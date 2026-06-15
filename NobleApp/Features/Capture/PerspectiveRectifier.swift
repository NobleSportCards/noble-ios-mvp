import CoreImage
import CoreImage.CIFilterBuiltins
import UIKit

/// Turns a captured still into a perfectly rectangular, portrait card texture:
/// re-detects the quad on the still (full quality), orients it to portrait,
/// applies `CIPerspectiveCorrection`, and snaps a card-like result to the
/// canonical 0.716 ratio at 2100px tall. Falls back to the live-preview quad,
/// then to a center crop.
struct RectificationOutput {
    let image: UIImage
    let usedCropFallback: Bool
    /// Detected card corner radius (fraction of the short side) when sub-pixel
    /// boundary refinement succeeded; 0 means "unknown" → the cutout uses its
    /// own default. Also signals that the card fills the frame precisely.
    var cornerRadiusFraction: CGFloat = 0
    /// The card's precise corners IN THIS IMAGE's normalized top-left space,
    /// detected on the clean composite (`refineComposite`). When present, the
    /// cutout follows them exactly (rounded-quad) instead of assuming the card
    /// fills the frame axis-aligned — that assumption is what clipped the
    /// borders on slightly-skewed real captures. nil ⇒ the cutout falls back to
    /// its axis-aligned rounded-rect (Simulator / no detection / post-deskew).
    var preciseCorners: CardQuad?
}

enum PerspectiveRectifier {
    /// Canonical texture height; the width comes from `canonicalCardAspect`
    /// (card-like detections are snapped to the true 0.716 card ratio so
    /// perspective foreshortening can't distort them), or the detected aspect
    /// for plausible non-card subjects. The viewer sizes its geometry from the
    /// texture, so nothing stretches.
    static let outputHeight: CGFloat = 2100
    /// Sanity range for width/height of a card-like subject.
    static let aspectRange: ClosedRange<CGFloat> = 0.5 ... 0.9
    /// Fallback size when no quad was found (legacy center-crop, 5:7).
    static let fallbackSize = CGSize(width: 1500, height: 2100)

    /// Outward expansion applied to the detected quad before correction, as
    /// a fraction of each corner's distance from the quad centroid. Buys a
    /// safety border so rounded corners / slight detection undershoot are
    /// never clipped — the alpha matte (CardMatteService) trims the border
    /// back to the true card edge afterwards.
    static let captureMargin: CGFloat = 0.02

    /// Pass-1 rectification margin: GENEROUS so the card can never clip even
    /// when the original is angled and detection is imperfect.
    static let pass1Margin: CGFloat = 0.06

    /// The rectified card keeps a uniform background GUTTER (not edge-to-edge),
    /// so `refineComposite` can re-detect the precise card edge against clean
    /// background (reliable, no padding hacks) and the cutout can hug it with a
    /// transparent margin. Validated on the golden set (calibration/): the old
    /// edge-to-edge fill made the cutout clip borders or bake in holder/table.
    static let gutterMargin: CGFloat = 0.10
    /// `refineComposite` squares the card once more when the precise corners
    /// (detected on the clean guttered image) reveal residual tilt beyond this.
    static let skewToleranceDegrees: CGFloat = 0.5

    /// Standard trading-card face ≈ 63mm × 88mm = 0.716. The rectified card is
    /// SNAPPED to this so steep-angle perspective foreshortening (which makes
    /// `CIPerspectiveCorrection` emit a squished/stretched rectangle) can't
    /// distort it — validated on the golden set (calibration/), where preserving
    /// the foreshortened aspect produced 0.62…0.90 instead of a clean 0.716.
    static let canonicalCardAspect: CGFloat = 63.0 / 88.0
    /// Snap only when the portrait-oriented detected aspect is already card-like
    /// (else keep the detected aspect — never force a wrong shape onto a bad
    /// detection). A graded slab's FACE is still the card, so it snaps too.
    static let snapAspectRange: ClosedRange<CGFloat> = 0.55 ... 0.92

    private static let ciContext = CIContext(options: [.cacheIntermediates: false])

    static func rectify(
        still: UIImage,
        liveQuadHint: CardQuad?,
        manualQuad: CardQuad? = nil
    ) -> RectificationOutput {
        guard let normalized = still.normalizedUp(), let cg = normalized.cgImage else {
            return RectificationOutput(image: still, usedCropFallback: true)
        }

        // The user confirmed the corners — they are DEFINITIVE. Warp straight
        // from them (oriented to portrait + snapped to 0.716, with a gutter so
        // the cutout can still hug sub-pixel). Auto-detection is skipped.
        // GUARD: only trust a plausible quad (not a degenerate/collapsed one) —
        // otherwise fall through to auto-detection (never produce a zoomed/
        // rotated mess from a bad quad).
        let stillAspect = CGFloat(cg.width) / CGFloat(max(1, cg.height))
        if let manualQuad,
           manualQuad.fillFraction > 0.08,
           manualQuad.maxCornerAngleDeviation(aspect: stillAspect) < 35,
           let corrected = applyCorrection(cgImage: cg, quad: manualQuad, margin: self.gutterMargin)
        {
            return RectificationOutput(image: corrected, usedCropFallback: false)
        }

        let detector = RectangleDetector()

        // Best path: TWO-PASS rectification. Pass 1 rectifies with a generous
        // margin (the card can never clip, even on angled captures); pass 2
        // re-detects the precise boundary on the clean fronto-parallel result —
        // far more reliable — and fully deskews it. This is what kills the
        // residual-skew corner clipping on angled real-world photos.
        if let twoPass = twoPassRectify(cg: cg, detector: detector) {
            return twoPass
        }

        // Single-pass refinement (when pass 2 can't re-detect): document
        // segmentation + sub-pixel boundary refinement on the original.
        if let observation = detector.detectDocumentObservation(in: cg),
           let refined = CardBoundaryRefiner.refine(observation: observation),
           let corrected = applyCorrection(cgImage: cg, quad: refined.quad, margin: self.gutterMargin)
        {
            return RectificationOutput(
                image: corrected,
                usedCropFallback: false,
                cornerRadiusFraction: refined.cornerRadiusFraction
            )
        }

        // Fallback ladder: document quad → rectangle detector → live-preview
        // quad. Each candidate is run through correction; the first whose
        // result is card-shaped wins.
        let candidates = [detector.detectDocument(in: cg), detector.detect(in: cg), liveQuadHint]
        for case let quad? in candidates {
            if let corrected = applyCorrection(cgImage: cg, quad: quad) {
                return RectificationOutput(image: corrected, usedCropFallback: false)
            }
        }

        // No quad: segmentation-assisted crop (S3) — crop to the salient
        // foreground (the held card/slab) instead of a blind center crop.
        if let bbox = SegmentationService.foregroundBoundingBox(in: cg),
           aspectRange.contains(bbox.width * CGFloat(cg.width) / (bbox.height * CGFloat(cg.height)))
        {
            let pixelRect = CGRect(
                x: bbox.minX * CGFloat(cg.width),
                y: bbox.minY * CGFloat(cg.height),
                width: bbox.width * CGFloat(cg.width),
                height: bbox.height * CGFloat(cg.height)
            )
            if let croppedCG = cg.cropping(to: pixelRect) {
                let image = UIImage(cgImage: croppedCG, scale: 1, orientation: .up)
                let targetW = (outputHeight * pixelRect.width / pixelRect.height).rounded()
                let scaled = image.scaled(to: CGSize(width: targetW, height: self.outputHeight)) ?? image
                return RectificationOutput(image: scaled, usedCropFallback: true)
            }
        }

        // Last resort: the old center-crop behaviour, flagged for the UI.
        let cropped = normalized.croppedToAspect(width: 5, height: 7)
        let scaled = cropped.scaled(to: self.fallbackSize) ?? cropped
        return RectificationOutput(image: scaled, usedCropFallback: true)
    }

    /// Two-pass rectify: rough rectify with a generous margin so the card
    /// can't clip, then re-detect the boundary on the clean fronto-parallel
    /// result and deskew precisely. Returns nil if either pass can't detect/
    /// refine, or pass 2's quad isn't card-shaped — the caller then falls back
    /// to the single-pass refinement (never worse).
    private static func twoPassRectify(cg: CGImage, detector: RectangleDetector) -> RectificationOutput? {
        // Pass 1 — rough, generous margin (card surrounded by a clean border).
        guard let obs1 = detector.detectDocumentObservation(in: cg),
              let refined1 = CardBoundaryRefiner.refine(observation: obs1),
              let pass1 = applyCorrection(cgImage: cg, quad: refined1.quad, margin: self.pass1Margin),
              let pass1CG = pass1.normalizedUp()?.cgImage
        else { return nil }

        // Pass 2 — re-detect on the clean image (single card, fronto-parallel)
        // and deskew, leaving a uniform gutter. Detection is far more reliable
        // here, and the gutter lets the cutout hug the precise card edge.
        guard let obs2 = detector.detectDocumentObservation(in: pass1CG),
              let refined2 = CardBoundaryRefiner.refine(observation: obs2),
              refined2.quad.fillFraction > 0.5,
              refined2.quad.maxCornerAngleDeviation < 14,
              let final = applyCorrection(cgImage: pass1CG, quad: refined2.quad, margin: self.gutterMargin)
        else { return nil }

        return RectificationOutput(
            image: final,
            usedCropFallback: false,
            cornerRadiusFraction: refined2.cornerRadiusFraction
        )
    }

    /// Final geometry pass on the GLARE-COMPOSITED image (the one actually saved
    /// + cut). The rectified composite carries a clean background gutter, so:
    ///   1. detect the precise card edge on it (reliable — card on background);
    ///   2. if the corners reveal residual tilt, SQUARE the card once more using
    ///      those accurate corners and re-detect;
    ///   3. return the (squared) image + the precise corners, so the cutout
    ///      hugs the true card edge with a transparent margin.
    /// Returns nil when no boundary is detected (Simulator without the Neural
    /// Engine, or low contrast) → caller keeps the plain composite and the
    /// cutout uses its axis-aligned fallback (never worse).
    static func refineComposite(_ image: UIImage) -> RectificationOutput? {
        guard let normalized = image.normalizedUp(), let cg = normalized.cgImage,
              let seed = detectPreciseCorners(cg) else { return nil }

        // SUB-PIXEL refine the seg seed against the full-res edges (position-only,
        // never-worse). The refined corners drive the square + the cutout hug.
        let refined = CardEdgeRefiner.refine(cgImage: cg, seed: seed.quad, seedRadius: seed.cornerRadiusFraction)
        let best = refined?.quad ?? seed.quad
        let bestRadius = refined?.cornerRadiusFraction ?? seed.cornerRadiusFraction

        // Square once more using the refined corners when tilted, then re-refine.
        if self.skewDegrees(best) > self.skewToleranceDegrees,
           let squared = applyCorrection(cgImage: cg, quad: best, margin: self.gutterMargin),
           let squaredCG = squared.normalizedUp()?.cgImage,
           let seed2 = detectPreciseCorners(squaredCG)
        {
            let refined2 = CardEdgeRefiner.refine(
                cgImage: squaredCG,
                seed: seed2.quad,
                seedRadius: seed2.cornerRadiusFraction
            )
            return RectificationOutput(
                image: squared,
                usedCropFallback: false,
                cornerRadiusFraction: refined2?.cornerRadiusFraction ?? seed2.cornerRadiusFraction,
                preciseCorners: refined2?.quad ?? seed2.quad
            )
        }

        return RectificationOutput(
            image: image,
            usedCropFallback: false,
            cornerRadiusFraction: bestRadius,
            preciseCorners: best
        )
    }

    /// Auto-detects the card quad on an ORIGINAL still (any angle) for the
    /// manual corner-adjust pre-fill. Synchronous Vision — call off-main.
    static func autoQuad(for image: UIImage) -> CardQuad? {
        guard let cg = image.normalizedUp()?.cgImage else { return nil }
        let detector = RectangleDetector()
        if let observation = detector.detectDocumentObservation(in: cg),
           let refined = CardBoundaryRefiner.refine(observation: observation)
        {
            return refined.quad
        }
        return detector.detectDocument(in: cg) ?? detector.detect(in: cg)
    }

    /// Detects the precise card edge on a rectified (gutter-bearing) image —
    /// reliable because the card sits on clean background. nil if no boundary.
    static func detectPreciseCorners(_ cg: CGImage) -> RefinedBoundary? {
        let detector = RectangleDetector()
        guard let observation = detector.detectDocumentObservation(in: cg),
              let refined = CardBoundaryRefiner.refine(observation: observation) else { return nil }
        return refined
    }

    /// Largest deviation (degrees) of the 4 edges from axis-aligned — the
    /// residual rotation/skew left in the composite.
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

    /// Pushes each corner away from the quad centroid by `fraction`, clamped
    /// to the unit square so we never sample outside the image.
    private static func expanded(_ quad: CardQuad, by fraction: CGFloat) -> CardQuad {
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

    /// Rotates the quad's corner roles 90° so a LANDSCAPE-detected card maps to
    /// a PORTRAIT rectangle (the long physical edge becomes the height). Cards
    /// photographed sideways are common; without this they'd rectify to a
    /// landscape texture (or be rejected by the aspect gate). Measures the two
    /// edge-pair lengths in pixels; reassigns labels only when the top pair is
    /// the longer one. The 180° "which way is up" ambiguity is left to a future
    /// content heuristic.
    static func rotatedToPortrait(_ q: CardQuad, imageW: CGFloat, imageH: CGFloat) -> CardQuad {
        func px(_ p: CGPoint) -> CGPoint {
            CGPoint(x: p.x * imageW, y: p.y * imageH)
        }
        let tl = px(q.topLeft), tr = px(q.topRight), br = px(q.bottomRight), bl = px(q.bottomLeft)
        let topLen = (hypot(tr.x - tl.x, tr.y - tl.y) + hypot(br.x - bl.x, br.y - bl.y)) / 2
        let sideLen = (hypot(bl.x - tl.x, bl.y - tl.y) + hypot(br.x - tr.x, br.y - tr.y)) / 2
        guard topLen > sideLen else { return q }
        return CardQuad(topLeft: q.bottomLeft, topRight: q.topLeft, bottomRight: q.topRight, bottomLeft: q.bottomRight)
    }

    /// CIPerspectiveCorrection with corners converted from our normalized
    /// top-left space into Core Image's pixel bottom-left space. Orients to
    /// portrait and snaps to the canonical card aspect (removes foreshortening
    /// distortion) — see `canonicalCardAspect`.
    private static func applyCorrection(
        cgImage: CGImage, quad rawQuad: CardQuad, margin: CGFloat = captureMargin
    ) -> UIImage? {
        let width = CGFloat(cgImage.width)
        let height = CGFloat(cgImage.height)
        let ciImage = CIImage(cgImage: cgImage)

        // Expand the quad outward (rounded corners aren't clipped), then orient
        // the card to portrait before correction.
        let quad = self.rotatedToPortrait(
            self.expanded(rawQuad, by: margin), imageW: width, imageH: height
        )

        func ciPoint(_ p: CGPoint) -> CGPoint {
            CGPoint(x: p.x * width, y: (1 - p.y) * height)
        }

        let filter = CIFilter.perspectiveCorrection()
        filter.inputImage = ciImage
        filter.topLeft = ciPoint(quad.topLeft)
        filter.topRight = ciPoint(quad.topRight)
        filter.bottomRight = ciPoint(quad.bottomRight)
        filter.bottomLeft = ciPoint(quad.bottomLeft)

        guard var output = filter.outputImage else { return nil }
        output = output.transformed(by: CGAffineTransform(
            translationX: -output.extent.minX,
            y: -output.extent.minY
        ))

        // Snap a card-like result to the canonical aspect (un-distort); keep the
        // detected aspect when plausible but non-card; reject otherwise.
        let naturalAspect = output.extent.width / output.extent.height
        let targetAspect: CGFloat
        if self.snapAspectRange.contains(naturalAspect) {
            targetAspect = self.canonicalCardAspect
        } else if self.aspectRange.contains(naturalAspect) {
            targetAspect = naturalAspect
        } else {
            return nil
        }

        let targetSize = CGSize(
            width: (outputHeight * targetAspect).rounded(),
            height: self.outputHeight
        )
        let sx = targetSize.width / output.extent.width
        let sy = targetSize.height / output.extent.height
        output = output.transformed(by: CGAffineTransform(scaleX: sx, y: sy))

        let target = CGRect(origin: .zero, size: targetSize)
        guard let rendered = ciContext.createCGImage(output, from: target) else { return nil }
        return UIImage(cgImage: rendered, scale: 1, orientation: .up)
    }
}

// MARK: — UIImage helpers

extension UIImage {
    /// Re-renders so `imageOrientation` is `.up` and `cgImage` matches
    /// what's on screen — required before handing pixels to Vision/CI.
    func normalizedUp() -> UIImage? {
        if imageOrientation == .up, cgImage != nil { return self }
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.image { _ in
            draw(in: CGRect(origin: .zero, size: size))
        }
    }

    func scaled(to target: CGSize) -> UIImage? {
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: target, format: format)
        return renderer.image { _ in
            draw(in: CGRect(origin: .zero, size: target))
        }
    }

    /// Center-crop to a given aspect (moved here from CameraView — it's a
    /// pipeline concern, and the fallback path still uses it).
    func croppedToAspect(width: CGFloat, height: CGFloat) -> UIImage {
        let target = width / height
        let current = size.width / size.height

        guard abs(current - target) > 0.01 else { return self }

        let cropRect: CGRect
        if current > target {
            let newW = size.height * target
            cropRect = CGRect(x: (size.width - newW) / 2, y: 0, width: newW, height: size.height)
        } else {
            let newH = size.width / target
            cropRect = CGRect(x: 0, y: (size.height - newH) / 2, width: size.width, height: newH)
        }

        let scale = self.scale
        let pixelRect = CGRect(
            x: cropRect.origin.x * scale,
            y: cropRect.origin.y * scale,
            width: cropRect.width * scale,
            height: cropRect.height * scale
        )

        guard let cg = cgImage?.cropping(to: pixelRect) else { return self }
        return UIImage(cgImage: cg, scale: scale, orientation: imageOrientation)
    }
}
