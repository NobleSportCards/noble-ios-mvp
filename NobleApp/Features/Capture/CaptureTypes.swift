import CoreGraphics
import Foundation
import UIKit

/// User-facing capture scope. Front is always required; back is optional.
enum CaptureMode: String, Codable, CaseIterable {
    case frontOnly
    case frontAndBack

    var displayName: String {
        switch self {
        case .frontOnly: "FRONT ONLY"
        case .frontAndBack: "FRONT + BACK"
        }
    }
}

enum CaptureQualityState: String, Codable {
    case searching
    case needsRetake
    case needsRescue
    case accepted
}

enum CardBoundaryMode: String, Codable {
    /// Default for raw card capture: the physical outer card is the subject.
    case outerCard
    /// Reserved for explicit holder/slab workflows where the inner card window
    /// is intentionally extracted from a larger physical object.
    case innerCardInHolder
}

enum CardWarpModel: String, Codable {
    case homography
    case curvedMesh
    case fallback
}

struct CardBoundaryCandidate: Codable, Equatable {
    var source: String
    var areaRatio: Double
    var containmentScore: Double
    var minInsetFraction: Double
    var outerBoundaryScore: Double
    var rejectionReason: String?

    init(
        source: String,
        areaRatio: Double,
        containmentScore: Double,
        minInsetFraction: Double,
        outerBoundaryScore: Double,
        rejectionReason: String? = nil
    ) {
        self.source = source
        self.areaRatio = areaRatio
        self.containmentScore = containmentScore
        self.minInsetFraction = minInsetFraction
        self.outerBoundaryScore = outerBoundaryScore
        self.rejectionReason = rejectionReason
    }
}

struct CardBoundaryFit: Codable, Equatable {
    var corners: CardQuad
    var cornerRadiusFraction: Double
    var curvatureScore: Double
    var perEdgeConfidence: [Double]
    var warpModel: CardWarpModel
    var candidate: CardBoundaryCandidate?

    init(
        corners: CardQuad,
        cornerRadiusFraction: Double,
        curvatureScore: Double = 0,
        perEdgeConfidence: [Double] = [1, 1, 1, 1],
        warpModel: CardWarpModel = .homography,
        candidate: CardBoundaryCandidate? = nil
    ) {
        self.corners = corners
        self.cornerRadiusFraction = cornerRadiusFraction
        self.curvatureScore = curvatureScore
        self.perEdgeConfidence = perEdgeConfidence
        self.warpModel = warpModel
        self.candidate = candidate
    }
}

/// The objective quality report used by the live guide, processing rescue
/// logic, persisted scan metadata, and calibration gates.
struct CaptureQualityReport: Codable, Equatable {
    var blurScore: Double
    var meanLuma: Double
    var clippedFraction: Double
    var glareRatio: Double
    var fillRatio: Double
    var angleDeviationDegrees: Double
    var cornerConfidence: Double
    var skewDegrees: Double
    var state: CaptureQualityState
    var selectedFrameIndex: Int
    var frameSharpness: Double
    var homographyResidual: Double
    var mergeUsed: Bool
    var mergeRejectedFrameCount: Int
    var edgePreservationScore: Double
    var backgroundSliverScore: Double
    var outerBoundaryConfidence: Double
    var ghostingScore: Double
    var edgeCompletenessScore: Double
    var opaqueBackgroundPixelCount: Int
    var rgbContaminationScore: Double
    var alphaBBoxAspect: Double
    var frontBackLeakScore: Double

    init(
        blurScore: Double,
        meanLuma: Double,
        clippedFraction: Double,
        glareRatio: Double,
        fillRatio: Double,
        angleDeviationDegrees: Double,
        cornerConfidence: Double,
        skewDegrees: Double,
        state: CaptureQualityState,
        selectedFrameIndex: Int = 0,
        frameSharpness: Double = 0,
        homographyResidual: Double = 0,
        mergeUsed: Bool = false,
        mergeRejectedFrameCount: Int = 0,
        edgePreservationScore: Double = 0,
        backgroundSliverScore: Double = 0,
        outerBoundaryConfidence: Double = 0,
        ghostingScore: Double = 0,
        edgeCompletenessScore: Double = 0,
        opaqueBackgroundPixelCount: Int = 0,
        rgbContaminationScore: Double = 0,
        alphaBBoxAspect: Double = 0,
        frontBackLeakScore: Double = 0
    ) {
        self.blurScore = blurScore
        self.meanLuma = meanLuma
        self.clippedFraction = clippedFraction
        self.glareRatio = glareRatio
        self.fillRatio = fillRatio
        self.angleDeviationDegrees = angleDeviationDegrees
        self.cornerConfidence = cornerConfidence
        self.skewDegrees = skewDegrees
        self.state = state
        self.selectedFrameIndex = selectedFrameIndex
        self.frameSharpness = frameSharpness
        self.homographyResidual = homographyResidual
        self.mergeUsed = mergeUsed
        self.mergeRejectedFrameCount = mergeRejectedFrameCount
        self.edgePreservationScore = edgePreservationScore
        self.backgroundSliverScore = backgroundSliverScore
        self.outerBoundaryConfidence = outerBoundaryConfidence
        self.ghostingScore = ghostingScore
        self.edgeCompletenessScore = edgeCompletenessScore
        self.opaqueBackgroundPixelCount = opaqueBackgroundPixelCount
        self.rgbContaminationScore = rgbContaminationScore
        self.alphaBBoxAspect = alphaBBoxAspect
        self.frontBackLeakScore = frontBackLeakScore
    }

    static let empty = CaptureQualityReport(
        blurScore: 0,
        meanLuma: 0,
        clippedFraction: 1,
        glareRatio: 1,
        fillRatio: 0,
        angleDeviationDegrees: 90,
        cornerConfidence: 0,
        skewDegrees: 90,
        state: .searching
    )

    var lightingPass: Bool {
        self.meanLuma >= 0.22 && self.meanLuma <= 0.88 && self.clippedFraction <= 0.06
    }

    var focusPass: Bool {
        self.blurScore >= 0.0010
    }

    var anglePass: Bool {
        self.angleDeviationDegrees <= 10
    }

    var framingPass: Bool {
        self.fillRatio >= 0.18 && self.fillRatio <= 0.64
    }

    var glarePass: Bool {
        self.glareRatio <= 0.08
    }

    var allLiveGatesPass: Bool {
        self.lightingPass && self.focusPass && self.anglePass && self.framingPass && self.glarePass
    }

    var recommendedBurstCount: Int {
        self.glareRatio > 0.04 || self.clippedFraction > 0.035 ? 5 : 3
    }

    var hint: String? {
        if self.fillRatio < 0.18 { return "MOVE CLOSER · FILL THE FRAME" }
        if self.fillRatio > 0.64 { return "MOVE FARTHER · LEAVE BORDER" }
        if !self.lightingPass { return "FIND BRIGHTER · EVEN LIGHT" }
        if !self.anglePass { return "HOLD PHONE FLAT OVER CARD" }
        if !self.focusPass { return "HOLD STEADY · FOCUSING" }
        if !self.glarePass { return "TILT AWAY FROM GLARE" }
        return nil
    }

    func mergedForPersistence(with processed: ProcessingQualityReport) -> CaptureQualityReport {
        var copy = self
        copy.skewDegrees = processed.skewDegrees
        copy.state = processed.acceptanceState
        copy.selectedFrameIndex = processed.selectedFrameIndex
        copy.frameSharpness = processed.frameSharpness
        copy.homographyResidual = processed.homographyResidual
        copy.mergeUsed = processed.mergeUsed
        copy.mergeRejectedFrameCount = processed.mergeRejectedFrameCount
        copy.edgePreservationScore = processed.edgePreservationScore
        copy.backgroundSliverScore = processed.backgroundSliverScore
        copy.outerBoundaryConfidence = processed.outerBoundaryConfidence
        copy.ghostingScore = processed.ghostingScore
        copy.edgeCompletenessScore = processed.edgeCompletenessScore
        copy.opaqueBackgroundPixelCount = processed.opaqueBackgroundPixelCount
        copy.rgbContaminationScore = processed.rgbContaminationScore
        copy.alphaBBoxAspect = processed.alphaBBoxAspect
        copy.frontBackLeakScore = processed.frontBackLeakScore
        return copy
    }
}

struct LiveCaptureAnalysis: Equatable {
    let quad: CardQuad?
    let imageSize: CGSize
    let report: CaptureQualityReport
    let stableProgress: Double
    let isStable: Bool

    var isCaptureReady: Bool {
        self.report.allLiveGatesPass && self.isStable
    }
}

/// A complete side capture. `frames` stays as an array so processing can handle
/// legacy/mocked multi-frame inputs, while the default camera shutter stores a
/// single high-quality still per side.
struct CaptureSideOutput {
    let side: CaptureSide
    let frames: [UIImage]
    let selectedFrame: UIImage
    let quadHint: CardQuad?
    let videoFieldOfView: Float?
    let qualityReport: CaptureQualityReport
}

struct ProcessingQualityReport: Codable, Equatable {
    static let rescueBackgroundSliverScore = 0.0025
    static let retakeBackgroundSliverScore = 0.02
    static let rescueOpaqueBackgroundPixelCount = 4
    static let retakeOpaqueBackgroundPixelCount = 32
    static let rescueRGBContaminationScore = 0.012
    static let retakeRGBContaminationScore = 0.06
    static let rescueFrontBackLeakScore = 0.005
    static let retakeFrontBackLeakScore = 0.02
    static let rescueBorderLossPx: CGFloat = 2
    static let retakeBorderLossPx: CGFloat = 8
    static let rescueTransparentBorderErrorPx: CGFloat = 4
    static let retakeTransparentBorderErrorPx: CGFloat = 12
    static let reviewedPersistenceMinimumOuterBoundaryConfidence = 0.82

    var usedCropFallback: Bool
    var skewDegrees: Double
    var cornerRadiusFraction: Double
    var aspect: Double
    var cutoutSucceeded: Bool
    var fallbackReason: String?
    var candidateSource: String
    var candidateScore: Double
    var manualRescueRequired: Bool
    var retakeReason: String?
    var textureWidth: Int
    var textureHeight: Int
    var borderLossPx: Double
    var transparentBorderErrorPx: Double
    var selectedFrameIndex: Int
    var frameSharpness: Double
    var homographyResidual: Double
    var mergeUsed: Bool
    var mergeRejectedFrameCount: Int
    var edgePreservationScore: Double
    var backgroundSliverScore: Double
    var outerBoundaryConfidence: Double
    var ghostingScore: Double
    var edgeCompletenessScore: Double
    var opaqueBackgroundPixelCount: Int
    var rgbContaminationScore: Double
    var alphaBBoxAspect: Double
    var frontBackLeakScore: Double

    init(
        usedCropFallback: Bool,
        skewDegrees: Double,
        cornerRadiusFraction: Double,
        aspect: Double,
        cutoutSucceeded: Bool,
        fallbackReason: String?,
        candidateSource: String = "unknown",
        candidateScore: Double = 0,
        manualRescueRequired: Bool = false,
        retakeReason: String? = nil,
        textureWidth: Int = 0,
        textureHeight: Int = 0,
        borderLossPx: Double = 0,
        transparentBorderErrorPx: Double = 0,
        selectedFrameIndex: Int = 0,
        frameSharpness: Double = 0,
        homographyResidual: Double = 0,
        mergeUsed: Bool = false,
        mergeRejectedFrameCount: Int = 0,
        edgePreservationScore: Double = 0,
        backgroundSliverScore: Double = 0,
        outerBoundaryConfidence: Double = 0,
        ghostingScore: Double = 0,
        edgeCompletenessScore: Double = 1,
        opaqueBackgroundPixelCount: Int = 0,
        rgbContaminationScore: Double = 0,
        alphaBBoxAspect: Double = 63.0 / 88.0,
        frontBackLeakScore: Double = 0
    ) {
        self.usedCropFallback = usedCropFallback
        self.skewDegrees = skewDegrees
        self.cornerRadiusFraction = cornerRadiusFraction
        self.aspect = aspect
        self.cutoutSucceeded = cutoutSucceeded
        self.fallbackReason = fallbackReason
        self.candidateSource = candidateSource
        self.candidateScore = candidateScore
        self.manualRescueRequired = manualRescueRequired
        self.retakeReason = retakeReason
        self.textureWidth = textureWidth
        self.textureHeight = textureHeight
        self.borderLossPx = borderLossPx
        self.transparentBorderErrorPx = transparentBorderErrorPx
        self.selectedFrameIndex = selectedFrameIndex
        self.frameSharpness = frameSharpness
        self.homographyResidual = homographyResidual
        self.mergeUsed = mergeUsed
        self.mergeRejectedFrameCount = mergeRejectedFrameCount
        self.edgePreservationScore = edgePreservationScore
        self.backgroundSliverScore = backgroundSliverScore
        self.outerBoundaryConfidence = outerBoundaryConfidence
        self.ghostingScore = ghostingScore
        self.edgeCompletenessScore = edgeCompletenessScore
        self.opaqueBackgroundPixelCount = opaqueBackgroundPixelCount
        self.rgbContaminationScore = rgbContaminationScore
        self.alphaBBoxAspect = alphaBBoxAspect
        self.frontBackLeakScore = frontBackLeakScore
    }

    var acceptanceState: CaptureQualityState {
        if self.retakeReason != nil { return .needsRetake }
        if self.usedCropFallback { return .needsRetake }
        if self.ghostingScore > 0.08 { return .needsRetake }
        if self.skewDegrees > 2 { return .needsRetake }
        if self.borderLossPx > Self.retakeBorderLossPx { return .needsRetake }
        if self.transparentBorderErrorPx > Self.retakeTransparentBorderErrorPx { return .needsRetake }
        if self.backgroundSliverScore > Self.retakeBackgroundSliverScore { return .needsRetake }
        if self.opaqueBackgroundPixelCount > Self.retakeOpaqueBackgroundPixelCount { return .needsRetake }
        if self.rgbContaminationScore > Self.retakeRGBContaminationScore { return .needsRetake }
        if self.frontBackLeakScore > Self.retakeFrontBackLeakScore { return .needsRetake }
        if !(0.706 ... 0.726).contains(self.aspect) { return .needsRescue }
        if self.alphaBBoxAspect > 0, !(0.706 ... 0.726).contains(self.alphaBBoxAspect) { return .needsRescue }
        if self.skewDegrees > 0.75 { return .needsRescue }
        if !self.cutoutSucceeded { return .needsRescue }
        if self.manualRescueRequired { return .needsRescue }
        if self.borderLossPx > Self.rescueBorderLossPx || self.transparentBorderErrorPx > Self.rescueTransparentBorderErrorPx { return .needsRescue }
        if self.edgeCompletenessScore < 0.985 { return .needsRescue }
        if self.backgroundSliverScore > Self.rescueBackgroundSliverScore { return .needsRescue }
        if self.opaqueBackgroundPixelCount > Self.rescueOpaqueBackgroundPixelCount { return .needsRescue }
        if self.rgbContaminationScore > Self.rescueRGBContaminationScore { return .needsRescue }
        if self.frontBackLeakScore > Self.rescueFrontBackLeakScore { return .needsRescue }
        return .accepted
    }

    /// A scan that is not strong enough for silent auto-accept can still be
    /// user-approved after Studio Review when the cutout itself is clean. This
    /// keeps hard failures blocked while avoiding the dead-end UX where a good
    /// manual rescue only offers retake/adjust again.
    var allowsReviewedPersistence: Bool {
        guard self.acceptanceState == .needsRescue else { return false }
        guard self.retakeReason == nil,
              !self.usedCropFallback,
              self.ghostingScore <= 0.08,
              self.skewDegrees <= 2,
              self.cutoutSucceeded
        else { return false }

        let alphaAspectOK = self.alphaBBoxAspect > 0
            ? (0.700 ... 0.732).contains(self.alphaBBoxAspect)
            : (0.700 ... 0.732).contains(self.aspect)

        return alphaAspectOK
            && self.outerBoundaryConfidence >= Self.reviewedPersistenceMinimumOuterBoundaryConfidence
            && self.borderLossPx <= 3
            && self.transparentBorderErrorPx <= 6
            && self.edgeCompletenessScore >= 0.97
            && self.backgroundSliverScore <= 0.0035
            && self.opaqueBackgroundPixelCount <= 8
            && self.rgbContaminationScore <= 0.016
            && self.frontBackLeakScore <= 0.006
    }
}

struct DiagnosticBundle: Codable, Equatable {
    let selectedFrameIndex: Int
    let frontReport: ProcessingQualityReport
    let backReport: ProcessingQualityReport?
    let createdAt: Date
}

struct ProcessedCardAsset {
    let originalFront: UIImage
    let rectifiedFront: UIImage
    let originalBack: UIImage?
    let rectifiedBack: UIImage?
    let cutoutFront: UIImage?
    let cutoutBack: UIImage?
    let cornerRadiusFraction: CGFloat
    let frontReport: ProcessingQualityReport
    let backReport: ProcessingQualityReport?
    let diagnosticBundle: DiagnosticBundle?
}

enum ProcessedAssetPersistenceGate {
    static func blockingSide(
        front: ProcessingQualityReport,
        back: ProcessingQualityReport?,
        mode: CaptureMode
    ) -> CaptureSide? {
        if front.acceptanceState != .accepted {
            return .front
        }
        if mode == .frontAndBack,
           let back,
           back.acceptanceState != .accepted
        {
            return .back
        }
        return nil
    }
}
