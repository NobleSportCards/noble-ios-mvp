@testable import Noble
import XCTest

@MainActor
final class CaptureFlowTests: XCTestCase {
    func testInitialState() {
        let flow = CaptureFlowViewModel()
        XCTAssertEqual(flow.phase, .aiming)
        XCTAssertEqual(flow.side, .front)
        XCTAssertEqual(flow.captureMode, .frontAndBack)
        XCTAssertNil(flow.frontPreview)
        XCTAssertNil(flow.result)
    }

    func testSkipAndStartBackRequireFlipPrompt() {
        let flow = CaptureFlowViewModel()
        // Not in flipPrompt — both are no-ops and produce no result.
        flow.skipBack()
        XCTAssertEqual(flow.phase, .aiming)
        XCTAssertNil(flow.result)
        flow.startBackCapture()
        XCTAssertEqual(flow.phase, .aiming)
    }

    func testFlowHasNoManualAdjustPhases() {
        // The manual corner-adjust step is gone — the flow goes straight from
        // capture to automatic processing. This exhaustive switch is a compile-time
        // lock: re-introducing a `.preparing`/`.adjustFront`/`.adjustBack` case
        // would break it.
        let phase: CaptureFlowViewModel.Phase = .flipPrompt
        switch phase {
        case .aiming, .capturing, .flipPrompt:
            break
        }
    }

    func testResetFlowReturnsToAimingFront() {
        let flow = CaptureFlowViewModel()
        flow.resetFlow()
        XCTAssertEqual(flow.phase, .aiming)
        XCTAssertEqual(flow.side, .front)
        XCTAssertNil(flow.result)
    }

    func testHolderTypeRoundTrip() {
        for holder in HolderType.allCases {
            XCTAssertEqual(HolderType(rawValue: holder.rawValue), holder)
        }
        // Persisted raw values are part of the data contract — lock them.
        XCTAssertEqual(HolderType.raw.rawValue, "raw")
        XCTAssertEqual(HolderType.toploader.rawValue, "toploader")
        XCTAssertEqual(HolderType.oneTouch.rawValue, "oneTouch")
        XCTAssertEqual(HolderType.gradedSlab.rawValue, "gradedSlab")
    }

    func testCaptureModeContract() {
        XCTAssertEqual(CaptureMode.frontOnly.rawValue, "frontOnly")
        XCTAssertEqual(CaptureMode.frontAndBack.rawValue, "frontAndBack")
        XCTAssertEqual(CaptureMode.frontOnly.displayName, "FRONT ONLY")
        XCTAssertEqual(CaptureMode.frontAndBack.displayName, "FRONT + BACK")
    }

    func testProcessedReviewAlwaysOffersAcceptWhenAssetExists() {
        for state in [CaptureQualityState.searching, .needsRetake, .needsRescue, .accepted] {
            XCTAssertTrue(
                ProcessingReviewActionPolicy.shouldShowAcceptAction(
                    hasProcessedAsset: true,
                    state: state
                ),
                "Review must keep ACCEPT SCAN visible for \(state.rawValue) once processing produced an asset."
            )
        }

        XCTAssertFalse(
            ProcessingReviewActionPolicy.shouldShowAcceptAction(
                hasProcessedAsset: false,
                state: .accepted
            )
        )
    }
}
