import Foundation
import UIKit

enum CardProcessingPipeline {
    static func process(_ capture: CaptureResult) -> ProcessedCardAsset {
        self.processLocal(capture)
    }

    static func processCloudPreferred(
        _ capture: CaptureResult,
        cloudService: CloudCardProcessingService? = CloudCardProcessingService.configured()
    ) async -> ProcessedCardAsset {
        guard let cloudService else {
            return await self.processLocalDetached(capture)
        }

        do {
            return try await cloudService.process(capture)
        } catch {
            return await self.processLocalDetached(capture)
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

    private static func processLocalDetached(_ capture: CaptureResult) async -> ProcessedCardAsset {
        await Task.detached(priority: .userInitiated) {
            self.processLocal(capture)
        }.value
    }

    private struct SideResult {
        let original: UIImage
        let texture: UIImage
        let cutout: CardMatteService.Cutout?
        let report: ProcessingQualityReport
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
        let rectification = reduction.rectification
        let texture = TextureEnhancer.viewerFaithful(rectification.image) ?? rectification.image
        let cutout = CardMatteService.makeCutout(
            from: texture,
            holderType: holderType,
            cornerRadiusFraction: rectification.cornerRadiusFraction,
            preciseCorners: rectification.preciseCorners,
            segmentationPolygon: rectification.alphaPolygon
        )

        let report = self.makeProcessingReport(
            rectification: rectification,
            cutout: cutout,
            reduction: reduction
        )
        let original = side.frames[safe: reduction.selectedFrameIndex]?.normalizedUp()
            ?? side.selectedFrame.normalizedUp()
            ?? side.frames.first?.normalizedUp()
            ?? texture

        return SideResult(original: original, texture: texture, cutout: cutout, report: report)
    }

    private static func makeProcessingReport(
        rectification: RectificationOutput,
        cutout: CardMatteService.Cutout?,
        reduction: GlareReductionResult
    ) -> ProcessingQualityReport {
        let size = rectification.image.size
        let aspect = size.height > 0 ? Double(size.width / size.height) : 0
        let skew = rectification.preciseCorners.map {
            Double(PerspectiveRectifier.skewDegrees($0))
        } ?? (rectification.usedCropFallback ? 90 : 0)

        let border = self.borderMetrics(
            rectified: rectification.image,
            cutout: cutout,
            preciseCorners: rectification.preciseCorners
        )
        let boundarySource = rectification.boundaryFit?.candidate?.source ?? "unknownBoundary"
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
            cornerRadiusFraction: Double(cutout?.cornerRadiusFraction ?? rectification.cornerRadiusFraction),
            aspect: aspect,
            cutoutSucceeded: cutout != nil,
            fallbackReason: rectification.usedCropFallback ? "cropFallback" : nil,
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
        case "mlSegOuterCard", "manualOuterCardSafe":
            return false
        default:
            return true
        }
    }

    private static func borderMetrics(
        rectified: UIImage,
        cutout: CardMatteService.Cutout?,
        preciseCorners: CardQuad?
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

        let rectSize = rectified.size
        let cutSize = cutout.image.size
        let expectedCardSize: CGSize
        if let box = preciseCorners?.boundingBox, box.width > 0, box.height > 0 {
            expectedCardSize = CGSize(
                width: rectSize.width * box.width,
                height: rectSize.height * box.height
            )
        } else {
            let height = rectSize.height / (1 + 2 * PerspectiveRectifier.gutterMargin)
            expectedCardSize = CGSize(
                width: height * PerspectiveRectifier.canonicalCardAspect,
                height: height
            )
        }
        let minimumCardHeight = expectedCardSize.height * 0.92
        let minimumCardWidth = expectedCardSize.width * 0.92

        let borderLoss = max(0, minimumCardWidth - cutSize.width, minimumCardHeight - cutSize.height)
        let sliver = max(0, cutSize.width - expectedCardSize.width - 12, cutSize.height - expectedCardSize.height - 12)
        let edgeScore = max(0, 1 - Double(borderLoss / 32))
        let sliverScore = max(
            min(1, Double(sliver / 32)),
            cutout.metrics.backgroundSliverScore,
            cutout.metrics.rgbContaminationScore
        )
        let alphaAspect = Double(cutout.metrics.alphaBBoxAspect)
        let aspectScore = alphaAspect > 0 ? max(0, 1 - abs(alphaAspect - Double(PerspectiveRectifier.canonicalCardAspect)) * 40) : 0
        let confidence = max(0, min(1, edgeScore * (1 - sliverScore) * aspectScore * cutout.metrics.edgeCompletenessScore))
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
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        guard indices.contains(index) else { return nil }
        return self[index]
    }
}
