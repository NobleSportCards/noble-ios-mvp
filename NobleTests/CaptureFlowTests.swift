@testable import Noble
import XCTest

@MainActor
final class CaptureFlowTests: XCTestCase {
    func testInitialState() {
        let flow = CaptureFlowViewModel()
        XCTAssertEqual(flow.phase, .aiming)
        XCTAssertEqual(flow.side, .front)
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
}
