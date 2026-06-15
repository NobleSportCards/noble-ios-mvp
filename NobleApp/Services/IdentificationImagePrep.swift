import CoreImage
import CoreImage.CIFilterBuiltins
import UIKit

/// Preprocesses the front image before it's sent to Ximilar (`sport_id`).
/// The provider never changes (D2) and credit discipline is preserved — these
/// are purely image improvements that make identification robust across
/// lighting, holders and clutter:
///   1. crop to the card face (drops a toploader/slab label band);
///   2. normalize colour + exposure (gray-world white balance, auto enhance,
///      gentle contrast, highlight rolloff for plastic glare);
///   3. resize to a higher cap than before so fine text survives.
///
/// Everything is pure CoreImage and DETERMINISTIC (same input bytes → same
/// output bytes), so the SHA-256 cache key stays stable and a re-scan of the
/// same capture still costs zero credits.
enum IdentificationImagePrep {
    /// Long-side cap for the uploaded image. Raised from the old 1000 so set
    /// logos / card numbers stay legible; named for golden-set calibration.
    static let maxDimension: CGFloat = 1400

    private static let ciContext = CIContext(options: [.cacheIntermediates: false])

    // MARK: — Public

    /// Crop to face → normalize → resize → JPEG. Returns nil only when the
    /// input can't be decoded (caller falls back to the raw bytes).
    static func prepare(_ jpeg: Data, maxDimension: CGFloat = IdentificationImagePrep.maxDimension) -> Data? {
        guard let image = UIImage(data: jpeg),
              let normalized = image.normalizedUp(),
              let cg = normalized.cgImage else { return nil }

        let face = self.cropToCardFace(cg)

        var ci = CIImage(cgImage: face)
        ci = self.grayWorldBalanced(ci)
        ci = self.autoEnhanced(ci)
        ci = self.contrastBoosted(ci)
        ci = self.highlightRolledOff(ci)

        guard let outCG = ciContext.createCGImage(ci, from: ci.extent) else { return nil }
        let resized = self.resizedDown(UIImage(cgImage: outCG), maxDimension: maxDimension)
        return resized.jpegData(compressionQuality: 0.85)
    }

    /// Composites an RGBA cutout over white → opaque JPEG. Sending the
    /// background-free card (rather than card + environment) is the single
    /// biggest reduction in "surrounding clutter" confusion for the matcher.
    static func flattenOnWhite(_ data: Data) -> Data? {
        guard let image = UIImage(data: data), let normalized = image.normalizedUp() else { return nil }
        let size = normalized.size
        guard size.width > 1, size.height > 1 else { return nil }

        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        let flattened = renderer.image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            normalized.draw(in: CGRect(origin: .zero, size: size))
        }
        return flattened.jpegData(compressionQuality: 0.9)
    }

    /// Pre-flight gate: is the card face sharp enough and not blown out? Lets
    /// the caller avoid spending a credit on an unusable capture. Deliberately
    /// permissive — only blocks clearly bad images (calibrate on the golden
    /// set). Normalization fixes exposure, so this keys on sharpness + severe
    /// clipping, which normalization can't recover.
    static func isUsable(_ jpeg: Data) -> Bool {
        guard let image = UIImage(data: jpeg),
              let normalized = image.normalizedUp(),
              let cg = normalized.cgImage else { return false }
        guard let stats = grayStats(self.cropToCardFace(cg)) else { return true }
        return stats.laplacianVariance >= 0.0004 && stats.clippedFraction <= 0.35
    }

    // MARK: — Crop

    private static func cropToCardFace(_ cg: CGImage) -> CGImage {
        guard let rect = HolderClassifier.innerCardRect(cg) else { return cg }
        let px = CGRect(
            x: rect.minX * CGFloat(cg.width),
            y: rect.minY * CGFloat(cg.height),
            width: rect.width * CGFloat(cg.width),
            height: rect.height * CGFloat(cg.height)
        ).integral
        return cg.cropping(to: px) ?? cg
    }

    // MARK: — Normalization (CoreImage)

    /// Gray-world white balance: neutralize a colour cast by scaling R and B
    /// so their average matches G. Averaged over the CENTRAL region only, so
    /// a white matte / background border doesn't skew the estimate.
    static func grayWorldBalanced(_ image: CIImage) -> CIImage {
        let extent = image.extent
        guard extent.width > 4, extent.height > 4 else { return image }
        let central = extent.insetBy(dx: extent.width * 0.2, dy: extent.height * 0.2)

        let average = CIFilter.areaAverage()
        average.inputImage = image
        average.extent = central
        guard let averaged = average.outputImage else { return image }

        var rgba = [Float](repeating: 0, count: 4)
        self.ciContext.render(
            averaged, toBitmap: &rgba, rowBytes: 16,
            bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
            format: .RGBAf, colorSpace: CGColorSpaceCreateDeviceRGB()
        )
        let r = rgba[0], g = rgba[1], b = rgba[2]
        guard r > 0.01, g > 0.01, b > 0.01 else { return image }

        // Clamp gains so an off colour is corrected without wild shifts.
        let gainR = CGFloat(min(1.6, max(0.6, g / r)))
        let gainB = CGFloat(min(1.6, max(0.6, g / b)))

        let matrix = CIFilter.colorMatrix()
        matrix.inputImage = image
        matrix.rVector = CIVector(x: gainR, y: 0, z: 0, w: 0)
        matrix.gVector = CIVector(x: 0, y: 1, z: 0, w: 0)
        matrix.bVector = CIVector(x: 0, y: 0, z: gainB, w: 0)
        matrix.aVector = CIVector(x: 0, y: 0, z: 0, w: 1)
        return matrix.outputImage ?? image
    }

    /// Apple's recommended auto exposure/tone chain for the histogram.
    private static func autoEnhanced(_ image: CIImage) -> CIImage {
        var result = image
        for filter in image.autoAdjustmentFilters(options: [.enhance: true, .redEye: false]) {
            filter.setValue(result, forKey: kCIInputImageKey)
            if let output = filter.outputImage { result = output }
        }
        return result
    }

    static func contrastBoosted(_ image: CIImage) -> CIImage {
        let filter = CIFilter.colorControls()
        filter.inputImage = image
        filter.contrast = 1.05
        filter.saturation = 1.03
        filter.brightness = 0
        return filter.outputImage ?? image
    }

    /// Pull highlights down to recover detail under specular plastic glare.
    static func highlightRolledOff(_ image: CIImage) -> CIImage {
        let filter = CIFilter.highlightShadowAdjust()
        filter.inputImage = image
        filter.highlightAmount = 0.7
        filter.shadowAmount = 0
        return filter.outputImage ?? image
    }

    // MARK: — Helpers

    private static func resizedDown(_ image: UIImage, maxDimension: CGFloat) -> UIImage {
        let longSide = max(image.size.width, image.size.height)
        guard longSide > maxDimension else { return image }
        let scale = maxDimension / longSide
        let target = CGSize(
            width: (image.size.width * scale).rounded(),
            height: (image.size.height * scale).rounded()
        )
        return image.scaled(to: target) ?? image
    }

    private static func grayStats(_ cg: CGImage) -> CaptureQualityGate.GrayStats? {
        let targetW = 256
        let scale = CGFloat(targetW) / CGFloat(cg.width)
        let w = targetW
        let h = max(8, Int(CGFloat(cg.height) * scale))
        var pixels = [UInt8](repeating: 0, count: w * h)
        guard let ctx = CGContext(
            data: &pixels, width: w, height: h,
            bitsPerComponent: 8, bytesPerRow: w,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .low
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        return CaptureQualityGate.stats(gray: pixels, width: w, height: h)
    }
}
