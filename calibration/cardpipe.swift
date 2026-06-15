// cardpipe — macOS calibration harness for the Noble capture→3D pipeline.
//
// Runs the REAL Vision (VNDetectDocumentSegmentation) + CoreImage pipeline on
// still photos, so the capture→rectify→cutout→color path can be calibrated
// offline against the golden set (the Simulator has no Neural Engine and the
// device requires Xcode). It COMPILES the real, UIKit-free app code
// (CaptureGeometry, CardBoundaryRefiner, RectangleDetector) and PORTS the three
// UIImage-based stages (PerspectiveRectifier, CardMatteService, TextureEnhancer)
// to CGImage with byte-identical math/constants. Fixes found here are mirrored
// back into the app's Swift.
//
// Build: see calibration/run.sh. Usage: cardpipe <out-dir> <img1> [img2 ...]

import AppKit
import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Vision

// MARK: — Minimal app shims (so the ported stages compile unchanged)

enum HolderType { case raw, toploader, oneTouch, gradedSlab }

/// The app's fallback ladder uses this; not needed for well-detected cards.
enum SegmentationService {
    static func foregroundBoundingBox(in _: CGImage) -> CGRect? {
        nil
    }
}

// MARK: — I/O helpers

let ctx = CIContext(options: [.cacheIntermediates: false])
let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
let deviceRGB = CGColorSpaceCreateDeviceRGB()

/// Loads a still and bakes EXIF orientation so everything works in "up" space
/// (mirrors UIImage.normalizedUp()).
func loadOrientedCG(_ path: String) -> CGImage? {
    guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
          let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
    let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
    let orientation = (props?[kCGImagePropertyOrientation] as? UInt32) ?? 1
    if orientation == 1 { return cg }
    let oriented = CIImage(cgImage: cg).oriented(forExifOrientation: Int32(orientation))
    return ctx.createCGImage(oriented, from: oriented.extent)
}

func writePNG(_ cg: CGImage, _ path: String) {
    guard let dest = CGImageDestinationCreateWithURL(
        URL(fileURLWithPath: path) as CFURL, UTType.png.identifier as CFString, 1, nil
    ) else { return }
    CGImageDestinationAddImage(dest, cg, nil)
    CGImageDestinationFinalize(dest)
}

func scaleCG(_ cg: CGImage, to size: CGSize) -> CGImage? {
    let w = Int(size.width.rounded()), h = Int(size.height.rounded())
    guard w > 0, h > 0, let c = CGContext(
        data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
        space: srgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { return nil }
    c.interpolationQuality = .high
    c.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
    return c.makeImage()
}

// MARK: — Ported PerspectiveRectifier (CGImage)

struct RectOut {
    var cg: CGImage
    var usedCropFallback: Bool
    var cornerRadiusFraction: CGFloat = 0
    var preciseCorners: CardQuad?
}

enum Rectifier {
    static let outputHeight: CGFloat = 2100
    static let aspectRange: ClosedRange<CGFloat> = 0.5 ... 0.9
    static let captureMargin: CGFloat = 0.02
    static let refinedMargin: CGFloat = 0.003
    static let pass1Margin: CGFloat = 0.06
    static let skewToleranceDegrees: CGFloat = 0.5
    /// Standard TCG card face = 63mm × 88mm ≈ 0.716. The rectified card is
    /// snapped to this so steep-angle foreshortening can't distort it.
    static let canonicalCardAspect: CGFloat = 63.0 / 88.0
    /// Only snap when the portrait-oriented detected aspect is already card-like
    /// (else keep detected — avoids forcing a wrong shape onto a bad detection).
    static let snapAspectRange: ClosedRange<CGFloat> = 0.55 ... 0.92
    /// The rectified card keeps a uniform background GUTTER (not edge-to-edge)
    /// so the cutout step can re-detect the precise card edge against clean
    /// background and hug it with a transparent margin.
    static let gutterMargin: CGFloat = 0.10

    static func rectify(cg: CGImage) -> RectOut {
        let detector = RectangleDetector()
        if let twoPass = twoPassRectify(cg: cg, detector: detector) { return twoPass }
        if let obs = detector.detectDocumentObservation(in: cg),
           let refined = CardBoundaryRefiner.refine(observation: obs),
           let corrected = applyCorrection(cgImage: cg, quad: refined.quad, margin: gutterMargin)
        {
            return RectOut(cg: corrected, usedCropFallback: false, cornerRadiusFraction: refined.cornerRadiusFraction)
        }
        let candidates = [detector.detectDocument(in: cg), detector.detect(in: cg)]
        for case let quad? in candidates {
            if let corrected = applyCorrection(cgImage: cg, quad: quad) {
                return RectOut(cg: corrected, usedCropFallback: false)
            }
        }
        return RectOut(cg: cg, usedCropFallback: true)
    }

    static func twoPassRectify(cg: CGImage, detector: RectangleDetector) -> RectOut? {
        guard let obs1 = detector.detectDocumentObservation(in: cg),
              let refined1 = CardBoundaryRefiner.refine(observation: obs1),
              let pass1 = applyCorrection(cgImage: cg, quad: refined1.quad, margin: pass1Margin)
        else { return nil }
        guard let obs2 = detector.detectDocumentObservation(in: pass1),
              let refined2 = CardBoundaryRefiner.refine(observation: obs2),
              refined2.quad.fillFraction > 0.5,
              refined2.quad.maxCornerAngleDeviation < 14,
              let final = applyCorrection(cgImage: pass1, quad: refined2.quad, margin: gutterMargin)
        else { return nil }
        return RectOut(cg: final, usedCropFallback: false, cornerRadiusFraction: refined2.cornerRadiusFraction)
    }

    /// Detects the precise card edge on the rectified (gutter-bearing) image —
    /// reliable because the card now sits on clean background — so the cutout
    /// can hug it. Returns nil if no boundary (caller keeps axis-aligned).
    static func detectPreciseCorners(_ cg: CGImage) -> RefinedBoundary? {
        let detector = RectangleDetector()
        guard let obs = detector.detectDocumentObservation(in: cg),
              let refined = CardBoundaryRefiner.refine(observation: obs) else { return nil }
        return refined
    }

    /// Seed (low-res seg) → SUB-PIXEL refine (`CardEdgeRefiner`) → square if
    /// tilted → re-refine. Returns the final image + precise corners + radius.
    static func refineComposite(_ cg: CGImage) -> RectOut? {
        guard let seed = detectPreciseCorners(cg) else { return nil }
        let refined = CardEdgeRefiner.refine(cgImage: cg, seed: seed.quad, seedRadius: seed.cornerRadiusFraction)
        let best = refined?.quad ?? seed.quad
        let bestRadius = refined?.cornerRadiusFraction ?? seed.cornerRadiusFraction

        if self.skewDegrees(best) > self.skewToleranceDegrees,
           let squared = applyCorrection(cgImage: cg, quad: best, margin: gutterMargin)
        {
            if let seed2 = detectPreciseCorners(squared) {
                let refined2 = CardEdgeRefiner.refine(
                    cgImage: squared,
                    seed: seed2.quad,
                    seedRadius: seed2.cornerRadiusFraction
                )
                return RectOut(
                    cg: squared, usedCropFallback: false,
                    cornerRadiusFraction: refined2?.cornerRadiusFraction ?? seed2.cornerRadiusFraction,
                    preciseCorners: refined2?.quad ?? seed2.quad
                )
            }
            return RectOut(cg: squared, usedCropFallback: false, cornerRadiusFraction: bestRadius, preciseCorners: nil)
        }
        return RectOut(cg: cg, usedCropFallback: false, cornerRadiusFraction: bestRadius, preciseCorners: best)
    }

    static func skewDegrees(_ q: CardQuad) -> CGFloat {
        func deg(_ dx: CGFloat, _ dy: CGFloat) -> CGFloat {
            atan2(dy, dx) * 180 / .pi
        }
        let top = deg(q.topRight.x - q.topLeft.x, q.topRight.y - q.topLeft.y)
        let bottom = deg(q.bottomRight.x - q.bottomLeft.x, q.bottomRight.y - q.bottomLeft.y)
        let left = deg(q.bottomLeft.x - q.topLeft.x, q.bottomLeft.y - q.topLeft.y) - 90
        let right = deg(q.bottomRight.x - q.topRight.x, q.bottomRight.y - q.topRight.y) - 90
        return max(max(abs(top), abs(bottom)), max(abs(left), abs(right)))
    }

    static func expanded(_ quad: CardQuad, by fraction: CGFloat) -> CardQuad {
        let cx = (quad.topLeft.x + quad.topRight.x + quad.bottomRight.x + quad.bottomLeft.x) / 4
        let cy = (quad.topLeft.y + quad.topRight.y + quad.bottomRight.y + quad.bottomLeft.y) / 4
        func push(_ p: CGPoint) -> CGPoint {
            CGPoint(
                x: min(1, max(0, cx + (p.x - cx) * (1 + fraction))),
                y: min(1, max(0, cy + (p.y - cy) * (1 + fraction)))
            )
        }
        return CardQuad(
            topLeft: push(quad.topLeft),
            topRight: push(quad.topRight),
            bottomRight: push(quad.bottomRight),
            bottomLeft: push(quad.bottomLeft)
        )
    }

    /// Rotates the quad's corner roles 90° so a landscape-detected card maps to
    /// a PORTRAIT rectangle (the long physical edge becomes the height).
    static func rotatedToPortrait(_ q: CardQuad, imageW: CGFloat, imageH: CGFloat) -> CardQuad {
        func px(_ p: CGPoint) -> CGPoint {
            CGPoint(x: p.x * imageW, y: p.y * imageH)
        }
        let tl = px(q.topLeft), tr = px(q.topRight), br = px(q.bottomRight), bl = px(q.bottomLeft)
        let topLen = (hypot(tr.x - tl.x, tr.y - tl.y) + hypot(br.x - bl.x, br.y - bl.y)) / 2
        let sideLen = (hypot(bl.x - tl.x, bl.y - tl.y) + hypot(br.x - tr.x, br.y - tr.y)) / 2
        guard topLen > sideLen else { return q } // already portrait-assigned
        // Relabel so the short edge becomes the new top: newTL=BL, TR=TL, BR=TR, BL=BR.
        return CardQuad(topLeft: q.bottomLeft, topRight: q.topLeft, bottomRight: q.topRight, bottomLeft: q.bottomRight)
    }

    static func applyCorrection(cgImage: CGImage, quad rawQuad: CardQuad, margin: CGFloat = captureMargin) -> CGImage? {
        let width = CGFloat(cgImage.width), height = CGFloat(cgImage.height)
        let ciImage = CIImage(cgImage: cgImage)
        let oriented = self.rotatedToPortrait(self.expanded(rawQuad, by: margin), imageW: width, imageH: height)
        func ciPoint(_ p: CGPoint) -> CGPoint {
            CGPoint(x: p.x * width, y: (1 - p.y) * height)
        }
        let filter = CIFilter.perspectiveCorrection()
        filter.inputImage = ciImage
        filter.topLeft = ciPoint(oriented.topLeft)
        filter.topRight = ciPoint(oriented.topRight)
        filter.bottomRight = ciPoint(oriented.bottomRight)
        filter.bottomLeft = ciPoint(oriented.bottomLeft)
        guard var output = filter.outputImage else { return nil }
        output = output.transformed(by: CGAffineTransform(translationX: -output.extent.minX, y: -output.extent.minY))
        let naturalAspect = output.extent.width / output.extent.height
        // Snap to the canonical card aspect when card-like (removes foreshorten
        // distortion); else keep detected if plausible; else reject.
        let targetAspect: CGFloat
        if self.snapAspectRange.contains(naturalAspect) { targetAspect = self.canonicalCardAspect }
        else if self.aspectRange.contains(naturalAspect) { targetAspect = naturalAspect }
        else { return nil }
        let targetSize = CGSize(width: (outputHeight * targetAspect).rounded(), height: self.outputHeight)
        let sx = targetSize.width / output.extent.width, sy = targetSize.height / output.extent.height
        output = output.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
        return ctx.createCGImage(output, from: CGRect(origin: .zero, size: targetSize))
    }
}

// MARK: — Ported CardMatteService (CGImage)

enum Matte {
    static let cornerRadiusFraction: CGFloat = 0.05
    static let frameInsetFraction: CGFloat = 0.015
    static let refinedInsetFraction: CGFloat = 0.0015
    /// Transparent margin (fraction of the card bbox) kept around the rounded-
    /// quad cutout, so the silhouette reads as a clean isolated card.
    static let cutoutBboxMargin: CGFloat = 0.02

    struct Cutout { let cg: CGImage; let cornerRadiusFraction: CGFloat }

    static func makeCutout(
        from cg: CGImage,
        cornerRadiusFraction detectedRadius: CGFloat = 0,
        preciseCorners: CardQuad? = nil
    ) -> Cutout? {
        let width = cg.width, height = cg.height
        guard width > 16, height > 16 else { return nil }
        if let corners = preciseCorners,
           let quadCutout = makeQuadCutout(
               cg: cg,
               width: width,
               height: height,
               corners: corners,
               detectedRadius: detectedRadius
           )
        { return quadCutout }

        let refined = detectedRadius > 0
        let inset = refined ? self.refinedInsetFraction : self.frameInsetFraction
        let radiusFraction = refined ? detectedRadius : self.cornerRadiusFraction
        let rect = self.cardRect(width: width, height: height, insetFraction: inset)
        guard rect.width >= 16, rect.height >= 16 else { return nil }
        let radiusPx = radiusFraction * min(rect.width, rect.height)
        let alpha = self.roundedRectAlpha(width: width, height: height, rect: rect, radiusPx: radiusPx)
        guard let cutoutCG = composite(rgb: cg, alpha: alpha, width: width, height: height, crop: rect)
        else { return nil }
        return Cutout(cg: cutoutCG, cornerRadiusFraction: radiusFraction)
    }

    static func makeQuadCutout(
        cg: CGImage,
        width: Int,
        height: Int,
        corners: CardQuad,
        detectedRadius: CGFloat
    ) -> Cutout? {
        let pts = corners.scaled(to: CGSize(width: width, height: height))
        guard pts.count == 4 else { return nil }
        let topEdge = hypot(pts[1].x - pts[0].x, pts[1].y - pts[0].y)
        let leftEdge = hypot(pts[3].x - pts[0].x, pts[3].y - pts[0].y)
        let shortSide = min(topEdge, leftEdge)
        guard shortSide >= 16 else { return nil }
        let radiusFraction = detectedRadius > 0 ? detectedRadius : self.cornerRadiusFraction
        let radiusPx = radiusFraction * shortSide
        let alpha = self.roundedQuadAlpha(width: width, height: height, corners: pts, radiusPx: radiusPx)
        let xs = pts.map(\.x), ys = pts.map(\.y)
        guard let minX = xs.min(), let maxX = xs.max(), let minY = ys.min(), let maxY = ys.max() else { return nil }
        let raw = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        let bbox = raw.insetBy(dx: -raw.width * self.cutoutBboxMargin, dy: -raw.height * self.cutoutBboxMargin).integral
        guard bbox.width >= 16, bbox.height >= 16 else { return nil }
        guard let cutoutCG = composite(rgb: cg, alpha: alpha, width: width, height: height, crop: bbox)
        else { return nil }
        return Cutout(cg: cutoutCG, cornerRadiusFraction: radiusFraction)
    }

    static func roundedQuadAlpha(width: Int, height: Int, corners: [CGPoint], radiusPx: CGFloat) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: width * height)
        guard corners.count == 4, let c = CGContext(
            data: &bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return bytes }
        let h = CGFloat(height)
        let pts = corners.map { CGPoint(x: $0.x, y: h - $0.y) }
        var edges = [CGFloat](repeating: 0, count: 4)
        for i in 0 ..< 4 {
            let a = pts[i], b = pts[(i + 1) % 4]
            edges[i] = hypot(b.x - a.x, b.y - a.y)
        }
        let radius = max(0, min(radiusPx, (edges.min() ?? 0) / 2))
        c.move(to: CGPoint(x: (pts[3].x + pts[0].x) / 2, y: (pts[3].y + pts[0].y) / 2))
        for i in 0 ..< 4 {
            c.addArc(tangent1End: pts[i], tangent2End: pts[(i + 1) % 4], radius: radius)
        }
        c.closePath()
        c.setFillColor(gray: 1, alpha: 1)
        c.fillPath()
        return bytes
    }

    static func cardRect(width: Int, height: Int, insetFraction: CGFloat) -> CGRect {
        CGRect(x: 0, y: 0, width: width, height: height)
            .insetBy(dx: insetFraction * CGFloat(width), dy: insetFraction * CGFloat(height)).integral
    }

    static func roundedRectAlpha(width: Int, height: Int, rect: CGRect, radiusPx: CGFloat) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: width * height)
        guard let c = CGContext(
            data: &bytes,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        )
        else { return bytes }
        c.setFillColor(gray: 1, alpha: 1)
        let flipped = CGRect(x: rect.minX, y: CGFloat(height) - rect.maxY, width: rect.width, height: rect.height)
        let radius = min(radiusPx, min(rect.width, rect.height) / 2)
        c.addPath(CGPath(roundedRect: flipped, cornerWidth: radius, cornerHeight: radius, transform: nil))
        c.fillPath()
        return bytes
    }

    static func composite(rgb cg: CGImage, alpha: [UInt8], width: Int, height: Int, crop: CGRect) -> CGImage? {
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        guard let c = CGContext(
            data: &rgba,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: deviceRGB,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
        else { return nil }
        c.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
        for i in 0 ..< (width * height) {
            rgba[i * 4 + 3] = alpha[i]
        }
        guard let provider = CGDataProvider(data: Data(rgba) as CFData),
              let full = CGImage(
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bitsPerPixel: 32,
                  bytesPerRow: width * 4,
                  space: deviceRGB,
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: false,
                  intent: .defaultIntent
              )
        else { return nil }
        let cropRect = crop.integral.intersection(CGRect(x: 0, y: 0, width: width, height: height))
        guard cropRect.width >= 1, cropRect.height >= 1 else { return full }
        return full.cropping(to: cropRect) ?? full
    }
}

// MARK: — Ported TextureEnhancer (CGImage)

enum Enhancer {
    static let wbLumaPercentile: CGFloat = 0.7
    static let wbChromaMax: CGFloat = 0.12
    static let wbMinSamples = 8
    static let wbGainClampLow: CGFloat = 0.85
    static let wbGainClampHigh: CGFloat = 1.2
    static let wbBlend: CGFloat = 0.6
    static let contrast: CGFloat = 1.03
    static let saturation: CGFloat = 1.05
    static let highlightAmount: CGFloat = 0.85
    static let brightnessGainClampLow: CGFloat = 0.9
    static let brightnessGainClampHigh: CGFloat = 1.15
    static let unsharpRadius: CGFloat = 2.0
    static let unsharpIntensity: CGFloat = 0.35

    static func enhance(_ cg: CGImage) -> CGImage? {
        let source = CIImage(cgImage: cg)
        var ci = source
        ci = self.whiteBalanced(ci)
        ci = self.gradedContrastSaturation(ci)
        ci = self.highlightRolledOff(ci)
        ci = self.brightnessPreserved(ci, reference: source)
        ci = self.sharpened(ci)
        return ctx.createCGImage(
            ci,
            from: CGRect(x: 0, y: 0, width: cg.width, height: cg.height),
            format: .RGBA8,
            colorSpace: srgb
        )
    }

    static func whiteBalanced(_ image: CIImage) -> CIImage {
        guard let ref = nearNeutralReference(image) else { return image }
        let target = (ref.r + ref.g + ref.b) / 3
        guard target > 0.02 else { return image }
        func gain(_ c: CGFloat) -> CGFloat {
            guard c > 0.02 else { return 1 }
            let raw = max(wbGainClampLow, min(wbGainClampHigh, target / c))
            return 1 + self.wbBlend * (raw - 1)
        }
        let m = CIFilter.colorMatrix()
        m.inputImage = image
        m.rVector = CIVector(x: gain(ref.r), y: 0, z: 0, w: 0)
        m.gVector = CIVector(x: 0, y: gain(ref.g), z: 0, w: 0)
        m.bVector = CIVector(x: 0, y: 0, z: gain(ref.b), w: 0)
        m.aVector = CIVector(x: 0, y: 0, z: 0, w: 1)
        return m.outputImage ?? image
    }

    static func nearNeutralReference(_ image: CIImage) -> (r: CGFloat, g: CGFloat, b: CGFloat)? {
        let extent = image.extent
        guard extent.width > 8, extent.height > 8 else { return nil }
        let w = 64, h = max(8, Int((64 * extent.height / extent.width).rounded()))
        let scaled = image.transformed(by: CGAffineTransform(
            scaleX: CGFloat(w) / extent.width,
            y: CGFloat(h) / extent.height
        ))
        var px = [UInt8](repeating: 0, count: w * h * 4)
        ctx.render(
            scaled,
            toBitmap: &px,
            rowBytes: w * 4,
            bounds: CGRect(x: 0, y: 0, width: w, height: h),
            format: .RGBA8,
            colorSpace: deviceRGB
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
            if lumas[i] >= lumaThreshold,
               max(r, g, b) - min(r, g, b) <= self.wbChromaMax { sr += r; sg += g; sb += b; n += 1 }
        }
        guard n >= self.wbMinSamples else { return nil }
        return (sr / CGFloat(n), sg / CGFloat(n), sb / CGFloat(n))
    }

    static func gradedContrastSaturation(_ image: CIImage) -> CIImage {
        let f = CIFilter.colorControls()
        f.inputImage = image; f.contrast = Float(self.contrast); f.saturation = Float(self.saturation); f.brightness = 0
        return f.outputImage ?? image
    }

    static func highlightRolledOff(_ image: CIImage) -> CIImage {
        let f = CIFilter.highlightShadowAdjust()
        f.inputImage = image; f.highlightAmount = Float(self.highlightAmount); f.shadowAmount = 0
        return f.outputImage ?? image
    }

    static func brightnessPreserved(_ image: CIImage, reference: CIImage) -> CIImage {
        guard let refL = meanLuma(reference), let curL = meanLuma(image), curL > 0.01 else { return image }
        let gain = max(brightnessGainClampLow, min(brightnessGainClampHigh, refL / curL))
        guard abs(gain - 1) > 0.005 else { return image }
        let m = CIFilter.colorMatrix()
        m.inputImage = image
        m.rVector = CIVector(x: gain, y: 0, z: 0, w: 0)
        m.gVector = CIVector(x: 0, y: gain, z: 0, w: 0)
        m.bVector = CIVector(x: 0, y: 0, z: gain, w: 0)
        m.aVector = CIVector(x: 0, y: 0, z: 0, w: 1)
        return m.outputImage ?? image
    }

    static func meanLuma(_ image: CIImage) -> CGFloat? {
        let extent = image.extent
        guard extent.width > 1, extent.height > 1 else { return nil }
        let avg = CIFilter.areaAverage()
        avg.inputImage = image; avg.extent = extent
        guard let out = avg.outputImage else { return nil }
        var px = [UInt8](repeating: 0, count: 4)
        ctx.render(
            out,
            toBitmap: &px,
            rowBytes: 4,
            bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
            format: .RGBA8,
            colorSpace: deviceRGB
        )
        return 0.2126 * CGFloat(px[0]) / 255 + 0.7152 * CGFloat(px[1]) / 255 + 0.0722 * CGFloat(px[2]) / 255
    }

    static func sharpened(_ image: CIImage) -> CIImage {
        let s = CIFilter.unsharpMask()
        s.inputImage = image; s.radius = Float(self.unsharpRadius); s.intensity = Float(self.unsharpIntensity)
        return s.outputImage ?? image
    }
}

// MARK: — Diagnostics

/// Draws the detected quad + a checkerboard-backed cutout for visual review.
func cutoutOverChecker(_ cutout: CGImage) -> CGImage? {
    let w = cutout.width, h = cutout.height
    guard let c = CGContext(
        data: nil,
        width: w,
        height: h,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: srgb,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { return nil }
    let s = max(16, w / 24)
    for y in stride(from: 0, to: h, by: s) {
        for x in stride(from: 0, to: w, by: s) {
            let on = ((x / s) + (y / s)) % 2 == 0
            c.setFillColor(gray: on ? 0.85 : 0.6, alpha: 1)
            c.fill(CGRect(x: x, y: y, width: s, height: s))
        }
    }
    c.draw(cutout, in: CGRect(x: 0, y: 0, width: w, height: h))
    return c.makeImage()
}

// MARK: — main

@main enum Tool {
    static func main() {
        let args = CommandLine.arguments
        guard args.count >= 3 else {
            FileHandle.standardError.write("usage: cardpipe <out-dir> <img...>\n".data(using: .utf8)!)
            exit(2)
        }
        let outDir = args[1]
        try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)

        for path in args[2...] {
            let name = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
            guard let cg = loadOrientedCG(path) else { print("\(name): LOAD FAIL"); continue }

            // Rectify (upright, 0.716, gutter) → refineComposite (SUB-PIXEL
            // edge refine + square) → enhance → rounded-quad cutout hugging the
            // precise corners with a transparent margin.
            let rect = Rectifier.rectify(cg: cg)
            let refined = Rectifier.refineComposite(rect.cg)
            let finalCG = refined?.cg ?? rect.cg
            let precise = refined?.preciseCorners
            let radius = refined?.cornerRadiusFraction ?? rect.cornerRadiusFraction
            let textured = Enhancer.enhance(finalCG) ?? finalCG
            let cutout = Matte.makeCutout(from: textured, cornerRadiusFraction: radius, preciseCorners: precise)

            writePNG(textured, "\(outDir)/\(name)_rect.png")
            if let cut = cutout, let chk = cutoutOverChecker(cut.cg) { writePNG(chk, "\(outDir)/\(name)_cut.png") }

            let aspect = CGFloat(finalCG.width) / CGFloat(finalCG.height)
            let skew = precise.map { Rectifier.skewDegrees($0) } ?? -1
            print(String(
                format: "%@: rect=%dx%d aspect=%.3f fallback=%@ radius=%.4f corners=%@ skewDeg=%.2f cutout=%@",
                name,
                finalCG.width,
                finalCG.height,
                aspect,
                rect.usedCropFallback ? "YES" : "no",
                radius,
                precise == nil ? "nil" : "yes",
                skew,
                cutout == nil ? "NIL" : "ok"
            ))
        }
    }
}
