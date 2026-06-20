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
    var boundaryFit: CardBoundaryFit?
    var alphaBounds: CGRect?
    /// Optional normalized top-left polygon in the rectified image's coordinate
    /// space. When a true instance-segmentation model is available, this keeps
    /// the exact visible physical contour available for the final RGBA matte
    /// instead of reducing everything to a four-corner quad.
    var alphaPolygon: [CGPoint]?
    var warpModel: CardWarpModel = .homography
    var curvatureScore: Double = 0
}

enum PerspectiveRectifier {
    #if DEBUG
    struct RectifiedSegmentationProbeCandidate {
        let label: String
        let image: UIImage
        let segmentation: MLCardSegmenter.Segmentation?
        let rectification: RectificationOutput?
    }
    #endif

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
    static let pass1Margin: CGFloat = 0.12

    /// The rectified card keeps a uniform background GUTTER (not edge-to-edge),
    /// so `refineComposite` can re-detect the precise card edge against clean
    /// background (reliable, no padding hacks) and the cutout can hug it with a
    /// transparent margin. Validated on the golden set (calibration/): the old
    /// edge-to-edge fill made the cutout clip borders or bake in holder/table.
    static let gutterMargin: CGFloat = 0.02
    /// Extra gutter for boundaries that are user-confirmed or otherwise not
    /// backed by a true segmentation mask. This intentionally preserves more
    /// physical card so the quality gate/manual review can trim or reject,
    /// instead of silently amputating borders during homography.
    static let conservativeGutterMargin: CGFloat = 0.12
    /// Instance-segmentation masks are the right authority for the final matte,
    /// but real masks are often slightly conservative along pale/silver card
    /// edges. Preserve extra source pixels during the first warp, then let the
    /// rectified polygon/connected-background cleanup choose the exact alpha.
    static let segmentationGutterMargin: CGFloat = 0.06
    /// `refineComposite` squares the card once more when the precise corners
    /// (detected on the clean guttered image) reveal residual tilt beyond this.
    static let skewToleranceDegrees: CGFloat = 0.5
    /// `refineComposite` iterates the detect→square pass until residual tilt is
    /// below this, or `refineMaxPasses` is reached (each pass is never-worse: a
    /// pass that can't reduce skew is discarded). Drives an angled capture to
    /// "completely frontal" — re-detecting on an ever-cleaner image monotonically
    /// removes the last fraction of a degree the first pass leaves.
    static let refineConvergenceSkew: CGFloat = 0.3
    static let refineMaxPasses = 3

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

    /// A card-like result snaps to `canonicalCardAspect` UNLESS metric aspect
    /// recovery (`AspectRecovery`) — using MEASURED camera intrinsics — confidently
    /// reports a genuinely non-standard ratio (differing from canonical by more
    /// than this tolerance), in which case the true shape is preserved instead of
    /// force-stretched. The override is gated on measured intrinsics on purpose:
    /// an assumed principal point recovers the aspect too noisily on real angled
    /// captures (e.g. it pulled a steeply-tilted standard card to 0.87 on the
    /// golden set), so without measured intrinsics we keep the canonical snap.
    static let aspectSnapToleranceMeasured: CGFloat = 0.03

    private static let ciContext = CIContext(options: [.cacheIntermediates: false])

    static func rectify(
        still: UIImage,
        liveQuadHint: CardQuad?,
        manualQuad: CardQuad? = nil,
        videoFieldOfView: Float? = nil
    ) -> RectificationOutput {
        guard let normalized = still.normalizedUp(), let cg = normalized.cgImage else {
            return RectificationOutput(image: still, usedCropFallback: true)
        }

        // Camera intrinsics for THIS original still (enables exact metric aspect
        // recovery; nil FOV ⇒ centered/unknown-f, which keeps the canonical snap).
        let intrinsics = self.intrinsics(
            videoFieldOfView: videoFieldOfView,
            imageSize: CGSize(width: cg.width, height: cg.height)
        )

        // The user confirmed the corners, so skip original-still auto-detection.
        // After the first warp, still try a guarded edge re-detection on the
        // clean guttered image; manual taps can land a few pixels inside the
        // physical card, and this pass recovers the true outer contour before
        // the matte has any chance to amputate a side/corner.
        // GUARD: only trust a plausible quad (not a degenerate/collapsed one) —
        // otherwise fall through to auto-detection (never produce a zoomed/
        // rotated mess from a bad quad).
        let stillAspect = CGFloat(cg.width) / CGFloat(max(1, cg.height))
        if let manualQuad,
           manualQuad.fillFraction > 0.08,
           manualQuad.maxCornerAngleDeviation(aspect: stillAspect) < 35 {
            let manualSeed = self.edgeRefinedOriginalBoundary(
                cg: cg,
                seed: manualQuad,
                seedRadius: self.canonicalCornerRadiusFraction
            ) ?? (quad: manualQuad, radius: self.canonicalCornerRadiusFraction)

            if let corrected = applyCorrection(
                cgImage: cg, quad: manualSeed.quad, margin: self.conservativeGutterMargin, intrinsics: intrinsics
            ) {
                if var refined = self.refineComposite(corrected, expectedMargin: self.conservativeGutterMargin) {
                    let corners = refined.preciseCorners ?? self.destinationQuad(margin: self.conservativeGutterMargin)
                    refined.boundaryFit = self.boundaryFit(
                        corners: corners,
                        radius: refined.cornerRadiusFraction > 0 ? refined.cornerRadiusFraction : manualSeed.radius,
                        source: "manualOuterCardSafe"
                    )
                    return refined
                }

                let corners = self.rectifiedPhysicalQuad(
                    sourceQuad: manualSeed.quad,
                    margin: self.conservativeGutterMargin,
                    imageSize: CGSize(width: cg.width, height: cg.height)
                ) ?? self.destinationQuad(margin: self.conservativeGutterMargin)
                return RectificationOutput(
                    image: corrected,
                    usedCropFallback: false,
                    cornerRadiusFraction: manualSeed.radius,
                    preciseCorners: corners,
                    boundaryFit: self.boundaryFit(corners: corners, radius: manualSeed.radius, source: "manualOuterCard")
                )
            }
        }

        // ML ROI seed: the local detector is trained to find the whole card
        // region under real-world desk/table conditions. Its rectangle is NOT a
        // crop. It only scopes OpenCV's outer-edge search, then the usual clean
        // two-pass deskew/cutout path takes over.
        if let mlSeeded = mlSeededTwoPassRectify(cg: cg, intrinsics: intrinsics) {
            return mlSeeded
        }

        // OpenCV/Vision fallback after ML. This still uses robust Vision seeds +
        // sub-pixel OpenCV warp, but it is deliberately behind the model ROI path:
        // the model is trained on Noble's real desk/table captures, while Vision
        // can snap to internal art/text rectangles on busy card fronts.
        if OpenCVCardPipeline.isEnabled,
           let opencv = OpenCVCardPipeline.rectifyForPipeline(
               normalizedCG: cg, manualQuad: nil, videoFieldOfView: videoFieldOfView
           )
        {
            return opencv
        }

        let detector = RectangleDetector()

        // Best path: TWO-PASS rectification. Pass 1 rectifies with a generous
        // margin (the card can never clip, even on angled captures); pass 2
        // re-detects the precise boundary on the clean fronto-parallel result —
        // far more reliable — and fully deskews it. This is what kills the
        // residual-skew corner clipping on angled real-world photos.
        if let twoPass = twoPassRectify(cg: cg, detector: detector, intrinsics: intrinsics) {
            return twoPass
        }

        // Single-pass refinement (when pass 2 can't re-detect): document
        // segmentation + sub-pixel boundary refinement on the original.
        if let observation = detector.detectDocumentObservation(in: cg),
           let refined = CardBoundaryRefiner.refine(observation: observation),
           let corrected = applyCorrection(
               cgImage: cg, quad: refined.quad, margin: self.conservativeGutterMargin, intrinsics: intrinsics
           )
        {
            let corners = self.rectifiedPhysicalQuad(
                sourceQuad: refined.quad,
                margin: self.conservativeGutterMargin,
                imageSize: CGSize(width: cg.width, height: cg.height)
            ) ?? self.destinationQuad(margin: self.conservativeGutterMargin)
            return RectificationOutput(
                image: corrected,
                usedCropFallback: false,
                cornerRadiusFraction: refined.cornerRadiusFraction,
                preciseCorners: corners,
                boundaryFit: self.boundaryFit(
                    corners: corners,
                    radius: refined.cornerRadiusFraction,
                    source: "visionOuterCardConservative"
                )
            )
        }

        // Fallback ladder: document quad → rectangle detector → live-preview
        // quad. Each candidate is run through correction; the first whose
        // result is card-shaped wins.
        let candidates = [detector.detectDocument(in: cg), detector.detect(in: cg), liveQuadHint]
        for case let quad? in candidates {
            if let corrected = applyCorrection(
                cgImage: cg, quad: quad, margin: self.conservativeGutterMargin, intrinsics: intrinsics
            ) {
                let corners = self.rectifiedPhysicalQuad(
                    sourceQuad: quad,
                    margin: self.conservativeGutterMargin,
                    imageSize: CGSize(width: cg.width, height: cg.height)
                ) ?? self.destinationQuad(margin: self.conservativeGutterMargin)
                return RectificationOutput(
                    image: corrected,
                    usedCropFallback: false,
                    cornerRadiusFraction: self.canonicalCornerRadiusFraction,
                    preciseCorners: corners,
                    boundaryFit: self.boundaryFit(corners: corners, radius: self.canonicalCornerRadiusFraction, source: "fallbackOuterCard")
                )
            }
        }

        // Better rescue seed than a bbox crop: Vision foreground segmentation
        // can sometimes isolate the physical card when document/rectangle
        // detectors fail. It is not trusted for auto-accept; the processing
        // gate marks this source for Studio Review/manual rescue.
        if let foreground = SegmentationService.foregroundBoundary(in: cg),
           self.isUsableOriginalBoundary(foreground.boundary.quad, imageSize: CGSize(width: cg.width, height: cg.height)),
           let output = self.mlOutputFromRefinedQuad(
               cg: cg,
               quad: foreground.boundary.quad,
               cornerRadius: foreground.boundary.cornerRadiusFraction,
               intrinsics: intrinsics,
               source: "visionForegroundOuterCard"
           )
        {
            return output
        }

        // Last resort: a non-authoritative preview only, flagged for retake/
        // manual rescue. A foreground/bbox crop is deliberately NOT used here:
        // axis-aligned boxes include table pixels on angled cards and can miss
        // physical borders, so they must never become a saved texture.
        let cropped = normalized.croppedToAspect(width: 5, height: 7)
        let scaled = cropped.scaled(to: self.fallbackSize) ?? cropped
        return RectificationOutput(image: scaled, usedCropFallback: true, warpModel: .fallback)
    }

    /// Two-pass rectify: rough rectify with a generous margin so the card
    /// can't clip, then re-detect the boundary on the clean fronto-parallel
    /// result and deskew precisely. Returns nil if either pass can't detect/
    /// refine, or pass 2's quad isn't card-shaped — the caller then falls back
    /// to the single-pass refinement (never worse).
    private static func twoPassRectify(
        cg: CGImage, detector: RectangleDetector, intrinsics: CameraIntrinsics
    ) -> RectificationOutput? {
        // Pass 1 — rough, generous margin (card surrounded by a clean border).
        // Real intrinsics here let metric recovery decide the true aspect.
        guard let obs1 = detector.detectDocumentObservation(in: cg),
              let refined1 = CardBoundaryRefiner.refine(observation: obs1),
              let pass1 = applyCorrectionDetailed(
                  cgImage: cg, quad: refined1.quad, margin: self.pass1Margin, intrinsics: intrinsics
              ),
              let pass1CG = pass1.image.normalizedUp()?.cgImage
        else { return nil }

        // Propagate pass-1's aspect into pass 2 ONLY when it preserved a
        // non-standard shape (metric override fired); otherwise let pass 2 decide
        // normally, keeping exact parity with the canonical-snap path.
        let forced: CGFloat? = abs(pass1.targetAspect - self.canonicalCardAspect) > 1e-4
            ? pass1.targetAspect : nil

        // Pass 2 — re-detect on the clean image (single card, fronto-parallel)
        // and deskew, leaving a uniform gutter. Detection is far more reliable
        // here, and the gutter lets the cutout hug the precise card edge.
        guard let obs2 = detector.detectDocumentObservation(in: pass1CG),
              let refined2 = CardBoundaryRefiner.refine(observation: obs2),
              refined2.quad.fillFraction > 0.5,
              refined2.quad.maxCornerAngleDeviation < 14,
              let final = applyCorrection(
                  cgImage: pass1CG, quad: refined2.quad, margin: self.gutterMargin,
                  forceTargetAspect: forced
              )
        else { return nil }

        let corners = self.rectifiedPhysicalQuad(
            sourceQuad: refined2.quad,
            margin: self.gutterMargin,
            imageSize: CGSize(width: pass1CG.width, height: pass1CG.height)
        ) ?? self.destinationQuad(margin: self.gutterMargin)
        return RectificationOutput(
            image: final,
            usedCropFallback: false,
            cornerRadiusFraction: refined2.cornerRadiusFraction,
            preciseCorners: corners,
            boundaryFit: self.boundaryFit(corners: corners, radius: refined2.cornerRadiusFraction, source: "twoPassOuterCard")
        )
    }

    private static func mlSeededTwoPassRectify(
        cg: CGImage,
        intrinsics: CameraIntrinsics
    ) -> RectificationOutput? {
        let imageSize = CGSize(width: cg.width, height: cg.height)
        if let segmentation = MLCardSegmenter.shared.segmentBest(in: cg) {
            var candidateSeeds: [(quad: CardQuad, radius: CGFloat)] = []
            if let refinedSeed = self.edgeRefinedOriginalBoundary(
                cg: cg,
                seed: segmentation.boundary,
                seedRadius: self.canonicalCornerRadiusFraction
            ) {
                candidateSeeds.append(refinedSeed)
            }
            candidateSeeds.append((quad: segmentation.boundary, radius: self.canonicalCornerRadiusFraction))

            for seed in candidateSeeds where self.isPlausibleOriginalOuterBoundary(seed.quad, imageSize: imageSize) {
                if let segmented = {
                   let alphaPolygon = self.rectifiedAlphaPolygon(
                       segmentation.polygon,
                       sourceQuad: seed.quad,
                       margin: self.outputMargin(for: "mlSegOuterCard"),
                       imageSize: imageSize
                   )
                   if alphaPolygon == nil,
                      let opencv = self.opencvOriginalRectify(cg: cg, near: seed.quad) {
                       return opencv
                   }
                   return self.mlOutputFromRefinedQuad(
                       cg: cg,
                       quad: seed.quad,
                       cornerRadius: seed.radius,
                       intrinsics: intrinsics,
                       source: "mlSegOuterCard",
                       segmentationPolygon: segmentation.polygon
                   )
                }() {
                    return segmented
                }
            }
        }

        guard OpenCVCardPipeline.isAvailable,
              let detection = MLCardDetector.shared.detectBest(in: cg)
        else { return nil }

        let oriented = UIImage(cgImage: cg, scale: 1, orientation: .up)
        var refinedQuad: CardQuad?
        var refinedRadius = self.canonicalCornerRadiusFraction

        if let segmented = self.detectorBoxRectifiedSegmentation(
            cg: cg,
            detection: detection,
            intrinsics: intrinsics
        ) {
            return segmented
        }

        if let detectorSeed = self.detectorEdgeRefinedBoundary(
            cg: cg,
            detection: detection,
            imageSize: imageSize
        ),
            let direct = self.mlOutputFromRefinedQuad(
                cg: cg,
                quad: detectorSeed.quad,
                cornerRadius: detectorSeed.radius,
                intrinsics: intrinsics,
                source: "mlDetectorEdgeRefinedOuterCard"
            )
        {
            return direct
        }

        for padding in [CGFloat(0.18), CGFloat(0.28), CGFloat(0.40)] {
            let roi = detection.refinementROI(padding: padding)
            let detected = OpenCVCardPipeline.detectCardQuad(oriented, roi: roi)
            if detected.count == 4 {
                let normalizedPoints = detected.map {
                    CGPoint(x: $0.x / imageSize.width, y: $0.y / imageSize.height)
                }
                if let quad = CardQuad(unordered: normalizedPoints),
                   self.isPlausibleOriginalOuterBoundary(quad, imageSize: imageSize)
                {
                    refinedQuad = quad
                    refinedRadius = self.canonicalCornerRadiusFraction
                    break
                }
            }

            if let visionROI = self.detectDocumentBoundary(in: cg, roi: roi),
               self.isPlausibleOriginalOuterBoundary(visionROI.quad, imageSize: imageSize)
            {
                refinedQuad = visionROI.quad
                refinedRadius = visionROI.cornerRadiusFraction
                break
            }
        }

        if refinedQuad == nil,
           let fullImageBoundary = self.detectPreciseCornersWithRetries(cg, attempts: 3),
           self.isUsableOriginalBoundary(fullImageBoundary.quad, imageSize: imageSize),
           self.isBoundary(fullImageBoundary.quad, consistentWith: detection)
        {
            refinedQuad = fullImageBoundary.quad
            refinedRadius = fullImageBoundary.cornerRadiusFraction
        }

        if let refinedQuad {
            let seed = self.edgeRefinedOriginalBoundary(
                cg: cg,
                seed: refinedQuad,
                seedRadius: refinedRadius
            ) ?? (quad: refinedQuad, radius: refinedRadius)
            if let direct = self.mlOutputFromRefinedQuad(
               cg: cg,
               quad: seed.quad,
               cornerRadius: seed.radius,
               intrinsics: intrinsics,
               source: "mlROIRefinedOuterCard"
            ) {
                return direct
            }
        }

        if var opencvBoundary = OpenCVCardPipeline.rectifyForPipeline(
            normalizedCG: cg,
            manualQuad: nil,
            videoFieldOfView: nil
        ) {
            let corners = opencvBoundary.preciseCorners ?? self.destinationQuad(margin: self.gutterMargin)
            opencvBoundary.boundaryFit = self.boundaryFit(
                corners: corners,
                radius: opencvBoundary.cornerRadiusFraction,
                source: "mlROIRefinedOuterCard"
            )
            return opencvBoundary
        }

        let roughBoxQuad: CardQuad = {
            // Last ML-seeded option: use the detector box only as a broad first
            // pass crop/deskew seed. This is not accepted as a final boundary;
            // the second pass below must re-detect a plausible physical card edge
            // on the cleaned image before this path can return.
            let roi = detection.refinementROI(padding: 0.16)
            return CardQuad(
                topLeft: CGPoint(x: roi.minX, y: roi.minY),
                topRight: CGPoint(x: roi.maxX, y: roi.minY),
                bottomRight: CGPoint(x: roi.maxX, y: roi.maxY),
                bottomLeft: CGPoint(x: roi.minX, y: roi.maxY)
            )
        }()

        let quad = refinedQuad ?? roughBoxQuad

        guard let pass1 = applyCorrectionDetailed(
            cgImage: cg,
            quad: quad,
            margin: self.pass1Margin,
            intrinsics: intrinsics
        ),
            let pass1CG = pass1.image.normalizedUp()?.cgImage
        else { return nil }

        let forced: CGFloat? = abs(pass1.targetAspect - self.canonicalCardAspect) > 1e-4
            ? pass1.targetAspect : nil

        guard let seed2 = self.detectPreciseCorners(pass1CG),
              seed2.quad.fillFraction > 0.5,
              seed2.quad.maxCornerAngleDeviation < 14,
              self.isPlausibleOuterBoundary(
                  seed2.quad,
                  imageSize: CGSize(width: pass1CG.width, height: pass1CG.height)
              ),
              let final = applyCorrection(
                  cgImage: pass1CG,
                  quad: seed2.quad,
                  margin: self.gutterMargin,
                  forceTargetAspect: forced
              )
        else { return nil }

        let corners = self.rectifiedPhysicalQuad(
            sourceQuad: seed2.quad,
            margin: self.gutterMargin,
            imageSize: CGSize(width: pass1CG.width, height: pass1CG.height)
        ) ?? self.destinationQuad(margin: self.gutterMargin)
        return RectificationOutput(
            image: final,
            usedCropFallback: false,
            cornerRadiusFraction: seed2.cornerRadiusFraction,
            preciseCorners: corners,
            boundaryFit: self.boundaryFit(
                corners: corners,
                radius: seed2.cornerRadiusFraction,
                source: "mlBoxSeedRefinedOuterCard"
            )
        )
    }

    private static func detectorBoxRectifiedSegmentation(
        cg: CGImage,
        detection: MLCardDetector.Detection,
        intrinsics: CameraIntrinsics
    ) -> RectificationOutput? {
        let box = detection.boundingBox
        guard box.width > 0, box.height > 0 else { return nil }

        let boxQuad = CardQuad(
            topLeft: CGPoint(x: box.minX, y: box.minY),
            topRight: CGPoint(x: box.maxX, y: box.minY),
            bottomRight: CGPoint(x: box.maxX, y: box.maxY),
            bottomLeft: CGPoint(x: box.minX, y: box.maxY)
        )
        guard let warped = applyCorrection(
            cgImage: cg,
            quad: boxQuad,
            margin: self.conservativeGutterMargin,
            intrinsics: intrinsics,
            forceTargetAspect: self.canonicalCardAspect
        ) else { return nil }

        // The detector rectangle remains only a normalization/ROI seed. The
        // returned geometry must come from the trained segmenter on that warp.
        return self.rectifiedSegmentationOutput(from: warped)
    }

    private static func detectPreciseCornersWithRetries(_ cg: CGImage, attempts: Int) -> RefinedBoundary? {
        for _ in 0 ..< max(1, attempts) {
            if let boundary = self.detectPreciseCorners(cg) {
                return boundary
            }
        }
        return nil
    }

    private static func isBoundary(_ quad: CardQuad, consistentWith detection: MLCardDetector.Detection) -> Bool {
        let boundaryBox = quad.boundingBox
        let roi = detection.refinementROI(padding: 0.28)
        let intersection = boundaryBox.intersection(roi)
        guard !intersection.isNull, intersection.width > 0, intersection.height > 0 else { return false }

        let boundaryArea = max(0.0001, boundaryBox.width * boundaryBox.height)
        let overlap = (intersection.width * intersection.height) / boundaryArea
        let center = CGPoint(x: boundaryBox.midX, y: boundaryBox.midY)
        return overlap >= 0.35 && roi.contains(center)
    }

    private static func detectorEdgeRefinedBoundary(
        cg: CGImage,
        detection: MLCardDetector.Detection,
        imageSize: CGSize
    ) -> (quad: CardQuad, radius: CGFloat)? {
        var best: (quad: CardQuad, radius: CGFloat, confidence: Float)?
        for seed in self.detectorAspectSeeds(detection: detection, imageSize: imageSize) {
            guard self.isUsableOriginalBoundary(seed, imageSize: imageSize),
                  self.isBoundary(seed, consistentWith: detection),
                  let refined = self.edgeRefinedOriginalBoundary(
                      cg: cg,
                      seed: seed,
                      seedRadius: self.canonicalCornerRadiusFraction
                  ),
                  self.isBoundary(refined.quad, consistentWith: detection)
            else { continue }

            let edge = CardEdgeRefiner.refine(
                cgImage: cg,
                seed: refined.quad,
                seedRadius: refined.radius
            )
            let confidence = edge?.confidence ?? 0
            guard confidence >= 0.10 || refined.quad.meanCornerDistance(to: seed) > 0.004 else { continue }
            if best == nil || confidence > (best?.confidence ?? 0) {
                best = (refined.quad, refined.radius, confidence)
            }
        }
        return best.map { ($0.quad, $0.radius) }
    }

    private static func detectorAspectSeeds(
        detection: MLCardDetector.Detection,
        imageSize: CGSize
    ) -> [CardQuad] {
        guard imageSize.width > 0, imageSize.height > 0 else { return [] }
        let box = detection.boundingBox
        guard box.width > 0, box.height > 0 else { return [] }

        let imageAspect = imageSize.width / imageSize.height
        let normalizedCardRatio = self.canonicalCardAspect / max(0.001, imageAspect)
        let center = CGPoint(x: box.midX, y: box.midY)

        func make(width: CGFloat, height: CGFloat) -> CardQuad? {
            guard width > 0.04, height > 0.04 else { return nil }
            let maxWidth = min(width, 0.98)
            let maxHeight = min(height, 0.98)
            let minX = max(0.002, center.x - maxWidth / 2)
            let minY = max(0.002, center.y - maxHeight / 2)
            let maxX = min(0.998, center.x + maxWidth / 2)
            let maxY = min(0.998, center.y + maxHeight / 2)
            guard maxX - minX > 0.04, maxY - minY > 0.04 else { return nil }
            return CardQuad(
                topLeft: CGPoint(x: minX, y: minY),
                topRight: CGPoint(x: maxX, y: minY),
                bottomRight: CGPoint(x: maxX, y: maxY),
                bottomLeft: CGPoint(x: minX, y: maxY)
            )
        }

        var seeds: [CardQuad] = []
        for heightScale in [CGFloat(0.78), CGFloat(0.86), CGFloat(0.94), CGFloat(1.02)] {
            var height = box.height * heightScale
            var width = height * normalizedCardRatio
            let maxSeedWidth = box.width * 1.12
            let maxSeedHeight = box.height * 1.08
            if width > maxSeedWidth {
                width = maxSeedWidth
                height = width / normalizedCardRatio
            }
            if height > maxSeedHeight {
                height = maxSeedHeight
                width = height * normalizedCardRatio
            }
            if let seed = make(width: width, height: height) {
                seeds.append(seed)
            }
        }

        if let boxSeed = make(width: box.width, height: box.height) {
            seeds.append(boxSeed)
        }
        return seeds
    }

    /// Refines a candidate boundary against the original full-resolution still
    /// before the first warp. This is the critical "outer boundary first" step:
    /// if a segmenter/manual point lands slightly inside the real edge, a later
    /// matte cannot recover pixels already clipped by homography.
    private static func edgeRefinedOriginalBoundary(
        cg: CGImage,
        seed: CardQuad,
        seedRadius: CGFloat
    ) -> (quad: CardQuad, radius: CGFloat)? {
        let imageSize = CGSize(width: cg.width, height: cg.height)
        guard let refined = CardEdgeRefiner.refine(cgImage: cg, seed: seed, seedRadius: seedRadius),
              refined.confidence >= 0.08,
              self.isUsableOriginalBoundary(refined.quad, imageSize: imageSize)
        else { return nil }

        let seedBox = seed.boundingBox
        let refinedBox = refined.quad.boundingBox
        guard seedBox.width > 0,
              seedBox.height > 0,
              refinedBox.width > 0,
              refinedBox.height > 0
        else { return nil }

        let widthRatio = refinedBox.width / seedBox.width
        let heightRatio = refinedBox.height / seedBox.height
        let trustedExpansion = refined.confidence >= 0.22
        // Bias toward preserving the whole physical card. A refinement that
        // moves inward can silently amputate a visible border; a mild outward
        // miss can still be trimmed by the clean-gutter second pass/matte.
        let minScale: CGFloat = refined.confidence >= 0.45 ? 0.92 : 0.96
        let maxScale: CGFloat = trustedExpansion ? 1.34 : 1.24
        let maxCornerMotion: CGFloat = trustedExpansion ? 0.105 : 0.075
        guard (minScale ... maxScale).contains(widthRatio),
              (minScale ... maxScale).contains(heightRatio),
              refined.quad.meanCornerDistance(to: seed) <= maxCornerMotion
        else { return nil }

        return (refined.quad, refined.cornerRadiusFraction)
    }

    private static func mlOutputFromRefinedQuad(
        cg: CGImage,
        quad: CardQuad,
        cornerRadius: CGFloat,
        intrinsics: CameraIntrinsics,
        source: String,
        segmentationPolygon: [CGPoint]? = nil
    ) -> RectificationOutput? {
        let margin = self.outputMargin(for: source)
        guard let corrected = applyCorrection(
            cgImage: cg,
            quad: quad,
            margin: margin,
            intrinsics: intrinsics,
            forceTargetAspect: source == "mlSegOuterCard" ? self.canonicalCardAspect : nil
        ) else { return nil }

        let alphaPolygon = self.rectifiedAlphaPolygon(
            segmentationPolygon,
            sourceQuad: quad,
            margin: margin,
            imageSize: CGSize(width: cg.width, height: cg.height)
        )

        if self.attemptsCompositeRefinement(for: source),
           var refined = self.refineComposite(corrected, expectedMargin: margin) {
            let corners = refined.preciseCorners ?? self.destinationQuad(margin: margin)
            refined.boundaryFit = self.boundaryFit(
                corners: corners,
                radius: refined.cornerRadiusFraction,
                source: source
            )
            return refined
        }

        let corners = self.rectifiedPhysicalQuad(
            sourceQuad: quad,
            margin: margin,
            imageSize: CGSize(width: cg.width, height: cg.height)
        ) ?? self.destinationQuad(margin: margin)
        return RectificationOutput(
            image: corrected,
            usedCropFallback: false,
            cornerRadiusFraction: cornerRadius,
            preciseCorners: corners,
            boundaryFit: self.boundaryFit(
                corners: corners,
                radius: cornerRadius,
                source: source
            ),
            alphaPolygon: alphaPolygon
        )
    }

    static func rectifiedSegmentationOutput(from image: UIImage) -> RectificationOutput? {
        guard let normalized = image.normalizedUp(),
              let cg = normalized.cgImage,
              let segmentation = MLCardSegmenter.shared.segmentBest(in: cg)
        else { return nil }

        let imageSize = CGSize(width: cg.width, height: cg.height)
        guard self.isPlausibleRectifiedSegmentation(segmentation, imageSize: imageSize) else { return nil }

        let margin = self.segmentationGutterMargin
        guard let squared = applyCorrection(
            cgImage: cg,
            quad: segmentation.boundary,
            margin: margin,
            forceTargetAspect: self.canonicalCardAspect
        ) else { return nil }

        guard let alphaPolygon = self.rectifiedAlphaPolygon(
            segmentation.polygon,
            sourceQuad: segmentation.boundary,
            margin: margin,
            imageSize: imageSize
        ) else { return nil }

        let corners = self.rectifiedPhysicalQuad(
            sourceQuad: segmentation.boundary,
            margin: margin,
            imageSize: imageSize
        ) ?? self.destinationQuad(margin: margin)

        return RectificationOutput(
            image: squared,
            usedCropFallback: false,
            cornerRadiusFraction: self.canonicalCornerRadiusFraction,
            preciseCorners: corners,
            boundaryFit: self.boundaryFit(
                corners: corners,
                radius: self.canonicalCornerRadiusFraction,
                source: "mlSegRectifiedOuterCard"
            ),
            alphaPolygon: alphaPolygon
        )
    }

    #if DEBUG
    static func rectifiedSegmentationProbeCandidates(
        from image: UIImage,
        videoFieldOfView: Float? = nil
    ) -> [RectifiedSegmentationProbeCandidate] {
        guard let normalized = image.normalizedUp(),
              let cg = normalized.cgImage
        else { return [] }

        let imageSize = CGSize(width: cg.width, height: cg.height)
        let intrinsics = self.intrinsics(videoFieldOfView: videoFieldOfView, imageSize: imageSize)
        var candidates: [RectifiedSegmentationProbeCandidate] = []

        func appendCandidate(label: String, quad: CardQuad, margin: CGFloat, forceCanonical: Bool) {
            guard let warped = applyCorrection(
                cgImage: cg,
                quad: quad,
                margin: margin,
                intrinsics: intrinsics,
                forceTargetAspect: forceCanonical ? self.canonicalCardAspect : nil
            ),
                  let warpedCG = warped.normalizedUp()?.cgImage
            else { return }

            candidates.append(
                RectifiedSegmentationProbeCandidate(
                    label: label,
                    image: warped,
                    segmentation: MLCardSegmenter.shared.segmentBest(in: warpedCG),
                    rectification: self.rectifiedSegmentationOutput(from: warped)
                )
            )
        }

        if let detection = MLCardDetector.shared.detectBest(in: cg) {
            let box = detection.boundingBox
            let boxQuad = CardQuad(
                topLeft: CGPoint(x: box.minX, y: box.minY),
                topRight: CGPoint(x: box.maxX, y: box.minY),
                bottomRight: CGPoint(x: box.maxX, y: box.maxY),
                bottomLeft: CGPoint(x: box.minX, y: box.maxY)
            )
            appendCandidate(
                label: "detectorBox_mConservative",
                quad: boxQuad,
                margin: self.conservativeGutterMargin,
                forceCanonical: true
            )

            let roi = detection.refinementROI(padding: 0.28)
            let roiQuad = CardQuad(
                topLeft: CGPoint(x: roi.minX, y: roi.minY),
                topRight: CGPoint(x: roi.maxX, y: roi.minY),
                bottomRight: CGPoint(x: roi.maxX, y: roi.maxY),
                bottomLeft: CGPoint(x: roi.minX, y: roi.maxY)
            )
            appendCandidate(
                label: "detectorROI_p0.28_m0",
                quad: roiQuad,
                margin: 0,
                forceCanonical: true
            )

            if let edge = self.detectorEdgeRefinedBoundary(cg: cg, detection: detection, imageSize: imageSize) {
                appendCandidate(
                    label: "detectorEdge_mConservative",
                    quad: edge.quad,
                    margin: self.conservativeGutterMargin,
                    forceCanonical: true
                )
            }
        }

        if let precise = self.detectPreciseCorners(cg) {
            appendCandidate(
                label: "preciseCorners_mConservative",
                quad: precise.quad,
                margin: self.conservativeGutterMargin,
                forceCanonical: true
            )
        }

        return candidates
    }
    #endif

    private static func opencvOriginalRectify(cg: CGImage, near reference: CardQuad?) -> RectificationOutput? {
        guard OpenCVCardPipeline.isAvailable else { return nil }

        let original = UIImage(cgImage: cg, scale: 1, orientation: .up)
        guard let opencv = OpenCVCardPipeline.rectify(original, videoFieldOfView: nil, gutter: 0),
              (0.700 ... 0.732).contains(opencv.aspect),
              opencv.cornersPx.count == 4
        else { return nil }

        let imageSize = CGSize(width: cg.width, height: cg.height)
        let sourceQuad = CardQuad(
            topLeft: CGPoint(x: opencv.cornersPx[0].x / imageSize.width, y: opencv.cornersPx[0].y / imageSize.height),
            topRight: CGPoint(x: opencv.cornersPx[1].x / imageSize.width, y: opencv.cornersPx[1].y / imageSize.height),
            bottomRight: CGPoint(x: opencv.cornersPx[2].x / imageSize.width, y: opencv.cornersPx[2].y / imageSize.height),
            bottomLeft: CGPoint(x: opencv.cornersPx[3].x / imageSize.width, y: opencv.cornersPx[3].y / imageSize.height)
        )
        guard self.isUsableOriginalBoundary(sourceQuad, imageSize: imageSize),
              reference.map({ self.isBoundary(sourceQuad, alignedWith: $0) }) ?? true
        else { return nil }

        let corners = self.destinationQuad(margin: 0)
        let output = RectificationOutput(
            image: opencv.image,
            usedCropFallback: false,
            cornerRadiusFraction: self.canonicalCornerRadiusFraction,
            preciseCorners: nil,
            boundaryFit: self.boundaryFit(
                corners: corners,
                radius: self.canonicalCornerRadiusFraction,
                source: "opencvOuterCard"
            )
        )
        return output
    }

    private static func isBoundary(_ quad: CardQuad, alignedWith reference: CardQuad) -> Bool {
        let box = quad.boundingBox
        let referenceBox = reference.boundingBox
        let intersection = box.intersection(referenceBox)
        guard !intersection.isNull,
              intersection.width > 0,
              intersection.height > 0
        else { return false }

        let area = max(0.0001, box.width * box.height)
        let referenceArea = max(0.0001, referenceBox.width * referenceBox.height)
        let overlap = intersection.width * intersection.height / min(area, referenceArea)
        let center = CGPoint(x: box.midX, y: box.midY)
        let referenceCenter = CGPoint(x: referenceBox.midX, y: referenceBox.midY)
        let centerDistance = hypot(center.x - referenceCenter.x, center.y - referenceCenter.y)
        let areaRatio = area / referenceArea
        return overlap >= 0.55
            && centerDistance <= 0.18
            && (0.55 ... 1.80).contains(areaRatio)
    }

    static func outputMargin(for source: String) -> CGFloat {
        if source == "mlSegOuterCard" {
            return self.segmentationGutterMargin
        }
        return self.allowsCompositeRefinement(for: source) ? self.gutterMargin : self.conservativeGutterMargin
    }

    static func allowsCompositeRefinement(for source: String) -> Bool {
        source == "mlSegOuterCard"
            || source == "twoPassOuterCard"
            || source == "visionOuterCard"
            || source == "opencvOuterCard"
            || source == "refinedCompositeOuterCard"
    }

    static func attemptsCompositeRefinement(for source: String) -> Bool {
        // A true instance-segmentation result already carries the exact outer
        // card polygon. Re-detecting on the guttered composite can replace that
        // polygon with a weaker four-corner fit and leak table pixels into the
        // final cutout, so keep the trained mask as the matte authority.
        source != "manualOuterCard"
            && source != "mlSegOuterCard"
    }

    /// Runs document/rectangle detection inside an ML ROI, then maps the
    /// resulting ANGLED card boundary back into the original still. The ML box
    /// is axis-aligned and can include table pixels; this helper is the guardrail
    /// that keeps the box as a search window rather than crop authority.
    private static func detectDocumentBoundary(in cg: CGImage, roi normalizedROI: CGRect) -> RefinedBoundary? {
        let imageW = CGFloat(cg.width)
        let imageH = CGFloat(cg.height)
        guard imageW > 0, imageH > 0 else { return nil }

        let clamped = normalizedROI.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        let pixelROI = CGRect(
            x: clamped.minX * imageW,
            y: clamped.minY * imageH,
            width: clamped.width * imageW,
            height: clamped.height * imageH
        )
        .integral
        .intersection(CGRect(x: 0, y: 0, width: imageW, height: imageH))

        guard pixelROI.width > 48, pixelROI.height > 48,
              let crop = cg.cropping(to: pixelROI)
        else { return nil }

        let detector = RectangleDetector()
        let cropBoundary: RefinedBoundary?
        if let observation = detector.detectDocumentObservation(in: crop) {
            let rawQuad = CardQuad(
                visionTopLeft: observation.topLeft,
                topRight: observation.topRight,
                bottomRight: observation.bottomRight,
                bottomLeft: observation.bottomLeft
            )
            if let refined = CardBoundaryRefiner.refine(observation: observation) {
                cropBoundary = refined
            } else {
                cropBoundary = RefinedBoundary(
                    quad: rawQuad,
                    cornerRadiusFraction: self.canonicalCornerRadiusFraction,
                    confidence: observation.confidence
                )
            }
        } else if let quad = detector.detect(in: crop) {
            cropBoundary = RefinedBoundary(
                quad: quad,
                cornerRadiusFraction: self.canonicalCornerRadiusFraction,
                confidence: 0.55
            )
        } else {
            cropBoundary = nil
        }

        guard let cropBoundary else { return nil }
        let cropNorm = CGRect(
            x: pixelROI.minX / imageW,
            y: pixelROI.minY / imageH,
            width: pixelROI.width / imageW,
            height: pixelROI.height / imageH
        )
        func map(_ p: CGPoint) -> CGPoint {
            CGPoint(
                x: cropNorm.minX + p.x * cropNorm.width,
                y: cropNorm.minY + p.y * cropNorm.height
            )
        }
        let mapped = CardQuad(
            topLeft: map(cropBoundary.quad.topLeft),
            topRight: map(cropBoundary.quad.topRight),
            bottomRight: map(cropBoundary.quad.bottomRight),
            bottomLeft: map(cropBoundary.quad.bottomLeft)
        )
        return RefinedBoundary(
            quad: mapped,
            cornerRadiusFraction: cropBoundary.cornerRadiusFraction,
            confidence: cropBoundary.confidence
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
    static func refineComposite(_ image: UIImage, expectedMargin: CGFloat = gutterMargin) -> RectificationOutput? {
        guard let normalized = image.normalizedUp(), var cg = normalized.cgImage,
              let seed = detectPreciseCorners(cg) else { return nil }

        // SUB-PIXEL refine the seg seed against the full-res edges (position-only,
        // never-worse). The refined corners drive the square + the cutout hug.
        let refined = CardEdgeRefiner.refine(cgImage: cg, seed: seed.quad, seedRadius: seed.cornerRadiusFraction)
        var bestImage = image
        var bestCorners = refined?.quad ?? seed.quad
        var bestRadius = refined?.cornerRadiusFraction ?? seed.cornerRadiusFraction
        guard self.isPlausibleOuterBoundary(
            bestCorners,
            imageSize: CGSize(width: cg.width, height: cg.height),
            expectedMargin: expectedMargin
        ) else {
            return nil
        }
        guard self.matchesExpectedGutter(bestCorners, expectedMargin: expectedMargin) else {
            return nil
        }

        // Iteratively square the card until residual tilt converges. Re-detecting
        // on an ever-cleaner, more frontal image monotonically removes the last
        // fraction of a degree; each pass is discarded unless it actually lowers
        // the skew (never-worse), and a hard pass cap bounds the cost.
        var pass = 0
        while self.skewDegrees(bestCorners) > self.refineConvergenceSkew, pass < self.refineMaxPasses {
            pass += 1
            // Preserve a metric (non-canonical) aspect on the re-warp; else snap.
            let compAspect = CGFloat(cg.width) / CGFloat(cg.height)
            let forcedAspect: CGFloat? = abs(compAspect - self.canonicalCardAspect) > 0.02 ? compAspect : nil
            guard let squared = applyCorrection(
                cgImage: cg, quad: bestCorners, margin: expectedMargin, forceTargetAspect: forcedAspect
            ),
                let squaredCG = squared.normalizedUp()?.cgImage,
                let seedN = detectPreciseCorners(squaredCG)
            else { break }

            let refinedN = CardEdgeRefiner.refine(
                cgImage: squaredCG, seed: seedN.quad, seedRadius: seedN.cornerRadiusFraction
            )
            let newCorners = refinedN?.quad ?? seedN.quad
            guard self.isPlausibleOuterBoundary(
                newCorners,
                imageSize: CGSize(width: squaredCG.width, height: squaredCG.height),
                expectedMargin: expectedMargin
            ) else { break }
            guard self.matchesExpectedGutter(newCorners, expectedMargin: expectedMargin) else { break }
            // Accept only if this pass actually reduced the residual tilt.
            guard self.skewDegrees(newCorners) < self.skewDegrees(bestCorners) - 0.01 else { break }
            bestImage = squared
            bestCorners = newCorners
            bestRadius = refinedN?.cornerRadiusFraction ?? seedN.cornerRadiusFraction
            cg = squaredCG
        }

        return RectificationOutput(
            image: bestImage,
            usedCropFallback: false,
            cornerRadiusFraction: bestRadius,
            preciseCorners: bestCorners,
            boundaryFit: self.boundaryFit(corners: bestCorners, radius: bestRadius, source: "refinedCompositeOuterCard"),
            curvatureScore: 0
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

    /// Auto-detects the card quad on an ORIGINAL still (any angle) for the
    /// manual corner-adjust pre-fill. Synchronous Vision — call off-main.
    static func autoQuad(for image: UIImage) -> CardQuad? {
        guard let cg = image.normalizedUp()?.cgImage else { return nil }
        let imageSize = CGSize(width: cg.width, height: cg.height)
        if let segmentation = MLCardSegmenter.shared.segmentBest(in: cg),
           self.isPlausibleOriginalOuterBoundary(segmentation.boundary, imageSize: imageSize) {
            return segmentation.boundary
        }

        if let detection = MLCardDetector.shared.detectBest(in: cg) {
            for padding in [CGFloat(0.18), CGFloat(0.28), CGFloat(0.40)] {
                if let boundary = self.detectDocumentBoundary(in: cg, roi: detection.refinementROI(padding: padding)),
                   self.isUsableOriginalBoundary(boundary.quad, imageSize: imageSize) {
                    return boundary.quad
                }
            }
        }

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
        // In the final, low-gutter rectification the physical card should occupy
        // the predicted guttered region. Conservative first-pass outputs reserve
        // more table around the card, so fixed 0.80 fill rejected the true outer
        // edge and fell back to an inward virtual quad. Scale the lower bound by
        // the expected gutter while still rejecting small internal art/text boxes.
        return (0.706 ... 0.726).contains(pixelAspect) && (lowerFill ... 0.99).contains(fill)
    }

    private static func isPlausibleOriginalOuterBoundary(_ q: CardQuad, imageSize: CGSize) -> Bool {
        guard imageSize.width > 0, imageSize.height > 0 else { return false }
        let box = q.boundingBox
        let fill = box.width * box.height
        let imageAspect = imageSize.width / imageSize.height
        let angle = q.maxCornerAngleDeviation(aspect: imageAspect)
        let touchesFrame = box.minX <= 0.001 || box.minY <= 0.001 || box.maxX >= 0.999 || box.maxY >= 0.999
        return fill >= 0.10 && fill <= 0.92 && angle <= 42 && !touchesFrame
    }

    private static func isUsableOriginalBoundary(_ q: CardQuad, imageSize: CGSize) -> Bool {
        guard imageSize.width > 0, imageSize.height > 0 else { return false }
        let box = q.boundingBox
        let fill = box.width * box.height
        let imageAspect = imageSize.width / imageSize.height
        let angle = q.maxCornerAngleDeviation(aspect: imageAspect)
        return fill >= 0.08 && fill <= 0.985 && angle <= 45
    }

    static let canonicalCornerRadiusFraction: CGFloat = 0.04

    /// When a quad is expanded by `margin` before warping, the true physical
    /// card lands inside the output canvas at this normalized inset. Passing
    /// these virtual corners downstream is the safety net that prevents the
    /// gutter from becoming part of the card matte when final edge detection is
    /// unavailable.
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

    static func boundaryFit(corners: CardQuad, radius: CGFloat, source: String) -> CardBoundaryFit {
        CardBoundaryFit(
            corners: corners,
            cornerRadiusFraction: Double(radius),
            curvatureScore: 0,
            perEdgeConfidence: [1, 1, 1, 1],
            warpModel: .homography,
            candidate: CardBoundaryCandidate(
                source: source,
                areaRatio: Double(corners.fillFraction),
                containmentScore: 1,
                minInsetFraction: Double(min(
                    corners.boundingBox.minX,
                    corners.boundingBox.minY,
                    1 - corners.boundingBox.maxX,
                    1 - corners.boundingBox.maxY
                )),
                outerBoundaryScore: 1
            )
        )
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

    static func rectifiedAlphaPolygonForTesting(
        _ polygon: [CGPoint]?,
        sourceQuad rawQuad: CardQuad,
        margin: CGFloat,
        imageSize: CGSize
    ) -> [CGPoint]? {
        self.rectifiedAlphaPolygon(
            polygon,
            sourceQuad: rawQuad,
            margin: margin,
            imageSize: imageSize
        )
    }

    static func rectifiedPhysicalQuadForTesting(
        sourceQuad rawQuad: CardQuad,
        margin: CGFloat,
        imageSize: CGSize
    ) -> CardQuad? {
        self.rectifiedPhysicalQuad(sourceQuad: rawQuad, margin: margin, imageSize: imageSize)
    }

    private static func rectifiedAlphaPolygon(
        _ polygon: [CGPoint]?,
        sourceQuad rawQuad: CardQuad,
        margin: CGFloat,
        imageSize: CGSize
    ) -> [CGPoint]? {
        guard let clamped = self.rectifiedPolygonUnchecked(
            polygon,
            sourceQuad: rawQuad,
            margin: margin,
            imageSize: imageSize
        ) else { return nil }
        let reference = self.rectifiedPhysicalQuad(sourceQuad: rawQuad, margin: margin, imageSize: imageSize)
        guard self.isPlausibleRectifiedAlphaPolygon(clamped, reference: reference) else { return nil }
        return clamped
    }

    private static func rectifiedPolygonUnchecked(
        _ polygon: [CGPoint]?,
        sourceQuad rawQuad: CardQuad,
        margin: CGFloat,
        imageSize: CGSize
    ) -> [CGPoint]? {
        guard let polygon, polygon.count >= 8, imageSize.width > 0, imageSize.height > 0 else { return nil }

        let sourceQuad = self.rotatedToPortrait(
            self.expanded(rawQuad, by: margin),
            imageW: imageSize.width,
            imageH: imageSize.height
        )
        let source = [
            sourceQuad.topLeft,
            sourceQuad.topRight,
            sourceQuad.bottomRight,
            sourceQuad.bottomLeft
        ]
        let destination = [
            CGPoint(x: 0, y: 0),
            CGPoint(x: 1, y: 0),
            CGPoint(x: 1, y: 1),
            CGPoint(x: 0, y: 1)
        ]
        guard let homography = self.homography(from: source, to: destination) else { return nil }

        let mapped = polygon.compactMap { self.apply(homography, to: $0) }
        guard mapped.count >= 8 else { return nil }
        let clamped = mapped.map {
            CGPoint(
                x: min(1, max(0, $0.x)),
                y: min(1, max(0, $0.y))
            )
        }
        return clamped
    }

    private static func rectifiedPhysicalQuad(
        sourceQuad rawQuad: CardQuad,
        margin: CGFloat,
        imageSize: CGSize
    ) -> CardQuad? {
        guard imageSize.width > 0, imageSize.height > 0 else { return nil }
        let expandedPortrait = self.rotatedToPortrait(
            self.expanded(rawQuad, by: margin),
            imageW: imageSize.width,
            imageH: imageSize.height
        )
        let physicalPortrait = self.rotatedToPortrait(
            rawQuad,
            imageW: imageSize.width,
            imageH: imageSize.height
        )
        let source = [
            expandedPortrait.topLeft,
            expandedPortrait.topRight,
            expandedPortrait.bottomRight,
            expandedPortrait.bottomLeft
        ]
        let destination = [
            CGPoint(x: 0, y: 0),
            CGPoint(x: 1, y: 0),
            CGPoint(x: 1, y: 1),
            CGPoint(x: 0, y: 1)
        ]
        guard let homography = self.homography(from: source, to: destination),
              let tl = self.apply(homography, to: physicalPortrait.topLeft),
              let tr = self.apply(homography, to: physicalPortrait.topRight),
              let br = self.apply(homography, to: physicalPortrait.bottomRight),
              let bl = self.apply(homography, to: physicalPortrait.bottomLeft)
        else { return nil }

        func clamp(_ point: CGPoint) -> CGPoint {
            CGPoint(x: min(1, max(0, point.x)), y: min(1, max(0, point.y)))
        }
        return CardQuad(
            topLeft: clamp(tl),
            topRight: clamp(tr),
            bottomRight: clamp(br),
            bottomLeft: clamp(bl)
        )
    }

    private static func isPlausibleRectifiedAlphaPolygon(_ polygon: [CGPoint], reference: CardQuad?) -> Bool {
        guard polygon.count >= 8 else { return false }
        let box = self.boundingBox(of: polygon)
        guard box.width > 0, box.height > 0 else { return false }

        let referenceBox = reference?.boundingBox ?? self.destinationQuad(margin: self.segmentationGutterMargin).boundingBox
        guard referenceBox.width > 0, referenceBox.height > 0 else { return false }
        let widthRatio = box.width / referenceBox.width
        let heightRatio = box.height / referenceBox.height
        let area = self.polygonArea(polygon)
        let fill = area / max(1e-6, box.width * box.height)
        let minInset = min(box.minX, box.minY, 1 - box.maxX, 1 - box.maxY)

        return (0.82 ... 1.08).contains(widthRatio)
            && (0.82 ... 1.08).contains(heightRatio)
            && fill >= 0.55
            && minInset >= 0.004
    }

    private static func isPlausibleRectifiedSegmentation(
        _ segmentation: MLCardSegmenter.Segmentation,
        imageSize: CGSize
    ) -> Bool {
        guard imageSize.width > 0, imageSize.height > 0 else { return false }
        guard segmentation.polygon.count >= 8 else { return false }
        let box = segmentation.boundary.boundingBox
        guard box.width > 0, box.height > 0 else { return false }

        let pixelAspect = (box.width * imageSize.width) / max(1, box.height * imageSize.height)
        let fill = box.width * box.height
        let inset = min(box.minX, box.minY, 1 - box.maxX, 1 - box.maxY)
        let imageAspect = imageSize.width / imageSize.height
        let angle = segmentation.boundary.maxCornerAngleDeviation(aspect: imageAspect)

        return (0.670 ... 0.770).contains(pixelAspect)
            && (0.58 ... 0.96).contains(fill)
            && inset >= 0.004
            && angle <= 24
    }

    private static func boundingBox(of points: [CGPoint]) -> CGRect {
        guard let minX = points.map(\.x).min(),
              let maxX = points.map(\.x).max(),
              let minY = points.map(\.y).min(),
              let maxY = points.map(\.y).max()
        else { return .zero }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    private static func polygonArea(_ points: [CGPoint]) -> CGFloat {
        guard points.count >= 3 else { return 0 }
        var area: CGFloat = 0
        for index in points.indices {
            let a = points[index]
            let b = points[(index + 1) % points.count]
            area += a.x * b.y - b.x * a.y
        }
        return abs(area) * 0.5
    }

    private static func homography(from source: [CGPoint], to destination: [CGPoint]) -> [CGFloat]? {
        guard source.count == 4, destination.count == 4 else { return nil }
        var matrix = [[CGFloat]]()
        var rhs = [CGFloat]()
        matrix.reserveCapacity(8)
        rhs.reserveCapacity(8)

        for index in 0 ..< 4 {
            let x = source[index].x
            let y = source[index].y
            let u = destination[index].x
            let v = destination[index].y
            matrix.append([x, y, 1, 0, 0, 0, -u * x, -u * y])
            rhs.append(u)
            matrix.append([0, 0, 0, x, y, 1, -v * x, -v * y])
            rhs.append(v)
        }

        return self.solveLinearSystem(matrix, rhs: rhs).map { values in
            values + [1]
        }
    }

    private static func apply(_ h: [CGFloat], to point: CGPoint) -> CGPoint? {
        guard h.count == 9 else { return nil }
        let x = point.x
        let y = point.y
        let denominator = h[6] * x + h[7] * y + h[8]
        guard abs(denominator) > 1e-9 else { return nil }
        let u = (h[0] * x + h[1] * y + h[2]) / denominator
        let v = (h[3] * x + h[4] * y + h[5]) / denominator
        guard u.isFinite, v.isFinite else { return nil }
        return CGPoint(x: u, y: v)
    }

    private static func solveLinearSystem(_ matrix: [[CGFloat]], rhs: [CGFloat]) -> [CGFloat]? {
        let n = rhs.count
        guard matrix.count == n, matrix.allSatisfy({ $0.count == n }) else { return nil }
        var a = matrix
        var b = rhs

        for column in 0 ..< n {
            var pivot = column
            var pivotValue = abs(a[column][column])
            for row in (column + 1) ..< n {
                let value = abs(a[row][column])
                if value > pivotValue {
                    pivot = row
                    pivotValue = value
                }
            }
            guard pivotValue > 1e-10 else { return nil }
            if pivot != column {
                a.swapAt(pivot, column)
                b.swapAt(pivot, column)
            }

            let scale = a[column][column]
            for col in column ..< n {
                a[column][col] /= scale
            }
            b[column] /= scale

            for row in 0 ..< n where row != column {
                let factor = a[row][column]
                guard abs(factor) > 1e-12 else { continue }
                for col in column ..< n {
                    a[row][col] -= factor * a[column][col]
                }
                b[row] -= factor * b[column]
            }
        }

        return b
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
        cgImage: CGImage, quad rawQuad: CardQuad, margin: CGFloat = captureMargin,
        intrinsics: CameraIntrinsics? = nil, forceTargetAspect: CGFloat? = nil
    ) -> UIImage? {
        self.applyCorrectionDetailed(
            cgImage: cgImage, quad: rawQuad, margin: margin,
            intrinsics: intrinsics, forceTargetAspect: forceTargetAspect
        )?.image
    }

    /// As `applyCorrection`, but also returns the aspect it warped to, so a
    /// two-pass flow can propagate a metric-preserved (non-canonical) aspect from
    /// pass 1 into pass 2 instead of letting pass 2 re-snap it to canonical.
    private static func applyCorrectionDetailed(
        cgImage: CGImage, quad rawQuad: CardQuad, margin: CGFloat = captureMargin,
        intrinsics: CameraIntrinsics? = nil, forceTargetAspect: CGFloat? = nil
    ) -> (image: UIImage, targetAspect: CGFloat)? {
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

        let naturalAspect = output.extent.width / output.extent.height
        let targetAspect: CGFloat
        if let forced = forceTargetAspect {
            // The caller already decided the true aspect (pass-1 metric result);
            // honor it verbatim so a non-standard card isn't re-snapped.
            targetAspect = forced
        } else {
            // Recover the card's TRUE aspect from the perspective geometry of the
            // (portrait-oriented) detected quad, so an angled capture of a
            // non-standard cut isn't force-stretched onto the canonical ratio.
            let imageSizePx = CGSize(width: width, height: height)
            let intr = intrinsics ?? .centered(imageSize: imageSizePx)
            // FOCAL-ROBUST: only trust the override on a well-conditioned pose
            // (perspective on BOTH axes), where the recovered aspect is stable
            // under focal-length error. Single-axis tilt + an uncalibrated
            // FOV-derived f could otherwise STRETCH a standard card on device.
            let metricAspect = AspectRecovery.recoverFocalRobust(
                cornersPx: quad.scaled(to: imageSizePx), intrinsics: intr
            ).map { CGFloat($0) }

            // Snap a card-like result to the canonical aspect (un-distort); keep
            // the detected aspect when plausible but non-card; reject otherwise.
            if self.snapAspectRange.contains(naturalAspect) {
                // Default: snap to the canonical card ratio (calibrated on the
                // golden set). Override only when the focal-robust metric recovery
                // is confident the card is a genuinely non-standard shape —
                // preserving its true proportions rather than deforming. (Returns
                // nil without measured intrinsics or on an ill-conditioned pose.)
                if let m = metricAspect, self.aspectRange.contains(m),
                   abs(m - self.canonicalCardAspect) > self.aspectSnapToleranceMeasured
                {
                    targetAspect = m
                } else {
                    targetAspect = self.canonicalCardAspect
                }
            } else if self.aspectRange.contains(naturalAspect) {
                targetAspect = naturalAspect
            } else {
                return nil
            }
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
        return (UIImage(cgImage: rendered, scale: 1, orientation: .up), targetAspect)
    }

    /// Builds pixel-space camera intrinsics from the capture's horizontal field
    /// of view (`AVCaptureDevice.activeFormat.videoFieldOfView`, degrees) for the
    /// given image size. Focal length need not be exact — a card's recovered
    /// aspect is robust to a sizeable `f` error (a standard card still snaps to
    /// canonical), but a real `f` is enough to recover a genuinely non-standard
    /// card's shape. Returns a centered/unknown-`f` value when no FOV is given.
    static func intrinsics(videoFieldOfView fov: Float?, imageSize: CGSize) -> CameraIntrinsics {
        guard let fov, fov > 1, fov < 179, imageSize.width > 0, imageSize.height > 0 else {
            return .centered(imageSize: imageSize)
        }
        // videoFieldOfView is the horizontal (long-axis) FOV; focal length in
        // pixels is axis-independent for square pixels, so derive it from the
        // longer image dimension. (Robust even if this guesses the wrong axis.)
        let longer = max(imageSize.width, imageSize.height)
        let f = (longer / 2) / CGFloat(tan(Double(fov) * .pi / 180 / 2))
        return CameraIntrinsics(fx: f, fy: f, cx: imageSize.width / 2, cy: imageSize.height / 2, hasValue: true)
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
