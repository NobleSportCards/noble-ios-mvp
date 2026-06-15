import CoreGraphics
@testable import Noble
import XCTest

/// The sub-pixel refiner must pull a slightly-off seed onto the true card edge
/// (using the colour gradient), and be deterministic (fixed sampling → identical
/// corners → stable SHA cache + harness↔device parity).
final class CardEdgeRefinerTests: XCTestCase {
    /// Synthetic card: a blue rectangle on a tan "table", card pixels in
    /// x∈[60,340) y∈[60,500) of a 400×560 image.
    private func syntheticCard() -> (rgba: [UInt8], w: Int, h: Int) {
        let w = 400, h = 560
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        for y in 0 ..< h {
            for x in 0 ..< w {
                let inside = x >= 60 && x < 340 && y >= 60 && y < 500
                let o = (y * w + x) * 4
                if inside { rgba[o] = 40; rgba[o + 1] = 120; rgba[o + 2] = 200 } // card blue
                else { rgba[o] = 180; rgba[o + 1] = 140; rgba[o + 2] = 90 } // table tan
                rgba[o + 3] = 255
            }
        }
        return (rgba, w, h)
    }

    func testRefinesSeedOntoTrueEdge() throws {
        let (rgba, w, h) = self.syntheticCard()
        // Seed ~8px OUTSIDE the true card edges (the enclosing seg behaviour).
        let seed = CardQuad(
            topLeft: CGPoint(x: 0.13, y: 0.093), topRight: CGPoint(x: 0.87, y: 0.093),
            bottomRight: CGPoint(x: 0.87, y: 0.907), bottomLeft: CGPoint(x: 0.13, y: 0.907)
        )
        let r = try XCTUnwrap(CardEdgeRefiner.refine(rgba: rgba, width: w, height: h, seed: seed, seedRadius: 0.05))

        // True edges: left 60/400=0.15, right 340/400=0.85, top 60/560≈0.107, bottom 500/560≈0.893.
        XCTAssertEqual(r.quad.topLeft.x, 0.15, accuracy: 0.012)
        XCTAssertEqual(r.quad.topLeft.y, 0.107, accuracy: 0.012)
        XCTAssertEqual(r.quad.bottomRight.x, 0.85, accuracy: 0.012)
        XCTAssertEqual(r.quad.bottomRight.y, 0.893, accuracy: 0.012)
        XCTAssertGreaterThan(r.confidence, 0.3, "a clear colour edge should refine confidently")
    }

    func testDeterministic() throws {
        let (rgba, w, h) = self.syntheticCard()
        let seed = CardQuad(
            topLeft: CGPoint(x: 0.13, y: 0.093), topRight: CGPoint(x: 0.87, y: 0.093),
            bottomRight: CGPoint(x: 0.87, y: 0.907), bottomLeft: CGPoint(x: 0.13, y: 0.907)
        )
        let a = try XCTUnwrap(CardEdgeRefiner.refine(rgba: rgba, width: w, height: h, seed: seed, seedRadius: 0.05))
        let b = try XCTUnwrap(CardEdgeRefiner.refine(rgba: rgba, width: w, height: h, seed: seed, seedRadius: 0.05))
        XCTAssertEqual(a.quad, b.quad, "identical pixels must yield identical corners")
    }

    /// A uniform image (no edge) must keep the seed exactly — never worse.
    func testNoEdgeKeepsSeed() throws {
        let w = 300, h = 420
        let rgba = [UInt8](repeating: 128, count: w * h * 4)
        let seed = CardQuad(
            topLeft: CGPoint(x: 0.12, y: 0.1), topRight: CGPoint(x: 0.88, y: 0.1),
            bottomRight: CGPoint(x: 0.88, y: 0.9), bottomLeft: CGPoint(x: 0.12, y: 0.9)
        )
        let r = try XCTUnwrap(CardEdgeRefiner.refine(rgba: rgba, width: w, height: h, seed: seed, seedRadius: 0.05))
        XCTAssertEqual(r.quad.topLeft.x, seed.topLeft.x, accuracy: 0.001)
        XCTAssertEqual(r.quad.bottomRight.y, seed.bottomRight.y, accuracy: 0.001)
        XCTAssertEqual(r.confidence, 0, accuracy: 0.001, "no edge → no confidence, seed kept")
    }
}
