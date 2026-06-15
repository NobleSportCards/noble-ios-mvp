@testable import Noble
import XCTest

final class HolderClassifierTests: XCTestCase {
    /// Synthetic "slab face": bright label band across the top 15%, darker
    /// art below — the band detector must fire.
    func testLabelBandDetected() {
        let w = 64, h = 128
        var gray = [UInt8](repeating: 70, count: w * h)
        for y in 0 ..< Int(Double(h) * 0.15) {
            for x in 0 ..< w {
                gray[y * w + x] = 235
            }
        }
        XCTAssertTrue(HolderClassifier.hasLabelBand(gray: gray, width: w, height: h))
    }

    /// Uniform dark card art — no band.
    func testNoLabelBandOnPlainCard() {
        let w = 64, h = 128
        let gray = [UInt8](repeating: 90, count: w * h)
        XCTAssertFalse(HolderClassifier.hasLabelBand(gray: gray, width: w, height: h))
    }

    /// A bright stripe at the BOTTOM must not read as a label band.
    func testBottomStripeIsNotALabel() {
        let w = 64, h = 128
        var gray = [UInt8](repeating: 80, count: w * h)
        for y in Int(Double(h) * 0.85) ..< h {
            for x in 0 ..< w {
                gray[y * w + x] = 240
            }
        }
        XCTAssertFalse(HolderClassifier.hasLabelBand(gray: gray, width: w, height: h))
    }

    /// Bright overall image (white-bordered vintage card under strong
    /// light): body mean is high, so the threshold adapts and a top band
    /// barely brighter than the body must NOT fire.
    func testAdaptiveThresholdOnBrightCard() {
        let w = 64, h = 128
        var gray = [UInt8](repeating: 200, count: w * h)
        for y in 0 ..< Int(Double(h) * 0.15) {
            for x in 0 ..< w {
                gray[y * w + x] = 220
            } // only +20 over body
        }
        XCTAssertFalse(HolderClassifier.hasLabelBand(gray: gray, width: w, height: h))
    }

    func testFinishRawValuesLocked() {
        // Persisted raw values are part of the data contract.
        XCTAssertEqual(CardFinish.base.rawValue, "base")
        XCTAssertEqual(CardFinish.chrome.rawValue, "chrome")
        XCTAssertEqual(CardFinish.prizm.rawValue, "prizm")
        XCTAssertEqual(CardFinish.refractor.rawValue, "refractor")
        XCTAssertEqual(CardFinish.holo.rawValue, "holo")
        for finish in CardFinish.allCases {
            XCTAssertEqual(CardFinish(rawValue: finish.rawValue), finish)
        }
    }
}
