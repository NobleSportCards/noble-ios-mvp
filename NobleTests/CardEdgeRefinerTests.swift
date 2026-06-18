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

    private func syntheticAngledCard() -> (rgba: [UInt8], w: Int, h: Int, actual: CardQuad, seed: CardQuad) {
        let w = 400, h = 560
        let actualPx = [
            CGPoint(x: 80, y: 100),
            CGPoint(x: 320, y: 82),
            CGPoint(x: 340, y: 500),
            CGPoint(x: 64, y: 520)
        ]
        let seedPx = [
            CGPoint(x: 86, y: 106),
            CGPoint(x: 308, y: 90),
            CGPoint(x: 326, y: 492),
            CGPoint(x: 70, y: 514)
        ]
        func normalized(_ pts: [CGPoint]) -> CardQuad {
            CardQuad(
                topLeft: CGPoint(x: pts[0].x / CGFloat(w), y: pts[0].y / CGFloat(h)),
                topRight: CGPoint(x: pts[1].x / CGFloat(w), y: pts[1].y / CGFloat(h)),
                bottomRight: CGPoint(x: pts[2].x / CGFloat(w), y: pts[2].y / CGFloat(h)),
                bottomLeft: CGPoint(x: pts[3].x / CGFloat(w), y: pts[3].y / CGFloat(h))
            )
        }
        func inside(_ p: CGPoint, _ quad: [CGPoint]) -> Bool {
            var sign: CGFloat?
            for i in 0 ..< quad.count {
                let a = quad[i]
                let b = quad[(i + 1) % quad.count]
                let cross = (b.x - a.x) * (p.y - a.y) - (b.y - a.y) * (p.x - a.x)
                if abs(cross) < 0.001 { continue }
                if sign == nil {
                    sign = cross
                } else if let sign, sign * cross < 0 {
                    return false
                }
            }
            return true
        }

        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        for y in 0 ..< h {
            for x in 0 ..< w {
                let card = inside(CGPoint(x: CGFloat(x) + 0.5, y: CGFloat(y) + 0.5), actualPx)
                let o = (y * w + x) * 4
                if card {
                    rgba[o] = 42; rgba[o + 1] = 112; rgba[o + 2] = 212
                } else {
                    rgba[o] = 184; rgba[o + 1] = 142; rgba[o + 2] = 88
                }
                rgba[o + 3] = 255
            }
        }
        return (rgba, w, h, normalized(actualPx), normalized(seedPx))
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

    func testRefinesInwardSeedOutToPhysicalBorder() throws {
        let (rgba, w, h) = self.syntheticCard()
        // Seed ~8px INSIDE the true card edges. This is the failure mode that
        // eats printed borders on slightly tilted captures.
        let seed = CardQuad(
            topLeft: CGPoint(x: 0.17, y: 0.121), topRight: CGPoint(x: 0.83, y: 0.121),
            bottomRight: CGPoint(x: 0.83, y: 0.879), bottomLeft: CGPoint(x: 0.17, y: 0.879)
        )
        let r = try XCTUnwrap(CardEdgeRefiner.refine(rgba: rgba, width: w, height: h, seed: seed, seedRadius: 0.05))

        XCTAssertEqual(r.quad.topLeft.x, 0.15, accuracy: 0.012)
        XCTAssertEqual(r.quad.topLeft.y, 0.107, accuracy: 0.012)
        XCTAssertEqual(r.quad.bottomRight.x, 0.85, accuracy: 0.012)
        XCTAssertEqual(r.quad.bottomRight.y, 0.893, accuracy: 0.012)
        XCTAssertGreaterThan(r.confidence, 0.3)
    }

    func testRefinesAngledInwardSideWithoutAmputatingBorder() throws {
        let fixture = self.syntheticAngledCard()
        let r = try XCTUnwrap(CardEdgeRefiner.refine(
            rgba: fixture.rgba,
            width: fixture.w,
            height: fixture.h,
            seed: fixture.seed,
            seedRadius: 0.05
        ))

        XCTAssertEqual(r.quad.topRight.x, fixture.actual.topRight.x, accuracy: 0.025)
        XCTAssertEqual(r.quad.bottomRight.x, fixture.actual.bottomRight.x, accuracy: 0.025)
        XCTAssertGreaterThan(
            r.quad.bottomRight.x,
            fixture.seed.bottomRight.x + 0.018,
            "the real right border must be recovered before the homography/cutout stage"
        )
        XCTAssertGreaterThan(r.confidence, 0.25)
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
