@testable import Noble
import UIKit
import XCTest

final class QualityGateTests: XCTestCase {
    // MARK: — Gray stats math

    func testUniformMidGrayStats() throws {
        let w = 32, h = 32
        let gray = [UInt8](repeating: 128, count: w * h)
        let stats = CaptureQualityGate.stats(gray: gray, width: w, height: h)
        XCTAssertNotNil(stats)
        XCTAssertEqual(try XCTUnwrap(stats?.mean), 128.0 / 255.0, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(stats?.clippedFraction), 0, accuracy: 0.0001)
        // Perfectly flat image → zero Laplacian variance (blurry by definition).
        XCTAssertEqual(try XCTUnwrap(stats?.laplacianVariance), 0, accuracy: 1e-9)
    }

    func testClippedHighlightsAreCounted() throws {
        let w = 16, h = 16
        var gray = [UInt8](repeating: 100, count: w * h)
        // Blow out 25% of pixels.
        for i in 0 ..< (w * h / 4) {
            gray[i] = 255
        }
        let stats = CaptureQualityGate.stats(gray: gray, width: w, height: h)
        XCTAssertEqual(try XCTUnwrap(stats?.clippedFraction), 0.25, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(stats?.glareFraction), 0.25, accuracy: 0.001)
    }

    func testCheckerboardIsSharp() throws {
        // High-frequency detail → large Laplacian variance.
        let w = 32, h = 32
        var gray = [UInt8](repeating: 0, count: w * h)
        for y in 0 ..< h {
            for x in 0 ..< w {
                gray[y * w + x] = (x + y).isMultiple(of: 2) ? 255 : 0
            }
        }
        let stats = CaptureQualityGate.stats(gray: gray, width: w, height: h)
        XCTAssertGreaterThan(try XCTUnwrap(stats?.laplacianVariance), 0.5)
    }

    func testTooSmallBufferRejected() {
        XCTAssertNil(CaptureQualityGate.stats(gray: [1, 2, 3], width: 1, height: 3))
    }

    // MARK: — Verdict hints

    func testVerdictHintPriority() {
        var verdict = QualityVerdict()
        XCTAssertEqual(verdict.hint, "MOVE CLOSER · FILL THE FRAME")
        verdict.framing = true
        XCTAssertEqual(verdict.hint, "FIND BRIGHTER · EVEN LIGHT")
        verdict.lighting = true
        XCTAssertEqual(verdict.hint, "HOLD PHONE FLAT OVER CARD")
        verdict.angle = true
        XCTAssertEqual(verdict.hint, "HOLD STEADY · FOCUSING")
        verdict.focus = true
        XCTAssertNil(verdict.hint)
        XCTAssertTrue(verdict.allPass)
    }

    func testQualityReportAdaptiveBurst() {
        var report = CaptureQualityReport(
            blurScore: 0.002,
            meanLuma: 0.5,
            clippedFraction: 0.01,
            glareRatio: 0.01,
            fillRatio: 0.45,
            angleDeviationDegrees: 2,
            cornerConfidence: 0.9,
            skewDegrees: 0.2,
            state: .accepted
        )
        XCTAssertTrue(report.allLiveGatesPass)
        XCTAssertEqual(report.recommendedBurstCount, 3)

        report.glareRatio = 0.06
        XCTAssertEqual(report.recommendedBurstCount, 5)
        XCTAssertTrue(report.glarePass)

        report.glareRatio = 0.09
        XCTAssertFalse(report.glarePass)
        XCTAssertEqual(report.hint, "TILT AWAY FROM GLARE")
    }

    func testQualityReportHighFillAsksForMoreBorder() {
        let report = CaptureQualityReport(
            blurScore: 0.002,
            meanLuma: 0.5,
            clippedFraction: 0.01,
            glareRatio: 0.01,
            fillRatio: 0.78,
            angleDeviationDegrees: 2,
            cornerConfidence: 0.9,
            skewDegrees: 0.2,
            state: .searching
        )

        XCTAssertFalse(report.framingPass)
        XCTAssertEqual(report.hint, "MOVE FARTHER · LEAVE BORDER")
    }

    func testQualityReportKeepsExtraCaptureBreathingRoom() {
        let report = CaptureQualityReport(
            blurScore: 0.002,
            meanLuma: 0.5,
            clippedFraction: 0.01,
            glareRatio: 0.01,
            fillRatio: 0.68,
            angleDeviationDegrees: 2,
            cornerConfidence: 0.9,
            skewDegrees: 0.2,
            state: .searching
        )

        XCTAssertFalse(report.framingPass)
        XCTAssertEqual(report.hint, "MOVE FARTHER · LEAVE BORDER")
    }

    func testProcessingReportAcceptanceState() {
        var report = ProcessingQualityReport(
            usedCropFallback: false,
            skewDegrees: 0.4,
            cornerRadiusFraction: 0.05,
            aspect: 0.716,
            cutoutSucceeded: true,
            fallbackReason: nil
        )
        XCTAssertEqual(report.acceptanceState, .accepted)
        report.skewDegrees = 1.0
        XCTAssertEqual(report.acceptanceState, .needsRescue)
        report.skewDegrees = 2.5
        XCTAssertEqual(report.acceptanceState, .needsRetake)
        report.skewDegrees = 0.4
        report.cutoutSucceeded = false
        XCTAssertEqual(report.acceptanceState, .needsRescue)
        report.usedCropFallback = true
        XCTAssertEqual(report.acceptanceState, .needsRetake)
    }

    func testProcessingReportRejectsGhostedMerge() {
        var report = ProcessingQualityReport(
            usedCropFallback: false,
            skewDegrees: 0.2,
            cornerRadiusFraction: 0.05,
            aspect: 0.716,
            cutoutSucceeded: true,
            fallbackReason: nil,
            ghostingScore: 0.12
        )
        XCTAssertEqual(report.acceptanceState, .needsRetake)

        report.ghostingScore = 0.01
        report.borderLossPx = 8
        XCTAssertEqual(report.acceptanceState, .needsRescue)
        report.borderLossPx = 8.1
        XCTAssertEqual(report.acceptanceState, .needsRetake)
    }

    func testProcessingReportRejectsVisibleBackgroundSliver() {
        var report = ProcessingQualityReport(
            usedCropFallback: false,
            skewDegrees: 0.2,
            cornerRadiusFraction: 0.05,
            aspect: 63.0 / 88.0,
            cutoutSucceeded: true,
            fallbackReason: nil,
            edgeCompletenessScore: 0.99,
            opaqueBackgroundPixelCount: 0,
            rgbContaminationScore: 0.010,
            alphaBBoxAspect: 63.0 / 88.0
        )
        XCTAssertEqual(report.acceptanceState, .accepted)

        report.backgroundSliverScore = 0.003
        XCTAssertEqual(report.acceptanceState, .needsRescue)
        report.backgroundSliverScore = 0.021
        XCTAssertEqual(report.acceptanceState, .needsRetake)
        report.backgroundSliverScore = 0

        report.rgbContaminationScore = 0.013
        XCTAssertEqual(report.acceptanceState, .needsRescue)
        report.rgbContaminationScore = 0.061
        XCTAssertEqual(report.acceptanceState, .needsRetake)
        report.rgbContaminationScore = 0

        report.opaqueBackgroundPixelCount = 5
        XCTAssertEqual(report.acceptanceState, .needsRescue)
        report.opaqueBackgroundPixelCount = 33
        XCTAssertEqual(report.acceptanceState, .needsRetake)
    }

    func testOnlyTrueSegmentationOrRefinedManualBoundaryAvoidsManualRescue() {
        XCTAssertFalse(CardProcessingPipeline.boundaryRequiresReview("mlSegOuterCard"))
        XCTAssertFalse(CardProcessingPipeline.boundaryRequiresReview("mlSegRectifiedOuterCard"))
        XCTAssertFalse(CardProcessingPipeline.boundaryRequiresReview("manualOuterCardSafe"))

        XCTAssertTrue(CardProcessingPipeline.boundaryRequiresReview("manualOuterCard"))
        XCTAssertTrue(CardProcessingPipeline.boundaryRequiresReview("unknownBoundary"))
        XCTAssertTrue(CardProcessingPipeline.boundaryRequiresReview("twoPassOuterCard"))
        XCTAssertTrue(CardProcessingPipeline.boundaryRequiresReview("refinedCompositeOuterCard"))
        XCTAssertTrue(CardProcessingPipeline.boundaryRequiresReview("opencvOuterCard"))
        XCTAssertTrue(CardProcessingPipeline.boundaryRequiresReview("fallbackOuterCard"))
        XCTAssertTrue(CardProcessingPipeline.boundaryRequiresReview("mlDetectorEdgeRefinedOuterCard"))
        XCTAssertTrue(CardProcessingPipeline.boundaryRequiresReview("mlROIRefinedOuterCard"))
        XCTAssertTrue(CardProcessingPipeline.boundaryRequiresReview("mlBoxSeedRefinedOuterCard"))
        XCTAssertTrue(CardProcessingPipeline.boundaryRequiresReview("mlBoxSeedOnly"))
        XCTAssertTrue(CardProcessingPipeline.boundaryRequiresReview("opencvOuterCardConservative"))
        XCTAssertTrue(CardProcessingPipeline.boundaryRequiresReview("visionOuterCardConservative"))
        XCTAssertTrue(CardProcessingPipeline.boundaryRequiresReview("visionForegroundOuterCard"))
    }

    func testUnsafeNonAuthoritativeCutoutIsNotKeptFor3DPreview() {
        let unsafeMetrics = CardMatteService.CutoutMetrics(
            alphaBounds: CGRect(x: 0, y: 0, width: 100, height: 140),
            alphaBBoxAspect: 63.0 / 88.0,
            opaqueBackgroundPixelCount: 0,
            backgroundSliverScore: ProcessingQualityReport.retakeBackgroundSliverScore + 0.01,
            rgbContaminationScore: 0,
            edgeCompletenessScore: 1,
            transparentBorderErrorPx: 0
        )
        let cutout = CardMatteService.Cutout(
            image: UIImage(),
            cornerRadiusFraction: 0.04,
            metrics: unsafeMetrics
        )

        XCTAssertFalse(
            CardProcessingPipeline.shouldKeepCutout(cutout, boundarySource: "mlROIRefinedOuterCard"),
            "A non-authoritative ROI/fallback cutout that already looks like table sliver must not feed the 3D preview."
        )
        XCTAssertFalse(
            CardProcessingPipeline.shouldKeepCutout(cutout, boundarySource: "mlSegOuterCard"),
            "True segmentation is geometry authority, but a hard background failure must not feed the 3D preview."
        )

        let oversizedCutout = CardMatteService.Cutout(
            image: UIImage.makeSolidForQualityGateTests(size: CGSize(width: 1503, height: 2100)),
            cornerRadiusFraction: 0.04,
            metrics: CardMatteService.CutoutMetrics(
                alphaBounds: CGRect(x: 0, y: 0, width: 1503, height: 2100),
                alphaBBoxAspect: 63.0 / 88.0,
                opaqueBackgroundPixelCount: 0,
                backgroundSliverScore: 0,
                rgbContaminationScore: 0,
                edgeCompletenessScore: 1,
                transparentBorderErrorPx: 0
            )
        )

        XCTAssertFalse(
            CardProcessingPipeline.shouldKeepCutout(
                oversizedCutout,
                boundarySource: "mlROIRefinedOuterCard",
                rectifiedSize: CGSize(width: 1503, height: 2100)
            ),
            "A non-authoritative cutout that fills the whole rectified frame is likely table/background, not a safe card matte."
        )
        XCTAssertTrue(
            CardProcessingPipeline.shouldKeepCutout(
                oversizedCutout,
                boundarySource: "mlSegOuterCard",
                rectifiedSize: CGSize(width: 1503, height: 2100)
            ),
            "A clean authoritative segmenter matte may ignore geometric oversize because the mask, not bbox size, is crop authority."
        )

        let slightlyOversizedCutout = CardMatteService.Cutout(
            image: UIImage.makeSolidForQualityGateTests(size: CGSize(width: 918, height: 1260)),
            cornerRadiusFraction: 0.04,
            metrics: CardMatteService.CutoutMetrics(
                alphaBounds: CGRect(x: 0, y: 0, width: 918, height: 1260),
                alphaBBoxAspect: 63.0 / 88.0,
                opaqueBackgroundPixelCount: 0,
                backgroundSliverScore: 0,
                rgbContaminationScore: 0,
                edgeCompletenessScore: 1,
                transparentBorderErrorPx: 0
            )
        )
        let expectedCardBox = CardQuad(
            topLeft: CGPoint(x: 0.05, y: 0.05),
            topRight: CGPoint(x: 0.95, y: 0.05),
            bottomRight: CGPoint(x: 0.95, y: 0.95),
            bottomLeft: CGPoint(x: 0.05, y: 0.95)
        )

        XCTAssertFalse(
            CardProcessingPipeline.shouldKeepCutout(
                slightlyOversizedCutout,
                boundarySource: "mlROIRefinedOuterCard",
                rectifiedSize: CGSize(width: 1000, height: 1400),
                preciseCorners: expectedCardBox
            ),
            "Fallback/ROI cutouts must not be kept when the matte is slightly larger than the expected card body."
        )
    }

    func testCleanDetectorEdgeRecoveredCutoutCanFeed3DPreview() {
        let recoveredMetrics = CardMatteService.CutoutMetrics(
            alphaBounds: CGRect(x: 68, y: 95, width: 1367, height: 1910),
            alphaBBoxAspect: 0.7157068063,
            opaqueBackgroundPixelCount: 0,
            backgroundSliverScore: 0,
            rgbContaminationScore: 0.002,
            edgeCompletenessScore: 1,
            transparentBorderErrorPx: 0
        )
        let recoveredCutout = CardMatteService.Cutout(
            image: UIImage.makeSolidForQualityGateTests(size: CGSize(width: 1371, height: 1914)),
            cornerRadiusFraction: 0.04,
            metrics: recoveredMetrics
        )
        let conservativeSeedBox = CardQuad(
            topLeft: CGPoint(x: 0.10, y: 0.10),
            topRight: CGPoint(x: 0.90, y: 0.10),
            bottomRight: CGPoint(x: 0.90, y: 0.90),
            bottomLeft: CGPoint(x: 0.10, y: 0.90)
        )

        let diagnostics = CardProcessingPipeline.cutoutKeepDiagnostics(
            recoveredCutout,
            boundarySource: "mlDetectorEdgeRefinedOuterCard",
            rectifiedSize: CGSize(width: 1503, height: 2100),
            preciseCorners: conservativeSeedBox
        )
        XCTAssertTrue(diagnostics.cleanRecoveredDetectorBoundary)
        XCTAssertTrue(diagnostics.keep)
        XCTAssertTrue(
            CardProcessingPipeline.shouldKeepCutout(
                recoveredCutout,
                boundarySource: "mlDetectorEdgeRefinedOuterCard",
                rectifiedSize: CGSize(width: 1503, height: 2100),
                preciseCorners: conservativeSeedBox
            )
        )
    }

    func testFragmentedAlphaCutoutIsNotKeptFor3DPreview() {
        let fragmentedMetrics = CardMatteService.CutoutMetrics(
            alphaBounds: CGRect(x: 33, y: 64, width: 1433, height: 2001),
            alphaBBoxAspect: 0.71614,
            opaqueBackgroundPixelCount: 0,
            backgroundSliverScore: 0.001,
            rgbContaminationScore: 0.003,
            edgeCompletenessScore: 1,
            transparentBorderErrorPx: 0,
            alphaFillRatio: 0.934
        )
        let fragmentedCutout = CardMatteService.Cutout(
            image: UIImage.makeSolidForQualityGateTests(size: CGSize(width: 1437, height: 2005)),
            cornerRadiusFraction: 0.04,
            metrics: fragmentedMetrics
        )

        XCTAssertFalse(
            CardProcessingPipeline.shouldKeepCutout(
                fragmentedCutout,
                boundarySource: "mlDetectorEdgeRefinedOuterCard",
                rectifiedSize: CGSize(width: 1503, height: 2100)
            ),
            "A fragmented matte with large transparent gaps/fringe islands is not safe for the 3D preview."
        )
        XCTAssertFalse(
            CardProcessingPipeline.shouldKeepCutout(
                fragmentedCutout,
                boundarySource: "mlSegOuterCard",
                rectifiedSize: CGSize(width: 1503, height: 2100)
            ),
            "Even authoritative segmentation must not feed a visibly fragmented alpha matte into 3D."
        )
    }

    func testDetectorEdgeRecoveredCutoutRejectsVisibleRGBContamination() {
        let contaminatedMetrics = CardMatteService.CutoutMetrics(
            alphaBounds: CGRect(x: 68, y: 95, width: 1367, height: 1910),
            alphaBBoxAspect: 0.7157068063,
            opaqueBackgroundPixelCount: 0,
            backgroundSliverScore: 0,
            rgbContaminationScore: 0.010,
            edgeCompletenessScore: 1,
            transparentBorderErrorPx: 0
        )
        let contaminatedCutout = CardMatteService.Cutout(
            image: UIImage.makeSolidForQualityGateTests(size: CGSize(width: 1371, height: 1914)),
            cornerRadiusFraction: 0.04,
            metrics: contaminatedMetrics
        )
        let conservativeSeedBox = CardQuad(
            topLeft: CGPoint(x: 0.10, y: 0.10),
            topRight: CGPoint(x: 0.90, y: 0.10),
            bottomRight: CGPoint(x: 0.90, y: 0.90),
            bottomLeft: CGPoint(x: 0.10, y: 0.90)
        )

        let diagnostics = CardProcessingPipeline.cutoutKeepDiagnostics(
            contaminatedCutout,
            boundarySource: "mlDetectorEdgeRefinedOuterCard",
            rectifiedSize: CGSize(width: 1503, height: 2100),
            preciseCorners: conservativeSeedBox
        )
        XCTAssertFalse(diagnostics.cleanRecoveredDetectorBoundary)
        XCTAssertFalse(diagnostics.keep)
    }

    func testDetectorEdgeRecoveredCutoutStillRejectsFullCanvasMatte() {
        let fullCanvasMetrics = CardMatteService.CutoutMetrics(
            alphaBounds: CGRect(x: 0, y: 0, width: 1503, height: 2100),
            alphaBBoxAspect: 63.0 / 88.0,
            opaqueBackgroundPixelCount: 0,
            backgroundSliverScore: 0,
            rgbContaminationScore: 0,
            edgeCompletenessScore: 1,
            transparentBorderErrorPx: 0
        )
        let fullCanvasCutout = CardMatteService.Cutout(
            image: UIImage.makeSolidForQualityGateTests(size: CGSize(width: 1503, height: 2100)),
            cornerRadiusFraction: 0.04,
            metrics: fullCanvasMetrics
        )
        let conservativeSeedBox = CardQuad(
            topLeft: CGPoint(x: 0.10, y: 0.10),
            topRight: CGPoint(x: 0.90, y: 0.10),
            bottomRight: CGPoint(x: 0.90, y: 0.90),
            bottomLeft: CGPoint(x: 0.10, y: 0.90)
        )

        let diagnostics = CardProcessingPipeline.cutoutKeepDiagnostics(
            fullCanvasCutout,
            boundarySource: "mlDetectorEdgeRefinedOuterCard",
            rectifiedSize: CGSize(width: 1503, height: 2100),
            preciseCorners: conservativeSeedBox
        )
        XCTAssertFalse(diagnostics.cleanRecoveredDetectorBoundary)
        XCTAssertFalse(diagnostics.keep)
    }

    func testSegmenterRejectsSelfIntersectingPolygonCandidate() {
        let quad = CardQuad(
            topLeft: CGPoint(x: 0.2, y: 0.1),
            topRight: CGPoint(x: 0.8, y: 0.1),
            bottomRight: CGPoint(x: 0.8, y: 0.9),
            bottomLeft: CGPoint(x: 0.2, y: 0.9)
        )
        let bowTiePolygon = [
            CGPoint(x: 0.2, y: 0.1),
            CGPoint(x: 0.8, y: 0.1),
            CGPoint(x: 0.2, y: 0.9),
            CGPoint(x: 0.8, y: 0.9),
            CGPoint(x: 0.2, y: 0.1),
            CGPoint(x: 0.8, y: 0.1),
            CGPoint(x: 0.2, y: 0.9),
            CGPoint(x: 0.8, y: 0.9)
        ]
        let segmentation = MLCardSegmenter.Segmentation(
            boundary: quad,
            polygon: bowTiePolygon,
            confidence: 0.99,
            label: "card_visible_outer_boundary",
            source: "mlSegOuterCard"
        )

        XCTAssertNil(
            MLCardSegmenter.bestSegmentationForTesting([segmentation], imageSize: CGSize(width: 1200, height: 1600))
        )
    }

    func testSegmenterAcceptsCleanOuterPolygonCandidate() {
        let quad = CardQuad(
            topLeft: CGPoint(x: 0.2, y: 0.1),
            topRight: CGPoint(x: 0.8, y: 0.1),
            bottomRight: CGPoint(x: 0.8, y: 0.9),
            bottomLeft: CGPoint(x: 0.2, y: 0.9)
        )
        let cleanPolygon = [
            CGPoint(x: 0.2, y: 0.1),
            CGPoint(x: 0.5, y: 0.1),
            CGPoint(x: 0.8, y: 0.1),
            CGPoint(x: 0.8, y: 0.5),
            CGPoint(x: 0.8, y: 0.9),
            CGPoint(x: 0.5, y: 0.9),
            CGPoint(x: 0.2, y: 0.9),
            CGPoint(x: 0.2, y: 0.5)
        ]
        let segmentation = MLCardSegmenter.Segmentation(
            boundary: quad,
            polygon: cleanPolygon,
            confidence: 0.99,
            label: "card_visible_outer_boundary",
            source: "mlSegOuterCard"
        )

        XCTAssertNotNil(
            MLCardSegmenter.bestSegmentationForTesting([segmentation], imageSize: CGSize(width: 1200, height: 1600))
        )
    }

    func testBoundaryReviewReasonIsPersistedForNonAuthoritativeSources() {
        XCTAssertNil(
            CardProcessingPipeline.fallbackReason(
                usedCropFallback: false,
                boundaryReviewRequired: false,
                boundarySource: "mlSegOuterCard"
            )
        )
        XCTAssertEqual(
            CardProcessingPipeline.fallbackReason(
                usedCropFallback: false,
                boundaryReviewRequired: true,
                boundarySource: "mlROIRefinedOuterCard"
            ),
            "boundaryReview:mlROIRefinedOuterCard"
        )
        XCTAssertEqual(
            CardProcessingPipeline.fallbackReason(
                usedCropFallback: true,
                boundaryReviewRequired: true,
                boundarySource: "unknownBoundary"
            ),
            "cropFallback"
        )
    }

    func testPersistenceGateBlocksRejectedAssets() {
        let accepted = ProcessingQualityReport(
            usedCropFallback: false,
            skewDegrees: 0.2,
            cornerRadiusFraction: 0.05,
            aspect: 63.0 / 88.0,
            cutoutSucceeded: true,
            fallbackReason: nil,
            candidateScore: 0.95,
            edgePreservationScore: 0.99,
            outerBoundaryConfidence: 0.95,
            edgeCompletenessScore: 0.99,
            alphaBBoxAspect: 63.0 / 88.0
        )
        let rescue = ProcessingQualityReport(
            usedCropFallback: false,
            skewDegrees: 0.2,
            cornerRadiusFraction: 0.05,
            aspect: 63.0 / 88.0,
            cutoutSucceeded: true,
            fallbackReason: nil,
            manualRescueRequired: true,
            edgeCompletenessScore: 0.96,
            alphaBBoxAspect: 63.0 / 88.0
        )
        let retake = ProcessingQualityReport(
            usedCropFallback: false,
            skewDegrees: 0.2,
            cornerRadiusFraction: 0.05,
            aspect: 63.0 / 88.0,
            cutoutSucceeded: true,
            fallbackReason: nil,
            retakeReason: "sourceBorderTouch",
            alphaBBoxAspect: 63.0 / 88.0
        )

        XCTAssertNil(ProcessedAssetPersistenceGate.blockingSide(front: accepted, back: nil, mode: .frontOnly))
        XCTAssertEqual(ProcessedAssetPersistenceGate.blockingSide(front: rescue, back: nil, mode: .frontOnly), .front)
        XCTAssertEqual(ProcessedAssetPersistenceGate.blockingSide(front: accepted, back: retake, mode: .frontAndBack), .back)
        XCTAssertNil(ProcessedAssetPersistenceGate.blockingSide(front: accepted, back: retake, mode: .frontOnly))
    }

    func testReviewedPersistenceAllowsCleanManualRescueButBlocksHardFailures() {
        var reviewed = ProcessingQualityReport(
            usedCropFallback: false,
            skewDegrees: 0.6,
            cornerRadiusFraction: 0.05,
            aspect: 63.0 / 88.0,
            cutoutSucceeded: true,
            fallbackReason: "manualRescueReview",
            manualRescueRequired: true,
            backgroundSliverScore: 0.0015,
            outerBoundaryConfidence: 0.86,
            edgeCompletenessScore: 0.972,
            opaqueBackgroundPixelCount: 2,
            rgbContaminationScore: 0.010,
            alphaBBoxAspect: 63.0 / 88.0
        )

        XCTAssertEqual(reviewed.acceptanceState, CaptureQualityState.needsRescue)
        XCTAssertTrue(
            reviewed.allowsReviewedPersistence,
            "A clean rescue/manual-source scan should show USE THIS SCAN instead of trapping the user in retake/adjust."
        )

        reviewed.backgroundSliverScore = 0.008
        XCTAssertFalse(reviewed.allowsReviewedPersistence, "visible table/background must still block override")
        reviewed.backgroundSliverScore = 0.0015

        reviewed.borderLossPx = 4
        XCTAssertFalse(reviewed.allowsReviewedPersistence, "manual review must not override visible card-border loss")
        reviewed.borderLossPx = 0

        reviewed.rgbContaminationScore = 0.018
        XCTAssertFalse(reviewed.allowsReviewedPersistence, "desk/table color contamination must stay below the reviewed-save threshold")
        reviewed.rgbContaminationScore = 0.010

        reviewed.outerBoundaryConfidence = 0.78
        XCTAssertFalse(reviewed.allowsReviewedPersistence, "review override still needs objective outer-boundary confidence")
        reviewed.outerBoundaryConfidence = 0.86

        reviewed.ghostingScore = 0.12
        XCTAssertEqual(reviewed.acceptanceState, CaptureQualityState.needsRetake)
        XCTAssertFalse(reviewed.allowsReviewedPersistence, "ghosted burst merge is a hard retake")
        reviewed.ghostingScore = 0

        reviewed.retakeReason = "sourceBorderTouch"
        XCTAssertFalse(reviewed.allowsReviewedPersistence, "explicit retake reason must not be user-overridable")
    }

    // MARK: — Stability tracker

    func testStabilityRequiresConsecutiveCalmFrames() {
        var tracker = QuadStabilityTracker(requiredFrames: 3, driftThreshold: 0.015)
        let quad = CardQuad(
            topLeft: CGPoint(x: 0.2, y: 0.2),
            topRight: CGPoint(x: 0.8, y: 0.2),
            bottomRight: CGPoint(x: 0.8, y: 0.8),
            bottomLeft: CGPoint(x: 0.2, y: 0.8)
        )

        tracker.update(with: quad)
        XCTAssertFalse(tracker.isStable)
        tracker.update(with: quad)
        tracker.update(with: quad)
        XCTAssertTrue(tracker.isStable)

        // A jump resets the count…
        var jumped = quad
        jumped.topLeft = CGPoint(x: 0.4, y: 0.4)
        jumped.topRight = CGPoint(x: 0.9, y: 0.4)
        tracker.update(with: jumped)
        XCTAssertFalse(tracker.isStable)

        // Losing the quad briefly keeps the display quad alive, so the live UI
        // doesn't flicker back to the static guide.
        tracker.update(with: nil)
        XCTAssertEqual(tracker.progress, 0)
        XCTAssertNotNil(tracker.displayQuad)

        for _ in 0 ..< 6 {
            tracker.update(with: nil)
        }
        XCTAssertNil(tracker.displayQuad)
    }
}

private extension UIImage {
    static func makeSolidForQualityGateTests(size: CGSize) -> UIImage {
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
    }
}
