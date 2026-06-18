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
    static let pass1Margin: CGFloat = 0.12
    static let skewToleranceDegrees: CGFloat = 0.5
    /// Standard TCG card face = 63mm × 88mm ≈ 0.716. The rectified card is
    /// snapped to this so steep-angle foreshortening can't distort it.
    static let canonicalCardAspect: CGFloat = 63.0 / 88.0
    /// Only snap when the portrait-oriented detected aspect is already card-like
    /// (else keep detected — avoids forcing a wrong shape onto a bad detection).
    static let snapAspectRange: ClosedRange<CGFloat> = 0.55 ... 0.92
    /// Mirrors PerspectiveRectifier: override the canonical snap only with
    /// MEASURED intrinsics, when metric recovery is confident the card is
    /// genuinely non-standard. The harness has no measured intrinsics, so the
    /// override never fires here (golden parity with today's canonical snap).
    static let aspectSnapToleranceMeasured: CGFloat = 0.03
    /// The rectified card keeps a uniform background GUTTER (not edge-to-edge)
    /// so the cutout step can re-detect the precise card edge against clean
    /// background and hug it with a transparent margin.
    static let gutterMargin: CGFloat = 0.02
    static let conservativeGutterMargin: CGFloat = 0.12

    static func rectify(cg: CGImage) -> RectOut {
        let detector = RectangleDetector()
        if let twoPass = twoPassRectify(cg: cg, detector: detector) { return twoPass }
        if let obs = detector.detectDocumentObservation(in: cg),
           let refined = CardBoundaryRefiner.refine(observation: obs),
           let corrected = applyCorrection(cgImage: cg, quad: refined.quad, margin: conservativeGutterMargin)
        {
            return RectOut(
                cg: corrected,
                usedCropFallback: false,
                cornerRadiusFraction: refined.cornerRadiusFraction,
                preciseCorners: self.destinationQuad(margin: conservativeGutterMargin)
            )
        }
        let candidates = [detector.detectDocument(in: cg), detector.detect(in: cg)]
        for case let quad? in candidates {
            if let corrected = applyCorrection(cgImage: cg, quad: quad, margin: conservativeGutterMargin) {
                return RectOut(
                    cg: corrected,
                    usedCropFallback: false,
                    cornerRadiusFraction: Matte.cornerRadiusFraction,
                    preciseCorners: self.destinationQuad(margin: conservativeGutterMargin)
                )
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
        return RectOut(
            cg: final,
            usedCropFallback: false,
            cornerRadiusFraction: refined2.cornerRadiusFraction,
            preciseCorners: self.destinationQuad(margin: gutterMargin)
        )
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
    static func refineComposite(_ cg: CGImage, expectedMargin: CGFloat = gutterMargin) -> RectOut? {
        guard let seed = detectPreciseCorners(cg) else { return nil }
        let refined = CardEdgeRefiner.refine(cgImage: cg, seed: seed.quad, seedRadius: seed.cornerRadiusFraction)
        let best = refined?.quad ?? seed.quad
        let bestRadius = refined?.cornerRadiusFraction ?? seed.cornerRadiusFraction
        guard self.isPlausibleOuterBoundary(
            best,
            imageSize: CGSize(width: cg.width, height: cg.height),
            expectedMargin: expectedMargin
        ) else {
            return nil
        }
        guard self.matchesExpectedGutter(best, expectedMargin: expectedMargin) else {
            return nil
        }

        if self.skewDegrees(best) > self.skewToleranceDegrees,
           let squared = applyCorrection(cgImage: cg, quad: best, margin: expectedMargin)
        {
            if let seed2 = detectPreciseCorners(squared) {
                let refined2 = CardEdgeRefiner.refine(
                    cgImage: squared,
                    seed: seed2.quad,
                    seedRadius: seed2.cornerRadiusFraction
                )
                let corners = refined2?.quad ?? seed2.quad
                guard self.matchesExpectedGutter(corners, expectedMargin: expectedMargin) else {
                    return RectOut(cg: cg, usedCropFallback: false, cornerRadiusFraction: bestRadius, preciseCorners: best)
                }
                return RectOut(
                    cg: squared, usedCropFallback: false,
                    cornerRadiusFraction: refined2?.cornerRadiusFraction ?? seed2.cornerRadiusFraction,
                    preciseCorners: corners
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

    static func isPlausibleOuterBoundary(_ q: CardQuad, imageSize: CGSize) -> Bool {
        self.isPlausibleOuterBoundary(q, imageSize: imageSize, expectedMargin: self.gutterMargin)
    }

    static func isPlausibleOuterBoundary(
        _ q: CardQuad,
        imageSize: CGSize,
        expectedMargin: CGFloat
    ) -> Bool {
        guard imageSize.width > 0, imageSize.height > 0 else { return false }
        let box = q.boundingBox
        let pixelAspect = (box.width * imageSize.width) / max(1, box.height * imageSize.height)
        let fill = box.width * box.height
        let expectedSide = 1 / (1 + 2 * max(0, expectedMargin))
        let expectedFill = expectedSide * expectedSide
        let lowerFill = max(0.42, expectedFill * 0.74)
        return (0.69 ... 0.75).contains(pixelAspect) && (lowerFill ... 0.99).contains(fill)
    }

    static func destinationQuad(margin: CGFloat) -> CardQuad {
        let inset = margin > 0 ? margin / (1 + 2 * margin) : 0
        let minP = max(0, min(0.49, inset))
        let maxP = 1 - minP
        return CardQuad(
            topLeft: CGPoint(x: minP, y: minP),
            topRight: CGPoint(x: maxP, y: minP),
            bottomRight: CGPoint(x: maxP, y: maxP),
            bottomLeft: CGPoint(x: minP, y: maxP)
        )
    }

    static func matchesExpectedGutter(_ q: CardQuad, expectedMargin: CGFloat) -> Bool {
        let expected = self.destinationQuad(margin: expectedMargin).boundingBox
        let actual = q.boundingBox
        guard expected.width > 0, expected.height > 0 else { return false }
        let widthRatio = actual.width / expected.width
        let heightRatio = actual.height / expected.height
        let lower: CGFloat = expectedMargin >= self.conservativeGutterMargin * 0.8 ? 0.86 : 0.90
        let upper: CGFloat = expectedMargin >= self.conservativeGutterMargin * 0.8 ? 1.18 : 1.10
        return (lower ... upper).contains(widthRatio)
            && (lower ... upper).contains(heightRatio)
    }

    static func inferredMargin(from corners: CardQuad?) -> CGFloat? {
        guard let box = corners?.boundingBox, box.width > 0, box.height > 0 else { return nil }
        let inset = max(0, min(0.49, ((1 - box.width) + (1 - box.height)) / 4))
        guard inset < 0.49 else { return nil }
        return inset / max(0.001, 1 - 2 * inset)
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
        // Metric aspect recovery (mirrors PerspectiveRectifier): preserve a
        // genuinely non-standard cut instead of force-stretching it to canonical.
        let imageSizePx = CGSize(width: width, height: height)
        let intr = CameraIntrinsics.centered(imageSize: imageSizePx)
        let metricAspect = AspectRecovery.recover(
            cornersPx: oriented.scaled(to: imageSizePx), intrinsics: intr
        ).map { CGFloat($0) }
        let naturalAspect = output.extent.width / output.extent.height
        // Snap to the canonical card aspect when card-like (removes foreshorten
        // distortion); override only on a confident non-standard metric aspect;
        // else keep detected if plausible; else reject.
        let targetAspect: CGFloat
        if self.snapAspectRange.contains(naturalAspect) {
            if intr.hasValue, let m = metricAspect, self.aspectRange.contains(m),
               abs(m - self.canonicalCardAspect) > self.aspectSnapToleranceMeasured {
                targetAspect = m
            } else { targetAspect = self.canonicalCardAspect }
        }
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
    typealias ColorSample = (r: Double, g: Double, b: Double, meanDistance: Double, count: Int)

    struct Metrics {
        let alphaBounds: CGRect
        let alphaBBoxAspect: CGFloat
        let opaqueBackgroundPixelCount: Int
        let backgroundSliverScore: Double
        let rgbContaminationScore: Double
        let edgeCompletenessScore: Double
        let transparentBorderErrorPx: CGFloat

        static let empty = Metrics(
            alphaBounds: .zero,
            alphaBBoxAspect: 0,
            opaqueBackgroundPixelCount: 0,
            backgroundSliverScore: 0,
            rgbContaminationScore: 0,
            edgeCompletenessScore: 0,
            transparentBorderErrorPx: 0
        )
    }

    static let cornerRadiusFraction: CGFloat = 0.04
    static let frameInsetFraction: CGFloat = 0.002
    static let refinedInsetFraction: CGFloat = 0
    /// Transparent margin (fraction of the card bbox) — mirrors CardMatteService:
    /// near-zero so the cutout equals the card silhouette (a wider ring made the
    /// 3D plane sit outside the card and read as a "white border").
    static let cutoutBboxMargin: CGFloat = 0.006
    static let cutoutPaddingPx: CGFloat = 2
    static let visibleAlphaThreshold: UInt8 = 28
    static let maxAutoBackgroundSliverScore: Double = 0.0025
    static let enableOpaqueBackgroundColorTrim = true
    static let quadSafetyOutsetFraction: CGFloat = 0
    static let boundaryPreservationOutsetFraction: CGFloat = 0.018
    static let canonicalAlphaAspectRange: ClosedRange<CGFloat> = 0.706 ... 0.726
    static let expandedCanonicalAlphaAspectRange: ClosedRange<CGFloat> = 0.700 ... 0.732
    static let maxAspectExpansionFraction: CGFloat = 0.14
    static let minimumOuterRecoveryExpansionFraction: CGFloat = 0.004

    struct Cutout { let cg: CGImage; let cornerRadiusFraction: CGFloat; let metrics: Metrics }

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
        let gutterInset = Rectifier.gutterMargin / (1 + 2 * Rectifier.gutterMargin)
        let inset = refined ? max(self.refinedInsetFraction, gutterInset) : self.frameInsetFraction
        let radiusFraction = refined ? detectedRadius : self.cornerRadiusFraction
        let rect = self.cardRect(width: width, height: height, insetFraction: inset)
        guard rect.width >= 16, rect.height >= 16 else { return nil }
        let radiusPx = radiusFraction * min(rect.width, rect.height)
        var alpha = self.roundedRectAlpha(width: width, height: height, rect: rect, radiusPx: radiusPx)
        alpha = self.trimConnectedBackgroundFringe(cg: cg, alpha: alpha, width: width, height: height)
        let crop = self.cropRect(forAlpha: alpha, width: width, height: height, padding: self.cutoutPaddingPx) ?? rect
        guard let result = composite(rgb: cg, alpha: alpha, width: width, height: height, crop: crop)
        else { return nil }
        let resultPenalty = self.cutoutBackgroundPenalty(result.metrics)
        if resultPenalty > self.maxAutoBackgroundSliverScore,
           let insetRect = self.localInsetCardRectByForegroundScan(
               cg: cg,
               width: width,
               height: height,
               alpha: alpha,
               alphaBounds: result.metrics.alphaBounds
           )
        {
            var insetAlpha = self.roundedRectAlpha(
                width: width,
                height: height,
                rect: insetRect,
                radiusPx: radiusFraction * min(insetRect.width, insetRect.height)
            )
            insetAlpha = self.trimConnectedBackgroundFringe(cg: cg, alpha: insetAlpha, width: width, height: height)
            let insetCrop = self.cropRect(forAlpha: insetAlpha, width: width, height: height, padding: self.cutoutPaddingPx)
                ?? insetRect.insetBy(dx: -self.cutoutPaddingPx, dy: -self.cutoutPaddingPx)
            if let insetResult = composite(rgb: cg, alpha: insetAlpha, width: width, height: height, crop: insetCrop),
               self.shouldPreferCleanerBackgroundCandidate(
                   insetResult.metrics,
                   over: result.metrics,
                   baselinePenalty: resultPenalty
               )
            {
                return Cutout(cg: insetResult.image, cornerRadiusFraction: radiusFraction, metrics: insetResult.metrics)
            }
        }
        return Cutout(cg: result.image, cornerRadiusFraction: radiusFraction, metrics: result.metrics)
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
        let safePts = aspectProtected(pts, width: width, height: height, targetAspect: Rectifier.canonicalCardAspect)
        let protectedPts = outset(
            safePts,
            width: width,
            height: height,
            fraction: boundaryPreservationOutsetFraction
        )
        let topEdge = hypot(protectedPts[1].x - protectedPts[0].x, protectedPts[1].y - protectedPts[0].y)
        let leftEdge = hypot(protectedPts[3].x - protectedPts[0].x, protectedPts[3].y - protectedPts[0].y)
        let shortSide = min(topEdge, leftEdge)
        guard shortSide >= 16 else { return nil }
        let radiusFraction = detectedRadius > 0 ? detectedRadius : self.cornerRadiusFraction
        let originalShortSide = min(
            hypot(pts[1].x - pts[0].x, pts[1].y - pts[0].y),
            hypot(pts[3].x - pts[0].x, pts[3].y - pts[0].y)
        )
        let originalRadiusPx = radiusFraction * originalShortSide
        let radiusPx = radiusFraction * shortSide
        var alpha = self.roundedQuadAlpha(width: width, height: height, corners: protectedPts, radiusPx: radiusPx)
        let usedSafetyOutset = pointsDiffer(protectedPts, pts)
        alpha = self.trimConnectedBackgroundFringe(cg: cg, alpha: alpha, width: width, height: height)
        let crop = self.cropRect(forAlpha: alpha, width: width, height: height, padding: self.cutoutPaddingPx)
            ?? self.boundingRect(points: protectedPts).insetBy(dx: -self.cutoutPaddingPx, dy: -self.cutoutPaddingPx)
        guard let result = composite(rgb: cg, alpha: alpha, width: width, height: height, crop: crop)
        else { return nil }
        let resultPenalty = self.cutoutBackgroundPenalty(result.metrics)
        if let scannedQuad = self.outerCardQuadByEdgeScan(cg: cg, width: width, height: height) {
            let scannedShortSide = self.shortSide(points: scannedQuad)
            if scannedShortSide >= 16 {
                var scannedAlpha = self.roundedQuadAlpha(
                    width: width,
                    height: height,
                    corners: scannedQuad,
                    radiusPx: radiusFraction * scannedShortSide
                )
                scannedAlpha = self.trimConnectedBackgroundFringe(cg: cg, alpha: scannedAlpha, width: width, height: height)
                let scannedCrop = self.cropRect(forAlpha: scannedAlpha, width: width, height: height, padding: self.cutoutPaddingPx)
                    ?? self.boundingRect(points: scannedQuad).insetBy(dx: -self.cutoutPaddingPx, dy: -self.cutoutPaddingPx)
                if let scannedResult = composite(rgb: cg, alpha: scannedAlpha, width: width, height: height, crop: scannedCrop),
                   self.shouldPreferOuterBoundaryRecovery(
                       scannedResult.metrics,
                       over: result.metrics,
                       baselinePenalty: resultPenalty
                   )
                {
                    return Cutout(cg: scannedResult.image, cornerRadiusFraction: radiusFraction, metrics: scannedResult.metrics)
                }
            }
        }
        if resultPenalty > self.maxAutoBackgroundSliverScore {
            if let insetRect = self.localInsetCardRectByForegroundScan(
                cg: cg,
                width: width,
                height: height,
                alpha: alpha,
                alphaBounds: result.metrics.alphaBounds
            ) {
                var insetAlpha = self.roundedRectAlpha(
                    width: width,
                    height: height,
                    rect: insetRect,
                    radiusPx: radiusFraction * min(insetRect.width, insetRect.height)
                )
                insetAlpha = self.trimConnectedBackgroundFringe(cg: cg, alpha: insetAlpha, width: width, height: height)
                let insetCrop = self.cropRect(forAlpha: insetAlpha, width: width, height: height, padding: self.cutoutPaddingPx)
                    ?? insetRect.insetBy(dx: -self.cutoutPaddingPx, dy: -self.cutoutPaddingPx)
                if let insetResult = composite(rgb: cg, alpha: insetAlpha, width: width, height: height, crop: insetCrop),
                   self.shouldPreferCleanerBackgroundCandidate(
                       insetResult.metrics,
                       over: result.metrics,
                       baselinePenalty: resultPenalty
                   )
                {
                    return Cutout(cg: insetResult.image, cornerRadiusFraction: radiusFraction, metrics: insetResult.metrics)
                }
            }

            if let scannedQuad = self.outerCardQuadByEdgeScan(cg: cg, width: width, height: height) {
                let scannedShortSide = self.shortSide(points: scannedQuad)
                if scannedShortSide >= 16 {
                    var scannedAlpha = self.roundedQuadAlpha(
                        width: width,
                        height: height,
                        corners: scannedQuad,
                        radiusPx: radiusFraction * scannedShortSide
                    )
                    scannedAlpha = self.trimConnectedBackgroundFringe(cg: cg, alpha: scannedAlpha, width: width, height: height)
                    let scannedCrop = self.cropRect(forAlpha: scannedAlpha, width: width, height: height, padding: self.cutoutPaddingPx)
                        ?? self.boundingRect(points: scannedQuad).insetBy(dx: -self.cutoutPaddingPx, dy: -self.cutoutPaddingPx)
                    if let scannedResult = composite(rgb: cg, alpha: scannedAlpha, width: width, height: height, crop: scannedCrop),
                       self.shouldPreferCleanerBackgroundCandidate(
                           scannedResult.metrics,
                           over: result.metrics,
                           baselinePenalty: resultPenalty
                       )
                    {
                        return Cutout(cg: scannedResult.image, cornerRadiusFraction: radiusFraction, metrics: scannedResult.metrics)
                    }
                }
            }

            if let scannedRect = self.outerCardRectByEdgeScan(cg: cg, width: width, height: height) {
                var scannedAlpha = self.roundedRectAlpha(
                    width: width,
                    height: height,
                    rect: scannedRect,
                    radiusPx: radiusFraction * min(scannedRect.width, scannedRect.height)
                )
                scannedAlpha = self.trimConnectedBackgroundFringe(cg: cg, alpha: scannedAlpha, width: width, height: height)
                let scannedCrop = self.cropRect(forAlpha: scannedAlpha, width: width, height: height, padding: self.cutoutPaddingPx)
                    ?? scannedRect.insetBy(dx: -self.cutoutPaddingPx, dy: -self.cutoutPaddingPx)
                if let scannedResult = composite(rgb: cg, alpha: scannedAlpha, width: width, height: height, crop: scannedCrop),
                   self.shouldPreferCleanerBackgroundCandidate(
                       scannedResult.metrics,
                       over: result.metrics,
                       baselinePenalty: resultPenalty
                   )
                {
                    return Cutout(cg: scannedResult.image, cornerRadiusFraction: radiusFraction, metrics: scannedResult.metrics)
                }
            }
        }
        if resultPenalty > self.maxAutoBackgroundSliverScore {
            let expandedRadiusFraction = min(0.065, radiusFraction + 0.012)
            if expandedRadiusFraction > radiusFraction + 0.001 {
                let expandedRadiusPx = expandedRadiusFraction * shortSide
                var radiusAlpha = self.roundedQuadAlpha(
                    width: width,
                    height: height,
                    corners: protectedPts,
                    radiusPx: expandedRadiusPx
                )
                radiusAlpha = self.trimConnectedBackgroundFringe(cg: cg, alpha: radiusAlpha, width: width, height: height)
                let radiusCrop = self.cropRect(forAlpha: radiusAlpha, width: width, height: height, padding: self.cutoutPaddingPx)
                    ?? self.boundingRect(points: protectedPts).insetBy(dx: -self.cutoutPaddingPx, dy: -self.cutoutPaddingPx)
                if let radiusResult = composite(rgb: cg, alpha: radiusAlpha, width: width, height: height, crop: radiusCrop),
                   radiusResult.metrics.alphaBBoxAspect >= self.canonicalAlphaAspectRange.lowerBound,
                   radiusResult.metrics.alphaBBoxAspect <= self.canonicalAlphaAspectRange.upperBound,
                   radiusResult.metrics.edgeCompletenessScore >= 0.98,
                   self.cutoutBackgroundPenalty(radiusResult.metrics) + 0.002 < resultPenalty
                {
                    return Cutout(cg: radiusResult.image, cornerRadiusFraction: expandedRadiusFraction, metrics: radiusResult.metrics)
                }
            }
        }
        let resultAspectOutsideStandard = !self.canonicalAlphaAspectRange.contains(result.metrics.alphaBBoxAspect)
        if usedSafetyOutset, resultPenalty > self.maxAutoBackgroundSliverScore || resultAspectOutsideStandard {
            var fallbackAlpha = self.roundedQuadAlpha(
                width: width,
                height: height,
                corners: pts,
                radiusPx: originalRadiusPx
            )
            fallbackAlpha = self.trimConnectedBackgroundFringe(cg: cg, alpha: fallbackAlpha, width: width, height: height)
            let fallbackCrop = self.cropRect(forAlpha: fallbackAlpha, width: width, height: height, padding: self.cutoutPaddingPx)
                ?? self.boundingRect(points: pts).insetBy(dx: -self.cutoutPaddingPx, dy: -self.cutoutPaddingPx)
            if let fallback = composite(rgb: cg, alpha: fallbackAlpha, width: width, height: height, crop: fallbackCrop),
               fallback.metrics.alphaBBoxAspect >= self.canonicalAlphaAspectRange.lowerBound,
               fallback.metrics.alphaBBoxAspect <= self.canonicalAlphaAspectRange.upperBound,
               fallback.metrics.alphaBounds.width >= result.metrics.alphaBounds.width * 0.965,
               fallback.metrics.alphaBounds.height >= result.metrics.alphaBounds.height * 0.965,
               self.cutoutBackgroundPenalty(fallback.metrics) <= max(
                   resultPenalty + 0.003,
                   self.maxAutoBackgroundSliverScore
               )
            {
                return Cutout(cg: fallback.image, cornerRadiusFraction: radiusFraction, metrics: fallback.metrics)
            }
        }
        return Cutout(cg: result.image, cornerRadiusFraction: radiusFraction, metrics: result.metrics)
    }

    static func cutoutBackgroundPenalty(_ metrics: Metrics) -> Double {
        max(
            metrics.backgroundSliverScore,
            metrics.rgbContaminationScore,
            Double(metrics.opaqueBackgroundPixelCount) / 1200.0
        )
    }

    static func shouldPreferCleanerBackgroundCandidate(
        _ candidate: Metrics,
        over baseline: Metrics,
        baselinePenalty: Double
    ) -> Bool {
        let candidatePenalty = self.cutoutBackgroundPenalty(candidate)
        let candidateAspectError = abs(candidate.alphaBBoxAspect - Rectifier.canonicalCardAspect)
        let baselineAspectError = abs(baseline.alphaBBoxAspect - Rectifier.canonicalCardAspect)
        let requiredImprovement = baselinePenalty > 0.03 ? 0.003 : 0.0008
        let minPreservedExtent = baselinePenalty > 0.015 ? 0.86 : 0.94
        return candidate.alphaBBoxAspect >= self.canonicalAlphaAspectRange.lowerBound
            && candidate.alphaBBoxAspect <= self.canonicalAlphaAspectRange.upperBound
            && candidateAspectError <= max(0.006, baselineAspectError + 0.001)
            && candidate.edgeCompletenessScore >= 0.98
            && candidate.alphaBounds.width >= baseline.alphaBounds.width * minPreservedExtent
            && candidate.alphaBounds.height >= baseline.alphaBounds.height * minPreservedExtent
            && candidatePenalty + requiredImprovement < baselinePenalty
    }

    static func shouldPreferOuterBoundaryRecovery(
        _ candidate: Metrics,
        over baseline: Metrics,
        baselinePenalty: Double
    ) -> Bool {
        let candidatePenalty = self.cutoutBackgroundPenalty(candidate)
        let candidateAspectError = abs(candidate.alphaBBoxAspect - Rectifier.canonicalCardAspect)
        let baselineAspectError = abs(baseline.alphaBBoxAspect - Rectifier.canonicalCardAspect)
        let minWidthRecovery = max(2, baseline.alphaBounds.width * minimumOuterRecoveryExpansionFraction)
        let minHeightRecovery = max(2, baseline.alphaBounds.height * minimumOuterRecoveryExpansionFraction)
        let expandsWidth = candidate.alphaBounds.width >= baseline.alphaBounds.width + minWidthRecovery
        let expandsHeight = candidate.alphaBounds.height >= baseline.alphaBounds.height + minHeightRecovery
        let recoversLeft = candidate.alphaBounds.minX <= baseline.alphaBounds.minX - minWidthRecovery
            && candidate.alphaBounds.maxX >= baseline.alphaBounds.maxX - minWidthRecovery
        let recoversRight = candidate.alphaBounds.maxX >= baseline.alphaBounds.maxX + minWidthRecovery
            && candidate.alphaBounds.minX <= baseline.alphaBounds.minX + minWidthRecovery
        let recoversTop = candidate.alphaBounds.minY <= baseline.alphaBounds.minY - minHeightRecovery
            && candidate.alphaBounds.maxY >= baseline.alphaBounds.maxY - minHeightRecovery
        let recoversBottom = candidate.alphaBounds.maxY >= baseline.alphaBounds.maxY + minHeightRecovery
            && candidate.alphaBounds.minY <= baseline.alphaBounds.minY + minHeightRecovery
        let recoversSpecificSide = recoversLeft || recoversRight || recoversTop || recoversBottom
        let preservesArea = candidate.alphaBounds.width >= baseline.alphaBounds.width * 0.992
            && candidate.alphaBounds.height >= baseline.alphaBounds.height * 0.992
        let boundedExpansion = candidate.alphaBounds.width <= baseline.alphaBounds.width * 1.28
            && candidate.alphaBounds.height <= baseline.alphaBounds.height * 1.28
        let cleanEnough = candidatePenalty <= max(self.maxAutoBackgroundSliverScore, baselinePenalty + 0.0015)
            && candidate.opaqueBackgroundPixelCount <= baseline.opaqueBackgroundPixelCount + 8
            && candidate.rgbContaminationScore <= max(0.016, baseline.rgbContaminationScore + 0.003)

        return candidate.alphaBBoxAspect >= self.canonicalAlphaAspectRange.lowerBound
            && candidate.alphaBBoxAspect <= self.canonicalAlphaAspectRange.upperBound
            && candidateAspectError <= max(0.006, baselineAspectError + 0.001)
            && candidate.edgeCompletenessScore >= max(0.985, baseline.edgeCompletenessScore - 0.004)
            && preservesArea
            && boundedExpansion
            && cleanEnough
            && (expandsWidth || expandsHeight || recoversSpecificSide)
    }

    static func shortSide(points: [CGPoint]) -> CGFloat {
        guard points.count == 4 else { return 0 }
        return min(
            hypot(points[1].x - points[0].x, points[1].y - points[0].y),
            hypot(points[3].x - points[0].x, points[3].y - points[0].y)
        )
    }

    static func outset(_ points: [CGPoint], width: Int, height: Int, fraction: CGFloat) -> [CGPoint] {
        guard points.count == 4, fraction > 0 else { return points }
        let cx = points.reduce(CGFloat(0)) { $0 + $1.x } / CGFloat(points.count)
        let cy = points.reduce(CGFloat(0)) { $0 + $1.y } / CGFloat(points.count)
        let maxX = CGFloat(width - 1)
        let maxY = CGFloat(height - 1)
        return points.map { p in
            CGPoint(
                x: min(maxX, max(0, cx + (p.x - cx) * (1 + fraction))),
                y: min(maxY, max(0, cy + (p.y - cy) * (1 + fraction)))
            )
        }
    }

    static func aspectProtected(_ points: [CGPoint], width: Int, height: Int, targetAspect: CGFloat) -> [CGPoint] {
        guard points.count == 4 else { return points }
        let box = boundingRect(points: points)
        guard box.width > 1, box.height > 1 else { return points }
        let aspect = box.width / box.height
        guard !(canonicalAlphaAspectRange.lowerBound ... canonicalAlphaAspectRange.upperBound).contains(aspect),
              targetAspect > 0 else { return points }
        guard aspect < canonicalAlphaAspectRange.lowerBound else { return points }

        let desiredWidth = min(CGFloat(width), box.height * targetAspect)
        let scaleX = min(1 + maxAspectExpansionFraction, max(1, desiredWidth / box.width))
        guard scaleX > 1 else { return points }
        let cx = box.midX
        let maxX = CGFloat(width - 1)
        let maxY = CGFloat(height - 1)
        return points.map { p in
            CGPoint(
                x: min(maxX, max(0, cx + (p.x - cx) * scaleX)),
                y: min(maxY, max(0, p.y))
            )
        }
    }

    static func pointsDiffer(_ lhs: [CGPoint], _ rhs: [CGPoint]) -> Bool {
        guard lhs.count == rhs.count else { return true }
        return zip(lhs, rhs).contains { a, b in
            abs(a.x - b.x) > 0.01 || abs(a.y - b.y) > 0.01
        }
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

    static func boundingRect(points: [CGPoint]) -> CGRect {
        guard let minX = points.map(\.x).min(),
              let maxX = points.map(\.x).max(),
              let minY = points.map(\.y).min(),
              let maxY = points.map(\.y).max()
        else { return .zero }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY).integral
    }

    static func cropRect(forAlpha alpha: [UInt8], width: Int, height: Int, padding: CGFloat) -> CGRect? {
        guard let bbox = alphaBoundingBox(alpha, width: width, height: height, threshold: 8) else { return nil }
        return bbox
            .insetBy(dx: -padding, dy: -padding)
            .integral
    }

    static func alphaBoundingBox(_ alpha: [UInt8], width: Int, height: Int, threshold: UInt8) -> CGRect? {
        var minX = width
        var minY = height
        var maxX = -1
        var maxY = -1
        for y in 0 ..< height {
            let row = y * width
            for x in 0 ..< width where alpha[row + x] > threshold {
                minX = min(minX, x)
                minY = min(minY, y)
                maxX = max(maxX, x)
                maxY = max(maxY, y)
            }
        }
        guard maxX >= minX, maxY >= minY else { return nil }
        return CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
    }

    static func trimConnectedBackgroundFringe(cg: CGImage, alpha: [UInt8], width: Int, height: Int) -> [UInt8] {
        let debug = ProcessInfo.processInfo.environment["NOBLE_MATTE_DEBUG"] == "1"
        guard alpha.count == width * height,
              let rgba = rgbBytes(cg: cg, width: width, height: height),
              let box = alphaBoundingBox(alpha, width: width, height: height, threshold: 8)
        else { return alpha }

        let rawBackgroundSamples = outerBackgroundColorSamples(
            rgba: rgba,
            alpha: alpha,
            width: width,
            height: height,
            alphaBox: box
        )
        if debug { FileHandle.standardError.write("matte rawSamples=\(rawBackgroundSamples.count) ".data(using: .utf8)!) }
        guard !rawBackgroundSamples.isEmpty else { return alpha }
        let innerEdgeSample = innerEdgeColorSample(rgba: rgba, alpha: alpha, width: width, height: height, alphaBox: box)
        let separatedBackgroundSamples = backgroundSamplesSeparatedFromCard(
            rawBackgroundSamples,
            innerEdgeSample: innerEdgeSample,
            allowTexturedFallback: true
        ).filter { looksLikeSceneBackground($0) && !looksLikeCardBorderSample($0) }
        let warmBackgroundSamples = separatedBackgroundSamples.filter { isWarmWoodSample($0) }
        let backgroundSamples = warmBackgroundSamples.isEmpty ? separatedBackgroundSamples : warmBackgroundSamples
        let warmDominantBackground = !warmBackgroundSamples.isEmpty
        let rawSceneSamples = rawBackgroundSamples.filter {
            looksLikeSceneBackground($0) && !looksLikeCardBorderSample($0)
        }
        let rawWarmSceneSamples = rawSceneSamples.filter { isWarmWoodSample($0) }
        let strictSceneSamples = rawWarmSceneSamples.isEmpty ? rawSceneSamples : rawWarmSceneSamples
        if debug {
            let parts = backgroundSamples.map {
                String(format: "(%.0f,%.0f,%.0f md=%.1f n=%d)", $0.r, $0.g, $0.b, $0.meanDistance, $0.count)
            }.joined(separator: ",")
            FileHandle.standardError.write("bgSamples=\(backgroundSamples.count) \(parts)\n".data(using: .utf8)!)
        }
        guard !backgroundSamples.isEmpty else { return alpha }
        let haloCandidateAlpha = trimLowAlphaBackgroundHalo(
            rgba: rgba,
            alpha: alpha,
            width: width,
            height: height,
            alphaBox: box,
            backgroundSamples: backgroundSamples
        )
        let haloTrimmedAlpha = cardAspectPreservingAlpha(
            haloCandidateAlpha,
            fallback: alpha,
            originalBox: box,
            width: width,
            height: height,
            minPreservedFraction: 0.985
        )
        guard enableOpaqueBackgroundColorTrim else {
            return keepLargestAlphaComponent(haloTrimmedAlpha, width: width, height: height)
        }
        let basePerimeterBand = max(8, min(34, Int((CGFloat(min(width, height)) * 0.04).rounded())))
        let baseFloodBand = max(basePerimeterBand, min(72, Int((CGFloat(min(width, height)) * 0.045).rounded())))
        let minX = max(0, Int(box.minX))
        let minY = max(0, Int(box.minY))
        let maxX = min(width - 1, Int(box.maxX) - 1)
        let maxY = min(height - 1, Int(box.maxY) - 1)
        guard minX <= maxX, minY <= maxY else { return alpha }

        let alphaArea = haloTrimmedAlpha.reduce(0) { $0 + ($1 > 8 ? 1 : 0) }
        let texturedExternalBackground = backgroundSamples.contains { $0.meanDistance > 8 }
        let sceneExternalBackground = backgroundSamples.contains { isSceneLikeOpaqueTrimSample($0) }
        let perimeterBand = warmDominantBackground
            ? max(basePerimeterBand, min(72, Int((CGFloat(min(width, height)) * 0.050).rounded())))
            : sceneExternalBackground
            ? max(basePerimeterBand, min(82, Int((CGFloat(min(width, height)) * 0.060).rounded())))
            : basePerimeterBand
        let floodBand = warmDominantBackground
            ? max(perimeterBand, min(118, Int((CGFloat(min(width, height)) * 0.078).rounded())))
            : sceneExternalBackground
            ? max(perimeterBand, min(136, Int((CGFloat(min(width, height)) * 0.090).rounded())))
            : baseFloodBand
        let flatNeutralSamples = backgroundSamples.filter { sample in
            let luma = 0.2126 * sample.r + 0.7152 * sample.g + 0.0722 * sample.b
            let chroma = max(sample.r, sample.g, sample.b) - min(sample.r, sample.g, sample.b)
            return luma >= 145 && chroma <= 70
        }
        let flatBrightNeutralExterior = !sceneExternalBackground
            && !backgroundSamples.isEmpty
            && flatNeutralSamples.count >= max(1, backgroundSamples.count / 2)
        if flatBrightNeutralExterior {
            if debug { FileHandle.standardError.write("matte skip flatNeutral\n".data(using: .utf8)!) }
            return alpha
        }
        // Manual quads and ROI-seeded warps can leave a visible, fully-opaque
        // table ring around the card. Allow the larger cleanup only when the
        // outside sample looks like a textured real environment; a flat sample
        // may simply be the card's own border in a synthetic/full-card image.
        let cleanupFraction = warmDominantBackground ? 0.135 : (sceneExternalBackground ? 0.14 : 0.06)
        let maxRemoved = max(32, Int(Double(alphaArea) * cleanupFraction))
        func matchesAnyBackgroundSample(_ idx: Int) -> Bool {
            let o = idx * 4
            let pixel = (Double(rgba[o]), Double(rgba[o + 1]), Double(rgba[o + 2]))
            return backgroundSamples.contains { bg in
                let dr = pixel.0 - bg.r
                let dg = pixel.1 - bg.g
                let db = pixel.2 - bg.b
                let distance = sqrt(dr * dr + dg * dg + db * db)
                let threshold = isWarmWoodSample(bg)
                    ? max(46, min(92, bg.meanDistance + 48))
                    : max(28, min(56, bg.meanDistance + 22))
                guard distance <= threshold else { return false }
                let warm = isWarmWoodSample(bg)
                if warm, !isWarmWoodPixel(pixel) { return false }
                if looksLikeProtectedCardEdgePixel(pixel, against: bg) {
                    guard warm, let inner = innerEdgeSample else { return false }
                    let innerDistance = colorDistance(pixel, (inner.r, inner.g, inner.b))
                    let backgroundFavored = innerDistance > distance + max(34, bg.meanDistance * 0.60 + 22)
                    guard backgroundFavored else { return false }
                }
                if let inner = innerEdgeSample {
                    let innerDistance = colorDistance(pixel, (inner.r, inner.g, inner.b))
                    let margin = warm
                        ? max(14, min(34, bg.meanDistance * 0.45 + 12))
                        : max(10, min(26, bg.meanDistance * 0.35 + 8))
                    if innerDistance <= distance + margin { return false }
                    if warm, innerDistance < distance * 1.18 + 22 { return false }
                }
                return true
            }
        }

        func edgeDepth(_ x: Int, _ y: Int) -> Int {
            min(x - minX, maxX - x, y - minY, maxY - y)
        }

        func inPerimeterBand(_ x: Int, _ y: Int) -> Bool {
            edgeDepth(x, y) <= perimeterBand
        }

        func inFloodBand(_ x: Int, _ y: Int) -> Bool {
            edgeDepth(x, y) <= floodBand
        }

        func touchesTransparent(_ input: [UInt8], _ x: Int, _ y: Int) -> Bool {
            for yy in max(minY, y - 1) ... min(maxY, y + 1) {
                for xx in max(minX, x - 1) ... min(maxX, x + 1) {
                    if input[yy * width + xx] <= 8 { return true }
                }
            }
            return false
        }

        func floodClearConnectedExterior(_ input: [UInt8]) -> (alpha: [UInt8], removed: Int)? {
            var output = input
            var visited = [Bool](repeating: false, count: width * height)
            var queue = [Int]()
            queue.reserveCapacity(max(256, width + height))

            for y in minY ... maxY {
                for x in minX ... maxX where inFloodBand(x, y) {
                    let idx = y * width + x
                    guard input[idx] > 8,
                          !visited[idx],
                          matchesAnyBackgroundSample(idx),
                          edgeDepth(x, y) <= 1 || touchesTransparent(input, x, y)
                    else { continue }
                    visited[idx] = true
                    queue.append(idx)
                }
            }

            var head = 0
            var removed = 0
            while head < queue.count {
                let idx = queue[head]
                head += 1
                if output[idx] > 8 {
                    output[idx] = 0
                    removed += 1
                    if removed > maxRemoved { return nil }
                }
                let x = idx % width
                let y = idx / width
                for yy in max(minY, y - 1) ... min(maxY, y + 1) {
                    for xx in max(minX, x - 1) ... min(maxX, x + 1) {
                        let n = yy * width + xx
                        guard n != idx,
                              !visited[n],
                              input[n] > 8,
                              inFloodBand(xx, yy),
                              matchesAnyBackgroundSample(n)
                        else { continue }
                        visited[n] = true
                        queue.append(n)
                    }
                }
            }
            return removed > 0 ? (output, removed) : nil
        }

        func trimResidualExteriorBackground(_ input: [UInt8], removalBudget: Int) -> (alpha: [UInt8], removed: Int)? {
            guard removalBudget > 0 else { return nil }

            func looksLikeWarmBackgroundHighlight(
                _ pixel: (r: Double, g: Double, b: Double),
                sample: ColorSample
            ) -> Bool {
                let chroma = max(pixel.r, pixel.g, pixel.b) - min(pixel.r, pixel.g, pixel.b)
                let redGreen = pixel.r - pixel.g
                let greenBlue = pixel.g - pixel.b
                let sampleLuma = 0.2126 * sample.r + 0.7152 * sample.g + 0.0722 * sample.b
                let pixelLuma = 0.2126 * pixel.r + 0.7152 * pixel.g + 0.0722 * pixel.b
                return redGreen >= 4
                    && greenBlue >= -4
                    && greenBlue <= 70
                    && chroma >= 14
                    && pixelLuma >= sampleLuma - 26
            }

            func matchesResidualBackground(_ idx: Int) -> Bool {
                let o = idx * 4
                let pixel = (Double(rgba[o]), Double(rgba[o + 1]), Double(rgba[o + 2]))
                return backgroundSamples.contains { bg in
                    let distance = colorDistance(pixel, (bg.r, bg.g, bg.b))
                    let warm = isWarmWoodSample(bg)
                    let threshold = warm
                        ? max(58, min(126, bg.meanDistance + 66))
                        : max(34, min(82, bg.meanDistance + 34))
                    guard distance <= threshold else { return false }
                    if warm,
                       !isWarmWoodPixel(pixel),
                       !looksLikeWarmBackgroundHighlight(pixel, sample: bg)
                    {
                        return false
                    }
                    if looksLikeProtectedCardEdgePixel(pixel, against: bg) {
                        guard warm, let inner = innerEdgeSample else { return false }
                        let innerDistance = colorDistance(pixel, (inner.r, inner.g, inner.b))
                        let backgroundFavored = innerDistance > distance + max(42, bg.meanDistance * 0.70 + 26)
                        guard backgroundFavored else { return false }
                    }
                    if let inner = innerEdgeSample {
                        let innerDistance = colorDistance(pixel, (inner.r, inner.g, inner.b))
                        let requiredSeparation = warm ? 16.0 : 10.0
                        if innerDistance <= distance + requiredSeparation { return false }
                        if warm, innerDistance < distance * 1.12 + 18 { return false }
                    }
                    return true
                }
            }

            var candidate = [Bool](repeating: false, count: width * height)
            var seeds = [Int]()
            seeds.reserveCapacity(max(256, width + height))
            for y in minY ... maxY {
                for x in minX ... maxX where inFloodBand(x, y) {
                    let idx = y * width + x
                    guard input[idx] > 8, matchesResidualBackground(idx) else { continue }
                    candidate[idx] = true
                    if edgeDepth(x, y) <= 2 || touchesTransparent(input, x, y) {
                        seeds.append(idx)
                    }
                }
            }
            guard !seeds.isEmpty else { return nil }

            var output = input
            var visited = [Bool](repeating: false, count: width * height)
            var queue = seeds
            for idx in seeds { visited[idx] = true }
            var removed = 0
            var head = 0
            while head < queue.count {
                let idx = queue[head]
                head += 1
                if output[idx] > 8 {
                    output[idx] = 0
                    removed += 1
                    if removed > removalBudget { return nil }
                }
                let x = idx % width
                let y = idx / width
                for yy in max(minY, y - 1) ... min(maxY, y + 1) {
                    for xx in max(minX, x - 1) ... min(maxX, x + 1) {
                        let n = yy * width + xx
                        guard n != idx, !visited[n], candidate[n] else { continue }
                        visited[n] = true
                        queue.append(n)
                    }
                }
            }
            return removed > 0 ? (output, removed) : nil
        }

        func strictlyMatchesExteriorSceneBackground(_ idx: Int) -> Bool {
            guard !strictSceneSamples.isEmpty else { return false }
            let o = idx * 4
            let pixel = (Double(rgba[o]), Double(rgba[o + 1]), Double(rgba[o + 2]))
            return strictSceneSamples.contains { bg in
                let warm = isWarmWoodSample(bg)
                let distance = colorDistance(pixel, (bg.r, bg.g, bg.b))
                let threshold = warm
                    ? max(48, min(112, bg.meanDistance + 54))
                    : max(28, min(70, bg.meanDistance + 28))
                guard distance <= threshold else { return false }
                if warm {
                    guard isWarmWoodPixel(pixel) else { return false }
                    if looksLikeProtectedCardEdgePixel(pixel, against: bg) {
                        guard let inner = innerEdgeSample else { return false }
                        let innerDistance = colorDistance(pixel, (inner.r, inner.g, inner.b))
                        let backgroundFavored = innerDistance > distance + max(38, bg.meanDistance * 0.65 + 24)
                        guard backgroundFavored else { return false }
                    }
                    if let inner = innerEdgeSample {
                        let innerDistance = colorDistance(pixel, (inner.r, inner.g, inner.b))
                        if innerDistance <= distance + 12 { return false }
                        if innerDistance < distance * 1.10 + 16 { return false }
                    }
                    return true
                }
                if looksLikeProtectedCardEdgePixel(pixel, against: bg) { return false }
                return true
            }
        }

        func trimScatteredExteriorSceneBackground(_ input: [UInt8], removalBudget: Int) -> (alpha: [UInt8], removed: Int)? {
            guard removalBudget > 0, !strictSceneSamples.isEmpty, !warmDominantBackground else { return nil }
            let scatteredBand = max(perimeterBand, min(96, Int((CGFloat(min(width, height)) * 0.060).rounded())))
            var output = input
            var removed = 0

            func strictNeighborCount(_ x: Int, _ y: Int) -> Int {
                var count = 0
                for yy in max(minY, y - 1) ... min(maxY, y + 1) {
                    for xx in max(minX, x - 1) ... min(maxX, x + 1) where xx != x || yy != y {
                        let n = yy * width + xx
                        if input[n] > 8, strictlyMatchesExteriorSceneBackground(n) {
                            count += 1
                        }
                    }
                }
                return count
            }

            for y in minY ... maxY {
                for x in minX ... maxX where edgeDepth(x, y) <= scatteredBand {
                    let idx = y * width + x
                    guard input[idx] > 8,
                          strictlyMatchesExteriorSceneBackground(idx)
                    else { continue }
                    let nearOpenAlpha = edgeDepth(x, y) <= 2 || touchesTransparent(input, x, y)
                    let clusteredScene = strictNeighborCount(x, y) >= 3
                    guard nearOpenAlpha || clusteredScene else { continue }
                    output[idx] = 0
                    removed += 1
                    if removed > removalBudget { return nil }
                }
            }

            guard removed > 0 else { return nil }
            let preserved = cardAspectPreservingAlpha(
                output,
                fallback: input,
                originalBox: box,
                width: width,
                height: height,
                minPreservedFraction: sceneExternalBackground ? 0.92 : 0.96
            )
            guard preserved != input else { return nil }
            return (preserved, removed)
        }

        var output = haloTrimmedAlpha
        var removed = 0

        if texturedExternalBackground, let flooded = floodClearConnectedExterior(output) {
            output = flooded.alpha
            removed += flooded.removed
        }

        func clear(_ idx: Int) -> Bool {
            if output[idx] > 8 {
                output[idx] = 0
                removed += 1
                if removed > maxRemoved {
                    return false
                }
            }
            return true
        }

        for y in minY ... maxY {
            var x = maxX
            var scanned = 0
            while x >= minX && scanned <= perimeterBand {
                let idx = y * width + x
                if output[idx] <= 8 {
                    x -= 1; scanned += 1; continue
                }
                guard matchesAnyBackgroundSample(idx) else { break }
                guard clear(idx) else { return haloTrimmedAlpha }
                x -= 1; scanned += 1
            }

            x = minX
            scanned = 0
            while x <= maxX && scanned <= perimeterBand {
                let idx = y * width + x
                if output[idx] <= 8 {
                    x += 1; scanned += 1; continue
                }
                guard matchesAnyBackgroundSample(idx) else { break }
                guard clear(idx) else { return haloTrimmedAlpha }
                x += 1; scanned += 1
            }
        }

        for x in minX ... maxX {
            var y = maxY
            var scanned = 0
            while y >= minY && scanned <= perimeterBand {
                let idx = y * width + x
                if output[idx] <= 8 {
                    y -= 1; scanned += 1; continue
                }
                guard matchesAnyBackgroundSample(idx) else { break }
                guard clear(idx) else { return haloTrimmedAlpha }
                y -= 1; scanned += 1
            }

            y = minY
            scanned = 0
            while y <= maxY && scanned <= perimeterBand {
                let idx = y * width + x
                if output[idx] <= 8 {
                    y += 1; scanned += 1; continue
                }
                guard matchesAnyBackgroundSample(idx) else { break }
                guard clear(idx) else { return haloTrimmedAlpha }
                y += 1; scanned += 1
            }
        }

        if let residual = trimResidualExteriorBackground(output, removalBudget: maxRemoved - removed) {
            output = residual.alpha
            removed += residual.removed
        }

        if let scattered = trimScatteredExteriorSceneBackground(output, removalBudget: maxRemoved - removed) {
            output = scattered.alpha
            removed += scattered.removed
        }

        if debug { FileHandle.standardError.write("matte removed=\(removed) scene=\(sceneExternalBackground) textured=\(texturedExternalBackground)\n".data(using: .utf8)!) }
        guard removed >= 12 else { return haloTrimmedAlpha }
        guard let trimmedBox = alphaBoundingBox(output, width: width, height: height, threshold: 8) else {
            return haloTrimmedAlpha
        }
        let trimmedAspect = trimmedBox.height > 0 ? trimmedBox.width / trimmedBox.height : 0
        guard (canonicalAlphaAspectRange.lowerBound - 0.006 ... canonicalAlphaAspectRange.upperBound + 0.006)
            .contains(trimmedAspect)
        else {
            if debug { FileHandle.standardError.write("matte reject aspect=\(trimmedAspect)\n".data(using: .utf8)!) }
            return haloTrimmedAlpha
        }
        let minPreservedFraction: CGFloat = sceneExternalBackground ? 0.92 : 0.96
        guard trimmedBox.width >= box.width * minPreservedFraction,
              trimmedBox.height >= box.height * minPreservedFraction
        else {
            if debug {
                FileHandle.standardError.write(
                    String(format: "matte reject preserved %.3f %.3f\n", trimmedBox.width / box.width, trimmedBox.height / box.height)
                        .data(using: .utf8)!
                )
            }
            return keepLargestAlphaComponent(haloTrimmedAlpha, width: width, height: height)
        }
        let largest = keepLargestAlphaComponent(output, width: width, height: height)
        return cardAspectPreservingAlpha(
            largest,
            fallback: haloTrimmedAlpha,
            originalBox: box,
            width: width,
            height: height,
            minPreservedFraction: minPreservedFraction
        )
    }

    static func isSceneLikeOpaqueTrimSample(_ sample: ColorSample) -> Bool {
        let luma = 0.2126 * sample.r + 0.7152 * sample.g + 0.0722 * sample.b
        let chroma = max(sample.r, sample.g, sample.b) - min(sample.r, sample.g, sample.b)
        let warmWood = isWarmWoodSample(sample)
        let texturedScene = sample.meanDistance >= 8
        let darkScene = luma <= 130 && chroma <= 72
        return warmWood || texturedScene || darkScene
    }

    static func isWarmWoodSample(_ sample: ColorSample) -> Bool {
        let chroma = max(sample.r, sample.g, sample.b) - min(sample.r, sample.g, sample.b)
        return sample.r > sample.g + 10 && sample.g > sample.b + 6 && chroma >= 28
    }

    static func isWarmWoodPixel(_ pixel: (r: Double, g: Double, b: Double)) -> Bool {
        let chroma = max(pixel.r, pixel.g, pixel.b) - min(pixel.r, pixel.g, pixel.b)
        let redGreen = pixel.r - pixel.g
        let greenBlue = pixel.g - pixel.b
        return redGreen >= 8 && greenBlue >= 4 && greenBlue <= 54 && chroma >= 22
    }

    static func looksLikeProtectedCardEdgePixel(
        _ pixel: (r: Double, g: Double, b: Double),
        against background: ColorSample
    ) -> Bool {
        let luma = 0.2126 * pixel.r + 0.7152 * pixel.g + 0.0722 * pixel.b
        let chroma = max(pixel.r, pixel.g, pixel.b) - min(pixel.r, pixel.g, pixel.b)
        let backgroundLuma = 0.2126 * background.r + 0.7152 * background.g + 0.0722 * background.b
        let backgroundChroma = max(background.r, background.g, background.b) - min(background.r, background.g, background.b)
        let backgroundWarmWood = background.r > background.g + 10 && background.g > background.b + 6 && backgroundChroma >= 28

        let blueBackBorder = pixel.b > pixel.r + 16 && pixel.b > pixel.g + 4 && chroma >= 28 && pixel.b >= 42
        let cyanBlueBorder = pixel.b > pixel.r + 14 && pixel.g > pixel.r + 6 && chroma >= 30
        let coolPurpleBackBorder = pixel.b > pixel.r + 8 && pixel.b >= pixel.g && chroma >= 22 && luma <= 120
        if blueBackBorder || cyanBlueBorder { return true }
        if coolPurpleBackBorder { return true }

        let pixelLooksWarmWood = isWarmWoodPixel(pixel)
        let lightSilverBorder = luma >= 150 && chroma <= 42 && !pixelLooksWarmWood
        if lightSilverBorder, backgroundWarmWood || abs(luma - backgroundLuma) > 32 { return true }

        let warmPrintedCardFace = backgroundWarmWood
            && pixelLooksWarmWood
            && luma >= backgroundLuma + 10
            && chroma >= backgroundChroma + 14
            && (pixel.g - pixel.b) >= 18
        if warmPrintedCardFace { return true }

        let backgroundGreenBlue = background.g - background.b
        let saturatedWarmPrintedCardFace = backgroundWarmWood
            && pixelLooksWarmWood
            && luma >= backgroundLuma - 42
            && chroma >= backgroundChroma + 18
            && (pixel.g - pixel.b) >= max(18, backgroundGreenBlue + 6)
        if saturatedWarmPrintedCardFace { return true }

        let yellowPrintedCardFace = backgroundWarmWood
            && pixelLooksWarmWood
            && pixel.r >= 150
            && pixel.g >= 100
            && pixel.b <= 108
            && pixel.r >= background.r - 46
            && pixel.g >= background.g - 28
            && (pixel.g - pixel.b) >= 28
            && (pixel.b <= background.b - 10 || chroma >= backgroundChroma + 24)
        if yellowPrintedCardFace { return true }

        let orangePrintedCardFace = backgroundWarmWood
            && pixelLooksWarmWood
            && pixel.r >= 140
            && pixel.g >= 72
            && pixel.b <= 74
            && pixel.r >= background.r - 52
            && pixel.g >= background.g - 32
            && (pixel.g - pixel.b) >= 16
            && chroma >= backgroundChroma + 22
        if orangePrintedCardFace { return true }

        let saturatedPrintedBorder = chroma >= 70
            && !(pixel.r > pixel.g + 12 && pixel.g > pixel.b + 6)
        if saturatedPrintedBorder { return true }

        return false
    }

    static func keepLargestAlphaComponent(_ alpha: [UInt8], width: Int, height: Int) -> [UInt8] {
        guard alpha.count == width * height, width > 2, height > 2 else { return alpha }
        var visited = [Bool](repeating: false, count: alpha.count)
        var largest = [Int]()
        var queue = [Int]()

        for i in alpha.indices where alpha[i] > 8 && !visited[i] {
            queue.removeAll(keepingCapacity: true)
            var component = [Int]()
            visited[i] = true
            queue.append(i)
            var head = 0
            while head < queue.count {
                let idx = queue[head]
                head += 1
                component.append(idx)
                let x = idx % width
                let y = idx / width
                for yy in max(0, y - 1) ... min(height - 1, y + 1) {
                    for xx in max(0, x - 1) ... min(width - 1, x + 1) {
                        let n = yy * width + xx
                        guard n != idx, alpha[n] > 8, !visited[n] else { continue }
                        visited[n] = true
                        queue.append(n)
                    }
                }
            }
            if component.count > largest.count { largest = component }
        }

        let alphaArea = alpha.reduce(0) { $0 + ($1 > 8 ? 1 : 0) }
        guard !largest.isEmpty, largest.count < alphaArea else { return alpha }
        var output = [UInt8](repeating: 0, count: alpha.count)
        for idx in largest { output[idx] = alpha[idx] }
        if let originalBox = alphaBoundingBox(alpha, width: width, height: height, threshold: 8),
           let candidateBox = alphaBoundingBox(output, width: width, height: height, threshold: 8)
        {
            let originalAspect = originalBox.height > 0 ? originalBox.width / originalBox.height : 0
            let candidateAspect = candidateBox.height > 0 ? candidateBox.width / candidateBox.height : 0
            let expandedRange = canonicalAlphaAspectRange.lowerBound - 0.006 ... canonicalAlphaAspectRange.upperBound + 0.006
            if expandedRange.contains(originalAspect), !expandedRange.contains(candidateAspect) {
                return alpha
            }
        }
        return output
    }

    static func cardAspectPreservingAlpha(
        _ candidate: [UInt8],
        fallback: [UInt8],
        originalBox: CGRect,
        width: Int,
        height: Int,
        minPreservedFraction: CGFloat
    ) -> [UInt8] {
        guard candidate.count == width * height,
              fallback.count == width * height,
              let candidateBox = alphaBoundingBox(candidate, width: width, height: height, threshold: 8)
        else { return fallback }

        let originalAspect = originalBox.height > 0 ? originalBox.width / originalBox.height : 0
        let candidateAspect = candidateBox.height > 0 ? candidateBox.width / candidateBox.height : 0
        let originalLooksCanonical = expandedCanonicalAlphaAspectRange.contains(originalAspect)
            || canonicalAlphaAspectRange.contains(originalAspect)

        if originalLooksCanonical,
           !expandedCanonicalAlphaAspectRange.contains(candidateAspect)
        {
            return fallback
        }

        guard candidateBox.width >= originalBox.width * minPreservedFraction,
              candidateBox.height >= originalBox.height * minPreservedFraction
        else { return fallback }

        return candidate
    }

    static func trimLowAlphaBackgroundHalo(
        rgba: [UInt8],
        alpha: [UInt8],
        width: Int,
        height: Int,
        alphaBox: CGRect,
        backgroundSamples: [(r: Double, g: Double, b: Double, meanDistance: Double, count: Int)]
    ) -> [UInt8] {
        let minX = max(0, Int(alphaBox.minX))
        let minY = max(0, Int(alphaBox.minY))
        let maxX = min(width - 1, Int(alphaBox.maxX) - 1)
        let maxY = min(height - 1, Int(alphaBox.maxY) - 1)
        guard minX <= maxX, minY <= maxY else { return alpha }

        func matchesBackground(_ idx: Int) -> Bool {
            let o = idx * 4
            return backgroundSamples.contains { bg in
                let pixel = (Double(rgba[o]), Double(rgba[o + 1]), Double(rgba[o + 2]))
                let distance = colorDistance(
                    pixel,
                    (bg.r, bg.g, bg.b)
                )
                let threshold = max(26, min(54, bg.meanDistance + 20))
                guard distance <= threshold else { return false }
                if isWarmWoodSample(bg), !isWarmWoodPixel(pixel) { return false }
                if looksLikeProtectedCardEdgePixel(pixel, against: bg) { return false }
                return true
            }
        }

        func touchesTransparent(_ x: Int, _ y: Int) -> Bool {
            for yy in max(minY, y - 2) ... min(maxY, y + 2) {
                for xx in max(minX, x - 2) ... min(maxX, x + 2) {
                    if alpha[yy * width + xx] < 8 { return true }
                }
            }
            return false
        }

        var output = alpha
        var removed = 0
        for y in minY ... maxY {
            for x in minX ... maxX {
                let idx = y * width + x
                let a = alpha[idx]
                guard a > 8, a <= visibleAlphaThreshold, touchesTransparent(x, y), matchesBackground(idx) else { continue }
                output[idx] = 0
                removed += 1
            }
        }
        guard removed > 0,
              let originalBox = alphaBoundingBox(alpha, width: width, height: height, threshold: 8),
              let trimmedBox = alphaBoundingBox(output, width: width, height: height, threshold: 8)
        else { return alpha }
        let minPreservedFraction: CGFloat = 0.985
        guard trimmedBox.width >= originalBox.width * minPreservedFraction,
              trimmedBox.height >= originalBox.height * minPreservedFraction
        else { return alpha }
        return output
    }

    static func colorDistance(
        _ a: (r: Double, g: Double, b: Double),
        _ b: (r: Double, g: Double, b: Double)
    ) -> Double {
        let dr = a.r - b.r
        let dg = a.g - b.g
        let db = a.b - b.b
        return sqrt(dr * dr + dg * dg + db * db)
    }

    static func backgroundSamplesSeparatedFromCard(
        _ rawSamples: [ColorSample],
        innerEdgeSample: ColorSample?,
        allowTexturedFallback: Bool
    ) -> [ColorSample] {
        guard !rawSamples.isEmpty else { return [] }
        guard let inner = innerEdgeSample else { return rawSamples }

        let separated = rawSamples.filter { bg in
            let distance = colorDistance((bg.r, bg.g, bg.b), (inner.r, inner.g, inner.b))
            let threshold = max(34, min(78, bg.meanDistance + inner.meanDistance + 18))
            return distance > threshold
        }
        if !separated.isEmpty { return separated }

        guard allowTexturedFallback else { return [] }
        return rawSamples.filter { sample in
            sample.count >= 12 && sample.meanDistance >= 10 && looksLikeSceneBackground(sample)
        }
    }

    static func looksLikeSceneBackground(_ sample: ColorSample) -> Bool {
        let luma = 0.2126 * sample.r + 0.7152 * sample.g + 0.0722 * sample.b
        let chroma = max(sample.r, sample.g, sample.b) - min(sample.r, sample.g, sample.b)
        let warmWood = sample.r > sample.g + 10 && sample.g > sample.b + 6 && chroma >= 28
        let darkNeutral = luma <= 130 && chroma <= 42
        let texturedNeutral = sample.meanDistance >= 18 && chroma <= 52
        return warmWood || darkNeutral || texturedNeutral
    }

    static func looksLikeCardBorderSample(_ sample: ColorSample) -> Bool {
        let luma = 0.2126 * sample.r + 0.7152 * sample.g + 0.0722 * sample.b
        let chroma = max(sample.r, sample.g, sample.b) - min(sample.r, sample.g, sample.b)
        let blueBackBorder = sample.b > sample.r + 14 && sample.b > sample.g + 3 && chroma >= 24 && sample.b >= 40
        let coolPurpleBackBorder = sample.b > sample.r + 8 && sample.b >= sample.g && chroma >= 20 && luma <= 120
        let lightSilverBorder = luma >= 150 && chroma <= 42 && !isWarmWoodSample(sample)
        let saturatedPrintedBorder = chroma >= 70 && !(sample.r > sample.g + 12 && sample.g > sample.b + 6)
        return blueBackBorder || coolPurpleBackBorder || lightSilverBorder || saturatedPrintedBorder
    }

    static func innerEdgeColorSample(
        rgba: [UInt8],
        alpha: [UInt8],
        width: Int,
        height: Int,
        alphaBox: CGRect
    ) -> (r: Double, g: Double, b: Double, meanDistance: Double, count: Int)? {
        let minX = max(0, Int(alphaBox.minX))
        let minY = max(0, Int(alphaBox.minY))
        let maxX = min(width - 1, Int(alphaBox.maxX) - 1)
        let maxY = min(height - 1, Int(alphaBox.maxY) - 1)
        guard minX <= maxX, minY <= maxY else { return nil }

        let shortSide = max(1, min(maxX - minX + 1, maxY - minY + 1))
        let inset = max(8, Int((CGFloat(shortSide) * 0.055).rounded()))
        let band = max(4, Int((CGFloat(shortSide) * 0.018).rounded()))

        func clampedRange(_ start: Int, _ end: Int, lower: Int, upper: Int) -> ClosedRange<Int>? {
            let lo = max(lower, min(start, end))
            let hi = min(upper, max(start, end))
            return lo <= hi ? lo ... hi : nil
        }

        var indices: [Int] = []
        indices.reserveCapacity(8192)
        func collect(xs: ClosedRange<Int>?, ys: ClosedRange<Int>?) {
            guard let xs, let ys else { return }
            for y in ys {
                for x in xs {
                    let idx = y * width + x
                    if alpha[idx] > 192 { indices.append(idx) }
                }
            }
        }

        collect(
            xs: clampedRange(minX + inset, minX + inset + band, lower: minX, upper: maxX),
            ys: clampedRange(minY + inset, maxY - inset, lower: minY, upper: maxY)
        )
        collect(
            xs: clampedRange(maxX - inset - band, maxX - inset, lower: minX, upper: maxX),
            ys: clampedRange(minY + inset, maxY - inset, lower: minY, upper: maxY)
        )
        collect(
            xs: clampedRange(minX + inset, maxX - inset, lower: minX, upper: maxX),
            ys: clampedRange(minY + inset, minY + inset + band, lower: minY, upper: maxY)
        )
        collect(
            xs: clampedRange(minX + inset, maxX - inset, lower: minX, upper: maxX),
            ys: clampedRange(maxY - inset - band, maxY - inset, lower: minY, upper: maxY)
        )

        guard indices.count >= 24 else { return nil }
        var sr = 0.0, sg = 0.0, sb = 0.0
        for idx in indices {
            let o = idx * 4
            sr += Double(rgba[o])
            sg += Double(rgba[o + 1])
            sb += Double(rgba[o + 2])
        }
        let count = Double(indices.count)
        let mean = (r: sr / count, g: sg / count, b: sb / count)
        var totalDistance = 0.0
        for idx in indices {
            let o = idx * 4
            totalDistance += colorDistance(
                (Double(rgba[o]), Double(rgba[o + 1]), Double(rgba[o + 2])),
                mean
            )
        }
        return (mean.r, mean.g, mean.b, totalDistance / count, indices.count)
    }

    static func backgroundColorSample(
        rgba: [UInt8],
        alpha: [UInt8],
        width: Int,
        height: Int,
        alphaBox: CGRect
    ) -> (r: Double, g: Double, b: Double, meanDistance: Double, count: Int) {
        let minX = max(0, Int(alphaBox.minX))
        let minY = max(0, Int(alphaBox.minY))
        let maxX = min(width - 1, Int(alphaBox.maxX) - 1)
        let maxY = min(height - 1, Int(alphaBox.maxY) - 1)
        let band = max(6, Int((CGFloat(min(width, height)) * 0.04).rounded()))

        var indices: [Int] = []
        indices.reserveCapacity(8192)

        func collect(_ x: Int, _ y: Int) {
            guard x >= 0, x < width, y >= 0, y < height else { return }
            let idx = y * width + x
            guard alpha[idx] < 8 else { return }
            indices.append(idx)
        }

        for y in max(0, minY - band) ... min(height - 1, minY + band) {
            for x in max(0, minX - band) ... min(width - 1, maxX + band) {
                collect(x, y)
            }
        }
        for y in max(0, maxY - band) ... min(height - 1, maxY + band) {
            for x in max(0, minX - band) ... min(width - 1, maxX + band) {
                collect(x, y)
            }
        }
        for y in max(0, minY - band) ... min(height - 1, maxY + band) {
            for x in max(0, minX - band) ... min(width - 1, minX + band) {
                collect(x, y)
            }
            for x in max(0, maxX - band) ... min(width - 1, maxX + band) {
                collect(x, y)
            }
        }

        if indices.count < 24 {
            let corner = max(4, min(width, height) / 28)
            for y in 0 ..< min(height, corner) {
                for x in 0 ..< min(width, corner) { collect(x, y) }
                for x in max(0, width - corner) ..< width { collect(x, y) }
            }
            for y in max(0, height - corner) ..< height {
                for x in 0 ..< min(width, corner) { collect(x, y) }
                for x in max(0, width - corner) ..< width { collect(x, y) }
            }
        }

        guard !indices.isEmpty else { return (0, 0, 0, 0, 0) }
        var sr = 0.0, sg = 0.0, sb = 0.0
        for idx in indices {
            let o = idx * 4
            sr += Double(rgba[o])
            sg += Double(rgba[o + 1])
            sb += Double(rgba[o + 2])
        }
        let count = Double(indices.count)
        let mean = (r: sr / count, g: sg / count, b: sb / count)
        var dist = 0.0
        for idx in indices {
            let o = idx * 4
            let dr = Double(rgba[o]) - mean.r
            let dg = Double(rgba[o + 1]) - mean.g
            let db = Double(rgba[o + 2]) - mean.b
            dist += sqrt(dr * dr + dg * dg + db * db)
        }
        return (mean.r, mean.g, mean.b, dist / count, indices.count)
    }

    static func backgroundColorSamples(
        rgba: [UInt8],
        alpha: [UInt8],
        width: Int,
        height: Int,
        alphaBox: CGRect
    ) -> [(r: Double, g: Double, b: Double, meanDistance: Double, count: Int)] {
        let minX = max(0, Int(alphaBox.minX))
        let minY = max(0, Int(alphaBox.minY))
        let maxX = min(width - 1, Int(alphaBox.maxX) - 1)
        let maxY = min(height - 1, Int(alphaBox.maxY) - 1)
        let band = max(6, Int((CGFloat(min(width, height)) * 0.04).rounded()))

        func range(_ a: Int, _ b: Int, limit: Int) -> ClosedRange<Int>? {
            let lo = max(0, min(a, b))
            let hi = min(limit - 1, max(a, b))
            return lo <= hi ? lo ... hi : nil
        }

        func sample(_ xs: ClosedRange<Int>?, _ ys: ClosedRange<Int>?) -> (
            r: Double, g: Double, b: Double, meanDistance: Double, count: Int
        ) {
            guard let xs, let ys else { return (0, 0, 0, 0, 0) }
            var indices: [Int] = []
            indices.reserveCapacity(4096)
            for y in ys {
                for x in xs {
                    let idx = y * width + x
                    if alpha[idx] < 8 {
                        indices.append(idx)
                    }
                }
            }
            guard !indices.isEmpty else { return (0, 0, 0, 0, 0) }
            var sr = 0.0, sg = 0.0, sb = 0.0
            for idx in indices {
                let o = idx * 4
                sr += Double(rgba[o])
                sg += Double(rgba[o + 1])
                sb += Double(rgba[o + 2])
            }
            let count = Double(indices.count)
            let mean = (r: sr / count, g: sg / count, b: sb / count)
            var dist = 0.0
            for idx in indices {
                let o = idx * 4
                let dr = Double(rgba[o]) - mean.r
                let dg = Double(rgba[o + 1]) - mean.g
                let db = Double(rgba[o + 2]) - mean.b
                dist += sqrt(dr * dr + dg * dg + db * db)
            }
            return (mean.r, mean.g, mean.b, dist / count, indices.count)
        }

        var samples = [
            backgroundColorSample(rgba: rgba, alpha: alpha, width: width, height: height, alphaBox: alphaBox),
            sample(range(minX - band, maxX + band, limit: width), range(minY - band, minY + band, limit: height)),
            sample(range(minX - band, maxX + band, limit: width), range(maxY - band, maxY + band, limit: height)),
            sample(range(minX - band, minX + band, limit: width), range(minY - band, maxY + band, limit: height)),
            sample(range(maxX - band, maxX + band, limit: width), range(minY - band, maxY + band, limit: height))
        ]
        samples.removeAll { $0.count < 12 }
        return samples
    }

    static func outerBackgroundColorSamples(
        rgba: [UInt8],
        alpha: [UInt8],
        width: Int,
        height: Int,
        alphaBox: CGRect
    ) -> [(r: Double, g: Double, b: Double, meanDistance: Double, count: Int)] {
        let minX = max(0, Int(alphaBox.minX))
        let minY = max(0, Int(alphaBox.minY))
        let maxX = min(width - 1, Int(alphaBox.maxX) - 1)
        let maxY = min(height - 1, Int(alphaBox.maxY) - 1)
        let band = max(6, Int((CGFloat(min(width, height)) * 0.04).rounded()))

        func range(_ lo: Int, _ hi: Int, limit: Int) -> ClosedRange<Int>? {
            let a = max(0, min(lo, hi))
            let b = min(limit - 1, max(lo, hi))
            return a <= b ? a ... b : nil
        }

        func sample(_ xs: ClosedRange<Int>?, _ ys: ClosedRange<Int>?, accept: (Int) -> Bool) -> (
            r: Double, g: Double, b: Double, meanDistance: Double, count: Int
        ) {
            guard let xs, let ys else { return (0, 0, 0, 0, 0) }
            var indices: [Int] = []
            indices.reserveCapacity(4096)
            for y in ys {
                for x in xs {
                    let idx = y * width + x
                    if accept(idx) { indices.append(idx) }
                }
            }
            guard !indices.isEmpty else { return (0, 0, 0, 0, 0) }
            var sr = 0.0, sg = 0.0, sb = 0.0
            for idx in indices {
                let o = idx * 4
                sr += Double(rgba[o])
                sg += Double(rgba[o + 1])
                sb += Double(rgba[o + 2])
            }
            let count = Double(indices.count)
            let mean = (r: sr / count, g: sg / count, b: sb / count)
            var totalDistance = 0.0
            for idx in indices {
                let o = idx * 4
                totalDistance += colorDistance(
                    (Double(rgba[o]), Double(rgba[o + 1]), Double(rgba[o + 2])),
                    mean
                )
            }
            return (mean.r, mean.g, mean.b, totalDistance / count, indices.count)
        }

        var samples: [(r: Double, g: Double, b: Double, meanDistance: Double, count: Int)] = []
        let transparent: (Int) -> Bool = { alpha[$0] < 8 }
        let nonOpaque: (Int) -> Bool = { alpha[$0] < 192 }
        let opaque: (Int) -> Bool = { alpha[$0] > 192 }
        let interior = sample(
            range(Int(CGFloat(width) * 0.35), Int(CGFloat(width) * 0.65), limit: width),
            range(Int(CGFloat(height) * 0.35), Int(CGFloat(height) * 0.65), limit: height),
            accept: opaque
        )
        let edge = innerEdgeColorSample(
            rgba: rgba,
            alpha: alpha,
            width: width,
            height: height,
            alphaBox: alphaBox
        )
        let corner = max(8, min(band, Int((CGFloat(min(width, height)) * 0.035).rounded())))
        samples.append(sample(range(0, corner - 1, limit: width), range(0, corner - 1, limit: height), accept: nonOpaque))
        samples.append(sample(range(width - corner, width - 1, limit: width), range(0, corner - 1, limit: height), accept: nonOpaque))
        samples.append(sample(range(0, corner - 1, limit: width), range(height - corner, height - 1, limit: height), accept: nonOpaque))
        samples.append(sample(range(width - corner, width - 1, limit: width), range(height - corner, height - 1, limit: height), accept: nonOpaque))
        let tileCount = 8
        func appendHorizontalSamples(ys: ClosedRange<Int>?) {
            let span = max(1, maxX - minX + 1)
            let tileWidth = max(1, Int(ceil(Double(span) / Double(tileCount))))
            for start in stride(from: minX, through: maxX, by: tileWidth) {
                let end = min(maxX, start + tileWidth - 1)
                samples.append(sample(range(start, end, limit: width), ys, accept: transparent))
            }
        }

        func appendVerticalSamples(xs: ClosedRange<Int>?) {
            let span = max(1, maxY - minY + 1)
            let tileHeight = max(1, Int(ceil(Double(span) / Double(tileCount))))
            for start in stride(from: minY, through: maxY, by: tileHeight) {
                let end = min(maxY, start + tileHeight - 1)
                samples.append(sample(xs, range(start, end, limit: height), accept: transparent))
            }
        }

        if minY > 0 {
            appendHorizontalSamples(ys: range(minY - band, minY - 1, limit: height))
        }
        if maxY < height - 1 {
            appendHorizontalSamples(ys: range(maxY + 1, maxY + band, limit: height))
        }
        if minX > 0 {
            appendVerticalSamples(xs: range(minX - band, minX - 1, limit: width))
        }
        if maxX < width - 1 {
            appendVerticalSamples(xs: range(maxX + 1, maxX + band, limit: width))
        }
        samples.removeAll { $0.count < 12 || $0.meanDistance > 74 }
        if interior.count >= 32 {
            samples.removeAll { candidate in
                let distance = colorDistance(
                    (candidate.r, candidate.g, candidate.b),
                    (interior.r, interior.g, interior.b)
                )
                let threshold = max(34, min(82, candidate.meanDistance + interior.meanDistance + 22))
                return distance < threshold
            }
        }
        if let edge, edge.count >= 24 {
            samples.removeAll { candidate in
                let distance = colorDistance(
                    (candidate.r, candidate.g, candidate.b),
                    (edge.r, edge.g, edge.b)
                )
                let threshold = max(30, min(70, candidate.meanDistance + edge.meanDistance + 18))
                return distance < threshold
            }
        }
        return samples
    }

    static func shouldPrefer(scannedRect: CGRect, overAlpha alpha: [UInt8], width: Int, height: Int) -> Bool {
        guard let alphaBox = alphaBoundingBox(alpha, width: width, height: height, threshold: 8),
              scannedRect.width > 16, scannedRect.height > 16 else { return false }
        let canonical = Rectifier.canonicalCardAspect
        let scannedAspect = scannedRect.width / scannedRect.height
        let alphaAspect = alphaBox.width / max(1, alphaBox.height)
        let scannedAspectError = abs(scannedAspect - canonical)
        let alphaAspectError = abs(alphaAspect - canonical)
        let fillsEnough = scannedRect.width > CGFloat(width) * 0.55 && scannedRect.height > CGFloat(height) * 0.55
        let hasCanvasBreathingRoom = scannedRect.minX > 4
            && scannedRect.minY > 4
            && scannedRect.maxX < CGFloat(width - 4)
            && scannedRect.maxY < CGFloat(height - 4)
        let plausible = (0.66 ... 0.78).contains(scannedAspect) && fillsEnough
        let alphaIsGeometricallyWeak = alphaAspectError > 0.018
        let scanIsClearlyBetter = scannedAspectError + 0.012 < alphaAspectError
        return hasCanvasBreathingRoom && plausible && alphaIsGeometricallyWeak && scanIsClearlyBetter
    }

    static func shouldPrefer(scannedQuad points: [CGPoint], overAlpha alpha: [UInt8], width: Int, height: Int) -> Bool {
        guard points.count == 4,
              let alphaBox = alphaBoundingBox(alpha, width: width, height: height, threshold: 8)
        else { return false }
        let scanBox = boundingRect(points: points)
        let scanArea = polygonArea(points)
        let alphaArea = alphaBox.width * alphaBox.height
        guard scanBox.width > CGFloat(width) * 0.72,
              scanBox.height > CGFloat(height) * 0.72,
              scanArea >= alphaArea * 0.86 else { return false }
        let boxAspect = scanBox.width / max(1, scanBox.height)
        guard (0.66 ... 0.78).contains(boxAspect) else { return false }
        let maxShrinkX = max(8, CGFloat(width) * 0.065)
        let maxShrinkY = max(8, CGFloat(height) * 0.065)
        return scanBox.minX <= alphaBox.minX + maxShrinkX
            && scanBox.minY <= alphaBox.minY + maxShrinkY
            && scanBox.maxX >= alphaBox.maxX - maxShrinkX
            && scanBox.maxY >= alphaBox.maxY - maxShrinkY
    }

    static func polygonArea(_ points: [CGPoint]) -> CGFloat {
        guard points.count >= 3 else { return 0 }
        var area: CGFloat = 0
        for i in points.indices {
            let a = points[i]
            let b = points[(i + 1) % points.count]
            area += a.x * b.y - b.x * a.y
        }
        return abs(area) * 0.5
    }

    enum ScanSide { case top, bottom, left, right }

    static func outerCardQuadByEdgeScan(cg: CGImage, width: Int, height: Int) -> [CGPoint]? {
        guard let rgb = rgbBytes(cg: cg, width: width, height: height) else { return nil }
        let maxInsetX = max(12, Int(CGFloat(width) * 0.16))
        let maxInsetY = max(12, Int(CGFloat(height) * 0.16))
        guard let top = edgeLine(rgb: rgb, width: width, height: height, side: .top, searchLimit: maxInsetY),
              let bottom = edgeLine(rgb: rgb, width: width, height: height, side: .bottom, searchLimit: maxInsetY),
              let left = edgeLine(rgb: rgb, width: width, height: height, side: .left, searchLimit: maxInsetX),
              let right = edgeLine(rgb: rgb, width: width, height: height, side: .right, searchLimit: maxInsetX),
              let tl = CardBoundaryRefiner.intersect(top, left),
              let tr = CardBoundaryRefiner.intersect(top, right),
              let br = CardBoundaryRefiner.intersect(bottom, right),
              let bl = CardBoundaryRefiner.intersect(bottom, left)
        else { return nil }
        let loose = CGRect(
            x: -CGFloat(width) * 0.03,
            y: -CGFloat(height) * 0.03,
            width: CGFloat(width) * 1.06,
            height: CGFloat(height) * 1.06
        )
        let points = [
            CGPoint(x: tl.0, y: tl.1),
            CGPoint(x: tr.0, y: tr.1),
            CGPoint(x: br.0, y: br.1),
            CGPoint(x: bl.0, y: bl.1)
        ]
        guard points.allSatisfy({ loose.contains($0) }) else { return nil }
        return points.map {
            CGPoint(
                x: min(CGFloat(width - 1), max(0, $0.x)),
                y: min(CGFloat(height - 1), max(0, $0.y))
            )
        }
    }

    static func edgeLine(
        rgb: [UInt8], width: Int, height: Int, side: ScanSide, searchLimit: Int
    ) -> (a: CGFloat, b: CGFloat, c: CGFloat)? {
        let step = max(4, Int(CGFloat(min(width, height)) * 0.004))
        let marginX = max(step, Int(CGFloat(width) * 0.08))
        let marginY = max(step, Int(CGFloat(height) * 0.08))
        let xEnd = max(marginX, width - 1 - marginX)
        let yEnd = max(marginY, height - 1 - marginY)
        var points: [(CGFloat, CGFloat)] = []
        switch side {
        case .top, .bottom:
            for x in stride(from: marginX, through: xEnd, by: step) {
                if let p = edgeOffset(rgb: rgb, width: width, height: height, side: side, fixed: x, searchLimit: searchLimit) {
                    let y = side == .top ? p : height - 1 - p
                    points.append((CGFloat(x), CGFloat(y)))
                }
            }
        case .left, .right:
            for y in stride(from: marginY, through: yEnd, by: step) {
                if let p = edgeOffset(rgb: rgb, width: width, height: height, side: side, fixed: y, searchLimit: searchLimit) {
                    let x = side == .left ? p : width - 1 - p
                    points.append((CGFloat(x), CGFloat(y)))
                }
            }
        }
        guard points.count >= 18 else { return nil }
        return robustLine(points)
    }

    static func robustLine(_ points: [(CGFloat, CGFloat)]) -> (a: CGFloat, b: CGFloat, c: CGFloat)? {
        guard points.count >= 8, var line = CardBoundaryRefiner.fitLine(points) else { return nil }
        for _ in 0 ..< 2 {
            let distances = points.map { abs(line.a * $0.0 + line.b * $0.1 + line.c) }.sorted()
            let median = distances[distances.count / 2]
            let limit = max(6, min(24, median * 2.8 + 4))
            let kept = points.filter { abs(line.a * $0.0 + line.b * $0.1 + line.c) <= limit }
            guard kept.count >= max(8, points.count / 2),
                  let refined = CardBoundaryRefiner.fitLine(kept)
            else { break }
            line = refined
        }
        return line
    }

    static func edgeOffset(
        rgb: [UInt8], width: Int, height: Int, side: ScanSide, fixed: Int, searchLimit: Int
    ) -> Int? {
        let delta = 5
        let axisLength = side == .top || side == .bottom ? height : width
        let maxP = max(1, min(searchLimit, axisLength - delta - 1))
        guard maxP > delta else { return nil }
        var scores: [(p: Int, score: Double)] = []
        scores.reserveCapacity(maxP)
        for p in 0 ..< maxP {
            var total = 0.0
            var count = 0.0
            for t in -2 ... 2 {
                switch side {
                case .top:
                    total += pixelDiff(rgb, width, height, fixed + t, p, fixed + t, p + delta)
                case .bottom:
                    let y = height - 1 - p
                    total += pixelDiff(rgb, width, height, fixed + t, y, fixed + t, y - delta)
                case .left:
                    total += pixelDiff(rgb, width, height, p, fixed + t, p + delta, fixed + t)
                case .right:
                    let x = width - 1 - p
                    total += pixelDiff(rgb, width, height, x, fixed + t, x - delta, fixed + t)
                }
                count += 1
            }
            scores.append((p, total / max(1, count)))
        }
        guard let maxScore = scores.map(\.score).max(), maxScore >= 14 else { return nil }
        let mean = scores.reduce(0) { $0 + $1.score } / Double(scores.count)
        let threshold = max(14, min(42, max(maxScore * 0.42, mean + 7)))
        return scores.first(where: { $0.score >= threshold })?.p
    }

    static func pixelDiff(_ rgb: [UInt8], _ width: Int, _ height: Int, _ x1: Int, _ y1: Int, _ x2: Int, _ y2: Int) -> Double {
        let ax = min(max(x1, 0), width - 1)
        let ay = min(max(y1, 0), height - 1)
        let bx = min(max(x2, 0), width - 1)
        let by = min(max(y2, 0), height - 1)
        let ai = (ay * width + ax) * 4
        let bi = (by * width + bx) * 4
        let dr = Double(Int(rgb[ai]) - Int(rgb[bi]))
        let dg = Double(Int(rgb[ai + 1]) - Int(rgb[bi + 1]))
        let db = Double(Int(rgb[ai + 2]) - Int(rgb[bi + 2]))
        return sqrt(dr * dr + dg * dg + db * db)
    }

    static func outerCardRectByEdgeScan(cg: CGImage, width: Int, height: Int) -> CGRect? {
        guard let rgb = rgbBytes(cg: cg, width: width, height: height) else { return nil }
        let maxInsetX = max(8, Int(CGFloat(width) * 0.18))
        let maxInsetY = max(8, Int(CGFloat(height) * 0.18))
        let top = edgePosition(rgb: rgb, width: width, height: height, side: .top, searchLimit: maxInsetY)
        let bottom = edgePosition(rgb: rgb, width: width, height: height, side: .bottom, searchLimit: maxInsetY)
        let left = edgePosition(rgb: rgb, width: width, height: height, side: .left, searchLimit: maxInsetX)
        let right = edgePosition(rgb: rgb, width: width, height: height, side: .right, searchLimit: maxInsetX)
        let rect = CGRect(x: left, y: top, width: max(0, right - left), height: max(0, bottom - top)).integral
        guard rect.width > CGFloat(width) * 0.55,
              rect.height > CGFloat(height) * 0.55 else { return nil }
        return rect.intersection(CGRect(x: 0, y: 0, width: width, height: height))
    }

    static func localInsetCardRectByForegroundScan(
        cg: CGImage,
        width: Int,
        height: Int,
        alpha: [UInt8],
        alphaBounds: CGRect
    ) -> CGRect? {
        guard let rgb = rgbBytes(cg: cg, width: width, height: height),
              alpha.count == width * height,
              alphaBounds.width > CGFloat(width) * 0.40,
              alphaBounds.height > CGFloat(height) * 0.40
        else { return nil }

        let box = alphaBounds.integral.intersection(CGRect(x: 0, y: 0, width: width, height: height))
        guard box.width >= 16, box.height >= 16 else { return nil }

        let searchX = max(10, min(Int(CGFloat(width) * 0.18), Int(max(32, box.width * 0.18))))
        let searchY = max(10, min(Int(CGFloat(height) * 0.18), Int(max(32, box.height * 0.18))))
        let verticalInset = max(10, Int((box.height * 0.08).rounded()))
        let horizontalInset = max(10, Int((box.width * 0.08).rounded()))
        let yRange = max(0, Int(box.minY) + verticalInset) ... min(height - 1, Int(box.maxY) - verticalInset)
        let xRange = max(0, Int(box.minX) + horizontalInset) ... min(width - 1, Int(box.maxX) - horizontalInset)
        let rawBackgroundSamples = outerBackgroundColorSamples(
            rgba: rgb,
            alpha: alpha,
            width: width,
            height: height,
            alphaBox: box
        )
        let innerEdgeSample = innerEdgeColorSample(
            rgba: rgb,
            alpha: alpha,
            width: width,
            height: height,
            alphaBox: box
        )
        let separated = backgroundSamplesSeparatedFromCard(
            rawBackgroundSamples,
            innerEdgeSample: innerEdgeSample,
            allowTexturedFallback: true
        ).filter { looksLikeSceneBackground($0) && !looksLikeCardBorderSample($0) }
        let warm = separated.filter { isWarmWoodSample($0) }
        let backgroundSample = (warm.isEmpty ? separated : warm).max { $0.count < $1.count }

        let left = self.localInsetForegroundBoundaryPosition(
            rgb: rgb, width: width, height: height, side: .left,
            baseline: max(0, Int(box.minX)), searchLimit: searchX,
            orthogonalRange: yRange, backgroundSample: backgroundSample
        )
        let right = self.localInsetForegroundBoundaryPosition(
            rgb: rgb, width: width, height: height, side: .right,
            baseline: min(width - 1, Int(box.maxX) - 1), searchLimit: searchX,
            orthogonalRange: yRange, backgroundSample: backgroundSample
        )
        let top = self.localInsetForegroundBoundaryPosition(
            rgb: rgb, width: width, height: height, side: .top,
            baseline: max(0, Int(box.minY)), searchLimit: searchY,
            orthogonalRange: xRange, backgroundSample: backgroundSample
        )
        let bottom = self.localInsetForegroundBoundaryPosition(
            rgb: rgb, width: width, height: height, side: .bottom,
            baseline: min(height - 1, Int(box.maxY) - 1), searchLimit: searchY,
            orthogonalRange: xRange, backgroundSample: backgroundSample
        )

        let insetLeft = left.map { CGFloat($0) - box.minX } ?? 0
        let insetRight = right.map { box.maxX - CGFloat($0 + 1) } ?? 0
        let insetTop = top.map { CGFloat($0) - box.minY } ?? 0
        let insetBottom = bottom.map { box.maxY - CGFloat($0 + 1) } ?? 0
        let minUsefulInset = max(3, min(box.width, box.height) * 0.004)
        guard max(insetLeft, insetRight, insetTop, insetBottom) >= minUsefulInset else { return nil }

        let rect = CGRect(
            x: CGFloat(left ?? Int(box.minX)),
            y: CGFloat(top ?? Int(box.minY)),
            width: CGFloat((right ?? Int(box.maxX) - 1) - (left ?? Int(box.minX)) + 1),
            height: CGFloat((bottom ?? Int(box.maxY) - 1) - (top ?? Int(box.minY)) + 1)
        ).integral.intersection(CGRect(x: 0, y: 0, width: width, height: height))

        let aspect = rect.width / max(1, rect.height)
        guard rect.width >= box.width * 0.82,
              rect.height >= box.height * 0.82,
              rect.width <= box.width,
              rect.height <= box.height,
              self.expandedCanonicalAlphaAspectRange.contains(aspect)
        else { return nil }

        return rect
    }

    static func canvasBackgroundSample(rgb: [UInt8], width: Int, height: Int) -> ColorSample? {
        guard rgb.count == width * height * 4, width > 8, height > 8 else { return nil }
        let cornerSize = max(8, min(64, Int((CGFloat(min(width, height)) * 0.045).rounded())))
        var indices: [Int] = []
        indices.reserveCapacity(cornerSize * cornerSize * 4)
        func collect(xRange: Range<Int>, yRange: Range<Int>) {
            for y in yRange {
                for x in xRange {
                    indices.append(y * width + x)
                }
            }
        }
        collect(xRange: 0 ..< cornerSize, yRange: 0 ..< cornerSize)
        collect(xRange: max(0, width - cornerSize) ..< width, yRange: 0 ..< cornerSize)
        collect(xRange: 0 ..< cornerSize, yRange: max(0, height - cornerSize) ..< height)
        collect(xRange: max(0, width - cornerSize) ..< width, yRange: max(0, height - cornerSize) ..< height)
        guard indices.count >= 24 else { return nil }

        var sr = 0.0
        var sg = 0.0
        var sb = 0.0
        for idx in indices {
            let o = idx * 4
            sr += Double(rgb[o])
            sg += Double(rgb[o + 1])
            sb += Double(rgb[o + 2])
        }
        let count = Double(indices.count)
        let mean = (r: sr / count, g: sg / count, b: sb / count)
        var totalDistance = 0.0
        for idx in indices {
            let o = idx * 4
            totalDistance += colorDistance(
                (Double(rgb[o]), Double(rgb[o + 1]), Double(rgb[o + 2])),
                mean
            )
        }
        return (mean.r, mean.g, mean.b, totalDistance / count, indices.count)
    }

    static func localInsetForegroundBoundaryPosition(
        rgb: [UInt8],
        width: Int,
        height: Int,
        side: ScanSide,
        baseline: Int,
        searchLimit: Int,
        orthogonalRange: ClosedRange<Int>,
        backgroundSample: ColorSample?
    ) -> Int? {
        guard let backgroundSample else { return nil }
        let orthogonalCount = orthogonalRange.upperBound - orthogonalRange.lowerBound + 1
        guard searchLimit >= 4, orthogonalCount > 0 else { return nil }

        let low: Int
        let high: Int
        switch side {
        case .left:
            low = baseline
            high = min(width - 1, baseline + searchLimit)
        case .right:
            low = max(0, baseline - searchLimit)
            high = baseline
        case .top:
            low = baseline
            high = min(height - 1, baseline + searchLimit)
        case .bottom:
            low = max(0, baseline - searchLimit)
            high = baseline
        }
        guard low <= high else { return nil }

        let step = max(1, Int((CGFloat(orthogonalCount) * 0.004).rounded()))
        let requiredRatio = 0.58

        func pixel(_ x: Int, _ y: Int) -> (r: Double, g: Double, b: Double) {
            let i = (min(max(y, 0), height - 1) * width + min(max(x, 0), width - 1)) * 4
            return (Double(rgb[i]), Double(rgb[i + 1]), Double(rgb[i + 2]))
        }

        func looksLikeForeground(_ x: Int, _ y: Int) -> Bool {
            let px = pixel(x, y)
            if looksLikeProtectedCardEdgePixel(px, against: backgroundSample) {
                return true
            }
            let distance = colorDistance(px, (backgroundSample.r, backgroundSample.g, backgroundSample.b))
            let threshold = isWarmWoodSample(backgroundSample)
                ? max(46, min(92, backgroundSample.meanDistance + 42))
                : max(32, min(74, backgroundSample.meanDistance + 28))
            if distance <= threshold { return false }
            if isWarmWoodSample(backgroundSample), isWarmWoodPixel(px) { return false }
            return true
        }

        func foregroundRatio(at p: Int) -> Double {
            var foreground = 0
            var count = 0
            switch side {
            case .left, .right:
                for y in stride(from: orthogonalRange.lowerBound, through: orthogonalRange.upperBound, by: step) {
                    if looksLikeForeground(p, y) { foreground += 1 }
                    count += 1
                }
            case .top, .bottom:
                for x in stride(from: orthogonalRange.lowerBound, through: orthogonalRange.upperBound, by: step) {
                    if looksLikeForeground(x, p) { foreground += 1 }
                    count += 1
                }
            }
            return count > 0 ? Double(foreground) / Double(count) : 0
        }

        switch side {
        case .left, .top:
            for p in low ... high where foregroundRatio(at: p) >= requiredRatio { return p }
        case .right, .bottom:
            for p in stride(from: high, through: low, by: -1) where foregroundRatio(at: p) >= requiredRatio { return p }
        }
        return nil
    }

    static func edgePosition(rgb: [UInt8], width: Int, height: Int, side: ScanSide, searchLimit: Int) -> CGFloat {
        let step = 4, delta = 5
        let x0 = Int(CGFloat(width) * 0.08), x1 = Int(CGFloat(width) * 0.92)
        let y0 = Int(CGFloat(height) * 0.08), y1 = Int(CGFloat(height) * 0.92)
        func pixel(_ x: Int, _ y: Int) -> (Int, Int, Int) {
            let i = (min(max(y, 0), height - 1) * width + min(max(x, 0), width - 1)) * 4
            return (Int(rgb[i]), Int(rgb[i + 1]), Int(rgb[i + 2]))
        }
        func diff(_ a: (Int, Int, Int), _ b: (Int, Int, Int)) -> Double {
            Double(abs(a.0 - b.0) + abs(a.1 - b.1) + abs(a.2 - b.2)) / 3
        }
        func lineScore(_ p: Int) -> Double {
            var total = 0.0, count = 0.0
            switch side {
            case .top:
                for x in stride(from: x0, through: x1, by: step) { total += diff(pixel(x, p), pixel(x, p + delta)); count += 1 }
            case .bottom:
                let y = height - 1 - p
                for x in stride(from: x0, through: x1, by: step) { total += diff(pixel(x, y), pixel(x, y - delta)); count += 1 }
            case .left:
                for y in stride(from: y0, through: y1, by: step) { total += diff(pixel(p, y), pixel(p + delta, y)); count += 1 }
            case .right:
                let x = width - 1 - p
                for y in stride(from: y0, through: y1, by: step) { total += diff(pixel(x, y), pixel(x - delta, y)); count += 1 }
            }
            return count > 0 ? total / count : 0
        }
        var scores = [Double]()
        for p in 0 ..< searchLimit { scores.append(lineScore(p)) }
        let maxScore = scores.max() ?? 0
        let threshold = max(10, maxScore * 0.34)
        guard maxScore >= 10 else {
            switch side {
            case .top, .left: return 0
            case .bottom: return CGFloat(height)
            case .right: return CGFloat(width)
            }
        }
        let pos = scores.firstIndex(where: { $0 >= threshold })
            ?? scores.enumerated().max(by: { $0.element < $1.element })?.offset
            ?? 0
        switch side {
        case .top: return CGFloat(max(0, pos))
        case .bottom: return CGFloat(min(height, height - 1 - pos))
        case .left: return CGFloat(max(0, pos))
        case .right: return CGFloat(min(width, width - 1 - pos))
        }
    }

    static func rgbBytes(cg: CGImage, width: Int, height: Int) -> [UInt8]? {
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        guard let c = CGContext(
            data: &rgba,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: deviceRGB,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        c.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
        return rgba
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

    static func composite(
        rgb cg: CGImage, alpha: [UInt8], width: Int, height: Int, crop: CGRect
    ) -> (image: CGImage, metrics: Metrics)? {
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
        let sourceRgba = rgba
        self.defringeRGB(&rgba, alpha: alpha, width: width, height: height)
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
        let requestedCrop = crop.integral
        let imageBounds = CGRect(x: 0, y: 0, width: width, height: height)
        let cropRect = requestedCrop.intersection(imageBounds)
        let metrics = self.cutoutMetrics(
            alpha: alpha,
            rgba: rgba,
            sourceRgba: sourceRgba,
            width: width,
            height: height,
            crop: requestedCrop
        )
        guard cropRect.width >= 1, cropRect.height >= 1 else { return (full, metrics) }
        if requestedCrop == cropRect {
            return (full.cropping(to: cropRect) ?? full, metrics)
        }
        guard let padded = self.paddedCrop(
            rgba: rgba,
            alpha: alpha,
            width: width,
            height: height,
            requestedCrop: requestedCrop,
            overlap: cropRect
        ) else {
            return (full.cropping(to: cropRect) ?? full, metrics)
        }
        return (padded, metrics)
    }

    static func paddedCrop(
        rgba: [UInt8],
        alpha: [UInt8],
        width: Int,
        height: Int,
        requestedCrop: CGRect,
        overlap: CGRect
    ) -> CGImage? {
        let outW = max(1, Int(requestedCrop.width))
        let outH = max(1, Int(requestedCrop.height))
        var sr = 0, sg = 0, sb = 0, samples = 0
        for i in 0 ..< (width * height) where alpha[i] > 192 {
            let o = i * 4
            sr += Int(rgba[o]); sg += Int(rgba[o + 1]); sb += Int(rgba[o + 2]); samples += 1
        }
        let avg = samples > 0
            ? (UInt8(sr / samples), UInt8(sg / samples), UInt8(sb / samples))
            : (UInt8(0), UInt8(0), UInt8(0))
        var out = [UInt8](repeating: 0, count: outW * outH * 4)
        for i in 0 ..< (outW * outH) {
            let o = i * 4
            out[o] = avg.0; out[o + 1] = avg.1; out[o + 2] = avg.2; out[o + 3] = 0
        }
        let x0 = Int(overlap.minX), y0 = Int(overlap.minY)
        let x1 = Int(overlap.maxX), y1 = Int(overlap.maxY)
        let dx = Int(overlap.minX - requestedCrop.minX)
        let dy = Int(overlap.minY - requestedCrop.minY)
        for y in y0 ..< y1 {
            for x in x0 ..< x1 {
                let src = (y * width + x) * 4
                let dstX = x - x0 + dx
                let dstY = y - y0 + dy
                guard dstX >= 0, dstX < outW, dstY >= 0, dstY < outH else { continue }
                let dst = (dstY * outW + dstX) * 4
                out[dst] = rgba[src]; out[dst + 1] = rgba[src + 1]; out[dst + 2] = rgba[src + 2]; out[dst + 3] = rgba[src + 3]
            }
        }
        guard let provider = CGDataProvider(data: Data(out) as CFData),
              let cg = CGImage(
                  width: outW,
                  height: outH,
                  bitsPerComponent: 8,
                  bitsPerPixel: 32,
                  bytesPerRow: outW * 4,
                  space: deviceRGB,
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: false,
                  intent: .defaultIntent
              )
        else { return nil }
        return cg
    }

    static func defringeRGB(_ rgba: inout [UInt8], alpha: [UInt8], width: Int, height: Int) {
        guard width > 1, height > 1, rgba.count == width * height * 4 else { return }
        var sr = 0, sg = 0, sb = 0, samples = 0
        var hasColor = [Bool](repeating: false, count: width * height)
        for i in 0 ..< (width * height) where alpha[i] > 192 {
            let o = i * 4
            sr += Int(rgba[o]); sg += Int(rgba[o + 1]); sb += Int(rgba[o + 2])
            samples += 1; hasColor[i] = true
        }
        let avg = samples > 0
            ? (UInt8(sr / samples), UInt8(sg / samples), UInt8(sb / samples))
            : (UInt8(0), UInt8(0), UInt8(0))
        for _ in 0 ..< 8 {
            var next = rgba
            var nextHasColor = hasColor
            var changed = false
            for y in 0 ..< height {
                for x in 0 ..< width {
                    let idx = y * width + x
                    guard alpha[idx] < 250 else { continue }
                    var best: Int?
                    var bestAlpha = Int(alpha[idx])
                    for yy in max(0, y - 1) ... min(height - 1, y + 1) {
                        for xx in max(0, x - 1) ... min(width - 1, x + 1) {
                            let n = yy * width + xx
                            guard n != idx, hasColor[n] else { continue }
                            let a = Int(alpha[n])
                            if a >= bestAlpha { bestAlpha = a; best = n }
                        }
                    }
                    if let best {
                        let to = idx * 4, from = best * 4
                        next[to] = rgba[from]; next[to + 1] = rgba[from + 1]; next[to + 2] = rgba[from + 2]
                        nextHasColor[idx] = true
                        changed = true
                    }
                }
            }
            rgba = next; hasColor = nextHasColor
            if !changed { break }
        }
        for i in 0 ..< (width * height) where alpha[i] < 8 && !hasColor[i] {
            let o = i * 4
            rgba[o] = avg.0; rgba[o + 1] = avg.1; rgba[o + 2] = avg.2
        }
    }

    static func cutoutMetrics(
        alpha: [UInt8],
        rgba: [UInt8],
        sourceRgba: [UInt8],
        width: Int,
        height: Int,
        crop: CGRect
    ) -> Metrics {
        guard let alphaBounds = alphaBoundingBox(alpha, width: width, height: height, threshold: 8) else { return .empty }
        let requested = crop.integral
        let cropRect = requested.intersection(CGRect(x: 0, y: 0, width: width, height: height))
        let minX = max(0, Int(cropRect.minX)), minY = max(0, Int(cropRect.minY))
        let maxX = min(width - 1, Int(cropRect.maxX) - 1), maxY = min(height - 1, Int(cropRect.maxY) - 1)
        let requestedMinX = Int(requested.minX)
        let requestedMinY = Int(requested.minY)
        let requestedMaxX = Int(requested.maxX) - 1
        let requestedMaxY = Int(requested.maxY) - 1
        guard minX <= maxX, minY <= maxY else { return .empty }
        var opaqueBorder = 0
        var fringeTransparent = 0
        var contaminated = 0
        for y in minY ... maxY {
            for x in minX ... maxX {
                let idx = y * width + x
                let a = alpha[idx]
                if (x == requestedMinX || x == requestedMaxX || y == requestedMinY || y == requestedMaxY), a > 16 { opaqueBorder += 1 }
            }
        }
        for y in minY ... maxY {
            for x in minX ... maxX {
                let idx = y * width + x
                guard alpha[idx] < 8 else { continue }
                var nr = 0, ng = 0, nb = 0, ns = 0
                for yy in max(minY, y - 3) ... min(maxY, y + 3) {
                    for xx in max(minX, x - 3) ... min(maxX, x + 3) {
                        let n = yy * width + xx
                        guard alpha[n] > 192 else { continue }
                        let no = n * 4
                        nr += Int(rgba[no]); ng += Int(rgba[no + 1]); nb += Int(rgba[no + 2]); ns += 1
                    }
                }
                guard ns > 0 else { continue }
                fringeTransparent += 1
                let o = idx * 4
                let dr = Double(rgba[o]) - Double(nr) / Double(ns)
                let dg = Double(rgba[o + 1]) - Double(ng) / Double(ns)
                let db = Double(rgba[o + 2]) - Double(nb) / Double(ns)
                if sqrt(dr * dr + dg * dg + db * db) / 441.7 > 0.24 { contaminated += 1 }
            }
        }
        let extrapolatedPadding = max(
            0,
            -requested.minX,
            -requested.minY,
            requested.maxX - CGFloat(width),
            requested.maxY - CGFloat(height)
        )
        let transparentBorderError = CGFloat(opaqueBorder) + ceil(extrapolatedPadding)
        let borderPixels = max(1, 2 * ((maxX - minX + 1) + (maxY - minY + 1)))
        let backgroundSliverScore = opaqueBackgroundSliverScore(
            rgba: sourceRgba,
            alpha: alpha,
            width: width,
            height: height,
            alphaBox: alphaBounds
        )
        return Metrics(
            alphaBounds: alphaBounds,
            alphaBBoxAspect: alphaBounds.height > 0 ? alphaBounds.width / alphaBounds.height : 0,
            opaqueBackgroundPixelCount: opaqueBorder,
            backgroundSliverScore: backgroundSliverScore,
            rgbContaminationScore: fringeTransparent > 0 ? Double(contaminated) / Double(fringeTransparent) : 0,
            edgeCompletenessScore: max(0, 1 - Double(opaqueBorder) / Double(borderPixels)),
            transparentBorderErrorPx: transparentBorderError
        )
    }

    static func opaqueBackgroundSliverScore(
        rgba: [UInt8],
        alpha: [UInt8],
        width: Int,
        height: Int,
        alphaBox: CGRect
    ) -> Double {
        guard rgba.count == width * height * 4,
              alpha.count == width * height
        else { return 0 }

        let rawBackgroundSamples = outerBackgroundColorSamples(
            rgba: rgba,
            alpha: alpha,
            width: width,
            height: height,
            alphaBox: alphaBox
        )
        guard !rawBackgroundSamples.isEmpty else { return 0 }
        let innerEdgeSample = innerEdgeColorSample(
            rgba: rgba,
            alpha: alpha,
            width: width,
            height: height,
            alphaBox: alphaBox
        )
        let separatedBackgroundSamples = backgroundSamplesSeparatedFromCard(
            rawBackgroundSamples,
            innerEdgeSample: innerEdgeSample,
            allowTexturedFallback: true
        ).filter { looksLikeSceneBackground($0) && !looksLikeCardBorderSample($0) }
        let warmBackgroundSamples = separatedBackgroundSamples.filter { isWarmWoodSample($0) }
        let backgroundSamples = warmBackgroundSamples.isEmpty ? separatedBackgroundSamples : warmBackgroundSamples
        let rawSceneSamples = rawBackgroundSamples.filter {
            looksLikeSceneBackground($0) && !looksLikeCardBorderSample($0)
        }
        let rawWarmSceneSamples = rawSceneSamples.filter { isWarmWoodSample($0) }
        let strictSceneSamples = rawWarmSceneSamples.isEmpty ? rawSceneSamples : rawWarmSceneSamples
        let canvasSceneSample = canvasBackgroundSample(rgb: rgba, width: width, height: height).flatMap { sample -> ColorSample? in
            let luma = 0.2126 * sample.r + 0.7152 * sample.g + 0.0722 * sample.b
            let chroma = max(sample.r, sample.g, sample.b) - min(sample.r, sample.g, sample.b)
            let brightNeutral = luma >= 145 && chroma <= 52
            return brightNeutral && sample.count >= 24 ? sample : nil
        }
        guard !backgroundSamples.isEmpty || !strictSceneSamples.isEmpty || canvasSceneSample != nil else { return 0 }

        let minX = max(0, Int(alphaBox.minX))
        let minY = max(0, Int(alphaBox.minY))
        let maxX = min(width - 1, Int(alphaBox.maxX) - 1)
        let maxY = min(height - 1, Int(alphaBox.maxY) - 1)
        guard minX <= maxX, minY <= maxY else { return 0 }

        let band = max(10, min(96, Int((CGFloat(min(width, height)) * 0.060).rounded())))

        func matchesBackground(_ idx: Int) -> Bool {
            let o = idx * 4
            return backgroundSamples.contains { bg in
                let pixel = (Double(rgba[o]), Double(rgba[o + 1]), Double(rgba[o + 2]))
                let distance = colorDistance(
                    pixel,
                    (bg.r, bg.g, bg.b)
                )
                let threshold = isWarmWoodSample(bg)
                    ? max(52, min(104, bg.meanDistance + 54))
                    : max(46, min(96, bg.meanDistance + 44))
                guard distance <= threshold else { return false }
                if isWarmWoodSample(bg), !isWarmWoodPixel(pixel) { return false }
                if looksLikeProtectedCardEdgePixel(pixel, against: bg) { return false }
                if let inner = innerEdgeSample {
                    let innerDistance = colorDistance(pixel, (inner.r, inner.g, inner.b))
                    let margin = max(10, min(30, bg.meanDistance * 0.35 + 10))
                    if innerDistance <= distance + margin { return false }
                }
                return true
            }
        }

        func stronglyMatchesBackground(_ idx: Int) -> Bool {
            let o = idx * 4
            return backgroundSamples.contains { bg in
                let pixel = (Double(rgba[o]), Double(rgba[o + 1]), Double(rgba[o + 2]))
                let distance = colorDistance(
                    pixel,
                    (bg.r, bg.g, bg.b)
                )
                let threshold = isWarmWoodSample(bg)
                    ? max(42, min(88, bg.meanDistance + 42))
                    : max(28, min(62, bg.meanDistance + 24))
                guard distance <= threshold else { return false }
                if isWarmWoodSample(bg), !isWarmWoodPixel(pixel) { return false }
                if looksLikeProtectedCardEdgePixel(pixel, against: bg) { return false }
                if let inner = innerEdgeSample {
                    let innerDistance = colorDistance(pixel, (inner.r, inner.g, inner.b))
                    let margin = max(8, min(24, bg.meanDistance * 0.30 + 8))
                    if innerDistance <= distance + margin { return false }
                }
                return true
            }
        }

        func strictlyMatchesExteriorScene(_ idx: Int) -> Bool {
            let o = idx * 4
            return strictSceneSamples.contains { bg in
                let pixel = (Double(rgba[o]), Double(rgba[o + 1]), Double(rgba[o + 2]))
                let warm = isWarmWoodSample(bg)
                let distance = colorDistance(pixel, (bg.r, bg.g, bg.b))
                let threshold = warm
                    ? max(36, min(82, bg.meanDistance + 38))
                    : max(26, min(64, bg.meanDistance + 24))
                guard distance <= threshold else { return false }
                if warm {
                    guard isWarmWoodPixel(pixel) else { return false }
                    if looksLikeProtectedCardEdgePixel(pixel, against: bg) { return false }
                    if let inner = innerEdgeSample {
                        let innerDistance = colorDistance(pixel, (inner.r, inner.g, inner.b))
                        if innerDistance <= distance + 14 { return false }
                        if innerDistance < distance * 1.12 + 18 { return false }
                    }
                    return true
                }
                if looksLikeProtectedCardEdgePixel(pixel, against: bg) { return false }
                return true
            }
        }

        func matchesCanvasExteriorScene(_ idx: Int) -> Bool {
            guard let bg = canvasSceneSample else { return false }
            let o = idx * 4
            let pixel = (Double(rgba[o]), Double(rgba[o + 1]), Double(rgba[o + 2]))
            let distance = colorDistance(pixel, (bg.r, bg.g, bg.b))
            let threshold = max(20, min(52, bg.meanDistance + 20))
            guard distance <= threshold else { return false }
            return true
        }

        func inVisibleEdgeBand(_ x: Int, _ y: Int) -> Bool {
            min(x - minX, maxX - x, y - minY, maxY - y) <= band
        }

        var edgeOpaque = 0
        var backgroundLikeRunPixels = 0
        var backgroundLikeEdgePixels = 0
        var strictSceneRunPixels = 0
        var strictSceneEdgePixels = 0
        var canvasSceneRunPixels = 0
        var canvasSceneEdgePixels = 0
        var cornerOpaque = 0
        var strictSceneCornerPixels = 0
        let cornerBand = max(18, min(96, Int((CGFloat(min(width, height)) * 0.060).rounded())))
        func inCornerBand(_ x: Int, _ y: Int) -> Bool {
            let nearLeft = x - minX <= cornerBand
            let nearRight = maxX - x <= cornerBand
            let nearTop = y - minY <= cornerBand
            let nearBottom = maxY - y <= cornerBand
            return (nearLeft || nearRight) && (nearTop || nearBottom)
        }
        for y in minY ... maxY {
            for x in minX ... maxX where inVisibleEdgeBand(x, y) {
                let idx = y * width + x
                guard alpha[idx] > 192 else { continue }
                edgeOpaque += 1
                if stronglyMatchesBackground(idx) {
                    backgroundLikeEdgePixels += 1
                }
                if strictlyMatchesExteriorScene(idx) {
                    strictSceneEdgePixels += 1
                }
                if matchesCanvasExteriorScene(idx) {
                    canvasSceneEdgePixels += 1
                }
                if inCornerBand(x, y) {
                    cornerOpaque += 1
                    if strictlyMatchesExteriorScene(idx) {
                        strictSceneCornerPixels += 1
                    }
                }
            }
        }

        let minRunDepth = max(4, min(10, Int((CGFloat(min(width, height)) * 0.004).rounded())))

        func countRun(_ indices: [Int]) {
            if indices.count >= minRunDepth {
                backgroundLikeRunPixels += indices.count
            }
        }

        func countStrictRun(_ indices: [Int]) {
            if indices.count >= minRunDepth {
                strictSceneRunPixels += indices.count
            }
        }

        func countCanvasRun(_ indices: [Int]) {
            if indices.count >= minRunDepth {
                canvasSceneRunPixels += indices.count
            }
        }

        for y in minY ... maxY {
            var rightRun: [Int] = []
            var rightStrictRun: [Int] = []
            var rightCanvasRun: [Int] = []
            var x = maxX
            var scanned = 0
            while x >= minX && scanned <= band {
                let idx = y * width + x
                if alpha[idx] <= 8 {
                    x -= 1; scanned += 1; continue
                }
                if strictlyMatchesExteriorScene(idx) {
                    rightStrictRun.append(idx)
                }
                if matchesCanvasExteriorScene(idx) {
                    rightCanvasRun.append(idx)
                }
                guard alpha[idx] > 192, matchesBackground(idx) else {
                    if (!rightStrictRun.isEmpty && rightStrictRun.last == idx)
                        || (!rightCanvasRun.isEmpty && rightCanvasRun.last == idx)
                    {
                        x -= 1; scanned += 1; continue
                    }
                    break
                }
                rightRun.append(idx)
                x -= 1; scanned += 1
            }
            countRun(rightRun)
            countStrictRun(rightStrictRun)
            countCanvasRun(rightCanvasRun)

            var leftRun: [Int] = []
            var leftStrictRun: [Int] = []
            var leftCanvasRun: [Int] = []
            x = minX
            scanned = 0
            while x <= maxX && scanned <= band {
                let idx = y * width + x
                if alpha[idx] <= 8 {
                    x += 1; scanned += 1; continue
                }
                if strictlyMatchesExteriorScene(idx) {
                    leftStrictRun.append(idx)
                }
                if matchesCanvasExteriorScene(idx) {
                    leftCanvasRun.append(idx)
                }
                guard alpha[idx] > 192, matchesBackground(idx) else {
                    if (!leftStrictRun.isEmpty && leftStrictRun.last == idx)
                        || (!leftCanvasRun.isEmpty && leftCanvasRun.last == idx)
                    {
                        x += 1; scanned += 1; continue
                    }
                    break
                }
                leftRun.append(idx)
                x += 1; scanned += 1
            }
            countRun(leftRun)
            countStrictRun(leftStrictRun)
            countCanvasRun(leftCanvasRun)
        }

        for x in minX ... maxX {
            var bottomRun: [Int] = []
            var bottomStrictRun: [Int] = []
            var bottomCanvasRun: [Int] = []
            var y = maxY
            var scanned = 0
            while y >= minY && scanned <= band {
                let idx = y * width + x
                if alpha[idx] <= 8 {
                    y -= 1; scanned += 1; continue
                }
                if strictlyMatchesExteriorScene(idx) {
                    bottomStrictRun.append(idx)
                }
                if matchesCanvasExteriorScene(idx) {
                    bottomCanvasRun.append(idx)
                }
                guard alpha[idx] > 192, matchesBackground(idx) else {
                    if (!bottomStrictRun.isEmpty && bottomStrictRun.last == idx)
                        || (!bottomCanvasRun.isEmpty && bottomCanvasRun.last == idx)
                    {
                        y -= 1; scanned += 1; continue
                    }
                    break
                }
                bottomRun.append(idx)
                y -= 1; scanned += 1
            }
            countRun(bottomRun)
            countStrictRun(bottomStrictRun)
            countCanvasRun(bottomCanvasRun)

            var topRun: [Int] = []
            var topStrictRun: [Int] = []
            var topCanvasRun: [Int] = []
            y = minY
            scanned = 0
            while y <= maxY && scanned <= band {
                let idx = y * width + x
                if alpha[idx] <= 8 {
                    y += 1; scanned += 1; continue
                }
                if strictlyMatchesExteriorScene(idx) {
                    topStrictRun.append(idx)
                }
                if matchesCanvasExteriorScene(idx) {
                    topCanvasRun.append(idx)
                }
                guard alpha[idx] > 192, matchesBackground(idx) else {
                    if (!topStrictRun.isEmpty && topStrictRun.last == idx)
                        || (!topCanvasRun.isEmpty && topCanvasRun.last == idx)
                    {
                        y += 1; scanned += 1; continue
                    }
                    break
                }
                topRun.append(idx)
                y += 1; scanned += 1
            }
            countRun(topRun)
            countStrictRun(topStrictRun)
            countCanvasRun(topCanvasRun)
        }

        guard edgeOpaque > 0 else { return 0 }
        let runScore = Double(backgroundLikeRunPixels) / Double(edgeOpaque)
        let perimeterPixels = max(1, 2 * ((maxX - minX + 1) + (maxY - minY + 1)))
        let strictSceneScore = Double(strictSceneRunPixels) / Double(perimeterPixels)
        let edgeScore = Double(backgroundLikeEdgePixels) / Double(edgeOpaque)
        let scatteredEdgeScore = edgeScore >= 0.10 ? edgeScore * 0.30 : 0
        let strictEdgeScore = Double(strictSceneEdgePixels) / Double(edgeOpaque)
        let strictScatteredSceneScore = strictEdgeScore >= 0.03 ? strictEdgeScore * 0.05 : 0
        let canvasSceneScore = Double(canvasSceneRunPixels) / Double(perimeterPixels)
        let canvasEdgeScore = Double(canvasSceneEdgePixels) / Double(edgeOpaque)
        let canvasSceneLeakScore = canvasSceneScore >= 0.0035 ? canvasSceneScore : 0
        let canvasScatteredLeakScore = canvasEdgeScore >= 0.08 ? canvasEdgeScore * 0.06 : 0
        let cornerSceneScore = cornerOpaque > 0 ? Double(strictSceneCornerPixels) / Double(cornerOpaque) : 0
        let strictCornerSceneScore = cornerSceneScore >= 0.02 ? cornerSceneScore * 0.20 : 0
        return max(
            runScore,
            scatteredEdgeScore,
            strictSceneScore,
            strictScatteredSceneScore,
            strictCornerSceneScore,
            canvasSceneLeakScore,
            canvasScatteredLeakScore
        )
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

    static func viewerFaithful(_ cg: CGImage) -> CGImage? {
        let ci = CIImage(cgImage: cg)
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
            let expectedMargin = Rectifier.inferredMargin(from: rect.preciseCorners) ?? Rectifier.gutterMargin
            let refined = Rectifier.refineComposite(rect.cg, expectedMargin: expectedMargin)
            let finalCG = refined?.cg ?? rect.cg
            let precise = refined?.preciseCorners ?? rect.preciseCorners
            let radius = refined?.cornerRadiusFraction ?? rect.cornerRadiusFraction
            let textured = Enhancer.viewerFaithful(finalCG) ?? finalCG
            let cutout = Matte.makeCutout(from: textured, cornerRadiusFraction: radius, preciseCorners: precise)

            writePNG(textured, "\(outDir)/\(name)_rect.png")
            if let cut = cutout {
                writePNG(cut.cg, "\(outDir)/\(name)_cut_rgba.png")
                if let chk = cutoutOverChecker(cut.cg) { writePNG(chk, "\(outDir)/\(name)_cut.png") }
            }

            let aspect = CGFloat(finalCG.width) / CGFloat(finalCG.height)
            let skew = precise.map { Rectifier.skewDegrees($0) } ?? -1
            let cutW = cutout?.cg.width ?? 0
            let cutH = cutout?.cg.height ?? 0
            let expectedSize: CGSize
            if let box = precise?.boundingBox, box.width > 0, box.height > 0 {
                expectedSize = CGSize(
                    width: CGFloat(finalCG.width) * box.width,
                    height: CGFloat(finalCG.height) * box.height
                )
            } else {
                let h = CGFloat(finalCG.height) / (1 + 2 * Rectifier.gutterMargin)
                expectedSize = CGSize(width: h * Rectifier.canonicalCardAspect, height: h)
            }
            let minH = expectedSize.height * 0.92
            let minW = expectedSize.width * 0.92
            let borderLoss = cutout == nil ? 999 : max(0, minW - CGFloat(cutW), minH - CGFloat(cutH))
            let sliver = cutout == nil ? 999 : max(
                0,
                CGFloat(cutW) - expectedSize.width - 12,
                CGFloat(cutH) - expectedSize.height - 12
            )
            let alphaAspect = cutout?.metrics.alphaBBoxAspect ?? 0
            let opaqueBg = cutout?.metrics.opaqueBackgroundPixelCount ?? 999
            let bgSliverScore = cutout?.metrics.backgroundSliverScore ?? 1
            let rgbContam = cutout?.metrics.rgbContaminationScore ?? 1
            let edgeComplete = cutout?.metrics.edgeCompletenessScore ?? 0
            let state: String
            let gateReason: String
            if rect.usedCropFallback {
                state = "needsRetake"
                gateReason = "cropFallback"
            } else if cutout == nil {
                state = "needsRescue"
                gateReason = "cutout"
            } else if skew > 2 {
                state = "needsRetake"
                gateReason = "skew"
            } else if borderLoss > 8 {
                state = "needsRetake"
                gateReason = "borderLoss"
            } else if bgSliverScore > 0.02 {
                state = "needsRetake"
                gateReason = "backgroundSliver"
            } else if opaqueBg > 32 {
                state = "needsRetake"
                gateReason = "opaqueBackground"
            } else if rgbContam > 0.06 {
                state = "needsRetake"
                gateReason = "rgbContamination"
            } else if skew > 0.75 {
                state = "needsRescue"
                gateReason = "skew"
            } else if borderLoss > 2 {
                state = "needsRescue"
                gateReason = "borderLoss"
            } else if bgSliverScore > 0.0025 {
                state = "needsRescue"
                gateReason = "backgroundSliver"
            } else if opaqueBg > 4 {
                state = "needsRescue"
                gateReason = "opaqueBackground"
            } else if rgbContam > 0.012 {
                state = "needsRescue"
                gateReason = "rgbContamination"
            } else if edgeComplete < 0.985 {
                state = "needsRescue"
                gateReason = "edgeCompleteness"
            } else {
                state = "accepted"
                gateReason = "ok"
            }
            print(String(
                format: "%@: rect=%dx%d aspect=%.3f fallback=%@ radius=%.4f corners=%@ skewDeg=%.2f cutout=%@ cut=%dx%d borderLoss=%.1f sliver=%.1f alphaAspect=%.3f opaqueBg=%d bgSliver=%.4f rgbContam=%.4f edgeComplete=%.3f state=%@ reason=%@",
                name,
                finalCG.width,
                finalCG.height,
                aspect,
                rect.usedCropFallback ? "YES" : "no",
                radius,
                precise == nil ? "nil" : "yes",
                skew,
                cutout == nil ? "NIL" : "ok",
                cutW,
                cutH,
                borderLoss,
                sliver,
                alphaAspect,
                opaqueBg,
                bgSliverScore,
                rgbContam,
                edgeComplete,
                state,
                gateReason
            ))
        }
    }
}
