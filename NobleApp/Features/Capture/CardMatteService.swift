import CoreGraphics
import UIKit

/// Turns a rectified (fronto-parallel) card image into a clean, background
/// free RGBA cutout.
///
/// A trading card is a rounded rectangle, and the rectifier already delivers
/// it axis-aligned and filling the frame (with a small `captureMargin`
/// border). So the silhouette is a CLEAN synthetic rounded rectangle sized to
/// the card — NOT a traced ML foreground matte. The earlier matte approach
/// came out ragged/holed (the white card border vs. a light table is low
/// contrast), and `min(matte, rect)` preserved those holes → "missing
/// pieces". The geometric rounded rect has no holes, is deterministic, and —
/// crucially — works in the Simulator (no Neural Engine), so the 3D path is
/// finally testable without a device.
///
/// Returns `nil` only when the input can't be decoded; the caller then keeps
/// the opaque rectified image (never worse than before).
enum CardMatteService {
    private typealias ColorSample = (r: Double, g: Double, b: Double, meanDistance: Double, count: Int)

    enum CutoutBoundaryRefinement {
        /// Exhaustive recovery path used by tests/calibration when runtime is less important.
        case full
        /// Single-pass, device-friendly path used during the capture flow. If it is not good
        /// enough, quality gates move the scan to review instead of spending minutes refining.
        case interactive
    }

    private enum CutoutMetricsMode {
        case full
        case authoritativePolygon
    }

    struct CutoutMetrics {
        let alphaBounds: CGRect
        let alphaBBoxAspect: CGFloat
        let opaqueBackgroundPixelCount: Int
        let backgroundSliverScore: Double
        let rgbContaminationScore: Double
        let edgeCompletenessScore: Double
        let transparentBorderErrorPx: CGFloat
        let alphaFillRatio: Double

        init(
            alphaBounds: CGRect,
            alphaBBoxAspect: CGFloat,
            opaqueBackgroundPixelCount: Int,
            backgroundSliverScore: Double,
            rgbContaminationScore: Double,
            edgeCompletenessScore: Double,
            transparentBorderErrorPx: CGFloat,
            alphaFillRatio: Double = 1
        ) {
            self.alphaBounds = alphaBounds
            self.alphaBBoxAspect = alphaBBoxAspect
            self.opaqueBackgroundPixelCount = opaqueBackgroundPixelCount
            self.backgroundSliverScore = backgroundSliverScore
            self.rgbContaminationScore = rgbContaminationScore
            self.edgeCompletenessScore = edgeCompletenessScore
            self.transparentBorderErrorPx = transparentBorderErrorPx
            self.alphaFillRatio = alphaFillRatio
        }

        static let empty = CutoutMetrics(
            alphaBounds: .zero,
            alphaBBoxAspect: 0,
            opaqueBackgroundPixelCount: 0,
            backgroundSliverScore: 0,
            rgbContaminationScore: 0,
            edgeCompletenessScore: 0,
            transparentBorderErrorPx: 0,
            alphaFillRatio: 0
        )
    }

    struct Cutout {
        /// RGBA image cropped to the card bounds (straight alpha).
        let image: UIImage
        /// Corner radius as a fraction of the card's short side.
        let cornerRadiusFraction: CGFloat
        let metrics: CutoutMetrics
    }

    /// Card corner radius as a fraction of the short side. A modern card's
    /// ~1/8" radius on a 2.5" width ≈ 0.05. Tunable; detecting a vintage
    /// sharp cut is a future refinement.
    static let cornerRadiusFraction: CGFloat = 0.04
    /// Inset (per side) used for the frame-inset path (raw cards), to land on
    /// the card edge just inside the rectifier's outward margin so no thin
    /// background sliver survives. Tunable — calibrate on device.
    static let frameInsetFraction: CGFloat = 0.002
    /// Adaptive inset candidates for the OpenCV-from-original rescue path. The
    /// detector can return a quad just outside the physical rounded card when a
    /// clean back face is photographed on a dark table; try the smallest clean
    /// inset first so good detections keep as much border as possible.
    private static let trustedRectifiedInsetFractions: [CGFloat] = [0.002, 0.006, 0.010, 0.014, 0.018, 0.024, 0.030]
    /// Inset when the boundary was refined (the card already fills the frame
    /// edge-to-edge via precise virtual corners, so only a sliver is trimmed).
    static let refinedInsetFraction: CGFloat = 0
    /// Transparent margin (fraction of the card bbox) kept around the rounded-
    /// quad cutout. Near-zero (just enough for anti-aliasing): a larger outward
    /// ring made the cutout PNG wider than the card, so the 3D plane sat outside
    /// the true silhouette and its side-rim read as a "white border".
    static let cutoutBboxMargin: CGFloat = 0.006
    static let cutoutPaddingPx: CGFloat = 2
    private static let visibleAlphaThreshold: UInt8 = 28
    private static let maxAutoBackgroundSliverScore: Double = 0.0025
    private static let enableOpaqueBackgroundColorTrim = true
    // The final matte must not grow outside the detected physical card. Any
    // outward safety margin here can become visible table pixels in the 3D
    // preview; border preservation belongs in boundary detection/refinement.
    static let quadSafetyOutsetFraction: CGFloat = 0
    /// The detector/refiner can still land a few pixels inside the physical
    /// card when the still is angled or slightly bowed. Add a tiny geometric
    /// buffer before color-connected background cleanup, so the next stage has
    /// real border pixels to preserve instead of receiving an already-amputated
    /// card.
    private static let boundaryPreservationOutsetFraction: CGFloat = 0.018
    /// Instance segmentation masks can be a few pixels conservative around a
    /// real card edge, especially on white/silver borders. Grow the polygon a
    /// hair before connected-background cleanup so "almost exact" masks do not
    /// become amputated cutouts.
    private static let polygonBoundaryPreservationOutsetFraction: CGFloat = 0.006
    /// Extra recovery attempts for cases where the detected quad is clean but
    /// subtly inside the visible physical edge. Each candidate still goes through
    /// connected-background cleanup and strict contamination gates before it can
    /// replace the baseline.
    private static let geometricBoundaryRecoveryOutsetFractions: [CGFloat] = [0.026, 0.060, 0.120, 0.240]
    private static let polygonBoundaryRecoveryOutsetFractions: [CGFloat] = [0.012, 0.020, 0.032]
    private static let canonicalAlphaAspectRange: ClosedRange<CGFloat> = 0.706 ... 0.726
    private static let expandedCanonicalAlphaAspectRange: ClosedRange<CGFloat> = 0.700 ... 0.732
    private static let maxAspectExpansionFraction: CGFloat = 0.14
    private static let minimumOuterRecoveryExpansionFraction: CGFloat = 0.004

    static func makeCutout(
        from rectified: UIImage,
        holderType _: HolderType = .toploader,
        cornerRadiusFraction detectedRadius: CGFloat = 0,
        preciseCorners: CardQuad? = nil,
        segmentationPolygon: [CGPoint]? = nil,
        boundaryRefinement: CutoutBoundaryRefinement = .full
    ) -> Cutout? {
        guard let normalized = rectified.normalizedUp(), let cg = normalized.cgImage else { return nil }
        let width = cg.width
        let height = cg.height
        guard width > 16, height > 16 else { return nil }

        if let segmentationPolygon,
           let polygonCutout = makePolygonCutout(
               cg: cg,
               width: width,
               height: height,
               polygon: segmentationPolygon,
               detectedRadius: detectedRadius,
               boundaryRefinement: boundaryRefinement
           )
        {
            if let preciseCorners {
                let radiusFraction = detectedRadius > 0 ? detectedRadius : self.cornerRadiusFraction
                let physicalPoints = preciseCorners.scaled(to: CGSize(width: width, height: height))
                let physicalBox = self.boundingRect(points: physicalPoints)
                if let clamped = self.compositeRoundedQuadCandidate(
                    cg: cg,
                    width: width,
                    height: height,
                    points: physicalPoints,
                    radiusFraction: radiusFraction,
                    padding: self.cutoutPaddingPx
                ),
                    self.shouldPreferPhysicalQuadClamp(
                        clamped.metrics,
                        over: polygonCutout.metrics,
                        physicalBox: physicalBox
                    )
                {
                    return Cutout(
                        image: UIImage(cgImage: clamped.image, scale: 1, orientation: .up),
                        cornerRadiusFraction: radiusFraction,
                        metrics: clamped.metrics
                    )
                }
            }
            return polygonCutout
        }

        // Precise path: the rectifier detected the card's actual corners in this
        // image. Cut a rounded QUAD that follows them exactly — immune to the
        // residual skew that made the axis-aligned rounded-rect clip the border.
        if let corners = preciseCorners,
           let quadCutout = makeQuadCutout(
               cg: cg,
               width: width,
               height: height,
               corners: corners,
               detectedRadius: detectedRadius,
               boundaryRefinement: boundaryRefinement
           )
        {
            return quadCutout
        }

        // When the rectifier refined the boundary (virtual corners), the card
        // fills the frame precisely → minimal inset + the DETECTED radius. Else
        // undo the coarse capture margin and use the default radius.
        let refined = detectedRadius > 0
        let gutterInset = PerspectiveRectifier.gutterMargin / (1 + 2 * PerspectiveRectifier.gutterMargin)
        let inset = refined ? max(self.refinedInsetFraction, gutterInset) : self.frameInsetFraction
        let radiusFraction = refined ? detectedRadius : self.cornerRadiusFraction

        let rect = self.cardRect(width: width, height: height, insetFraction: inset)
        guard rect.width >= 16, rect.height >= 16 else { return nil }

        let radiusPx = radiusFraction * min(rect.width, rect.height)
        var alpha = self.roundedRectAlpha(width: width, height: height, rect: rect, radiusPx: radiusPx)
        alpha = self.trimConnectedBackgroundFringe(cg: cg, alpha: alpha, width: width, height: height)
        let crop = self.cropRect(forAlpha: alpha, width: width, height: height, padding: self.cutoutPaddingPx) ?? rect
        guard let result = self.composite(
            rgb: cg, alpha: alpha, width: width, height: height, crop: crop
        ) else { return nil }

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
            if let insetResult = self.composite(
                rgb: cg,
                alpha: insetAlpha,
                width: width,
                height: height,
                crop: insetCrop
            ), self.shouldPreferCleanerBackgroundCandidate(
                insetResult.metrics,
                over: result.metrics,
                baselinePenalty: resultPenalty
            ) {
                return Cutout(
                    image: UIImage(cgImage: insetResult.image, scale: 1, orientation: .up),
                    cornerRadiusFraction: radiusFraction,
                    metrics: insetResult.metrics
                )
            }
        }

        return Cutout(
            image: UIImage(cgImage: result.image, scale: 1, orientation: .up),
            cornerRadiusFraction: radiusFraction,
            metrics: result.metrics
        )
    }

    static func makeTrustedRectifiedCutout(
        from rectified: UIImage,
        cornerRadiusFraction detectedRadius: CGFloat = 0,
        insetFraction: CGFloat? = nil
    ) -> Cutout? {
        guard let normalized = rectified.normalizedUp(), let cg = normalized.cgImage else { return nil }
        let width = cg.width
        let height = cg.height
        guard width > 16, height > 16 else { return nil }

        let radiusFraction = detectedRadius > 0 ? detectedRadius : self.cornerRadiusFraction
        let gutterInset = PerspectiveRectifier.gutterMargin / (1 + 2 * PerspectiveRectifier.gutterMargin)
        let rect = self.cardRect(width: width, height: height, insetFraction: insetFraction ?? gutterInset)
        guard rect.width >= 16, rect.height >= 16 else { return nil }

        let alpha = self.roundedRectAlpha(
            width: width,
            height: height,
            rect: rect,
            radiusPx: radiusFraction * min(rect.width, rect.height)
        )
        let crop = self.cropRect(forAlpha: alpha, width: width, height: height, padding: self.cutoutPaddingPx)
            ?? rect.insetBy(dx: -self.cutoutPaddingPx, dy: -self.cutoutPaddingPx)
        guard let result = self.composite(
            rgb: cg,
            alpha: alpha,
            width: width,
            height: height,
            crop: crop
        ) else { return nil }

        return Cutout(
            image: UIImage(cgImage: result.image, scale: 1, orientation: .up),
            cornerRadiusFraction: radiusFraction,
            metrics: result.metrics
        )
    }

    static func makeAdaptiveTrustedRectifiedCutout(
        from rectified: UIImage,
        cornerRadiusFraction detectedRadius: CGFloat = 0
    ) -> Cutout? {
        var best: Cutout?
        var bestPenalty = Double.greatestFiniteMagnitude

        for inset in self.trustedRectifiedInsetFractions {
            guard let candidate = self.makeTrustedRectifiedCutout(
                from: rectified,
                cornerRadiusFraction: detectedRadius,
                insetFraction: inset
            ) else { continue }

            let penalty = self.cutoutBackgroundPenalty(candidate.metrics)
            if penalty < bestPenalty {
                best = candidate
                bestPenalty = penalty
            }
            if self.isTrustedRectifiedCutoutClean(candidate.metrics) {
                return candidate
            }
        }

        return best
    }

    private static func makePolygonCutout(
        cg: CGImage,
        width: Int,
        height: Int,
        polygon: [CGPoint],
        detectedRadius: CGFloat,
        boundaryRefinement: CutoutBoundaryRefinement
    ) -> Cutout? {
        let points = polygon.map {
            CGPoint(
                x: min(CGFloat(width - 1), max(0, $0.x * CGFloat(width))),
                y: min(CGFloat(height - 1), max(0, $0.y * CGFloat(height)))
            )
        }
        guard self.isPlausibleSegmentationPolygon(points, width: width, height: height) else { return nil }

        guard var result = self.compositePolygonCandidate(
            cg: cg,
            width: width,
            height: height,
            points: points,
            padding: self.cutoutPaddingPx,
            trimExteriorBackground: boundaryRefinement == .full,
            metricsMode: boundaryRefinement == .interactive ? .authoritativePolygon : .full
        ) else { return nil }

        if boundaryRefinement == .interactive {
            guard self.isUsableSegmentationPolygonCutout(result.metrics) else { return nil }
            return Cutout(
                image: UIImage(cgImage: result.image, scale: 1, orientation: .up),
                cornerRadiusFraction: detectedRadius > 0 ? detectedRadius : self.cornerRadiusFraction,
                metrics: result.metrics
            )
        }

        var baselinePenalty = self.cutoutBackgroundPenalty(result.metrics)
        if let localRect = self.localOuterCardRectByEdgeScan(
            cg: cg,
            width: width,
            height: height,
            alphaBounds: result.metrics.alphaBounds
        ),
            let localResult = self.compositeRoundedRectCandidate(
                cg: cg,
                width: width,
                height: height,
                rect: localRect,
                radiusFraction: detectedRadius > 0 ? detectedRadius : self.cornerRadiusFraction,
                padding: self.cutoutPaddingPx
            ),
            self.shouldPreferDirectEdgeScanRecovery(localResult.metrics, over: result.metrics)
        {
            result = localResult
            baselinePenalty = self.cutoutBackgroundPenalty(result.metrics)
        } else {
            let preservationPoints = self.outsetPolygon(
                points,
                width: width,
                height: height,
                fraction: self.polygonBoundaryPreservationOutsetFraction
            )
            if self.pointsDiffer(preservationPoints, points),
               let preserved = self.compositePolygonCandidate(
                   cg: cg,
                   width: width,
                   height: height,
                   points: preservationPoints,
                   padding: self.cutoutPaddingPx
               ),
               self.shouldPreferOuterBoundaryRecovery(
                   preserved.metrics,
                   over: result.metrics,
                   baselinePenalty: baselinePenalty
               )
            {
                result = preserved
                baselinePenalty = self.cutoutBackgroundPenalty(result.metrics)
            }
        }

        if boundaryRefinement == .full {
            for recoveryFraction in self.polygonBoundaryRecoveryOutsetFractions {
                let recoveryPoints = self.outsetPolygon(
                    points,
                    width: width,
                    height: height,
                    fraction: recoveryFraction
                )
                guard self.pointsDiffer(recoveryPoints, points),
                      let recovery = self.compositePolygonCandidate(
                          cg: cg,
                          width: width,
                          height: height,
                          points: recoveryPoints,
                          padding: self.cutoutPaddingPx
                      ),
                      self.shouldPreferOuterBoundaryRecovery(
                          recovery.metrics,
                          over: result.metrics,
                          baselinePenalty: baselinePenalty
                      )
                else { continue }
                result = recovery
            }
        }

        guard self.isUsableSegmentationPolygonCutout(result.metrics) else { return nil }

        return Cutout(
            image: UIImage(cgImage: result.image, scale: 1, orientation: .up),
            cornerRadiusFraction: detectedRadius > 0 ? detectedRadius : self.cornerRadiusFraction,
            metrics: result.metrics
        )
    }

    // MARK: — Rounded-quad cutout (follows the detected card corners)

    /// Builds the cutout from the card's 4 precise corners (rounded-quad alpha).
    /// The PNG is cropped after final alpha cleanup, so viewer geometry follows
    /// the physical card instead of any transparent gutter that existed before
    /// background-fringe trimming.
    private static func makeQuadCutout(
        cg: CGImage,
        width: Int,
        height: Int,
        corners: CardQuad,
        detectedRadius: CGFloat,
        boundaryRefinement: CutoutBoundaryRefinement
    ) -> Cutout? {
        let pts = corners.scaled(to: CGSize(width: width, height: height)) // [TL, TR, BR, BL]
        guard pts.count == 4 else { return nil }
        let safePts = self.aspectProtected(
            pts,
            width: width,
            height: height,
            targetAspect: PerspectiveRectifier.canonicalCardAspect
        )
        let protectedPts = self.outset(
            safePts,
            width: width,
            height: height,
            fraction: self.boundaryPreservationOutsetFraction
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
        let usedSafetyOutset = self.pointsDiffer(protectedPts, pts)

        let protectedBox = self.boundingRect(points: protectedPts)
        let nearlyFullCanvas = protectedBox.width >= CGFloat(width) * 0.90
            && protectedBox.height >= CGFloat(height) * 0.90
        if width * height > 2_000_000,
           nearlyFullCanvas,
           let fastRect = self.outerCardRectByEdgeScan(cg: cg, width: width, height: height),
           self.expandedCanonicalAlphaAspectRange.contains(fastRect.width / max(1, fastRect.height)),
           fastRect.width <= CGFloat(width) * 0.96,
           fastRect.height <= CGFloat(height) * 0.96
        {
            alpha = self.roundedRectAlpha(
                width: width,
                height: height,
                rect: fastRect,
                radiusPx: radiusFraction * min(fastRect.width, fastRect.height)
            )
            alpha = self.trimConnectedBackgroundFringe(cg: cg, alpha: alpha, width: width, height: height)
        } else {
            alpha = self.trimConnectedBackgroundFringe(cg: cg, alpha: alpha, width: width, height: height)
        }
        let crop = self.cropRect(forAlpha: alpha, width: width, height: height, padding: self.cutoutPaddingPx)
            ?? self.boundingRect(points: protectedPts).insetBy(dx: -self.cutoutPaddingPx, dy: -self.cutoutPaddingPx)
        guard var result = self.composite(
            rgb: cg, alpha: alpha, width: width, height: height, crop: crop
        ) else { return nil }

        let physicalBox = self.boundingRect(points: safePts)
        var usedPhysicalQuadClamp = false
        if usedSafetyOutset,
           let clamped = self.compositeRoundedQuadCandidate(
               cg: cg,
               width: width,
               height: height,
               points: safePts,
               radiusFraction: radiusFraction,
               padding: self.cutoutPaddingPx,
               preserveInteriorFill: true
           ),
           self.shouldPreferPhysicalQuadClamp(
               clamped.metrics,
               over: result.metrics,
               physicalBox: physicalBox
           )
        {
            result = clamped
            usedPhysicalQuadClamp = true
        }

        let cleanButPossiblyInward = !usedPhysicalQuadClamp
            && self.boundaryRecoveryBackgroundPenalty(result.metrics) <= self.maxAutoBackgroundSliverScore
        if cleanButPossiblyInward,
            let localRect = self.localOuterCardRectByEdgeScan(
            cg: cg,
            width: width,
            height: height,
            alphaBounds: result.metrics.alphaBounds
        ),
            let localResult = self.compositeRoundedRectCandidate(
                cg: cg,
                width: width,
                height: height,
                rect: localRect,
                radiusFraction: radiusFraction,
                padding: self.cutoutPaddingPx
            ),
            self.shouldPreferDirectEdgeScanRecovery(localResult.metrics, over: result.metrics)
        {
            result = localResult
        }

        let resultPenalty = self.cutoutBackgroundPenalty(result.metrics)
        if boundaryRefinement == .interactive {
            if resultPenalty > self.maxAutoBackgroundSliverScore,
               let insetRect = self.localInsetCardRectByForegroundScan(
                   cg: cg,
                   width: width,
                   height: height,
                   alpha: alpha,
                   alphaBounds: result.metrics.alphaBounds
               ),
               let insetResult = self.compositeRoundedRectCandidate(
                   cg: cg,
                   width: width,
                   height: height,
                   rect: insetRect,
                   radiusFraction: radiusFraction,
                   padding: self.cutoutPaddingPx
               ),
               self.shouldPreferCleanerBackgroundCandidate(
                   insetResult.metrics,
                   over: result.metrics,
                   baselinePenalty: resultPenalty
               )
            {
                return Cutout(
                    image: UIImage(cgImage: insetResult.image, scale: 1, orientation: .up),
                    cornerRadiusFraction: radiusFraction,
                    metrics: insetResult.metrics
                )
            }

            if resultPenalty > self.maxAutoBackgroundSliverScore {
                if let scannedQuad = self.outerCardQuadByEdgeScan(cg: cg, width: width, height: height) {
                    let scannedShortSide = self.shortSide(points: scannedQuad)
                    if scannedShortSide >= 16,
                       let scannedResult = self.compositeRoundedQuadCandidate(
                           cg: cg,
                           width: width,
                           height: height,
                           points: scannedQuad,
                           radiusFraction: radiusFraction,
                           padding: self.cutoutPaddingPx
                       ),
                       self.shouldPreferCleanerBackgroundCandidate(
                           scannedResult.metrics,
                           over: result.metrics,
                           baselinePenalty: resultPenalty
                       )
                    {
                        return Cutout(
                            image: UIImage(cgImage: scannedResult.image, scale: 1, orientation: .up),
                            cornerRadiusFraction: radiusFraction,
                            metrics: scannedResult.metrics
                        )
                    }
                }

                if let scannedRect = self.outerCardRectByEdgeScan(cg: cg, width: width, height: height),
                   let scannedResult = self.compositeRoundedRectCandidate(
                       cg: cg,
                       width: width,
                       height: height,
                       rect: scannedRect,
                       radiusFraction: radiusFraction,
                       padding: self.cutoutPaddingPx
                   ),
                   self.shouldPreferCleanerBackgroundCandidate(
                       scannedResult.metrics,
                       over: result.metrics,
                       baselinePenalty: resultPenalty
                   )
                {
                    return Cutout(
                        image: UIImage(cgImage: scannedResult.image, scale: 1, orientation: .up),
                        cornerRadiusFraction: radiusFraction,
                        metrics: scannedResult.metrics
                    )
                }
            }

            if !usedPhysicalQuadClamp {
                for recoveryFraction in self.geometricBoundaryRecoveryOutsetFractions {
                    let recoveryPts = self.outset(
                        safePts,
                        width: width,
                        height: height,
                        fraction: recoveryFraction
                    )
                    guard self.pointsDiffer(recoveryPts, protectedPts),
                          let recoveryResult = self.compositeRoundedQuadCandidate(
                              cg: cg,
                              width: width,
                              height: height,
                              points: recoveryPts,
                              radiusFraction: radiusFraction,
                              padding: self.cutoutPaddingPx
                          )
                    else { continue }
                    let shouldRecover = self.shouldPreferOuterBoundaryRecovery(
                        recoveryResult.metrics,
                        over: result.metrics,
                        baselinePenalty: resultPenalty
                    )
                    guard shouldRecover else { continue }

                    return Cutout(
                        image: UIImage(cgImage: recoveryResult.image, scale: 1, orientation: .up),
                        cornerRadiusFraction: radiusFraction,
                        metrics: recoveryResult.metrics
                    )
                }
            }

            return Cutout(
                image: UIImage(cgImage: result.image, scale: 1, orientation: .up),
                cornerRadiusFraction: radiusFraction,
                metrics: result.metrics
            )
        }

        for recoveryFraction in self.geometricBoundaryRecoveryOutsetFractions {
            let recoveryPts = self.outset(
                safePts,
                width: width,
                height: height,
                fraction: recoveryFraction
            )
            guard self.pointsDiffer(recoveryPts, protectedPts),
                  let recoveryResult = self.compositeRoundedQuadCandidate(
                      cg: cg,
                      width: width,
                      height: height,
                      points: recoveryPts,
                      radiusFraction: radiusFraction,
                      padding: self.cutoutPaddingPx
                  ),
                  self.shouldPreferOuterBoundaryRecovery(
                      recoveryResult.metrics,
                      over: result.metrics,
                      baselinePenalty: resultPenalty
                  )
            else { continue }

            return Cutout(
                image: UIImage(cgImage: recoveryResult.image, scale: 1, orientation: .up),
                cornerRadiusFraction: radiusFraction,
                metrics: recoveryResult.metrics
            )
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
                scannedAlpha = self.trimConnectedBackgroundFringe(
                    cg: cg,
                    alpha: scannedAlpha,
                    width: width,
                    height: height
                )
                let scannedCrop = self.cropRect(
                    forAlpha: scannedAlpha,
                    width: width,
                    height: height,
                    padding: self.cutoutPaddingPx
                ) ?? self.boundingRect(points: scannedQuad).insetBy(dx: -self.cutoutPaddingPx, dy: -self.cutoutPaddingPx)
                if let scannedResult = self.composite(
                    rgb: cg,
                    alpha: scannedAlpha,
                    width: width,
                    height: height,
                    crop: scannedCrop
                ), self.shouldPreferOuterBoundaryRecovery(
                    scannedResult.metrics,
                    over: result.metrics,
                    baselinePenalty: resultPenalty
                ) {
                    return Cutout(
                        image: UIImage(cgImage: scannedResult.image, scale: 1, orientation: .up),
                        cornerRadiusFraction: radiusFraction,
                        metrics: scannedResult.metrics
                    )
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
            scannedAlpha = self.trimConnectedBackgroundFringe(
                cg: cg,
                alpha: scannedAlpha,
                width: width,
                height: height
            )
            let scannedCrop = self.cropRect(
                forAlpha: scannedAlpha,
                width: width,
                height: height,
                padding: self.cutoutPaddingPx
            ) ?? scannedRect.insetBy(dx: -self.cutoutPaddingPx, dy: -self.cutoutPaddingPx)
            if let scannedResult = self.composite(
                rgb: cg,
                alpha: scannedAlpha,
                width: width,
                height: height,
                crop: scannedCrop
            ) {
                if self.shouldPreferOuterBoundaryRecovery(
                    scannedResult.metrics,
                    over: result.metrics,
                    baselinePenalty: resultPenalty
                ) || self.shouldPreferDirectEdgeScanRecovery(
                    scannedResult.metrics,
                    over: result.metrics
                ) {
                    return Cutout(
                        image: UIImage(cgImage: scannedResult.image, scale: 1, orientation: .up),
                        cornerRadiusFraction: radiusFraction,
                        metrics: scannedResult.metrics
                    )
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
                insetAlpha = self.trimConnectedBackgroundFringe(
                    cg: cg,
                    alpha: insetAlpha,
                    width: width,
                    height: height
                )
                let insetCrop = self.cropRect(
                    forAlpha: insetAlpha,
                    width: width,
                    height: height,
                    padding: self.cutoutPaddingPx
                ) ?? insetRect.insetBy(dx: -self.cutoutPaddingPx, dy: -self.cutoutPaddingPx)
                if let insetResult = self.composite(
                    rgb: cg,
                    alpha: insetAlpha,
                    width: width,
                    height: height,
                    crop: insetCrop
                ), self.shouldPreferCleanerBackgroundCandidate(
                    insetResult.metrics,
                    over: result.metrics,
                    baselinePenalty: resultPenalty
                ) {
                    return Cutout(
                        image: UIImage(cgImage: insetResult.image, scale: 1, orientation: .up),
                        cornerRadiusFraction: radiusFraction,
                        metrics: insetResult.metrics
                    )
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
                    scannedAlpha = self.trimConnectedBackgroundFringe(
                        cg: cg,
                        alpha: scannedAlpha,
                        width: width,
                        height: height
                    )
                    let scannedCrop = self.cropRect(
                        forAlpha: scannedAlpha,
                        width: width,
                        height: height,
                        padding: self.cutoutPaddingPx
                    ) ?? self.boundingRect(points: scannedQuad).insetBy(dx: -self.cutoutPaddingPx, dy: -self.cutoutPaddingPx)
                    if let scannedResult = self.composite(
                        rgb: cg,
                        alpha: scannedAlpha,
                        width: width,
                        height: height,
                        crop: scannedCrop
                    ), self.shouldPreferCleanerBackgroundCandidate(
                        scannedResult.metrics,
                        over: result.metrics,
                        baselinePenalty: resultPenalty
                    ) {
                        return Cutout(
                            image: UIImage(cgImage: scannedResult.image, scale: 1, orientation: .up),
                            cornerRadiusFraction: radiusFraction,
                            metrics: scannedResult.metrics
                        )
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
                scannedAlpha = self.trimConnectedBackgroundFringe(
                    cg: cg,
                    alpha: scannedAlpha,
                    width: width,
                    height: height
                )
                let scannedCrop = self.cropRect(
                    forAlpha: scannedAlpha,
                    width: width,
                    height: height,
                    padding: self.cutoutPaddingPx
                ) ?? scannedRect.insetBy(dx: -self.cutoutPaddingPx, dy: -self.cutoutPaddingPx)
                if let scannedResult = self.composite(
                    rgb: cg,
                    alpha: scannedAlpha,
                    width: width,
                    height: height,
                    crop: scannedCrop
                ), self.shouldPreferCleanerBackgroundCandidate(
                    scannedResult.metrics,
                    over: result.metrics,
                    baselinePenalty: resultPenalty
                ) {
                    return Cutout(
                        image: UIImage(cgImage: scannedResult.image, scale: 1, orientation: .up),
                        cornerRadiusFraction: radiusFraction,
                        metrics: scannedResult.metrics
                    )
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
                radiusAlpha = self.trimConnectedBackgroundFringe(
                    cg: cg,
                    alpha: radiusAlpha,
                    width: width,
                    height: height
                )
                let radiusCrop = self.cropRect(
                    forAlpha: radiusAlpha,
                    width: width,
                    height: height,
                    padding: self.cutoutPaddingPx
                ) ?? self.boundingRect(points: protectedPts).insetBy(dx: -self.cutoutPaddingPx, dy: -self.cutoutPaddingPx)
                if let radiusResult = self.composite(
                    rgb: cg,
                    alpha: radiusAlpha,
                    width: width,
                    height: height,
                    crop: radiusCrop
                ), self.canonicalAlphaAspectRange.contains(radiusResult.metrics.alphaBBoxAspect),
                   radiusResult.metrics.edgeCompletenessScore >= 0.98,
                   self.cutoutBackgroundPenalty(radiusResult.metrics) + 0.002 < resultPenalty
                {
                    return Cutout(
                        image: UIImage(cgImage: radiusResult.image, scale: 1, orientation: .up),
                        cornerRadiusFraction: expandedRadiusFraction,
                        metrics: radiusResult.metrics
                    )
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
            let fallbackCrop = self.cropRect(
                forAlpha: fallbackAlpha,
                width: width,
                height: height,
                padding: self.cutoutPaddingPx
            ) ?? self.boundingRect(points: pts).insetBy(dx: -self.cutoutPaddingPx, dy: -self.cutoutPaddingPx)
            if let fallback = self.composite(
                rgb: cg,
                alpha: fallbackAlpha,
                width: width,
                height: height,
                crop: fallbackCrop
            ), self.canonicalAlphaAspectRange.contains(fallback.metrics.alphaBBoxAspect),
               fallback.metrics.alphaBounds.width >= result.metrics.alphaBounds.width * 0.965,
               fallback.metrics.alphaBounds.height >= result.metrics.alphaBounds.height * 0.965,
               self.cutoutBackgroundPenalty(fallback.metrics) <= max(
                   resultPenalty + 0.003,
                   self.maxAutoBackgroundSliverScore
               )
            {
                return Cutout(
                    image: UIImage(cgImage: fallback.image, scale: 1, orientation: .up),
                    cornerRadiusFraction: radiusFraction,
                    metrics: fallback.metrics
                )
            }
        }
        return Cutout(
            image: UIImage(cgImage: result.image, scale: 1, orientation: .up),
            cornerRadiusFraction: radiusFraction,
            metrics: result.metrics
        )
    }

    private static func compositeRoundedQuadCandidate(
        cg: CGImage,
        width: Int,
        height: Int,
        points: [CGPoint],
        radiusFraction: CGFloat,
        padding: CGFloat,
        trimExteriorBackground: Bool = true,
        preserveInteriorFill: Bool = false
    ) -> (image: CGImage, metrics: CutoutMetrics)? {
        let side = self.shortSide(points: points)
        guard side >= 16 else { return nil }
        var alpha = self.roundedQuadAlpha(
            width: width,
            height: height,
            corners: points,
            radiusPx: radiusFraction * side
        )
        let solidAlpha = alpha
        if trimExteriorBackground {
            alpha = self.trimConnectedBackgroundFringe(cg: cg, alpha: alpha, width: width, height: height)
        }
        if preserveInteriorFill {
            alpha = self.restoreInteriorAlphaGaps(
                original: solidAlpha,
                trimmed: alpha,
                width: width,
                height: height
            )
        }
        let crop = self.cropRect(forAlpha: alpha, width: width, height: height, padding: padding)
            ?? self.boundingRect(points: points).insetBy(dx: -padding, dy: -padding)
        return self.composite(rgb: cg, alpha: alpha, width: width, height: height, crop: crop)
    }

    private static func compositeRoundedRectCandidate(
        cg: CGImage,
        width: Int,
        height: Int,
        rect: CGRect,
        radiusFraction: CGFloat,
        padding: CGFloat
    ) -> (image: CGImage, metrics: CutoutMetrics)? {
        let clamped = rect.integral.intersection(CGRect(x: 0, y: 0, width: width, height: height))
        guard clamped.width >= 16, clamped.height >= 16 else { return nil }
        var alpha = self.roundedRectAlpha(
            width: width,
            height: height,
            rect: clamped,
            radiusPx: radiusFraction * min(clamped.width, clamped.height)
        )
        alpha = self.trimConnectedBackgroundFringe(cg: cg, alpha: alpha, width: width, height: height)
        let crop = self.cropRect(forAlpha: alpha, width: width, height: height, padding: padding)
            ?? clamped.insetBy(dx: -padding, dy: -padding)
        return self.composite(rgb: cg, alpha: alpha, width: width, height: height, crop: crop)
    }

    private static func compositePolygonCandidate(
        cg: CGImage,
        width: Int,
        height: Int,
        points: [CGPoint],
        padding: CGFloat,
        trimExteriorBackground: Bool = true,
        metricsMode: CutoutMetricsMode = .full
    ) -> (image: CGImage, metrics: CutoutMetrics)? {
        guard points.count >= 6 else { return nil }
        var alpha = self.polygonAlpha(width: width, height: height, points: points)
        if trimExteriorBackground {
            alpha = self.trimConnectedBackgroundFringe(cg: cg, alpha: alpha, width: width, height: height)
        }
        let crop = self.cropRect(forAlpha: alpha, width: width, height: height, padding: padding)
            ?? self.boundingRect(points: points).insetBy(dx: -padding, dy: -padding)
        return self.composite(rgb: cg, alpha: alpha, width: width, height: height, crop: crop, metricsMode: metricsMode)
    }

    private static func restoreInteriorAlphaGaps(
        original: [UInt8],
        trimmed: [UInt8],
        width: Int,
        height: Int
    ) -> [UInt8] {
        guard original.count == trimmed.count,
              let box = self.alphaBoundingBox(original, width: width, height: height, threshold: 8)
        else { return trimmed }

        let minX = max(0, Int(box.minX))
        let minY = max(0, Int(box.minY))
        let maxX = min(width - 1, Int(box.maxX) - 1)
        let maxY = min(height - 1, Int(box.maxY) - 1)
        guard minX <= maxX, minY <= maxY else { return trimmed }

        let shortSide = min(maxX - minX + 1, maxY - minY + 1)
        let edgeBand = max(28, min(96, Int((Double(shortSide) * 0.045).rounded())))
        var output = trimmed
        for y in minY ... maxY {
            let yEdge = min(y - minY, maxY - y)
            for x in minX ... maxX {
                let idx = y * width + x
                guard original[idx] > 8, output[idx] <= 8 else { continue }
                let xEdge = min(x - minX, maxX - x)
                guard min(xEdge, yEdge) > edgeBand else { continue }
                output[idx] = original[idx]
            }
        }
        return output
    }

    private static func cutoutBackgroundPenalty(_ metrics: CutoutMetrics) -> Double {
        max(
            metrics.backgroundSliverScore,
            metrics.rgbContaminationScore,
            Double(metrics.opaqueBackgroundPixelCount) / 1200.0
        )
    }

    private static func isTrustedRectifiedCutoutClean(_ metrics: CutoutMetrics) -> Bool {
        metrics.backgroundSliverScore <= self.maxAutoBackgroundSliverScore
            && metrics.rgbContaminationScore <= 0.016
            && metrics.opaqueBackgroundPixelCount <= 8
            && metrics.transparentBorderErrorPx <= 6
            && metrics.edgeCompletenessScore >= 0.97
    }

    private static func boundaryRecoveryBackgroundPenalty(_ metrics: CutoutMetrics) -> Double {
        // For "did we recover the missing physical edge?" decisions, opaque
        // alpha touching the crop border is not itself a table/sliver signal: a
        // correctly cropped card naturally has opaque pixels near the middle of
        // each edge. Use the actual background/RGB contamination metrics here.
        max(metrics.backgroundSliverScore, metrics.rgbContaminationScore)
    }

    private static func shouldPreferCleanerBackgroundCandidate(
        _ candidate: CutoutMetrics,
        over baseline: CutoutMetrics,
        baselinePenalty: Double
    ) -> Bool {
        let candidatePenalty = self.cutoutBackgroundPenalty(candidate)
        let candidateAspectError = abs(candidate.alphaBBoxAspect - PerspectiveRectifier.canonicalCardAspect)
        let baselineAspectError = abs(baseline.alphaBBoxAspect - PerspectiveRectifier.canonicalCardAspect)
        let requiredImprovement = baselinePenalty > 0.03 ? 0.003 : 0.0008
        let baselineHasOpaqueFringe = baseline.backgroundSliverScore > self.maxAutoBackgroundSliverScore
            || baseline.opaqueBackgroundPixelCount > 0
        let minPreservedExtent = baselineHasOpaqueFringe
            ? (baselinePenalty > 0.015 ? 0.86 : 0.94)
            : 0.985
        let preservesPhysicalSides = baselineHasOpaqueFringe
            || (
                candidate.alphaBounds.minX <= baseline.alphaBounds.minX + 4
                    && candidate.alphaBounds.minY <= baseline.alphaBounds.minY + 4
                    && candidate.alphaBounds.maxX >= baseline.alphaBounds.maxX - 4
                    && candidate.alphaBounds.maxY >= baseline.alphaBounds.maxY - 4
            )
        return self.canonicalAlphaAspectRange.contains(candidate.alphaBBoxAspect)
            && candidateAspectError <= max(0.006, baselineAspectError + 0.001)
            && candidate.edgeCompletenessScore >= 0.98
            && candidate.alphaBounds.width >= baseline.alphaBounds.width * minPreservedExtent
            && candidate.alphaBounds.height >= baseline.alphaBounds.height * minPreservedExtent
            && preservesPhysicalSides
            && candidatePenalty + requiredImprovement < baselinePenalty
    }

    /// A crop can be visually "clean" while still cutting off the real card edge.
    /// Prefer an outside-in edge scan when it expands/preserves the physical card
    /// area and remains as clean as the baseline; this fixes the angled-card case
    /// where the detected quad sits just inside the border, so no table pixels are
    /// present to trigger the old background-only recovery path.
    private static func shouldPreferOuterBoundaryRecovery(
        _ candidate: CutoutMetrics,
        over baseline: CutoutMetrics,
        baselinePenalty: Double
    ) -> Bool {
        _ = baselinePenalty
        let candidatePenalty = self.boundaryRecoveryBackgroundPenalty(candidate)
        let baselineBackgroundPenalty = self.boundaryRecoveryBackgroundPenalty(baseline)
        let candidateAspectError = abs(candidate.alphaBBoxAspect - PerspectiveRectifier.canonicalCardAspect)
        let baselineAspectError = abs(baseline.alphaBBoxAspect - PerspectiveRectifier.canonicalCardAspect)
        let minWidthRecovery = max(2, baseline.alphaBounds.width * self.minimumOuterRecoveryExpansionFraction)
        let minHeightRecovery = max(2, baseline.alphaBounds.height * self.minimumOuterRecoveryExpansionFraction)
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
        let cleanEnough = candidatePenalty <= max(self.maxAutoBackgroundSliverScore, baselineBackgroundPenalty + 0.0015)
            && candidate.rgbContaminationScore <= max(0.016, baseline.rgbContaminationScore + 0.003)

        return self.canonicalAlphaAspectRange.contains(candidate.alphaBBoxAspect)
            && candidateAspectError <= max(0.006, baselineAspectError + 0.001)
            && candidate.edgeCompletenessScore >= max(0.985, baseline.edgeCompletenessScore - 0.004)
            && preservesArea
            && boundedExpansion
            && cleanEnough
            && (expandsWidth || expandsHeight || recoversSpecificSide)
    }

    private static func shouldPreferDirectEdgeScanRecovery(
        _ candidate: CutoutMetrics,
        over baseline: CutoutMetrics
    ) -> Bool {
        let minWidthRecovery = max(2, baseline.alphaBounds.width * self.minimumOuterRecoveryExpansionFraction)
        let minHeightRecovery = max(2, baseline.alphaBounds.height * self.minimumOuterRecoveryExpansionFraction)
        let expands = candidate.alphaBounds.width >= baseline.alphaBounds.width + minWidthRecovery
            || candidate.alphaBounds.height >= baseline.alphaBounds.height + minHeightRecovery
        let boundedExpansion = candidate.alphaBounds.width <= baseline.alphaBounds.width * 1.34
            && candidate.alphaBounds.height <= baseline.alphaBounds.height * 1.34
        let clean = self.boundaryRecoveryBackgroundPenalty(candidate) <= self.maxAutoBackgroundSliverScore
            && candidate.rgbContaminationScore <= 0.016
        return self.expandedCanonicalAlphaAspectRange.contains(candidate.alphaBBoxAspect)
            && candidate.edgeCompletenessScore >= 0.96
            && expands
            && boundedExpansion
            && clean
    }

    private static func shouldPreferPhysicalQuadClamp(
        _ candidate: CutoutMetrics,
        over baseline: CutoutMetrics,
        physicalBox: CGRect
    ) -> Bool {
        guard physicalBox.width >= 16, physicalBox.height >= 16 else { return false }
        let baselineOversize = max(
            0,
            baseline.alphaBounds.width - physicalBox.width,
            baseline.alphaBounds.height - physicalBox.height
        )
        let candidateOversize = max(
            0,
            candidate.alphaBounds.width - physicalBox.width,
            candidate.alphaBounds.height - physicalBox.height
        )
        let preservesPhysicalExtent = candidate.alphaBounds.width >= physicalBox.width * 0.985
            && candidate.alphaBounds.height >= physicalBox.height * 0.985
        let boundedShrink = candidate.alphaBounds.width >= baseline.alphaBounds.width * 0.955
            && candidate.alphaBounds.height >= baseline.alphaBounds.height * 0.955
        let preservesAlphaFill = candidate.alphaFillRatio >= max(0.985, baseline.alphaFillRatio - 0.006)

        return baselineOversize >= 8
            && candidateOversize + 4 < baselineOversize
            && self.expandedCanonicalAlphaAspectRange.contains(candidate.alphaBBoxAspect)
            && candidate.edgeCompletenessScore >= 0.965
            && candidate.opaqueBackgroundPixelCount <= 32
            && candidate.backgroundSliverScore <= max(0.020, baseline.backgroundSliverScore + 0.006)
            && candidate.rgbContaminationScore <= max(0.060, baseline.rgbContaminationScore + 0.003)
            && candidate.transparentBorderErrorPx <= 12
            && preservesPhysicalExtent
            && boundedShrink
            && preservesAlphaFill
    }

    private static func shortSide(points: [CGPoint]) -> CGFloat {
        guard points.count == 4 else { return 0 }
        return min(
            hypot(points[1].x - points[0].x, points[1].y - points[0].y),
            hypot(points[3].x - points[0].x, points[3].y - points[0].y)
        )
    }

    private static func outset(_ points: [CGPoint], width: Int, height: Int, fraction: CGFloat) -> [CGPoint] {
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

    private static func outsetPolygon(
        _ points: [CGPoint],
        width: Int,
        height: Int,
        fraction: CGFloat
    ) -> [CGPoint] {
        guard points.count >= 3, fraction > 0 else { return points }
        let cx = points.reduce(CGFloat(0)) { $0 + $1.x } / CGFloat(points.count)
        let cy = points.reduce(CGFloat(0)) { $0 + $1.y } / CGFloat(points.count)
        let maxX = CGFloat(width - 1)
        let maxY = CGFloat(height - 1)
        let offset = max(1, min(CGFloat(width), CGFloat(height)) * fraction)
        let shifted = self.offsetPolygonEdges(
            points,
            centroid: CGPoint(x: cx, y: cy),
            offset: offset,
            maxX: maxX,
            maxY: maxY
        )
        guard shifted.count == points.count else {
            return points.map { p in
                CGPoint(
                    x: min(maxX, max(0, cx + (p.x - cx) * (1 + fraction))),
                    y: min(maxY, max(0, cy + (p.y - cy) * (1 + fraction)))
                )
            }
        }
        return shifted
    }

    /// Expands an instance-segmentation polygon by shifting each physical edge
    /// along its outward normal, then intersecting adjacent shifted edges. This
    /// preserves an angled card's contour much better than scaling every point
    /// from the center, which can move corners unevenly and invite table pixels
    /// into the matte.
    private static func offsetPolygonEdges(
        _ points: [CGPoint],
        centroid: CGPoint,
        offset: CGFloat,
        maxX: CGFloat,
        maxY: CGFloat
    ) -> [CGPoint] {
        guard points.count >= 3, offset > 0 else { return points }

        let count = points.count
        var lines: [(a: CGFloat, b: CGFloat, c: CGFloat)] = []
        var normals: [CGVector] = []
        lines.reserveCapacity(count)
        normals.reserveCapacity(count)

        for index in 0 ..< count {
            let a = points[index]
            let b = points[(index + 1) % count]
            let dx = b.x - a.x
            let dy = b.y - a.y
            let length = hypot(dx, dy)
            guard length > 0.5 else { return [] }

            var nx = -dy / length
            var ny = dx / length
            let mid = CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
            if (centroid.x - mid.x) * nx + (centroid.y - mid.y) * ny > 0 {
                nx = -nx
                ny = -ny
            }

            guard let baseLine = self.lineThrough((a.x, a.y), (b.x, b.y)) else { return [] }
            let shiftedC = baseLine.c - (baseLine.a * nx + baseLine.b * ny) * offset
            lines.append((baseLine.a, baseLine.b, shiftedC))
            normals.append(CGVector(dx: nx, dy: ny))
        }

        func clamped(_ p: CGPoint) -> CGPoint {
            CGPoint(x: min(maxX, max(0, p.x)), y: min(maxY, max(0, p.y)))
        }

        func fallbackPoint(index: Int) -> CGPoint {
            let prev = normals[(index - 1 + count) % count]
            let next = normals[index]
            var nx = prev.dx + next.dx
            var ny = prev.dy + next.dy
            let length = hypot(nx, ny)
            if length > 1e-6 {
                nx /= length
                ny /= length
            } else {
                nx = next.dx
                ny = next.dy
            }
            return clamped(CGPoint(x: points[index].x + nx * offset, y: points[index].y + ny * offset))
        }

        let maxVertexMotion = max(8, offset * 4)
        return (0 ..< count).map { index in
            let previous = lines[(index - 1 + count) % count]
            let current = lines[index]
            guard let intersection = CardBoundaryRefiner.intersect(previous, current) else {
                return fallbackPoint(index: index)
            }
            let candidate = CGPoint(x: intersection.0, y: intersection.1)
            guard hypot(candidate.x - points[index].x, candidate.y - points[index].y) <= maxVertexMotion else {
                return fallbackPoint(index: index)
            }
            return clamped(candidate)
        }
    }

    private static func lineThrough(
        _ p1: (CGFloat, CGFloat),
        _ p2: (CGFloat, CGFloat)
    ) -> (a: CGFloat, b: CGFloat, c: CGFloat)? {
        let dx = p2.0 - p1.0
        let dy = p2.1 - p1.1
        let length = hypot(dx, dy)
        guard length > 1e-6 else { return nil }
        let a = -dy / length
        let b = dx / length
        return (a, b, -(a * p1.0 + b * p1.1))
    }

    /// If the final detected/card-confirmed quad is slightly inside one edge,
    /// preserve the physical card by expanding only the short dimension back to
    /// the standard trading-card aspect. This never shrinks a dimension, so it
    /// cannot remove visible border while trying to correct a user/manual miss.
    private static func aspectProtected(
        _ points: [CGPoint], width: Int, height: Int, targetAspect: CGFloat
    ) -> [CGPoint] {
        guard points.count == 4 else { return points }
        let box = self.boundingRect(points: points)
        guard box.width > 1, box.height > 1 else { return points }
        let aspect = box.width / box.height
        guard !self.canonicalAlphaAspectRange.contains(aspect), targetAspect > 0 else { return points }

        guard aspect < self.canonicalAlphaAspectRange.lowerBound else { return points }
        let desiredWidth = min(CGFloat(width), box.height * targetAspect)
        let scaleX = min(1 + self.maxAspectExpansionFraction, max(1, desiredWidth / box.width))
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

    private static func pointsDiffer(_ lhs: [CGPoint], _ rhs: [CGPoint]) -> Bool {
        guard lhs.count == rhs.count else { return true }
        return zip(lhs, rhs).contains { a, b in
            abs(a.x - b.x) > 0.01 || abs(a.y - b.y) > 0.01
        }
    }

    private static func isPlausibleSegmentationPolygon(_ points: [CGPoint], width: Int, height: Int) -> Bool {
        guard points.count >= 8, width > 0, height > 0 else { return false }
        let area = self.polygonArea(points)
        let imageArea = CGFloat(width * height)
        let box = self.boundingRect(points: points)
        guard area >= imageArea * 0.20,
              area <= imageArea * 0.98,
              box.width > 16,
              box.height > 16
        else { return false }

        let fill = area / max(1, box.width * box.height)
        let aspect = box.width / max(1, box.height)
        return fill >= 0.55
            && self.expandedCanonicalAlphaAspectRange.contains(aspect)
    }

    private static func isUsableSegmentationPolygonCutout(_ metrics: CutoutMetrics) -> Bool {
        self.expandedCanonicalAlphaAspectRange.contains(metrics.alphaBBoxAspect)
            && metrics.edgeCompletenessScore >= 0.94
            && metrics.transparentBorderErrorPx <= 14
            && metrics.opaqueBackgroundPixelCount <= 80
            && self.cutoutBackgroundPenalty(metrics) <= 0.035
    }

    private static func polygonAlpha(width: Int, height: Int, points: [CGPoint]) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: width * height)
        let gray = CGColorSpaceCreateDeviceGray()
        guard points.count >= 3,
              let ctx = CGContext(
                  data: &bytes,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: width,
                  space: gray,
                  bitmapInfo: CGImageAlphaInfo.none.rawValue
              )
        else { return bytes }

        let h = CGFloat(height)
        ctx.setShouldAntialias(true)
        ctx.setAllowsAntialiasing(true)
        ctx.move(to: CGPoint(x: points[0].x, y: h - points[0].y))
        for point in points.dropFirst() {
            ctx.addLine(to: CGPoint(x: point.x, y: h - point.y))
        }
        ctx.closePath()
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.fillPath()
        return bytes
    }

    /// Filled, anti-aliased rounded-quadrilateral alpha following 4 corners
    /// (top-left pixel space, ordered TL, TR, BR, BL) with tangent-arc fillets.
    private static func roundedQuadAlpha(
        width: Int, height: Int, corners: [CGPoint], radiusPx: CGFloat
    ) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: width * height)
        let gray = CGColorSpaceCreateDeviceGray()
        guard corners.count == 4, let ctx = CGContext(
            data: &bytes, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: width,
            space: gray, bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return bytes }

        // CGContext is y-up (origin bottom-left); flip the top-left corners.
        let h = CGFloat(height)
        let pts = corners.map { CGPoint(x: $0.x, y: h - $0.y) }
        let edges = (0 ..< 4).map { hypot(pts[($0 + 1) % 4].x - pts[$0].x, pts[($0 + 1) % 4].y - pts[$0].y) }
        let radius = max(0, min(radiusPx, (edges.min() ?? 0) / 2))

        ctx.move(to: CGPoint(x: (pts[3].x + pts[0].x) / 2, y: (pts[3].y + pts[0].y) / 2))
        for i in 0 ..< 4 {
            ctx.addArc(tangent1End: pts[i], tangent2End: pts[(i + 1) % 4], radius: radius)
        }
        ctx.closePath()
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.fillPath()
        return bytes
    }

    // MARK: — Card rectangle (pixels, top-left origin)

    private static func cardRect(width: Int, height: Int, insetFraction: CGFloat) -> CGRect {
        // The cutout is always the WHOLE photographed card. We do NOT crop to a
        // holder's inner rectangle: with toploader as the default holder, a free
        // photo is usually a raw card, and an inner-rect crop would eat the card
        // art. The toploader case is virtual geometry rendered AROUND this card.
        // The card fills the (refined) rectified frame, so just trim the inset.
        let full = CGRect(x: 0, y: 0, width: width, height: height)
        return full.insetBy(
            dx: insetFraction * CGFloat(width),
            dy: insetFraction * CGFloat(height)
        ).integral
    }

    private static func boundingRect(points: [CGPoint]) -> CGRect {
        guard let minX = points.map(\.x).min(),
              let maxX = points.map(\.x).max(),
              let minY = points.map(\.y).min(),
              let maxY = points.map(\.y).max()
        else { return .zero }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY).integral
    }

    private static func cropRect(
        forAlpha alpha: [UInt8], width: Int, height: Int, padding: CGFloat
    ) -> CGRect? {
        guard let bbox = self.alphaBoundingBox(alpha, width: width, height: height, threshold: 8) else { return nil }
        return bbox
            .insetBy(dx: -padding, dy: -padding)
            .integral
    }

    private static func alphaBoundingBox(
        _ alpha: [UInt8], width: Int, height: Int, threshold: UInt8
    ) -> CGRect? {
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

    private static func shouldPrefer(
        scannedRect: CGRect, overAlpha alpha: [UInt8], width: Int, height: Int
    ) -> Bool {
        guard let alphaBox = self.alphaBoundingBox(alpha, width: width, height: height, threshold: 8),
              scannedRect.width > 16, scannedRect.height > 16 else { return false }
        let canonical = PerspectiveRectifier.canonicalCardAspect
        let scannedAspect = scannedRect.width / scannedRect.height
        let alphaAspect = alphaBox.width / max(1, alphaBox.height)
        let scannedAspectError = abs(scannedAspect - canonical)
        let alphaAspectError = abs(alphaAspect - canonical)
        let scannedArea = scannedRect.width * scannedRect.height
        let alphaArea = alphaBox.width * alphaBox.height
        let maxShrinkX = max(2, CGFloat(width) * 0.018)
        let maxShrinkY = max(2, CGFloat(height) * 0.018)
        let preservesPhysicalBoundary = scannedArea >= alphaArea * 0.94
            && scannedRect.minX <= alphaBox.minX + maxShrinkX
            && scannedRect.minY <= alphaBox.minY + maxShrinkY
            && scannedRect.maxX >= alphaBox.maxX - maxShrinkX
            && scannedRect.maxY >= alphaBox.maxY - maxShrinkY
        let hasCanvasBreathingRoom = scannedRect.minX > 4
            && scannedRect.minY > 4
            && scannedRect.maxX < CGFloat(width - 4)
            && scannedRect.maxY < CGFloat(height - 4)
        let fillsEnough = scannedRect.width > CGFloat(width) * 0.55 && scannedRect.height > CGFloat(height) * 0.55
        let plausible = (0.66 ... 0.78).contains(scannedAspect) && fillsEnough
        let alphaIsGeometricallyWeak = alphaAspectError > 0.018
        let scanIsClearlyBetter = scannedAspectError + 0.012 < alphaAspectError
        return hasCanvasBreathingRoom
            && plausible
            && preservesPhysicalBoundary
            && alphaIsGeometricallyWeak
            && scanIsClearlyBetter
    }

    private static func shouldPrefer(
        scannedQuad points: [CGPoint], overAlpha alpha: [UInt8], width: Int, height: Int
    ) -> Bool {
        guard points.count == 4,
              let alphaBox = self.alphaBoundingBox(alpha, width: width, height: height, threshold: 8)
        else { return false }
        let scanBox = self.boundingRect(points: points)
        let scanArea = self.polygonArea(points)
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

    private static func polygonArea(_ points: [CGPoint]) -> CGFloat {
        guard points.count >= 3 else { return 0 }
        var area: CGFloat = 0
        for i in points.indices {
            let a = points[i]
            let b = points[(i + 1) % points.count]
            area += a.x * b.y - b.x * a.y
        }
        return abs(area) * 0.5
    }

    private static func outerCardQuadByEdgeScan(cg: CGImage, width: Int, height: Int) -> [CGPoint]? {
        guard let rgb = self.rgbBytes(cg: cg, width: width, height: height) else { return nil }
        let maxInsetX = max(12, Int(CGFloat(width) * 0.16))
        let maxInsetY = max(12, Int(CGFloat(height) * 0.16))
        guard let top = self.edgeLine(
            rgb: rgb, width: width, height: height, side: .top, searchLimit: maxInsetY
        ),
            let bottom = self.edgeLine(
                rgb: rgb, width: width, height: height, side: .bottom, searchLimit: maxInsetY
            ),
            let left = self.edgeLine(
                rgb: rgb, width: width, height: height, side: .left, searchLimit: maxInsetX
            ),
            let right = self.edgeLine(
                rgb: rgb, width: width, height: height, side: .right, searchLimit: maxInsetX
            ),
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

    private static func edgeLine(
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
                if let p = self.edgeOffset(rgb: rgb, width: width, height: height, side: side, fixed: x, searchLimit: searchLimit) {
                    let y = side == .top ? p : height - 1 - p
                    points.append((CGFloat(x), CGFloat(y)))
                }
            }
        case .left, .right:
            for y in stride(from: marginY, through: yEnd, by: step) {
                if let p = self.edgeOffset(rgb: rgb, width: width, height: height, side: side, fixed: y, searchLimit: searchLimit) {
                    let x = side == .left ? p : width - 1 - p
                    points.append((CGFloat(x), CGFloat(y)))
                }
            }
        }
        guard points.count >= 18 else { return nil }
        return self.robustLine(points)
    }

    private static func robustLine(_ points: [(CGFloat, CGFloat)]) -> (a: CGFloat, b: CGFloat, c: CGFloat)? {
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

    private static func edgeOffset(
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
                    total += self.pixelDiff(rgb, width, height, fixed + t, p, fixed + t, p + delta)
                case .bottom:
                    let y = height - 1 - p
                    total += self.pixelDiff(rgb, width, height, fixed + t, y, fixed + t, y - delta)
                case .left:
                    total += self.pixelDiff(rgb, width, height, p, fixed + t, p + delta, fixed + t)
                case .right:
                    let x = width - 1 - p
                    total += self.pixelDiff(rgb, width, height, x, fixed + t, x - delta, fixed + t)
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

    private static func pixelDiff(
        _ rgb: [UInt8], _ width: Int, _ height: Int, _ x1: Int, _ y1: Int, _ x2: Int, _ y2: Int
    ) -> Double {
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

    private static func outerCardRectByEdgeScan(cg: CGImage, width: Int, height: Int) -> CGRect? {
        guard let rgb = self.rgbBytes(cg: cg, width: width, height: height) else { return nil }
        let maxInsetX = max(8, Int(CGFloat(width) * 0.18))
        let maxInsetY = max(8, Int(CGFloat(height) * 0.18))
        let top = self.edgePosition(
            rgb: rgb, width: width, height: height,
            side: .top, searchLimit: maxInsetY
        )
        let bottom = self.edgePosition(
            rgb: rgb, width: width, height: height,
            side: .bottom, searchLimit: maxInsetY
        )
        let left = self.edgePosition(
            rgb: rgb, width: width, height: height,
            side: .left, searchLimit: maxInsetX
        )
        let right = self.edgePosition(
            rgb: rgb, width: width, height: height,
            side: .right, searchLimit: maxInsetX
        )
        let rect = CGRect(
            x: left,
            y: top,
            width: max(0, right - left),
            height: max(0, bottom - top)
        ).integral
        guard rect.width > CGFloat(width) * 0.55,
              rect.height > CGFloat(height) * 0.55 else { return nil }
        return rect.intersection(CGRect(x: 0, y: 0, width: width, height: height))
    }

    private enum ScanSide { case top, bottom, left, right }

    private static func localOuterCardRectByEdgeScan(
        cg: CGImage,
        width: Int,
        height: Int,
        alphaBounds: CGRect
    ) -> CGRect? {
        guard let rgb = self.rgbBytes(cg: cg, width: width, height: height),
              alphaBounds.width > CGFloat(width) * 0.40,
              alphaBounds.height > CGFloat(height) * 0.40
        else { return nil }

        let box = alphaBounds.integral.intersection(CGRect(x: 0, y: 0, width: width, height: height))
        guard box.width >= 16, box.height >= 16 else { return nil }

        let maxOutsetX = max(10, min(Int(CGFloat(width) * 0.16), Int(max(28, box.width * 0.22))))
        let maxOutsetY = max(10, min(Int(CGFloat(height) * 0.16), Int(max(28, box.height * 0.22))))
        let verticalInset = max(10, Int((box.height * 0.08).rounded()))
        let horizontalInset = max(10, Int((box.width * 0.08).rounded()))
        let yRange = max(0, Int(box.minY) + verticalInset) ... min(height - 1, Int(box.maxY) - verticalInset)
        let xRange = max(0, Int(box.minX) + horizontalInset) ... min(width - 1, Int(box.maxX) - horizontalInset)

        let baselineLeft = min(max(0, Int(box.minX)), width - 1)
        let baselineRight = min(max(0, Int(box.maxX) - 1), width - 1)
        let baselineTop = min(max(0, Int(box.minY)), height - 1)
        let baselineBottom = min(max(0, Int(box.maxY) - 1), height - 1)

        let backgroundSample = self.canvasBackgroundSample(rgb: rgb, width: width, height: height)
        let left = self.localEdgePosition(
            rgb: rgb,
            width: width,
            height: height,
            side: .left,
            baseline: baselineLeft,
            searchLimit: maxOutsetX,
            orthogonalRange: yRange
        ) ?? self.localForegroundBoundaryPosition(
            rgb: rgb,
            width: width,
            height: height,
            side: .left,
            baseline: baselineLeft,
            searchLimit: maxOutsetX,
            orthogonalRange: yRange,
            backgroundSample: backgroundSample
        )
        let right = self.localEdgePosition(
            rgb: rgb,
            width: width,
            height: height,
            side: .right,
            baseline: baselineRight,
            searchLimit: maxOutsetX,
            orthogonalRange: yRange
        ) ?? self.localForegroundBoundaryPosition(
            rgb: rgb,
            width: width,
            height: height,
            side: .right,
            baseline: baselineRight,
            searchLimit: maxOutsetX,
            orthogonalRange: yRange,
            backgroundSample: backgroundSample
        )
        let top = self.localEdgePosition(
            rgb: rgb,
            width: width,
            height: height,
            side: .top,
            baseline: baselineTop,
            searchLimit: maxOutsetY,
            orthogonalRange: xRange
        ) ?? self.localForegroundBoundaryPosition(
            rgb: rgb,
            width: width,
            height: height,
            side: .top,
            baseline: baselineTop,
            searchLimit: maxOutsetY,
            orthogonalRange: xRange,
            backgroundSample: backgroundSample
        )
        let bottom = self.localEdgePosition(
            rgb: rgb,
            width: width,
            height: height,
            side: .bottom,
            baseline: baselineBottom,
            searchLimit: maxOutsetY,
            orthogonalRange: xRange
        ) ?? self.localForegroundBoundaryPosition(
            rgb: rgb,
            width: width,
            height: height,
            side: .bottom,
            baseline: baselineBottom,
            searchLimit: maxOutsetY,
            orthogonalRange: xRange,
            backgroundSample: backgroundSample
        )

        let minRecoveryX = max(2, box.width * self.minimumOuterRecoveryExpansionFraction)
        let minRecoveryY = max(2, box.height * self.minimumOuterRecoveryExpansionFraction)
        let recoveredLeft = left.map { CGFloat($0) < box.minX - minRecoveryX } ?? false
        let recoveredRight = right.map { CGFloat($0) > box.maxX + minRecoveryX } ?? false
        let recoveredTop = top.map { CGFloat($0) < box.minY - minRecoveryY } ?? false
        let recoveredBottom = bottom.map { CGFloat($0) > box.maxY + minRecoveryY } ?? false
        guard recoveredLeft || recoveredRight || recoveredTop || recoveredBottom else { return nil }

        let rect = CGRect(
            x: CGFloat(left ?? baselineLeft),
            y: CGFloat(top ?? baselineTop),
            width: CGFloat((right ?? baselineRight) - (left ?? baselineLeft) + 1),
            height: CGFloat((bottom ?? baselineBottom) - (top ?? baselineTop) + 1)
        ).integral.intersection(CGRect(x: 0, y: 0, width: width, height: height))

        let aspect = rect.width / max(1, rect.height)
        guard rect.width >= box.width * 0.99,
              rect.height >= box.height * 0.99,
              rect.width <= box.width * 1.36,
              rect.height <= box.height * 1.36,
              (0.66 ... 0.78).contains(aspect)
        else { return nil }

        return rect
    }

    private static func localInsetCardRectByForegroundScan(
        cg: CGImage,
        width: Int,
        height: Int,
        alpha: [UInt8],
        alphaBounds: CGRect
    ) -> CGRect? {
        guard let rgb = self.rgbBytes(cg: cg, width: width, height: height),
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
        let rawBackgroundSamples = self.outerBackgroundColorSamples(
            rgba: rgb,
            alpha: alpha,
            width: width,
            height: height,
            alphaBox: box
        )
        let innerEdgeSample = self.innerEdgeColorSample(
            rgba: rgb,
            alpha: alpha,
            width: width,
            height: height,
            alphaBox: box
        )
        let separated = self.backgroundSamplesSeparatedFromCard(
            rawBackgroundSamples,
            innerEdgeSample: innerEdgeSample,
            allowTexturedFallback: true
        ).filter { self.looksLikeSceneBackground($0) && !self.looksLikeCardBorderSample($0) }
        let warm = separated.filter { self.isWarmWoodSample($0) }
        let backgroundSample = (warm.isEmpty ? separated : warm).max { $0.count < $1.count }

        let left = self.localInsetForegroundBoundaryPosition(
            rgb: rgb,
            width: width,
            height: height,
            side: .left,
            baseline: max(0, Int(box.minX)),
            searchLimit: searchX,
            orthogonalRange: yRange,
            backgroundSample: backgroundSample
        )
        let right = self.localInsetForegroundBoundaryPosition(
            rgb: rgb,
            width: width,
            height: height,
            side: .right,
            baseline: min(width - 1, Int(box.maxX) - 1),
            searchLimit: searchX,
            orthogonalRange: yRange,
            backgroundSample: backgroundSample
        )
        let top = self.localInsetForegroundBoundaryPosition(
            rgb: rgb,
            width: width,
            height: height,
            side: .top,
            baseline: max(0, Int(box.minY)),
            searchLimit: searchY,
            orthogonalRange: xRange,
            backgroundSample: backgroundSample
        )
        let bottom = self.localInsetForegroundBoundaryPosition(
            rgb: rgb,
            width: width,
            height: height,
            side: .bottom,
            baseline: min(height - 1, Int(box.maxY) - 1),
            searchLimit: searchY,
            orthogonalRange: xRange,
            backgroundSample: backgroundSample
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

    private static func localInsetForegroundBoundaryPosition(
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
            if self.looksLikeProtectedCardEdgePixel(px, against: backgroundSample) {
                return true
            }
            let distance = self.colorDistance(px, (backgroundSample.r, backgroundSample.g, backgroundSample.b))
            let threshold = self.isWarmWoodSample(backgroundSample)
                ? max(46, min(92, backgroundSample.meanDistance + 42))
                : max(32, min(74, backgroundSample.meanDistance + 28))
            if distance <= threshold { return false }
            if self.isWarmWoodSample(backgroundSample), self.isWarmWoodPixel(px) { return false }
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
            for p in low ... high where foregroundRatio(at: p) >= requiredRatio {
                return p
            }
        case .right, .bottom:
            for p in stride(from: high, through: low, by: -1) where foregroundRatio(at: p) >= requiredRatio {
                return p
            }
        }
        return nil
    }

    private static func localEdgePosition(
        rgb: [UInt8],
        width: Int,
        height: Int,
        side: ScanSide,
        baseline: Int,
        searchLimit: Int,
        orthogonalRange: ClosedRange<Int>
    ) -> Int? {
        let orthogonalCount = orthogonalRange.upperBound - orthogonalRange.lowerBound + 1
        guard searchLimit >= 4, orthogonalCount > 0 else { return nil }
        let low: Int
        let high: Int
        switch side {
        case .left:
            low = max(0, baseline - searchLimit)
            high = max(low, baseline - 1)
        case .right:
            low = min(width - 1, baseline + 1)
            high = min(width - 1, baseline + searchLimit)
        case .top:
            low = max(0, baseline - searchLimit)
            high = max(low, baseline - 1)
        case .bottom:
            low = min(height - 1, baseline + 1)
            high = min(height - 1, baseline + searchLimit)
        }
        guard low <= high else { return nil }

        let step = max(2, Int((CGFloat(orthogonalCount) * 0.006).rounded()))
        let delta = 5
        func score(_ p: Int) -> Double {
            var total = 0.0
            var count = 0.0
            switch side {
            case .left:
                for y in stride(from: orthogonalRange.lowerBound, through: orthogonalRange.upperBound, by: step) {
                    total += self.pixelDiff(rgb, width, height, p - 2, y, p + delta, y)
                    count += 1
                }
            case .right:
                for y in stride(from: orthogonalRange.lowerBound, through: orthogonalRange.upperBound, by: step) {
                    total += self.pixelDiff(rgb, width, height, p + 2, y, p - delta, y)
                    count += 1
                }
            case .top:
                for x in stride(from: orthogonalRange.lowerBound, through: orthogonalRange.upperBound, by: step) {
                    total += self.pixelDiff(rgb, width, height, x, p - 2, x, p + delta)
                    count += 1
                }
            case .bottom:
                for x in stride(from: orthogonalRange.lowerBound, through: orthogonalRange.upperBound, by: step) {
                    total += self.pixelDiff(rgb, width, height, x, p + 2, x, p - delta)
                    count += 1
                }
            }
            return count > 0 ? total / count : 0
        }

        var scores: [(position: Int, score: Double)] = []
        scores.reserveCapacity(high - low + 1)
        for p in low ... high {
            scores.append((p, score(p)))
        }
        guard let peak = scores.max(by: { $0.score < $1.score }),
              peak.score >= 16
        else { return nil }
        let mean = scores.reduce(0) { $0 + $1.score } / Double(max(1, scores.count))
        let threshold = max(16, max(peak.score * 0.58, mean + 7))
        let nearPeak = scores.filter { $0.score >= threshold }
        guard !nearPeak.isEmpty else { return peak.position }
        let bestScore = nearPeak.map(\.score).max() ?? peak.score
        let tied = nearPeak.filter { $0.score >= bestScore - 4 }

        // Prefer the strongest continuous physical edge, but when several
        // positions are nearly tied choose the outermost one. That keeps a
        // slightly inward detected quad from becoming the final crop line.
        switch side {
        case .left, .top:
            return tied.map(\.position).min() ?? peak.position
        case .right, .bottom:
            return tied.map(\.position).max() ?? peak.position
        }
    }

    private static func localForegroundBoundaryPosition(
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
            low = max(0, baseline - searchLimit)
            high = baseline
        case .right:
            low = baseline
            high = min(width - 1, baseline + searchLimit)
        case .top:
            low = max(0, baseline - searchLimit)
            high = baseline
        case .bottom:
            low = baseline
            high = min(height - 1, baseline + searchLimit)
        }
        guard low <= high else { return nil }

        let step = max(1, Int((CGFloat(orthogonalCount) * 0.004).rounded()))
        let requiredRatio = 0.56

        func pixel(_ x: Int, _ y: Int) -> (r: Double, g: Double, b: Double) {
            let i = (min(max(y, 0), height - 1) * width + min(max(x, 0), width - 1)) * 4
            return (Double(rgb[i]), Double(rgb[i + 1]), Double(rgb[i + 2]))
        }

        func looksLikeForeground(_ x: Int, _ y: Int) -> Bool {
            let px = pixel(x, y)
            if self.looksLikeProtectedCardEdgePixel(px, against: backgroundSample) {
                return true
            }
            let distance = self.colorDistance(px, (backgroundSample.r, backgroundSample.g, backgroundSample.b))
            let threshold = self.isWarmWoodSample(backgroundSample)
                ? max(46, min(92, backgroundSample.meanDistance + 42))
                : max(32, min(74, backgroundSample.meanDistance + 28))
            if distance <= threshold { return false }
            if self.isWarmWoodSample(backgroundSample), self.isWarmWoodPixel(px) { return false }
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
            for p in low ... high where foregroundRatio(at: p) >= requiredRatio {
                return p
            }
        case .right, .bottom:
            for p in stride(from: high, through: low, by: -1) where foregroundRatio(at: p) >= requiredRatio {
                return p
            }
        }
        return nil
    }

    private static func canvasBackgroundSample(rgb: [UInt8], width: Int, height: Int) -> ColorSample? {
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
            totalDistance += self.colorDistance(
                (Double(rgb[o]), Double(rgb[o + 1]), Double(rgb[o + 2])),
                mean
            )
        }
        return (mean.r, mean.g, mean.b, totalDistance / count, indices.count)
    }

    private static func edgePosition(
        rgb: [UInt8], width: Int, height: Int, side: ScanSide, searchLimit: Int
    ) -> CGFloat {
        guard searchLimit > 4 else { return 0 }
        let step = 4
        let delta = 5
        let x0 = Int(CGFloat(width) * 0.08)
        let x1 = Int(CGFloat(width) * 0.92)
        let y0 = Int(CGFloat(height) * 0.08)
        let y1 = Int(CGFloat(height) * 0.92)

        func pixel(_ x: Int, _ y: Int) -> (Int, Int, Int) {
            let i = (min(max(y, 0), height - 1) * width + min(max(x, 0), width - 1)) * 4
            return (Int(rgb[i]), Int(rgb[i + 1]), Int(rgb[i + 2]))
        }
        func diff(_ a: (Int, Int, Int), _ b: (Int, Int, Int)) -> Double {
            Double(abs(a.0 - b.0) + abs(a.1 - b.1) + abs(a.2 - b.2)) / 3.0
        }
        func lineScore(_ p: Int) -> Double {
            var total = 0.0
            var count = 0.0
            switch side {
            case .top:
                for x in stride(from: x0, through: x1, by: step) {
                    total += diff(pixel(x, p), pixel(x, p + delta)); count += 1
                }
            case .bottom:
                let y = height - 1 - p
                for x in stride(from: x0, through: x1, by: step) {
                    total += diff(pixel(x, y), pixel(x, y - delta)); count += 1
                }
            case .left:
                for y in stride(from: y0, through: y1, by: step) {
                    total += diff(pixel(p, y), pixel(p + delta, y)); count += 1
                }
            case .right:
                let x = width - 1 - p
                for y in stride(from: y0, through: y1, by: step) {
                    total += diff(pixel(x, y), pixel(x - delta, y)); count += 1
                }
            }
            return count > 0 ? total / count : 0
        }

        var scores = [Double]()
        for p in 0 ..< searchLimit {
            scores.append(lineScore(p))
        }
        let maxScore = scores.max() ?? 0
        let threshold = max(10, maxScore * 0.34)
        guard maxScore >= 10 else {
            switch side {
            case .top, .left: return 0
            case .bottom: return CGFloat(height)
            case .right: return CGFloat(width)
            }
        }
        let pos = scores.firstIndex(where: { $0 >= threshold }) ?? scores.enumerated().max(by: { $0.element < $1.element })?.offset ?? 0
        switch side {
        case .top: return CGFloat(max(0, pos))
        case .bottom: return CGFloat(min(height, height - 1 - pos))
        case .left: return CGFloat(max(0, pos))
        case .right: return CGFloat(min(width, width - 1 - pos))
        }
    }

    private static func rgbBytes(cg: CGImage, width: Int, height: Int) -> [UInt8]? {
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        guard let ctx = CGContext(
            data: &rgba,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
        return rgba
    }

    /// Removes table/background pixels that entered the synthetic card alpha
    /// because the manual/automatic quad was a touch outside the physical edge.
    /// This is intentionally connectivity-based and perimeter-bounded: only
    /// pixels similar to the sampled outside background AND connected to the
    /// alpha border can be cleared, so internal dark artwork/text is preserved.
    private static func trimConnectedBackgroundFringe(
        cg: CGImage,
        alpha: [UInt8],
        width: Int,
        height: Int
    ) -> [UInt8] {
        guard alpha.count == width * height,
              let rgba = self.rgbBytes(cg: cg, width: width, height: height),
              let box = self.alphaBoundingBox(alpha, width: width, height: height, threshold: 8)
        else { return alpha }

        let rawBackgroundSamples = self.outerBackgroundColorSamples(
            rgba: rgba,
            alpha: alpha,
            width: width,
            height: height,
            alphaBox: box
        )
        guard !rawBackgroundSamples.isEmpty else { return alpha }
        let innerEdgeSample = self.innerEdgeColorSample(rgba: rgba, alpha: alpha, width: width, height: height, alphaBox: box)
        let separatedBackgroundSamples = self.backgroundSamplesSeparatedFromCard(
            rawBackgroundSamples,
            innerEdgeSample: innerEdgeSample,
            allowTexturedFallback: true
        ).filter { self.looksLikeSceneBackground($0) && !self.looksLikeCardBorderSample($0) }
        let rawSceneSamples = rawBackgroundSamples.filter {
            self.looksLikeSceneBackground($0) && !self.looksLikeCardBorderSample($0)
        }
        let rawWarmSceneSamples = rawSceneSamples.filter { self.isWarmWoodSample($0) }
        let strictSceneSamples = rawWarmSceneSamples.isEmpty ? rawSceneSamples : rawWarmSceneSamples
        let trimCandidateSamples = separatedBackgroundSamples.isEmpty
            ? strictSceneSamples
            : separatedBackgroundSamples
        let warmBackgroundSamples = trimCandidateSamples.filter { self.isWarmWoodSample($0) }
        let backgroundSamples = warmBackgroundSamples.isEmpty ? trimCandidateSamples : warmBackgroundSamples
        let warmDominantBackground = !warmBackgroundSamples.isEmpty
        guard !backgroundSamples.isEmpty else { return alpha }
        let haloCandidateAlpha = self.trimLowAlphaBackgroundHalo(
            rgba: rgba,
            alpha: alpha,
            width: width,
            height: height,
            alphaBox: box,
            backgroundSamples: backgroundSamples
        )
        let haloTrimmedAlpha = self.cardAspectPreservingAlpha(
            haloCandidateAlpha,
            fallback: alpha,
            originalBox: box,
            width: width,
            height: height,
            minPreservedFraction: 0.985
        )
        guard self.enableOpaqueBackgroundColorTrim else {
            return self.keepLargestAlphaComponent(haloTrimmedAlpha, width: width, height: height)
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
        let sceneExternalBackground = backgroundSamples.contains { self.isSceneLikeOpaqueTrimSample($0) }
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
                let threshold = self.isWarmWoodSample(bg)
                    ? max(46, min(92, bg.meanDistance + 48))
                    : max(28, min(56, bg.meanDistance + 22))
                guard distance <= threshold else { return false }
                let warm = self.isWarmWoodSample(bg)
                if warm, !self.isWarmWoodPixel(pixel) { return false }
                if self.looksLikeProtectedCardEdgePixel(pixel, against: bg) {
                    guard warm, let inner = innerEdgeSample else { return false }
                    let innerDistance = self.colorDistance(pixel, (inner.r, inner.g, inner.b))
                    let backgroundFavored = innerDistance > distance + max(34, bg.meanDistance * 0.60 + 22)
                    guard backgroundFavored else { return false }
                }
                if let inner = innerEdgeSample {
                    let innerDistance = self.colorDistance(pixel, (inner.r, inner.g, inner.b))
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
                    let distance = self.colorDistance(pixel, (bg.r, bg.g, bg.b))
                    let warm = self.isWarmWoodSample(bg)
                    let threshold = warm
                        ? max(58, min(126, bg.meanDistance + 66))
                        : max(34, min(82, bg.meanDistance + 34))
                    guard distance <= threshold else { return false }
                    if warm,
                       !self.isWarmWoodPixel(pixel),
                       !looksLikeWarmBackgroundHighlight(pixel, sample: bg)
                    {
                        return false
                    }
                    if self.looksLikeProtectedCardEdgePixel(pixel, against: bg) {
                        guard warm, let inner = innerEdgeSample else { return false }
                        let innerDistance = self.colorDistance(pixel, (inner.r, inner.g, inner.b))
                        let backgroundFavored = innerDistance > distance + max(42, bg.meanDistance * 0.70 + 26)
                        guard backgroundFavored else { return false }
                    }
                    if let inner = innerEdgeSample {
                        let innerDistance = self.colorDistance(pixel, (inner.r, inner.g, inner.b))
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

        func trimWarmExteriorSkirtBeforeCoolCardEdge(_ input: [UInt8], removalBudget: Int) -> (alpha: [UInt8], removed: Int)? {
            guard removalBudget > 0, warmDominantBackground else { return nil }

            func looksLikeWarmExteriorHighlight(
                _ pixel: (r: Double, g: Double, b: Double),
                sample: ColorSample
            ) -> Bool {
                let chroma = max(pixel.r, pixel.g, pixel.b) - min(pixel.r, pixel.g, pixel.b)
                let redGreen = pixel.r - pixel.g
                let greenBlue = pixel.g - pixel.b
                let sampleLuma = 0.2126 * sample.r + 0.7152 * sample.g + 0.0722 * sample.b
                let pixelLuma = 0.2126 * pixel.r + 0.7152 * pixel.g + 0.0722 * pixel.b
                return pixel.r >= 95
                    && pixel.b <= 160
                    && redGreen >= 4
                    && greenBlue >= -6
                    && greenBlue <= 92
                    && chroma >= 14
                    && pixelLuma >= sampleLuma - 44
                    && pixelLuma <= sampleLuma + 92
            }

            func matchesWarmExteriorSkirt(_ idx: Int) -> Bool {
                let o = idx * 4
                let pixel = (Double(rgba[o]), Double(rgba[o + 1]), Double(rgba[o + 2]))
                return backgroundSamples.contains { bg in
                    guard self.isWarmWoodSample(bg) else { return false }
                    let distance = self.colorDistance(pixel, (bg.r, bg.g, bg.b))
                    let threshold = max(62, min(148, bg.meanDistance + 76))
                    guard distance <= threshold || looksLikeWarmExteriorHighlight(pixel, sample: bg) else {
                        return false
                    }
                    if self.looksLikeProtectedCoolCardEdgePixel(pixel) { return false }
                    if let inner = innerEdgeSample {
                        let innerDistance = self.colorDistance(pixel, (inner.r, inner.g, inner.b))
                        if innerDistance <= distance + 8 { return false }
                    }
                    return true
                }
            }

            let directionalBand = max(perimeterBand, min(112, Int((CGFloat(min(width, height)) * 0.068).rounded())))
            let maxDirectionalRun = max(8, min(48, Int((CGFloat(min(width, height)) * 0.032).rounded())))
            let terminatorLookahead = max(8, min(42, Int((CGFloat(min(width, height)) * 0.026).rounded())))

            func hasCoolTerminatorAhead(
                from startStep: Int,
                steps: Int,
                pointAt: (Int) -> (x: Int, y: Int)
            ) -> Bool {
                let end = min(steps, startStep + terminatorLookahead)
                var visibleChecked = 0
                for step in startStep ..< end {
                    let point = pointAt(step)
                    let idx = point.y * width + point.x
                    guard input[idx] > 8 else { continue }
                    visibleChecked += 1
                    if self.looksLikeProtectedCoolCardEdgePixelAt(rgba: rgba, index: idx) {
                        return true
                    }
                    if matchesWarmExteriorSkirt(idx) {
                        return false
                    }
                    if visibleChecked >= 10 { return false }
                }
                return false
            }

            func candidateRun(
                steps: Int,
                pointAt: (Int) -> (x: Int, y: Int)
            ) -> [Int] {
                var candidates: [Int] = []
                let limit = min(steps, directionalBand)
                for step in 0 ..< limit {
                    let point = pointAt(step)
                    let idx = point.y * width + point.x
                    guard input[idx] > 8 else { continue }
                    if matchesWarmExteriorSkirt(idx) {
                        candidates.append(idx)
                        if candidates.count > maxDirectionalRun {
                            return []
                        }
                        continue
                    }
                    if !candidates.isEmpty,
                       hasCoolTerminatorAhead(from: step, steps: steps, pointAt: pointAt)
                    {
                        return candidates
                    }
                    return []
                }
                return []
            }

            var clearMask = [Bool](repeating: false, count: input.count)
            var candidateCount = 0
            func mark(_ indices: [Int]) -> Bool {
                guard !indices.isEmpty else { return true }
                for idx in indices where !clearMask[idx] {
                    clearMask[idx] = true
                    candidateCount += 1
                    if candidateCount > removalBudget { return false }
                }
                return true
            }

            func coolSupportThreshold(span: Int) -> Int {
                max(18, min(72, span / 36))
            }

            func markWarmExteriorBeforeSupportedCoolEdge(
                steps: Int,
                span: Int,
                pointAt: (Int, Int) -> (x: Int, y: Int)
            ) -> Bool {
                let scanLimit = min(steps, directionalBand)
                let threshold = coolSupportThreshold(span: span)
                var coolStep: Int?
                for step in 0 ..< scanLimit {
                    var coolCount = 0
                    var visibleCount = 0
                    for offset in 0 ..< span {
                        let point = pointAt(step, offset)
                        let idx = point.y * width + point.x
                        guard input[idx] > 8 else { continue }
                        visibleCount += 1
                        if self.looksLikeProtectedCoolCardEdgePixelAt(rgba: rgba, index: idx) {
                            coolCount += 1
                        }
                    }
                    if coolCount >= threshold || (coolCount >= 12 && visibleCount > 0 && coolCount * 3 >= visibleCount) {
                        coolStep = step
                        break
                    }
                }

                guard let coolStep, coolStep >= 2 else { return true }
                var indices: [Int] = []
                indices.reserveCapacity(min(removalBudget - candidateCount, coolStep * max(1, span / 8)))
                for step in 0 ..< coolStep {
                    for offset in 0 ..< span {
                        let point = pointAt(step, offset)
                        let idx = point.y * width + point.x
                        guard input[idx] > 8, matchesWarmExteriorSkirt(idx) else { continue }
                        indices.append(idx)
                    }
                }
                return mark(indices)
            }

            guard markWarmExteriorBeforeSupportedCoolEdge(
                steps: maxY - minY + 1,
                span: maxX - minX + 1,
                pointAt: { step, offset in (x: minX + offset, y: minY + step) }
            ) else { return nil }
            guard markWarmExteriorBeforeSupportedCoolEdge(
                steps: maxY - minY + 1,
                span: maxX - minX + 1,
                pointAt: { step, offset in (x: minX + offset, y: maxY - step) }
            ) else { return nil }
            guard markWarmExteriorBeforeSupportedCoolEdge(
                steps: maxX - minX + 1,
                span: maxY - minY + 1,
                pointAt: { step, offset in (x: minX + step, y: minY + offset) }
            ) else { return nil }
            guard markWarmExteriorBeforeSupportedCoolEdge(
                steps: maxX - minX + 1,
                span: maxY - minY + 1,
                pointAt: { step, offset in (x: maxX - step, y: minY + offset) }
            ) else { return nil }

            for x in minX ... maxX {
                guard mark(candidateRun(steps: maxY - minY + 1) { step in
                    (x: x, y: minY + step)
                }) else { return nil }
                guard mark(candidateRun(steps: maxY - minY + 1) { step in
                    (x: x, y: maxY - step)
                }) else { return nil }
            }

            for y in minY ... maxY {
                guard mark(candidateRun(steps: maxX - minX + 1) { step in
                    (x: minX + step, y: y)
                }) else { return nil }
                guard mark(candidateRun(steps: maxX - minX + 1) { step in
                    (x: maxX - step, y: y)
                }) else { return nil }
            }

            guard candidateCount >= 24 else { return nil }
            var output = input
            for idx in output.indices where clearMask[idx] {
                output[idx] = 0
            }
            let preserved = self.cardAspectPreservingAlpha(
                output,
                fallback: input,
                originalBox: box,
                width: width,
                height: height,
                minPreservedFraction: 0.985
            )
            guard preserved != input else { return nil }
            return (preserved, candidateCount)
        }

        func strictlyMatchesExteriorSceneBackground(_ idx: Int) -> Bool {
            guard !strictSceneSamples.isEmpty else { return false }
            let o = idx * 4
            let pixel = (Double(rgba[o]), Double(rgba[o + 1]), Double(rgba[o + 2]))
            return strictSceneSamples.contains { bg in
                let warm = self.isWarmWoodSample(bg)
                let distance = self.colorDistance(pixel, (bg.r, bg.g, bg.b))
                let threshold = warm
                    ? max(48, min(112, bg.meanDistance + 54))
                    : max(28, min(70, bg.meanDistance + 28))
                guard distance <= threshold else { return false }
                if warm {
                    guard self.isWarmWoodPixel(pixel) else { return false }
                    if self.looksLikeProtectedCardEdgePixel(pixel, against: bg) {
                        guard let inner = innerEdgeSample else { return false }
                        let innerDistance = self.colorDistance(pixel, (inner.r, inner.g, inner.b))
                        let backgroundFavored = innerDistance > distance + max(38, bg.meanDistance * 0.65 + 24)
                        guard backgroundFavored else { return false }
                    }
                    if let inner = innerEdgeSample {
                        let innerDistance = self.colorDistance(pixel, (inner.r, inner.g, inner.b))
                        if innerDistance <= distance + 12 { return false }
                        if innerDistance < distance * 1.10 + 16 { return false }
                    }
                    return true
                }
                if self.looksLikeProtectedCardEdgePixel(pixel, against: bg) { return false }
                return true
            }
        }

        func trimScatteredExteriorSceneBackground(_ input: [UInt8], removalBudget: Int) -> (alpha: [UInt8], removed: Int)? {
            guard removalBudget > 0, !strictSceneSamples.isEmpty else { return nil }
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

            func looksLikeDarkNeutralInkEmbeddedInCard(_ idx: Int, _ x: Int, _ y: Int) -> Bool {
                let o = idx * 4
                let r = Double(rgba[o])
                let g = Double(rgba[o + 1])
                let b = Double(rgba[o + 2])
                let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b
                let chroma = max(r, g, b) - min(r, g, b)
                guard luma <= 82, chroma <= 48 else { return false }

                var cardSupport = 0
                let radius = max(8, min(18, Int((CGFloat(min(width, height)) * 0.014).rounded())))
                for yy in max(minY, y - radius) ... min(maxY, y + radius) {
                    for xx in max(minX, x - radius) ... min(maxX, x + radius) {
                        let n = yy * width + xx
                        guard input[n] > 192, !strictlyMatchesExteriorSceneBackground(n) else { continue }
                        let no = n * 4
                        let nr = Double(rgba[no])
                        let ng = Double(rgba[no + 1])
                        let nb = Double(rgba[no + 2])
                        let nluma = 0.2126 * nr + 0.7152 * ng + 0.0722 * nb
                        let nchroma = max(nr, ng, nb) - min(nr, ng, nb)
                        if nluma >= 115 || nchroma >= 70 {
                            cardSupport += 1
                            if cardSupport >= 8 { return true }
                        }
                    }
                }
                return false
            }

            for y in minY ... maxY {
                for x in minX ... maxX where edgeDepth(x, y) <= scatteredBand {
                    let idx = y * width + x
                    guard input[idx] > 8,
                          strictlyMatchesExteriorSceneBackground(idx)
                    else { continue }
                    let nearOpenAlpha = edgeDepth(x, y) <= 2 || touchesTransparent(input, x, y)
                    let protectedInk = looksLikeDarkNeutralInkEmbeddedInCard(idx, x, y)
                    let clusteredExterior = strictNeighborCount(x, y) >= 3 && !protectedInk
                    guard nearOpenAlpha || clusteredExterior else { continue }
                    output[idx] = 0
                    removed += 1
                    if removed > removalBudget { return nil }
                }
            }

            guard removed > 0 else { return nil }
            let preserved = self.cardAspectPreservingAlpha(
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

        if let warmSkirt = trimWarmExteriorSkirtBeforeCoolCardEdge(output, removalBudget: maxRemoved - removed) {
            output = warmSkirt.alpha
            removed += warmSkirt.removed
        }

        if let scattered = trimScatteredExteriorSceneBackground(output, removalBudget: maxRemoved - removed) {
            output = scattered.alpha
            removed += scattered.removed
        }

        guard removed >= 12 else { return haloTrimmedAlpha }
        guard let trimmedBox = self.alphaBoundingBox(output, width: width, height: height, threshold: 8) else {
            return haloTrimmedAlpha
        }
        let trimmedAspect = trimmedBox.height > 0 ? trimmedBox.width / trimmedBox.height : 0
        guard (self.canonicalAlphaAspectRange.lowerBound - 0.006 ... self.canonicalAlphaAspectRange.upperBound + 0.006)
            .contains(trimmedAspect)
        else {
            return haloTrimmedAlpha
        }
        let minPreservedFraction: CGFloat = sceneExternalBackground ? 0.92 : 0.96
        guard trimmedBox.width >= box.width * minPreservedFraction,
              trimmedBox.height >= box.height * minPreservedFraction
        else {
            return self.keepLargestAlphaComponent(haloTrimmedAlpha, width: width, height: height)
        }
        let largest = self.keepLargestAlphaComponent(output, width: width, height: height)
        return self.cardAspectPreservingAlpha(
            largest,
            fallback: haloTrimmedAlpha,
            originalBox: box,
            width: width,
            height: height,
            minPreservedFraction: minPreservedFraction
        )
    }

    private static func isSceneLikeOpaqueTrimSample(_ sample: ColorSample) -> Bool {
        let luma = 0.2126 * sample.r + 0.7152 * sample.g + 0.0722 * sample.b
        let chroma = max(sample.r, sample.g, sample.b) - min(sample.r, sample.g, sample.b)
        let warmWood = self.isWarmWoodSample(sample)
        let texturedScene = sample.meanDistance >= 8
        let darkScene = luma <= 130 && chroma <= 72
        return warmWood || texturedScene || darkScene
    }

    private static func isWarmWoodSample(_ sample: ColorSample) -> Bool {
        let chroma = max(sample.r, sample.g, sample.b) - min(sample.r, sample.g, sample.b)
        return sample.r > sample.g + 10 && sample.g > sample.b + 6 && chroma >= 28
    }

    private static func isWarmWoodPixel(_ pixel: (r: Double, g: Double, b: Double)) -> Bool {
        let chroma = max(pixel.r, pixel.g, pixel.b) - min(pixel.r, pixel.g, pixel.b)
        let redGreen = pixel.r - pixel.g
        let greenBlue = pixel.g - pixel.b
        return redGreen >= 8 && greenBlue >= 4 && greenBlue <= 54 && chroma >= 22
    }

    /// Extra guard for the opaque fringe cleanup. Background samples can be
    /// broad on real tables, so never clear pixels that strongly resemble a
    /// physical card edge: Pokemon back blue, silver/gray front foil/border, or
    /// saturated printed border colors. This keeps cleanup surgical instead of
    /// turning a slightly wide quad into a clipped card.
    private static func looksLikeProtectedCardEdgePixel(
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

        let pixelLooksWarmWood = self.isWarmWoodPixel(pixel)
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

    private static func looksLikeProtectedCoolCardEdgePixelAt(rgba: [UInt8], index: Int) -> Bool {
        let o = index * 4
        guard o + 2 < rgba.count else { return false }
        return self.looksLikeProtectedCoolCardEdgePixel((
            Double(rgba[o]),
            Double(rgba[o + 1]),
            Double(rgba[o + 2])
        ))
    }

    private static func looksLikeProtectedCoolCardEdgePixel(_ pixel: (r: Double, g: Double, b: Double)) -> Bool {
        let luma = 0.2126 * pixel.r + 0.7152 * pixel.g + 0.0722 * pixel.b
        let chroma = max(pixel.r, pixel.g, pixel.b) - min(pixel.r, pixel.g, pixel.b)
        let warmWood = self.isWarmWoodPixel(pixel)
        let blueBackBorder = pixel.b > pixel.r + 14 && pixel.b > pixel.g + 2 && chroma >= 22 && pixel.b >= 38
        let cyanBlueBorder = pixel.b > pixel.r + 12 && pixel.g > pixel.r + 6 && chroma >= 26
        let coolPurpleBackBorder = pixel.b > pixel.r + 5 && pixel.b >= pixel.g - 2 && chroma >= 14 && luma <= 125
        let darkCoolEdge = luma <= 92 && pixel.b >= pixel.r - 8 && chroma >= 8 && !warmWood
        let lightSilverBorder = luma >= 150 && chroma <= 42 && !warmWood
        return blueBackBorder || cyanBlueBorder || coolPurpleBackBorder || darkCoolEdge || lightSilverBorder
    }

    private static func keepLargestAlphaComponent(_ alpha: [UInt8], width: Int, height: Int) -> [UInt8] {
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
        if let originalBox = self.alphaBoundingBox(alpha, width: width, height: height, threshold: 8),
           let candidateBox = self.alphaBoundingBox(output, width: width, height: height, threshold: 8)
        {
            let originalAspect = originalBox.height > 0 ? originalBox.width / originalBox.height : 0
            let candidateAspect = candidateBox.height > 0 ? candidateBox.width / candidateBox.height : 0
            let expandedRange = self.canonicalAlphaAspectRange.lowerBound - 0.006 ... self.canonicalAlphaAspectRange.upperBound + 0.006
            if expandedRange.contains(originalAspect), !expandedRange.contains(candidateAspect) {
                return alpha
            }
        }
        return output
    }

    /// Safety valve for background cleanup. A cleanup pass may remove table
    /// pixels, but it must never turn a canonical card silhouette into a visibly
    /// narrow one; that is the exact failure mode that amputates a side border
    /// before the quality gate can see it. When in doubt, keep the wider alpha
    /// and let the report route the asset to Studio Review for any remaining
    /// background sliver.
    private static func cardAspectPreservingAlpha(
        _ candidate: [UInt8],
        fallback: [UInt8],
        originalBox: CGRect,
        width: Int,
        height: Int,
        minPreservedFraction: CGFloat
    ) -> [UInt8] {
        guard candidate.count == width * height,
              fallback.count == width * height,
              let candidateBox = self.alphaBoundingBox(candidate, width: width, height: height, threshold: 8)
        else { return fallback }

        let originalAspect = originalBox.height > 0 ? originalBox.width / originalBox.height : 0
        let candidateAspect = candidateBox.height > 0 ? candidateBox.width / candidateBox.height : 0
        let originalLooksCanonical = self.expandedCanonicalAlphaAspectRange.contains(originalAspect)
            || self.canonicalAlphaAspectRange.contains(originalAspect)

        if originalLooksCanonical,
           !self.expandedCanonicalAlphaAspectRange.contains(candidateAspect)
        {
            return fallback
        }

        guard candidateBox.width >= originalBox.width * minPreservedFraction,
              candidateBox.height >= originalBox.height * minPreservedFraction
        else { return fallback }

        return candidate
    }

    private static func trimLowAlphaBackgroundHalo(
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
                let distance = self.colorDistance(
                    pixel,
                    (bg.r, bg.g, bg.b)
                )
                let threshold = max(26, min(54, bg.meanDistance + 20))
                guard distance <= threshold else { return false }
                if self.isWarmWoodSample(bg), !self.isWarmWoodPixel(pixel) { return false }
                if self.looksLikeProtectedCardEdgePixel(pixel, against: bg) { return false }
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
                guard a > 8, a <= self.visibleAlphaThreshold, touchesTransparent(x, y), matchesBackground(idx) else { continue }
                output[idx] = 0
                removed += 1
            }
        }
        guard removed > 0,
              let originalBox = self.alphaBoundingBox(alpha, width: width, height: height, threshold: 8),
              let trimmedBox = self.alphaBoundingBox(output, width: width, height: height, threshold: 8)
        else { return alpha }

        let minPreservedFraction: CGFloat = 0.985
        guard trimmedBox.width >= originalBox.width * minPreservedFraction,
              trimmedBox.height >= originalBox.height * minPreservedFraction
        else { return alpha }
        return output
    }

    private static func colorDistance(
        _ a: (r: Double, g: Double, b: Double),
        _ b: (r: Double, g: Double, b: Double)
    ) -> Double {
        let dr = a.r - b.r
        let dg = a.g - b.g
        let db = a.b - b.b
        return sqrt(dr * dr + dg * dg + db * db)
    }

    private static func backgroundSamplesSeparatedFromCard(
        _ rawSamples: [ColorSample],
        innerEdgeSample: ColorSample?,
        allowTexturedFallback: Bool
    ) -> [ColorSample] {
        guard !rawSamples.isEmpty else { return [] }
        guard let inner = innerEdgeSample else { return rawSamples }

        let separated = rawSamples.filter { bg in
            let distance = self.colorDistance((bg.r, bg.g, bg.b), (inner.r, inner.g, inner.b))
            let threshold = max(34, min(78, bg.meanDistance + inner.meanDistance + 18))
            return distance > threshold
        }
        if !separated.isEmpty { return separated }

        guard allowTexturedFallback else { return [] }
        return rawSamples.filter { sample in
            sample.count >= 12 && sample.meanDistance >= 10 && self.looksLikeSceneBackground(sample)
        }
    }

    private static func looksLikeSceneBackground(_ sample: ColorSample) -> Bool {
        let luma = 0.2126 * sample.r + 0.7152 * sample.g + 0.0722 * sample.b
        let chroma = max(sample.r, sample.g, sample.b) - min(sample.r, sample.g, sample.b)
        let warmWood = sample.r > sample.g + 10 && sample.g > sample.b + 6 && chroma >= 28
        let darkNeutral = luma <= 130 && chroma <= 42
        let texturedNeutral = sample.meanDistance >= 18 && chroma <= 52
        return warmWood || darkNeutral || texturedNeutral
    }

    private static func looksLikeCardBorderSample(_ sample: ColorSample) -> Bool {
        let luma = 0.2126 * sample.r + 0.7152 * sample.g + 0.0722 * sample.b
        let chroma = max(sample.r, sample.g, sample.b) - min(sample.r, sample.g, sample.b)
        let blueBackBorder = sample.b > sample.r + 14 && sample.b > sample.g + 3 && chroma >= 24 && sample.b >= 40
        let coolPurpleBackBorder = sample.b > sample.r + 8 && sample.b >= sample.g && chroma >= 20 && luma <= 120
        let lightSilverBorder = luma >= 150 && chroma <= 42 && !self.isWarmWoodSample(sample)
        let saturatedPrintedBorder = chroma >= 70 && !(sample.r > sample.g + 12 && sample.g > sample.b + 6)
        return blueBackBorder || coolPurpleBackBorder || lightSilverBorder || saturatedPrintedBorder
    }

    private static func innerEdgeColorSample(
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
            totalDistance += self.colorDistance(
                (Double(rgba[o]), Double(rgba[o + 1]), Double(rgba[o + 2])),
                mean
            )
        }
        return (mean.r, mean.g, mean.b, totalDistance / count, indices.count)
    }

    private static func backgroundColorSample(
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
            for y in 0 ..< corner {
                for x in 0 ..< corner {
                    collect(x, y)
                    collect(width - 1 - x, y)
                    collect(x, height - 1 - y)
                    collect(width - 1 - x, height - 1 - y)
                }
            }
        }

        guard !indices.isEmpty else { return (0, 0, 0, 0, 0) }
        var sr = 0.0
        var sg = 0.0
        var sb = 0.0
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
            let dr = Double(rgba[o]) - mean.r
            let dg = Double(rgba[o + 1]) - mean.g
            let db = Double(rgba[o + 2]) - mean.b
            totalDistance += sqrt(dr * dr + dg * dg + db * db)
        }
        return (mean.r, mean.g, mean.b, totalDistance / count, indices.count)
    }

    private static func backgroundColorSamples(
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
            var totalDistance = 0.0
            for idx in indices {
                let o = idx * 4
                let dr = Double(rgba[o]) - mean.r
                let dg = Double(rgba[o + 1]) - mean.g
                let db = Double(rgba[o + 2]) - mean.b
                totalDistance += sqrt(dr * dr + dg * dg + db * db)
            }
            return (mean.r, mean.g, mean.b, totalDistance / count, indices.count)
        }

        var samples = [
            self.backgroundColorSample(rgba: rgba, alpha: alpha, width: width, height: height, alphaBox: alphaBox),
            sample(range(minX - band, maxX + band, limit: width), range(minY - band, minY + band, limit: height)),
            sample(range(minX - band, maxX + band, limit: width), range(maxY - band, maxY + band, limit: height)),
            sample(range(minX - band, minX + band, limit: width), range(minY - band, maxY + band, limit: height)),
            sample(range(maxX - band, maxX + band, limit: width), range(minY - band, maxY + band, limit: height))
        ]
        samples.removeAll { $0.count < 12 }
        return samples
    }

    // MARK: — Clean rounded-rect alpha (filled, anti-aliased)

    private static func roundedRectAlpha(width: Int, height: Int, rect: CGRect, radiusPx: CGFloat) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: width * height)
        let gray = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(
            data: &bytes, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: width,
            space: gray, bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return bytes }

        ctx.setFillColor(gray: 1, alpha: 1)
        // CGContext draws y-up (origin bottom-left); flip the top-left rect so
        // the filled rows land at rect.minY…maxY in memory.
        let flipped = CGRect(
            x: rect.minX, y: CGFloat(height) - rect.maxY,
            width: rect.width, height: rect.height
        )
        let radius = min(radiusPx, min(rect.width, rect.height) / 2)
        ctx.addPath(CGPath(
            roundedRect: flipped, cornerWidth: radius, cornerHeight: radius, transform: nil
        ))
        ctx.fillPath()
        return bytes
    }

    // MARK: — Composite

    /// Builds a straight-alpha RGBA CGImage (RGB from the source, A from the
    /// rounded-rect mask) and crops it to the card bounds.
    private static func composite(
        rgb cg: CGImage,
        alpha: [UInt8],
        width: Int,
        height: Int,
        crop: CGRect,
        metricsMode: CutoutMetricsMode = .full
    ) -> (image: CGImage, metrics: CutoutMetrics)? {
        let rgbSpace = CGColorSpaceCreateDeviceRGB()
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        guard let ctx = CGContext(
            data: &rgba, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: width * 4,
            space: rgbSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        // Opaque source → A=255, so RGB stays straight after we overwrite A.
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))

        for i in 0 ..< (width * height) {
            rgba[i * 4 + 3] = alpha[i]
        }
        let sourceRgba = rgba
        self.defringeRGB(&rgba, alpha: alpha, width: width, height: height)

        guard let provider = CGDataProvider(data: Data(rgba) as CFData),
              let full = CGImage(
                  width: width, height: height,
                  bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                  space: rgbSpace,
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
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
            crop: requestedCrop,
            mode: metricsMode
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

    private static func paddedCrop(
        rgba: [UInt8],
        alpha: [UInt8],
        width: Int,
        height: Int,
        requestedCrop: CGRect,
        overlap: CGRect
    ) -> CGImage? {
        let outW = max(1, Int(requestedCrop.width))
        let outH = max(1, Int(requestedCrop.height))
        var avg = (r: UInt8(0), g: UInt8(0), b: UInt8(0))
        var sr = 0
        var sg = 0
        var sb = 0
        var samples = 0
        for i in 0 ..< (width * height) where alpha[i] > 192 {
            let o = i * 4
            sr += Int(rgba[o]); sg += Int(rgba[o + 1]); sb += Int(rgba[o + 2]); samples += 1
        }
        if samples > 0 {
            avg = (UInt8(sr / samples), UInt8(sg / samples), UInt8(sb / samples))
        }

        var out = [UInt8](repeating: 0, count: outW * outH * 4)
        for i in 0 ..< (outW * outH) {
            let o = i * 4
            out[o] = avg.r
            out[o + 1] = avg.g
            out[o + 2] = avg.b
            out[o + 3] = 0
        }

        let x0 = Int(overlap.minX)
        let y0 = Int(overlap.minY)
        let x1 = Int(overlap.maxX)
        let y1 = Int(overlap.maxY)
        let dx = Int(overlap.minX - requestedCrop.minX)
        let dy = Int(overlap.minY - requestedCrop.minY)
        for y in y0 ..< y1 {
            for x in x0 ..< x1 {
                let src = (y * width + x) * 4
                let dstX = x - x0 + dx
                let dstY = y - y0 + dy
                guard dstX >= 0, dstX < outW, dstY >= 0, dstY < outH else { continue }
                let dst = (dstY * outW + dstX) * 4
                out[dst] = rgba[src]
                out[dst + 1] = rgba[src + 1]
                out[dst + 2] = rgba[src + 2]
                out[dst + 3] = rgba[src + 3]
            }
        }

        guard let provider = CGDataProvider(data: Data(out) as CFData),
              let cg = CGImage(
                  width: outW,
                  height: outH,
                  bitsPerComponent: 8,
                  bitsPerPixel: 32,
                  bytesPerRow: outW * 4,
                  space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: false,
                  intent: .defaultIntent
              )
        else { return nil }
        return cg
    }

    private static func defringeRGB(_ rgba: inout [UInt8], alpha: [UInt8], width: Int, height: Int) {
        guard width > 1, height > 1, rgba.count == width * height * 4, alpha.count == width * height else {
            return
        }

        let pixelCount = width * height
        let infinity = Int.max / 4
        var distance = [Int](repeating: infinity, count: pixelCount)

        var sr = 0
        var sg = 0
        var sb = 0
        var samples = 0

        for idx in 0 ..< pixelCount where alpha[idx] > 192 {
            let o = idx * 4
            sr += Int(rgba[o])
            sg += Int(rgba[o + 1])
            sb += Int(rgba[o + 2])
            samples += 1
            distance[idx] = 0
        }
        guard samples > 0 else { return }

        let averageCardColor = (UInt8(sr / samples), UInt8(sg / samples), UInt8(sb / samples))

        @inline(__always)
        func relax(_ idx: Int, from neighbor: Int, cost: Int) {
            let candidate = distance[neighbor] + cost
            guard candidate < distance[idx] else { return }
            let to = idx * 4
            let from = neighbor * 4
            rgba[to] = rgba[from]
            rgba[to + 1] = rgba[from + 1]
            rgba[to + 2] = rgba[from + 2]
            distance[idx] = candidate
        }

        for y in 0 ..< height {
            for x in 0 ..< width {
                let idx = y * width + x
                if x > 0 { relax(idx, from: idx - 1, cost: 10) }
                if y > 0 {
                    relax(idx, from: idx - width, cost: 10)
                    if x > 0 { relax(idx, from: idx - width - 1, cost: 14) }
                    if x + 1 < width { relax(idx, from: idx - width + 1, cost: 14) }
                }
            }
        }

        for y in stride(from: height - 1, through: 0, by: -1) {
            for x in stride(from: width - 1, through: 0, by: -1) {
                let idx = y * width + x
                if x + 1 < width { relax(idx, from: idx + 1, cost: 10) }
                if y + 1 < height {
                    relax(idx, from: idx + width, cost: 10)
                    if x + 1 < width { relax(idx, from: idx + width + 1, cost: 14) }
                    if x > 0 { relax(idx, from: idx + width - 1, cost: 14) }
                }
            }
        }

        for idx in 0 ..< pixelCount where distance[idx] == infinity {
            let o = idx * 4
            rgba[o] = averageCardColor.0
            rgba[o + 1] = averageCardColor.1
            rgba[o + 2] = averageCardColor.2
        }
    }

    #if DEBUG
    static func debugDefringeRGBForTests(_ rgba: inout [UInt8], alpha: [UInt8], width: Int, height: Int) {
        self.defringeRGB(&rgba, alpha: alpha, width: width, height: height)
    }
    #endif

    private static func cutoutMetrics(
        alpha: [UInt8],
        rgba: [UInt8],
        sourceRgba: [UInt8],
        width: Int,
        height: Int,
        crop: CGRect,
        mode: CutoutMetricsMode = .full
    ) -> CutoutMetrics {
        guard let alphaBounds = self.alphaBoundingBox(alpha, width: width, height: height, threshold: 8) else {
            return .empty
        }
        let requested = crop.integral
        let cropRect = requested.intersection(CGRect(x: 0, y: 0, width: width, height: height))
        let minX = max(0, Int(cropRect.minX))
        let minY = max(0, Int(cropRect.minY))
        let maxX = min(width - 1, Int(cropRect.maxX) - 1)
        let maxY = min(height - 1, Int(cropRect.maxY) - 1)
        let requestedMinX = Int(requested.minX)
        let requestedMinY = Int(requested.minY)
        let requestedMaxX = Int(requested.maxX) - 1
        let requestedMaxY = Int(requested.maxY) - 1
        guard minX <= maxX, minY <= maxY else { return .empty }

        var opaqueBorder = 0
        var fringeTransparent = 0
        var contaminated = 0

        func countOpaqueCropBorderPixel(x: Int, y: Int) {
            guard x >= minX, x <= maxX, y >= minY, y <= maxY else { return }
            if alpha[y * width + x] > 16 { opaqueBorder += 1 }
        }

        if requestedMinY >= minY, requestedMinY <= maxY {
            for x in minX ... maxX { countOpaqueCropBorderPixel(x: x, y: requestedMinY) }
        }
        if requestedMaxY != requestedMinY, requestedMaxY >= minY, requestedMaxY <= maxY {
            for x in minX ... maxX { countOpaqueCropBorderPixel(x: x, y: requestedMaxY) }
        }
        if requestedMinX >= minX, requestedMinX <= maxX, minY <= maxY {
            let y0 = max(minY, requestedMinY + 1)
            let y1 = min(maxY, requestedMaxY - 1)
            if y0 <= y1 {
                for y in y0 ... y1 { countOpaqueCropBorderPixel(x: requestedMinX, y: y) }
            }
        }
        if requestedMaxX != requestedMinX, requestedMaxX >= minX, requestedMaxX <= maxX, minY <= maxY {
            let y0 = max(minY, requestedMinY + 1)
            let y1 = min(maxY, requestedMaxY - 1)
            if y0 <= y1 {
                for y in y0 ... y1 { countOpaqueCropBorderPixel(x: requestedMaxX, y: y) }
            }
        }

        let contaminationStride: Int = switch mode {
        case .full:
            width * height > 2_000_000 ? 2 : 1
        case .authoritativePolygon:
            width * height > 2_000_000 ? 4 : 2
        }
        for y in stride(from: minY, through: maxY, by: contaminationStride) {
            for x in stride(from: minX, through: maxX, by: contaminationStride) {
                let idx = y * width + x
                guard alpha[idx] < 8 else { continue }
                var nr = 0
                var ng = 0
                var nb = 0
                var ns = 0
                for yy in max(minY, y - 3) ... min(maxY, y + 3) {
                    for xx in max(minX, x - 3) ... min(maxX, x + 3) {
                        let n = yy * width + xx
                        guard alpha[n] > 192 else { continue }
                        let no = n * 4
                        nr += Int(rgba[no])
                        ng += Int(rgba[no + 1])
                        nb += Int(rgba[no + 2])
                        ns += 1
                    }
                }
                guard ns > 0 else { continue }
                fringeTransparent += 1
                let o = idx * 4
                let dr = Double(rgba[o]) - Double(nr) / Double(ns)
                let dg = Double(rgba[o + 1]) - Double(ng) / Double(ns)
                let db = Double(rgba[o + 2]) - Double(nb) / Double(ns)
                let distance = sqrt(dr * dr + dg * dg + db * db) / 441.7
                if distance > 0.24 { contaminated += 1 }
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
        let edgeCompleteness = max(0, 1 - Double(opaqueBorder) / Double(borderPixels))
        let backgroundSliverScore: Double = switch mode {
        case .full:
            self.opaqueBackgroundSliverScore(
                rgba: sourceRgba,
                alpha: alpha,
                width: width,
                height: height,
                alphaBox: alphaBounds
            )
        case .authoritativePolygon:
            self.fastAuthoritativePolygonBackgroundSliverScore(
                rgba: sourceRgba,
                alpha: alpha,
                width: width,
                height: height,
                alphaBox: alphaBounds
            )
        }
        let alphaMinX = max(0, Int(alphaBounds.minX))
        let alphaMinY = max(0, Int(alphaBounds.minY))
        let alphaMaxX = min(width - 1, Int(alphaBounds.maxX) - 1)
        let alphaMaxY = min(height - 1, Int(alphaBounds.maxY) - 1)
        var alphaPixels = 0
        var alphaBoxPixels = 0
        if alphaMinX <= alphaMaxX, alphaMinY <= alphaMaxY {
            for y in alphaMinY ... alphaMaxY {
                for x in alphaMinX ... alphaMaxX {
                    alphaBoxPixels += 1
                    if alpha[y * width + x] > 8 {
                        alphaPixels += 1
                    }
                }
            }
        }
        return CutoutMetrics(
            alphaBounds: alphaBounds,
            alphaBBoxAspect: alphaBounds.height > 0 ? alphaBounds.width / alphaBounds.height : 0,
            opaqueBackgroundPixelCount: opaqueBorder,
            backgroundSliverScore: backgroundSliverScore,
            rgbContaminationScore: fringeTransparent > 0 ? Double(contaminated) / Double(fringeTransparent) : 0,
            edgeCompletenessScore: edgeCompleteness,
            transparentBorderErrorPx: transparentBorderError,
            alphaFillRatio: alphaBoxPixels > 0 ? Double(alphaPixels) / Double(alphaBoxPixels) : 0
        )
    }

    private static func opaqueBackgroundSliverScore(
        rgba: [UInt8],
        alpha: [UInt8],
        width: Int,
        height: Int,
        alphaBox: CGRect
    ) -> Double {
        guard rgba.count == width * height * 4,
              alpha.count == width * height
        else { return 0 }

        let rawBackgroundSamples = self.outerBackgroundColorSamples(
            rgba: rgba,
            alpha: alpha,
            width: width,
            height: height,
            alphaBox: alphaBox
        )
        guard !rawBackgroundSamples.isEmpty else { return 0 }
        let innerEdgeSample = self.innerEdgeColorSample(
            rgba: rgba,
            alpha: alpha,
            width: width,
            height: height,
            alphaBox: alphaBox
        )
        let separatedBackgroundSamples = self.backgroundSamplesSeparatedFromCard(
            rawBackgroundSamples,
            innerEdgeSample: innerEdgeSample,
            allowTexturedFallback: true
        ).filter { self.looksLikeSceneBackground($0) && !self.looksLikeCardBorderSample($0) }
        let warmBackgroundSamples = separatedBackgroundSamples.filter { self.isWarmWoodSample($0) }
        let backgroundSamples = warmBackgroundSamples.isEmpty ? separatedBackgroundSamples : warmBackgroundSamples
        let rawSceneSamples = rawBackgroundSamples.filter {
            self.looksLikeSceneBackground($0) && !self.looksLikeCardBorderSample($0)
        }
        let rawWarmSceneSamples = rawSceneSamples.filter { self.isWarmWoodSample($0) }
        let strictSceneSamples = rawWarmSceneSamples.isEmpty ? rawSceneSamples : rawWarmSceneSamples
        let canvasSceneSample = self.canvasBackgroundSample(rgb: rgba, width: width, height: height).flatMap { sample -> ColorSample? in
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
                let distance = self.colorDistance(
                    pixel,
                    (bg.r, bg.g, bg.b)
                )
                let threshold = self.isWarmWoodSample(bg)
                    ? max(52, min(104, bg.meanDistance + 54))
                    : max(46, min(96, bg.meanDistance + 44))
                guard distance <= threshold else { return false }
                if self.isWarmWoodSample(bg), !self.isWarmWoodPixel(pixel) { return false }
                if self.looksLikeProtectedCardEdgePixel(pixel, against: bg) { return false }
                if let inner = innerEdgeSample {
                    let innerDistance = self.colorDistance(pixel, (inner.r, inner.g, inner.b))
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
                let distance = self.colorDistance(
                    pixel,
                    (bg.r, bg.g, bg.b)
                )
                let threshold = self.isWarmWoodSample(bg)
                    ? max(42, min(88, bg.meanDistance + 42))
                    : max(28, min(62, bg.meanDistance + 24))
                guard distance <= threshold else { return false }
                if self.isWarmWoodSample(bg), !self.isWarmWoodPixel(pixel) { return false }
                if self.looksLikeProtectedCardEdgePixel(pixel, against: bg) { return false }
                if let inner = innerEdgeSample {
                    let innerDistance = self.colorDistance(pixel, (inner.r, inner.g, inner.b))
                    let margin = max(8, min(24, bg.meanDistance * 0.30 + 8))
                    if innerDistance <= distance + margin { return false }
                }
                return true
            }
        }

        // A second, stricter read used only for quality gating. Cleanup needs
        // card-edge protection so it does not erase yellow/silver borders, but
        // the quality report must still catch a gross table patch that survived
        // inside the matte. This score routes uncertain assets to Studio Review
        // instead of silently approving a visually polluted 3D texture.
        func strictlyMatchesExteriorScene(_ idx: Int) -> Bool {
            let o = idx * 4
            return strictSceneSamples.contains { bg in
                let pixel = (Double(rgba[o]), Double(rgba[o + 1]), Double(rgba[o + 2]))
                let warm = self.isWarmWoodSample(bg)
                let distance = self.colorDistance(pixel, (bg.r, bg.g, bg.b))
                let threshold = warm
                    ? max(36, min(82, bg.meanDistance + 38))
                    : max(26, min(64, bg.meanDistance + 24))
                guard distance <= threshold else { return false }
                if warm {
                    guard self.isWarmWoodPixel(pixel) else { return false }
                    if self.looksLikeProtectedCardEdgePixel(pixel, against: bg) { return false }
                    if let inner = innerEdgeSample {
                        let innerDistance = self.colorDistance(pixel, (inner.r, inner.g, inner.b))
                        if innerDistance <= distance + 14 { return false }
                        if innerDistance < distance * 1.12 + 18 { return false }
                    }
                    return true
                }
                if self.looksLikeProtectedCardEdgePixel(pixel, against: bg) { return false }
                return true
            }
        }

        func matchesCanvasExteriorScene(_ idx: Int) -> Bool {
            guard let bg = canvasSceneSample else { return false }
            let o = idx * 4
            let pixel = (Double(rgba[o]), Double(rgba[o + 1]), Double(rgba[o + 2]))
            let distance = self.colorDistance(pixel, (bg.r, bg.g, bg.b))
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
        let scanStep = width * height > 2_000_000 ? 2 : 1
        let cornerBand = max(18, min(96, Int((CGFloat(min(width, height)) * 0.060).rounded())))
        func inCornerBand(_ x: Int, _ y: Int) -> Bool {
            let nearLeft = x - minX <= cornerBand
            let nearRight = maxX - x <= cornerBand
            let nearTop = y - minY <= cornerBand
            let nearBottom = maxY - y <= cornerBand
            return (nearLeft || nearRight) && (nearTop || nearBottom)
        }
        for y in stride(from: minY, through: maxY, by: scanStep) {
            for x in stride(from: minX, through: maxX, by: scanStep) where inVisibleEdgeBand(x, y) {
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

        for y in stride(from: minY, through: maxY, by: scanStep) {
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

        for x in stride(from: minX, through: maxX, by: scanStep) {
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
        let perimeterPixels = max(1, 2 * ((maxX - minX + 1) + (maxY - minY + 1)) / scanStep)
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

    private static func fastAuthoritativePolygonBackgroundSliverScore(
        rgba: [UInt8],
        alpha: [UInt8],
        width: Int,
        height: Int,
        alphaBox: CGRect
    ) -> Double {
        guard rgba.count == width * height * 4,
              alpha.count == width * height
        else { return 0 }

        let rawBackgroundSamples = self.outerBackgroundColorSamples(
            rgba: rgba,
            alpha: alpha,
            width: width,
            height: height,
            alphaBox: alphaBox
        )
        guard !rawBackgroundSamples.isEmpty else { return 0 }
        let innerEdgeSample = self.innerEdgeColorSample(
            rgba: rgba,
            alpha: alpha,
            width: width,
            height: height,
            alphaBox: alphaBox
        )
        let separated = self.backgroundSamplesSeparatedFromCard(
            rawBackgroundSamples,
            innerEdgeSample: innerEdgeSample,
            allowTexturedFallback: true
        ).filter { self.looksLikeSceneBackground($0) && !self.looksLikeCardBorderSample($0) }
        let warmSamples = separated.filter { self.isWarmWoodSample($0) }
        let backgroundSamples = Array((warmSamples.isEmpty ? separated : warmSamples).prefix(8))
        guard !backgroundSamples.isEmpty else { return 0 }

        let minX = max(0, Int(alphaBox.minX))
        let minY = max(0, Int(alphaBox.minY))
        let maxX = min(width - 1, Int(alphaBox.maxX) - 1)
        let maxY = min(height - 1, Int(alphaBox.maxY) - 1)
        guard minX <= maxX, minY <= maxY else { return 0 }

        let shortSide = max(1, min(maxX - minX + 1, maxY - minY + 1))
        let band = max(8, min(34, Int((CGFloat(shortSide) * 0.024).rounded())))
        let pixelCount = width * height
        let step = pixelCount > 2_000_000 ? 4 : 2

        func matchesExteriorBackground(_ idx: Int) -> Bool {
            let o = idx * 4
            let pixel = (Double(rgba[o]), Double(rgba[o + 1]), Double(rgba[o + 2]))
            return backgroundSamples.contains { bg in
                let distance = self.colorDistance(pixel, (bg.r, bg.g, bg.b))
                let threshold = self.isWarmWoodSample(bg)
                    ? max(38, min(82, bg.meanDistance + 38))
                    : max(28, min(62, bg.meanDistance + 24))
                guard distance <= threshold else { return false }
                if self.isWarmWoodSample(bg), !self.isWarmWoodPixel(pixel) { return false }
                if self.looksLikeProtectedCardEdgePixel(pixel, against: bg) { return false }
                if let inner = innerEdgeSample {
                    let innerDistance = self.colorDistance(pixel, (inner.r, inner.g, inner.b))
                    if innerDistance <= distance + 12 { return false }
                    if innerDistance < distance * 1.10 + 16 { return false }
                }
                return true
            }
        }

        var sampledOpaque = 0
        var backgroundLike = 0
        var runLike = 0
        let minRunDepth = max(3, min(8, Int((CGFloat(shortSide) * 0.0035).rounded())))

        for y in stride(from: minY, through: maxY, by: step) {
            var leftRun = 0
            var x = minX
            var scanned = 0
            while x <= maxX && scanned <= band {
                let idx = y * width + x
                if alpha[idx] > 192 {
                    sampledOpaque += 1
                    if matchesExteriorBackground(idx) {
                        backgroundLike += 1
                        leftRun += 1
                    } else {
                        break
                    }
                }
                x += step
                scanned += step
            }
            if leftRun >= minRunDepth { runLike += leftRun }

            var rightRun = 0
            x = maxX
            scanned = 0
            while x >= minX && scanned <= band {
                let idx = y * width + x
                if alpha[idx] > 192 {
                    sampledOpaque += 1
                    if matchesExteriorBackground(idx) {
                        backgroundLike += 1
                        rightRun += 1
                    } else {
                        break
                    }
                }
                x -= step
                scanned += step
            }
            if rightRun >= minRunDepth { runLike += rightRun }
        }

        for x in stride(from: minX, through: maxX, by: step) {
            var topRun = 0
            var y = minY
            var scanned = 0
            while y <= maxY && scanned <= band {
                let idx = y * width + x
                if alpha[idx] > 192 {
                    sampledOpaque += 1
                    if matchesExteriorBackground(idx) {
                        backgroundLike += 1
                        topRun += 1
                    } else {
                        break
                    }
                }
                y += step
                scanned += step
            }
            if topRun >= minRunDepth { runLike += topRun }

            var bottomRun = 0
            y = maxY
            scanned = 0
            while y >= minY && scanned <= band {
                let idx = y * width + x
                if alpha[idx] > 192 {
                    sampledOpaque += 1
                    if matchesExteriorBackground(idx) {
                        backgroundLike += 1
                        bottomRun += 1
                    } else {
                        break
                    }
                }
                y -= step
                scanned += step
            }
            if bottomRun >= minRunDepth { runLike += bottomRun }
        }

        guard sampledOpaque > 0 else { return 0 }
        let scatteredScore = Double(backgroundLike) / Double(sampledOpaque)
        let runScore = Double(runLike) / Double(sampledOpaque)
        return max(runScore, scatteredScore >= 0.08 ? scatteredScore * 0.30 : 0)
    }

    private static func outerBackgroundColorSamples(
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
                totalDistance += self.colorDistance(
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
        let edge = self.innerEdgeColorSample(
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
        // When an over-wide detector/manual matte covers the table all the way
        // to the rectified canvas edge, there may be no transparent pixels
        // outside alpha to sample. In that case, sample the outer canvas in
        // tiles as a candidate exterior, then let the normal scene/background
        // separation filters reject real card borders.
        let canvasBand = max(3, min(18, band / 3))
        func appendCanvasHorizontalSamples(ys: ClosedRange<Int>?) {
            let tileWidth = max(1, Int(ceil(Double(width) / Double(tileCount))))
            for start in stride(from: 0, through: width - 1, by: tileWidth) {
                let end = min(width - 1, start + tileWidth - 1)
                samples.append(sample(range(start, end, limit: width), ys, accept: { _ in true }))
            }
        }

        func appendCanvasVerticalSamples(xs: ClosedRange<Int>?) {
            let tileHeight = max(1, Int(ceil(Double(height) / Double(tileCount))))
            for start in stride(from: 0, through: height - 1, by: tileHeight) {
                let end = min(height - 1, start + tileHeight - 1)
                samples.append(sample(xs, range(start, end, limit: height), accept: { _ in true }))
            }
        }

        if minY <= 1 {
            appendCanvasHorizontalSamples(ys: range(0, canvasBand - 1, limit: height))
        }
        if maxY >= height - 2 {
            appendCanvasHorizontalSamples(ys: range(height - canvasBand, height - 1, limit: height))
        }
        if minX <= 1 {
            appendCanvasVerticalSamples(xs: range(0, canvasBand - 1, limit: width))
        }
        if maxX >= width - 2 {
            appendCanvasVerticalSamples(xs: range(width - canvasBand, width - 1, limit: width))
        }
        samples.removeAll { $0.count < 12 || $0.meanDistance > 74 }
        if interior.count >= 32 {
            samples.removeAll { candidate in
                let distance = self.colorDistance(
                    (candidate.r, candidate.g, candidate.b),
                    (interior.r, interior.g, interior.b)
                )
                let threshold = max(34, min(82, candidate.meanDistance + interior.meanDistance + 22))
                return distance < threshold
            }
        }
        if let edge, edge.count >= 24 {
            samples.removeAll { candidate in
                let distance = self.colorDistance(
                    (candidate.r, candidate.g, candidate.b),
                    (edge.r, edge.g, edge.b)
                )
                let threshold = max(30, min(70, candidate.meanDistance + edge.meanDistance + 18))
                return distance < threshold
            }
        }
        return samples
    }
}
