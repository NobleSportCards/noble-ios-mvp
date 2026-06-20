import Foundation
import UIKit

struct CardProcessingProgressUpdate: Equatable {
    let fraction: Double
    let title: String
    let detail: String

    init(_ fraction: Double, _ title: String, detail: String) {
        self.fraction = min(1, max(0, fraction))
        self.title = title
        self.detail = detail
    }
}

enum CardProcessingPipeline {
    typealias ProgressHandler = (CardProcessingProgressUpdate) async -> Void
    private static let maxCleanRecoveredDetectorRGBContamination = 0.006
    private static let minimumCleanCutoutAlphaFillRatio = 0.985

    static func process(_ capture: CaptureResult) -> ProcessedCardAsset {
        self.processLocal(capture)
    }

    static func processCloudPreferred(
        _ capture: CaptureResult,
        cloudService: CloudCardProcessingService? = CloudCardProcessingService.configured(),
        progress: ProgressHandler? = nil
    ) async -> ProcessedCardAsset {
        await progress?(.init(
            0.04,
            "LOADING CAPTURE",
            detail: Self.captureDetail(capture)
        ))

        guard let cloudService else {
            return await self.processLocalDetached(capture, progress: progress)
        }

        do {
            await progress?(.init(
                0.12,
                "PREPARING SERVER PROCESSING",
                detail: Self.captureDetail(capture)
            ))
            let asset = try await cloudService.process(capture)
            await progress?(.init(
                0.72,
                "RECEIVED PROCESSED TEXTURES",
                detail: Self.assetDetail(asset)
            ))
            return asset
        } catch {
            await progress?(.init(
                0.16,
                "PROCESSING ON DEVICE",
                detail: "Using local reconstruction for this scan."
            ))
            return await self.processLocalDetached(capture, progress: progress)
        }
    }

    static func processLocal(_ capture: CaptureResult) -> ProcessedCardAsset {
        let front = self.processSide(
            capture.front,
            holderType: capture.holderType,
            liveQuadHint: capture.frontQuadHint,
            manualQuadHint: capture.frontManualQuadHint
        )

        let back = capture.back.map {
            self.processSide(
                $0,
                holderType: capture.holderType,
                liveQuadHint: $0.quadHint,
                manualQuadHint: capture.backManualQuadHint
            )
        }

        let diagnosticBundle = DiagnosticBundle(
            selectedFrameIndex: front.report.selectedFrameIndex,
            frontReport: front.report,
            backReport: back?.report,
            createdAt: .now
        )

        return ProcessedCardAsset(
            originalFront: front.original,
            rectifiedFront: front.texture,
            originalBack: back?.original,
            rectifiedBack: back?.texture,
            cutoutFront: front.cutout?.image,
            cutoutBack: back?.cutout?.image,
            cornerRadiusFraction: front.cutout?.cornerRadiusFraction ?? 0,
            frontReport: front.report,
            backReport: back?.report,
            diagnosticBundle: diagnosticBundle
        )
    }

    private static func processLocalDetached(
        _ capture: CaptureResult,
        progress: ProgressHandler?
    ) async -> ProcessedCardAsset {
        let priority = Task.currentPriority
        return await Task.detached(priority: priority) {
            await self.processLocalInstrumented(capture, progress: progress)
        }.value
    }

    private static func processLocalInstrumented(
        _ capture: CaptureResult,
        progress: ProgressHandler?
    ) async -> ProcessedCardAsset {
        let hasBack = capture.mode == .frontAndBack && capture.back != nil
        let frontSpan = hasBack ? 0.30 : 0.56
        let backSpan = 0.28

        let front = await self.processSide(
            capture.front,
            holderType: capture.holderType,
            liveQuadHint: capture.frontQuadHint,
            manualQuadHint: capture.frontManualQuadHint,
            progress: progress,
            sideName: "FRONT",
            start: 0.14,
            span: frontSpan
        )

        let back: SideResult?
        if let backOutput = capture.back {
            back = await self.processSide(
                backOutput,
                holderType: capture.holderType,
                liveQuadHint: backOutput.quadHint,
                manualQuadHint: capture.backManualQuadHint,
                progress: progress,
                sideName: "BACK",
                start: 0.46,
                span: backSpan
            )
        } else {
            back = nil
        }

        await progress?(.init(
            0.76,
            "CHECKING CARD EDGE",
            detail: Self.assetDetail(front: front, back: back)
        ))

        let diagnosticBundle = DiagnosticBundle(
            selectedFrameIndex: front.report.selectedFrameIndex,
            frontReport: front.report,
            backReport: back?.report,
            createdAt: .now
        )

        return ProcessedCardAsset(
            originalFront: front.original,
            rectifiedFront: front.texture,
            originalBack: back?.original,
            rectifiedBack: back?.texture,
            cutoutFront: front.cutout?.image,
            cutoutBack: back?.cutout?.image,
            cornerRadiusFraction: front.cutout?.cornerRadiusFraction ?? 0,
            frontReport: front.report,
            backReport: back?.report,
            diagnosticBundle: diagnosticBundle
        )
    }

    private struct SideResult {
        let original: UIImage
        let texture: UIImage
        let cutout: CardMatteService.Cutout?
        let report: ProcessingQualityReport
    }

    private struct CutoutDecision {
        let kept: CardMatteService.Cutout?
        let candidate: CardMatteService.Cutout?
    }

    private static func processSide(
        _ side: CaptureSideOutput,
        holderType: HolderType,
        liveQuadHint: CardQuad?,
        manualQuadHint: CardQuad?
    ) -> SideResult {
        let reduction = GlareReducer.compositeRectifiedWithReport(
            frames: side.frames,
            liveQuadHint: liveQuadHint,
            manualQuad: manualQuadHint,
            videoFieldOfView: side.videoFieldOfView
        )
        let rectification = self.refineRectificationWithRectifiedSegmentationIfAvailable(
            rectification: reduction.rectification
        )
        let texture = TextureEnhancer.viewerFaithful(rectification.image) ?? rectification.image
        let cutoutDecision = self.makeCutoutDecision(from: texture, holderType: holderType, rectification: rectification)
        let cutout = cutoutDecision.kept

        let report = self.makeProcessingReport(
            rectification: rectification,
            cutout: cutout,
            diagnosticCutout: cutoutDecision.candidate,
            reduction: reduction
        )
        let original = side.frames[safe: reduction.selectedFrameIndex]?.normalizedUp()
            ?? side.selectedFrame.normalizedUp()
            ?? side.frames.first?.normalizedUp()
            ?? texture

        return SideResult(original: original, texture: texture, cutout: cutout, report: report)
    }

    private static func processSide(
        _ side: CaptureSideOutput,
        holderType: HolderType,
        liveQuadHint: CardQuad?,
        manualQuadHint: CardQuad?,
        progress: ProgressHandler?,
        sideName: String,
        start: Double,
        span: Double
    ) async -> SideResult {
        func stage(_ offset: Double, _ title: String, detail: String) async {
            await progress?(.init(start + span * offset, title, detail: detail))
        }

        await stage(
            0,
            side.frames.count == 1 ? "ALIGNING \(sideName) IMAGE" : "ALIGNING \(sideName) FRAMES",
            detail: self.frameDetail(count: side.frames.count, sideName: sideName)
        )
        let reduction = GlareReducer.compositeRectifiedWithReport(
            frames: side.frames,
            liveQuadHint: liveQuadHint,
            manualQuad: manualQuadHint,
            videoFieldOfView: side.videoFieldOfView
        )
        let rectification = self.refineRectificationWithRectifiedSegmentationIfAvailable(
            rectification: reduction.rectification
        )

        await stage(
            0.46,
            "REBUILDING \(sideName) GEOMETRY",
            detail: self.selectedFrameDetail(
                selectedIndex: reduction.selectedFrameIndex,
                count: side.frames.count
            )
        )
        let texture = TextureEnhancer.viewerFaithful(rectification.image) ?? rectification.image

        await stage(
            0.68,
            "PREPARING \(sideName) TEXTURE",
            detail: "\(Int(texture.size.width.rounded())) x \(Int(texture.size.height.rounded())) texture prepared."
        )

        await stage(
            0.72,
            "REFINING \(sideName) EDGE",
            detail: "Building the transparent preview from the detected outer border."
        )
        let cutoutDecision = self.makeCutoutDecision(from: texture, holderType: holderType, rectification: rectification)
        let cutout = cutoutDecision.kept

        await stage(
            0.88,
            "CHECKING \(sideName) CUTOUT",
            detail: cutout == nil ? "Cutout needs review before saving." : "Transparent preview is ready."
        )
        let report = self.makeProcessingReport(
            rectification: rectification,
            cutout: cutout,
            diagnosticCutout: cutoutDecision.candidate,
            reduction: reduction
        )
        let original = side.frames[safe: reduction.selectedFrameIndex]?.normalizedUp()
            ?? side.selectedFrame.normalizedUp()
            ?? side.frames.first?.normalizedUp()
            ?? texture

        await stage(
            1,
            "\(sideName) READY",
            detail: cutout == nil ? "Review the detected card edge." : "Card edge and texture prepared."
        )

        return SideResult(original: original, texture: texture, cutout: cutout, report: report)
    }

    private static func refineRectificationWithRectifiedSegmentationIfAvailable(
        rectification: RectificationOutput
    ) -> RectificationOutput {
        let source = rectification.boundaryFit?.candidate?.source ?? "unknownBoundary"
        guard self.boundaryRequiresReview(source),
              let segmented = PerspectiveRectifier.rectifiedSegmentationOutput(from: rectification.image)
        else {
            return rectification
        }
        return segmented
    }

    private static func frameDetail(count: Int, sideName: String) -> String {
        let side = sideName.lowercased()
        return count == 1
            ? "Preparing the captured \(side) image."
            : "Preparing \(count) captured \(side) frames."
    }

    private static func selectedFrameDetail(selectedIndex: Int, count: Int) -> String {
        count == 1
            ? "Using the captured image."
            : "Selected frame \(selectedIndex + 1) of \(max(1, count))."
    }

    private static func captureDetail(_ capture: CaptureResult) -> String {
        let front = self.frameLabel(count: capture.front.frames.count, side: "Front")
        let back = capture.back.map { " · \(self.frameLabel(count: $0.frames.count, side: "Back"))" } ?? ""
        return "\(front)\(back)."
    }

    private static func frameLabel(count: Int, side: String) -> String {
        count == 1 ? "\(side) 1 image" : "\(side) \(count) frames"
    }

    private static func assetDetail(_ asset: ProcessedCardAsset) -> String {
        let frontSize = "\(Int(asset.rectifiedFront.size.width.rounded())) x \(Int(asset.rectifiedFront.size.height.rounded()))"
        if let back = asset.rectifiedBack {
            let backSize = "\(Int(back.size.width.rounded())) x \(Int(back.size.height.rounded()))"
            return "Front \(frontSize) · Back \(backSize)."
        }
        return "Front \(frontSize)."
    }

    private static func assetDetail(front: SideResult, back: SideResult?) -> String {
        let frontSize = "\(Int(front.texture.size.width.rounded())) x \(Int(front.texture.size.height.rounded()))"
        if let back {
            let backSize = "\(Int(back.texture.size.width.rounded())) x \(Int(back.texture.size.height.rounded()))"
            return "Front \(frontSize) · Back \(backSize)."
        }
        return "Front \(frontSize)."
    }

    private static func makeCutout(
        from texture: UIImage,
        holderType: HolderType,
        rectification: RectificationOutput
    ) -> CardMatteService.Cutout? {
        self.makeCutoutDecision(from: texture, holderType: holderType, rectification: rectification).kept
    }

    private static func makeCutoutDecision(
        from texture: UIImage,
        holderType: HolderType,
        rectification: RectificationOutput
    ) -> CutoutDecision {
        let boundarySource = rectification.boundaryFit?.candidate?.source ?? "unknownBoundary"
        if boundarySource == "opencvOuterCard",
           let trusted = CardMatteService.makeTrustedRectifiedCutout(
               from: texture,
               cornerRadiusFraction: rectification.cornerRadiusFraction
           )
        {
            return CutoutDecision(kept: trusted, candidate: trusted)
        }

        guard let cutout = CardMatteService.makeCutout(
            from: texture,
            holderType: holderType,
            cornerRadiusFraction: rectification.cornerRadiusFraction,
            preciseCorners: rectification.preciseCorners,
            segmentationPolygon: rectification.alphaPolygon,
            boundaryRefinement: .interactive
        ) else { return CutoutDecision(kept: nil, candidate: nil) }

        let keep = self.shouldKeepCutout(
            cutout,
            boundarySource: boundarySource,
            rectifiedSize: self.pixelSize(of: texture),
            preciseCorners: rectification.preciseCorners
        )
        return CutoutDecision(kept: keep ? cutout : nil, candidate: cutout)
    }

    struct CutoutKeepDiagnostics: Equatable {
        let cutoutSize: CGSize
        let expectedCardSize: CGSize?
        let oversizePx: CGFloat
        let oversizeTolerancePx: CGFloat
        let oversizeScore: Double
        let cleanRecoveredDetectorBoundary: Bool
        let keep: Bool
    }

    static func shouldKeepCutout(
        _ cutout: CardMatteService.Cutout,
        boundarySource: String,
        rectifiedSize: CGSize? = nil,
        preciseCorners: CardQuad? = nil
    ) -> Bool {
        return self.cutoutKeepDiagnostics(
            cutout,
            boundarySource: boundarySource,
            rectifiedSize: rectifiedSize,
            preciseCorners: preciseCorners
        ).keep
    }

    static func cutoutKeepDiagnostics(
        _ cutout: CardMatteService.Cutout,
        boundarySource: String,
        rectifiedSize: CGSize? = nil,
        preciseCorners: CardQuad? = nil
    ) -> CutoutKeepDiagnostics {
        let metrics = cutout.metrics
        let cutoutSize = self.pixelSize(of: cutout.image)
        let boundaryReviewRequired = self.boundaryRequiresReview(boundarySource)
        let cleanRecoveredDetectorBoundary = self.isCleanRecoveredDetectorBoundary(
            boundarySource: boundarySource,
            metrics: metrics,
            rectifiedSize: rectifiedSize
        )
        let expectedSize: CGSize?
        let oversizeTolerance: CGFloat
        let oversizePx: CGFloat
        if let rectifiedSize {
            let expected = self.expectedCardSize(
                rectifiedSize: rectifiedSize,
                preciseCorners: preciseCorners
            )
            expectedSize = expected
            let rawOversize = max(
                0,
                cutoutSize.width - expected.width,
                cutoutSize.height - expected.height
            )
            oversizeTolerance = cleanRecoveredDetectorBoundary
                ? max(12, rawOversize + 1)
                : 12
            oversizePx = max(0, rawOversize - oversizeTolerance)
        } else {
            expectedSize = nil
            oversizeTolerance = 12
            oversizePx = 0
        }
        let oversizeScore = boundaryReviewRequired ? min(1, Double(oversizePx / 32)) : 0
        let keep = metrics.backgroundSliverScore <= ProcessingQualityReport.retakeBackgroundSliverScore
            && metrics.rgbContaminationScore <= ProcessingQualityReport.retakeRGBContaminationScore
            && metrics.transparentBorderErrorPx <= ProcessingQualityReport.retakeTransparentBorderErrorPx
            && metrics.opaqueBackgroundPixelCount <= ProcessingQualityReport.retakeOpaqueBackgroundPixelCount
            && metrics.alphaFillRatio >= self.minimumCleanCutoutAlphaFillRatio
            && oversizeScore <= ProcessingQualityReport.retakeBackgroundSliverScore
        return CutoutKeepDiagnostics(
            cutoutSize: cutoutSize,
            expectedCardSize: expectedSize,
            oversizePx: oversizePx,
            oversizeTolerancePx: oversizeTolerance,
            oversizeScore: oversizeScore,
            cleanRecoveredDetectorBoundary: cleanRecoveredDetectorBoundary,
            keep: keep
        )
    }

    private static func makeProcessingReport(
        rectification: RectificationOutput,
        cutout: CardMatteService.Cutout?,
        diagnosticCutout: CardMatteService.Cutout? = nil,
        reduction: GlareReductionResult
    ) -> ProcessingQualityReport {
        let size = rectification.image.size
        let aspect = size.height > 0 ? Double(size.width / size.height) : 0
        let skew = rectification.preciseCorners.map {
            Double(PerspectiveRectifier.skewDegrees($0))
        } ?? (rectification.usedCropFallback ? 90 : 0)

        let boundarySource = rectification.boundaryFit?.candidate?.source ?? "unknownBoundary"
        let measuredCutout = cutout ?? diagnosticCutout
        let border = self.borderMetrics(
            rectified: rectification.image,
            cutout: measuredCutout,
            preciseCorners: rectification.preciseCorners,
            boundarySource: boundarySource
        )
        let boundaryReviewRequired = self.boundaryRequiresReview(boundarySource)
        let manualRescue = skew > 0.75
            || boundaryReviewRequired
            || border.borderLossPx > ProcessingQualityReport.rescueBorderLossPx
            || border.transparentBorderErrorPx > ProcessingQualityReport.rescueTransparentBorderErrorPx
            || border.edgeCompletenessScore < 0.985
            || border.backgroundSliverScore > ProcessingQualityReport.rescueBackgroundSliverScore
            || border.opaqueBackgroundPixelCount > ProcessingQualityReport.rescueOpaqueBackgroundPixelCount
            || border.rgbContaminationScore > ProcessingQualityReport.rescueRGBContaminationScore
            || (border.alphaBBoxAspect > 0 && !(0.706 ... 0.726).contains(border.alphaBBoxAspect))
            || cutout == nil

        let retakeReason: String? = if rectification.usedCropFallback {
            "cropFallback"
        } else if reduction.ghostingScore > 0.08 {
            "ghosting"
        } else if reduction.frameSharpness < 0.00025 {
            "blur"
        } else if border.borderLossPx > ProcessingQualityReport.retakeBorderLossPx {
            "borderLoss"
        } else if border.transparentBorderErrorPx > ProcessingQualityReport.retakeTransparentBorderErrorPx {
            "transparentBorderError"
        } else if border.backgroundSliverScore > ProcessingQualityReport.retakeBackgroundSliverScore {
            "backgroundSliver"
        } else if border.opaqueBackgroundPixelCount > ProcessingQualityReport.retakeOpaqueBackgroundPixelCount {
            "opaqueBackground"
        } else if border.rgbContaminationScore > ProcessingQualityReport.retakeRGBContaminationScore {
            "rgbContamination"
        } else if border.frontBackLeakScore > ProcessingQualityReport.retakeFrontBackLeakScore {
            "frontBackLeak"
        } else {
            nil
        }

        let frameSource = reduction.mergeUsed ? "bestFrame+homographyMerge" : "bestFrame"

        return ProcessingQualityReport(
            usedCropFallback: rectification.usedCropFallback,
            skewDegrees: skew,
            cornerRadiusFraction: Double(
                cutout?.cornerRadiusFraction
                    ?? diagnosticCutout?.cornerRadiusFraction
                    ?? rectification.cornerRadiusFraction
            ),
            aspect: aspect,
            cutoutSucceeded: cutout != nil,
            fallbackReason: self.fallbackReason(
                usedCropFallback: rectification.usedCropFallback,
                boundaryReviewRequired: boundaryReviewRequired,
                boundarySource: boundarySource
            ),
            candidateSource: "\(boundarySource)|\(frameSource)",
            candidateScore: reduction.candidateScore,
            manualRescueRequired: manualRescue,
            retakeReason: retakeReason,
            textureWidth: Int(size.width.rounded()),
            textureHeight: Int(size.height.rounded()),
            borderLossPx: border.borderLossPx,
            transparentBorderErrorPx: border.transparentBorderErrorPx,
            selectedFrameIndex: reduction.selectedFrameIndex,
            frameSharpness: reduction.frameSharpness,
            homographyResidual: reduction.homographyResidual,
            mergeUsed: reduction.mergeUsed,
            mergeRejectedFrameCount: reduction.mergeRejectedFrameCount,
            edgePreservationScore: border.edgePreservationScore,
            backgroundSliverScore: border.backgroundSliverScore,
            outerBoundaryConfidence: border.outerBoundaryConfidence,
            ghostingScore: reduction.ghostingScore,
            edgeCompletenessScore: border.edgeCompletenessScore,
            opaqueBackgroundPixelCount: border.opaqueBackgroundPixelCount,
            rgbContaminationScore: border.rgbContaminationScore,
            alphaBBoxAspect: border.alphaBBoxAspect,
            frontBackLeakScore: border.frontBackLeakScore
        )
    }

    static func boundaryRequiresReview(_ source: String) -> Bool {
        switch source {
        case "mlSegOuterCard", "mlSegRectifiedOuterCard", "manualOuterCardSafe":
            return false
        default:
            return true
        }
    }

    static func fallbackReason(
        usedCropFallback: Bool,
        boundaryReviewRequired: Bool,
        boundarySource: String
    ) -> String? {
        if usedCropFallback { return "cropFallback" }
        if boundaryReviewRequired { return "boundaryReview:\(boundarySource)" }
        return nil
    }

    private static func borderMetrics(
        rectified: UIImage,
        cutout: CardMatteService.Cutout?,
        preciseCorners: CardQuad?,
        boundarySource: String
    ) -> (
        borderLossPx: Double,
        transparentBorderErrorPx: Double,
        edgePreservationScore: Double,
        backgroundSliverScore: Double,
        outerBoundaryConfidence: Double,
        edgeCompletenessScore: Double,
        opaqueBackgroundPixelCount: Int,
        rgbContaminationScore: Double,
        alphaBBoxAspect: Double,
        frontBackLeakScore: Double
    ) {
        guard let cutout else {
            return (999, 999, 0, 1, 0, 0, 999, 1, 0, 0)
        }

        let rectSize = self.pixelSize(of: rectified)
        let cutSize = self.pixelSize(of: cutout.image)
        let expectedCardSize = self.expectedCardSize(
            rectifiedSize: rectSize,
            preciseCorners: preciseCorners
        )
        let minimumCardHeight = expectedCardSize.height * 0.92
        let minimumCardWidth = expectedCardSize.width * 0.92

        let borderLoss = max(0, minimumCardWidth - cutSize.width, minimumCardHeight - cutSize.height)
        let keepDiagnostics = self.cutoutKeepDiagnostics(
            cutout,
            boundarySource: boundarySource,
            rectifiedSize: rectSize,
            preciseCorners: preciseCorners
        )
        let boundaryReviewRequired = self.boundaryRequiresReview(boundarySource)
        let sliver = boundaryReviewRequired ? keepDiagnostics.oversizePx : 0
        let edgeScore = max(0, 1 - Double(borderLoss / 32))
        let sliverScore = max(min(1, Double(sliver / 32)), cutout.metrics.backgroundSliverScore)
        let contaminationScore = cutout.metrics.rgbContaminationScore
        let alphaAspect = Double(cutout.metrics.alphaBBoxAspect)
        let aspectScore = alphaAspect > 0 ? max(0, 1 - abs(alphaAspect - Double(PerspectiveRectifier.canonicalCardAspect)) * 40) : 0
        let confidencePenalty = max(sliverScore, contaminationScore)
        let confidence = max(
            0,
            min(1, edgeScore * (1 - confidencePenalty) * aspectScore * cutout.metrics.edgeCompletenessScore)
        )
        return (
            Double(borderLoss),
            max(Double(sliver), Double(cutout.metrics.transparentBorderErrorPx)),
            edgeScore,
            sliverScore,
            confidence,
            cutout.metrics.edgeCompletenessScore,
            cutout.metrics.opaqueBackgroundPixelCount,
            cutout.metrics.rgbContaminationScore,
            alphaAspect,
            0
        )
    }

    private static func pixelSize(of image: UIImage) -> CGSize {
        if let cg = image.cgImage {
            return CGSize(width: cg.width, height: cg.height)
        }
        return CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
    }

    private static func isCleanRecoveredDetectorBoundary(
        boundarySource: String,
        metrics: CardMatteService.CutoutMetrics,
        rectifiedSize: CGSize?
    ) -> Bool {
        guard boundarySource == "mlDetectorEdgeRefinedOuterCard",
              let rectifiedSize,
              rectifiedSize.width > 0,
              rectifiedSize.height > 0,
              (0.706 ... 0.726).contains(metrics.alphaBBoxAspect),
              metrics.backgroundSliverScore <= ProcessingQualityReport.rescueBackgroundSliverScore,
              metrics.rgbContaminationScore <= self.maxCleanRecoveredDetectorRGBContamination,
              metrics.transparentBorderErrorPx <= 0.5,
              metrics.opaqueBackgroundPixelCount == 0,
              metrics.alphaFillRatio >= self.minimumCleanCutoutAlphaFillRatio,
              metrics.edgeCompletenessScore >= 0.995
        else { return false }

        let alphaBounds = metrics.alphaBounds
        guard alphaBounds.width > 0, alphaBounds.height > 0 else { return false }
        let minCanvasInset = min(
            alphaBounds.minX,
            alphaBounds.minY,
            rectifiedSize.width - alphaBounds.maxX,
            rectifiedSize.height - alphaBounds.maxY
        )
        return minCanvasInset >= 1
            && alphaBounds.width <= rectifiedSize.width * 0.965
            && alphaBounds.height <= rectifiedSize.height * 0.965
    }

    private static func expectedCardSize(
        rectifiedSize: CGSize,
        preciseCorners: CardQuad?
    ) -> CGSize {
        if let box = preciseCorners?.boundingBox, box.width > 0, box.height > 0 {
            return CGSize(
                width: rectifiedSize.width * box.width,
                height: rectifiedSize.height * box.height
            )
        }

        let height = rectifiedSize.height / (1 + 2 * PerspectiveRectifier.gutterMargin)
        return CGSize(
            width: height * PerspectiveRectifier.canonicalCardAspect,
            height: height
        )
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        guard indices.contains(index) else { return nil }
        return self[index]
    }
}
