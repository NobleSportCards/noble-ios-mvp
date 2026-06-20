import CoreImage
import CoreImage.CIFilterBuiltins
import UIKit

/// Deterministic "faithful + clean" grade of the rectified card texture before
/// it becomes the 3D front/back (and the cutout RGB). The goal is FIDELITY:
/// reproduce the real card's colours (vivid as in the hand), correcting only a
/// mild light/white cast — gently, BOUNDED and CONSISTENTLY (the same treatment
/// for fronts and backs). It must never wash the colour out or shift it per
/// card.
///
/// Why this is deliberately light-touch (lesson from device scans): the old
/// chain (gray-world + homomorphic flat-field + hard highlight rolloff) made
/// the texture 15–25% darker and swung saturation by ±40–70% depending on the
/// card content — it neutralised the legitimately-blue card backs and crushed
/// highlights. So:
///   • white balance uses a NEAR-NEUTRAL (white-patch) reference — the bright,
///     low-chroma pixels (whites/grays on the card), NOT a global average — so
///     a strongly-coloured back is preserved, not "corrected" to gray;
///   • the lighting flat-field is gone (glare is handled earlier when a
///     multi-frame input is explicitly provided; flattening killed the real
///     brightness/relief);
///   • highlight rolloff is gentle (closer to 1.0 = barely pulls highlights);
///   • a bounded brightness-preservation step matches the output's mean luma
///     back to the input's, so the texture can't come out dim;
///   • contrast/saturation get only a tiny, UNIFORM nudge.
///
/// Fully deterministic (no `autoAdjust`) — same input bytes → same output
/// bytes, so any downstream hash/cache stays stable. Returns nil only if the
/// image can't be decoded; the caller then keeps the un-enhanced texture
/// (never worse). All tunables are named constants for device calibration.
enum TextureEnhancer {
    private static let ciContext = CIContext(options: [.cacheIntermediates: false])
    private static let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
    private static let deviceRGB = CGColorSpaceCreateDeviceRGB()

    // MARK: — Tunables (calibrate on device / golden set)

    /// White-patch reference: a pixel counts as a neutral light sample when its
    /// luma is in the top `wbLumaPercentile` AND its chroma (max−min RGB) is
    /// below `wbChromaMax`. Averaged → the illuminant estimate.
    static let wbLumaPercentile: CGFloat = 0.7
    static let wbChromaMax: CGFloat = 0.12
    static let wbMinSamples = 8
    /// Per-channel WB gain is clamped, then blended toward identity — so the
    /// correction is a nudge, never a wild shift (this is what stops backs from
    /// being desaturated).
    static let wbGainClampLow: CGFloat = 0.85
    static let wbGainClampHigh: CGFloat = 1.2
    static let wbBlend: CGFloat = 0.6

    /// Small, uniform pop (NOT content-dependent).
    static let contrast: CGFloat = 1.03
    static let saturation: CGFloat = 1.05

    /// Highlight rolloff — `CIHighlightShadowAdjust.highlightAmount` is 1.0 for
    /// "no change" and LOWER values pull highlights down. Keep it close to 1.0:
    /// just enough specular insurance without crushing whites/brightness.
    static let highlightAmount: CGFloat = 0.85

    /// Bounded brightness preservation: scale the final luma back toward the
    /// input's mean, clamped — the texture can't come out dim (or blown).
    static let brightnessGainClampLow: CGFloat = 0.9
    static let brightnessGainClampHigh: CGFloat = 1.15

    static let unsharpRadius: CGFloat = 2.0
    static let unsharpIntensity: CGFloat = 0.35

    // MARK: — Public

    static func enhance(_ image: UIImage) -> UIImage? {
        guard let normalized = image.normalizedUp(), let cg = normalized.cgImage else { return nil }
        let source = CIImage(cgImage: cg)

        var ci = source
        ci = self.whiteBalanced(ci) // near-neutral (white-patch) bounded WB
        ci = self.gradedContrastSaturation(ci) // tiny uniform pop
        ci = self.highlightRolledOff(ci) // gentle glare insurance
        ci = self.brightnessPreserved(ci, reference: source) // can't come out dim
        ci = self.sharpened(ci) // crispness last

        let rect = CGRect(x: 0, y: 0, width: cg.width, height: cg.height)
        guard let out = ciContext.createCGImage(
            ci, from: rect, format: .RGBA8, colorSpace: self.srgb
        ) else { return nil }
        return UIImage(cgImage: out, scale: 1, orientation: .up)
    }

    /// Texture path for the interactive 3D viewer. It intentionally preserves
    /// the captured card surface: no global sharpening, no saturation/contrast
    /// pop, no highlight rolloff. The renderer can add foil/plastic effects as
    /// separate lighting, but the base art must remain faithful.
    static func viewerFaithful(_ image: UIImage) -> UIImage? {
        guard let normalized = image.normalizedUp(), let cg = normalized.cgImage else { return nil }
        let ci = CIImage(cgImage: cg)
        let rect = CGRect(x: 0, y: 0, width: cg.width, height: cg.height)
        guard let out = ciContext.createCGImage(
            ci, from: rect, format: .RGBA8, colorSpace: self.srgb
        ) else { return nil }
        return UIImage(cgImage: out, scale: 1, orientation: .up)
    }

    // MARK: — White balance (near-neutral / white-patch reference)

    /// Neutralizes a mild colour cast using the brightest LOW-CHROMA pixels as
    /// the white reference (so a saturated card back is never "corrected" to
    /// gray). Gains are clamped + blended toward identity; no confident neutral
    /// region ⇒ no-op.
    static func whiteBalanced(_ image: CIImage) -> CIImage {
        guard let ref = nearNeutralReference(image) else { return image }
        let target = (ref.r + ref.g + ref.b) / 3
        guard target > 0.02 else { return image }

        func gain(_ c: CGFloat) -> CGFloat {
            guard c > 0.02 else { return 1 }
            let raw = max(self.wbGainClampLow, min(self.wbGainClampHigh, target / c))
            return 1 + self.wbBlend * (raw - 1)
        }
        let gr = gain(ref.r), gg = gain(ref.g), gb = gain(ref.b)

        let matrix = CIFilter.colorMatrix()
        matrix.inputImage = image
        matrix.rVector = CIVector(x: gr, y: 0, z: 0, w: 0)
        matrix.gVector = CIVector(x: 0, y: gg, z: 0, w: 0)
        matrix.bVector = CIVector(x: 0, y: 0, z: gb, w: 0)
        matrix.aVector = CIVector(x: 0, y: 0, z: 0, w: 1)
        return matrix.outputImage ?? image
    }

    /// Average RGB of the bright, near-neutral pixels (the white-patch
    /// reference). Renders a small sRGB sample so the percentile + chroma gate
    /// are display-referred and deterministic.
    static func nearNeutralReference(_ image: CIImage) -> (r: CGFloat, g: CGFloat, b: CGFloat)? {
        let extent = image.extent
        guard extent.width > 8, extent.height > 8 else { return nil }
        let w = 64
        let h = max(8, Int((64 * extent.height / extent.width).rounded()))
        let scaled = image.transformed(by: CGAffineTransform(
            scaleX: CGFloat(w) / extent.width, y: CGFloat(h) / extent.height
        ))
        var px = [UInt8](repeating: 0, count: w * h * 4)
        self.ciContext.render(
            scaled, toBitmap: &px, rowBytes: w * 4,
            bounds: CGRect(x: 0, y: 0, width: w, height: h),
            format: .RGBA8, colorSpace: self.deviceRGB
        )

        var lumas = [CGFloat](repeating: 0, count: w * h)
        for i in 0 ..< (w * h) {
            let r = CGFloat(px[i * 4]) / 255, g = CGFloat(px[i * 4 + 1]) / 255, b = CGFloat(px[i * 4 + 2]) / 255
            lumas[i] = 0.2126 * r + 0.7152 * g + 0.0722 * b
        }
        let lumaThreshold = lumas.sorted()[Int(CGFloat(w * h) * self.wbLumaPercentile)]

        var sr: CGFloat = 0, sg: CGFloat = 0, sb: CGFloat = 0, n = 0
        for i in 0 ..< (w * h) {
            let r = CGFloat(px[i * 4]) / 255, g = CGFloat(px[i * 4 + 1]) / 255, b = CGFloat(px[i * 4 + 2]) / 255
            let chroma = max(r, g, b) - min(r, g, b)
            if lumas[i] >= lumaThreshold, chroma <= self.wbChromaMax {
                sr += r
                sg += g
                sb += b
                n += 1
            }
        }
        guard n >= self.wbMinSamples else { return nil }
        return (sr / CGFloat(n), sg / CGFloat(n), sb / CGFloat(n))
    }

    // MARK: — Tone

    private static func gradedContrastSaturation(_ image: CIImage) -> CIImage {
        let filter = CIFilter.colorControls()
        filter.inputImage = image
        filter.contrast = Float(self.contrast)
        filter.saturation = Float(self.saturation)
        filter.brightness = 0
        return filter.outputImage ?? image
    }

    private static func highlightRolledOff(_ image: CIImage) -> CIImage {
        let filter = CIFilter.highlightShadowAdjust()
        filter.inputImage = image
        filter.highlightAmount = Float(self.highlightAmount)
        filter.shadowAmount = 0
        return filter.outputImage ?? image
    }

    /// Scales RGB so the output's mean luma matches the input's, clamped — the
    /// single guard that stops the grade from coming out dim.
    private static func brightnessPreserved(_ image: CIImage, reference: CIImage) -> CIImage {
        guard let refL = meanLuma(reference), let curL = meanLuma(image), curL > 0.01 else { return image }
        let gain = max(self.brightnessGainClampLow, min(self.brightnessGainClampHigh, refL / curL))
        guard abs(gain - 1) > 0.005 else { return image }
        let matrix = CIFilter.colorMatrix()
        matrix.inputImage = image
        matrix.rVector = CIVector(x: gain, y: 0, z: 0, w: 0)
        matrix.gVector = CIVector(x: 0, y: gain, z: 0, w: 0)
        matrix.bVector = CIVector(x: 0, y: 0, z: gain, w: 0)
        matrix.aVector = CIVector(x: 0, y: 0, z: 0, w: 1)
        return matrix.outputImage ?? image
    }

    private static func meanLuma(_ image: CIImage) -> CGFloat? {
        let extent = image.extent
        guard extent.width > 1, extent.height > 1 else { return nil }
        let average = CIFilter.areaAverage()
        average.inputImage = image
        average.extent = extent
        guard let out = average.outputImage else { return nil }
        var px = [UInt8](repeating: 0, count: 4)
        self.ciContext.render(
            out, toBitmap: &px, rowBytes: 4,
            bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
            format: .RGBA8, colorSpace: self.deviceRGB
        )
        let r = CGFloat(px[0]) / 255, g = CGFloat(px[1]) / 255, b = CGFloat(px[2]) / 255
        return 0.2126 * r + 0.7152 * g + 0.0722 * b
    }

    private static func sharpened(_ image: CIImage) -> CIImage {
        let sharpen = CIFilter.unsharpMask()
        sharpen.inputImage = image
        sharpen.radius = Float(self.unsharpRadius)
        sharpen.intensity = Float(self.unsharpIntensity)
        return sharpen.outputImage ?? image
    }
}
