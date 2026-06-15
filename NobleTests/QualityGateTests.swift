@testable import Noble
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

        // …and losing the quad resets entirely.
        tracker.update(with: nil)
        XCTAssertEqual(tracker.progress, 0)
    }
}
