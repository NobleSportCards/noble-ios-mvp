import CoreGraphics
@testable import Noble
import XCTest

final class CardBoundaryRefinerTests: XCTestCase {
    /// A confidence mask with a known rounded rectangle (symmetric inset, so
    /// the top-first byte order doesn't matter).
    private func roundedRectMask(w: Int, h: Int, inset: Int, radius: CGFloat) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: w * h)
        let space = CGColorSpaceCreateDeviceGray()
        let ctx = CGContext(
            data: &bytes, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
            space: space, bitmapInfo: CGImageAlphaInfo.none.rawValue
        )!
        ctx.setFillColor(gray: 1, alpha: 1)
        let rect = CGRect(x: inset, y: inset, width: w - 2 * inset, height: h - 2 * inset)
        ctx.addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
        ctx.fillPath()
        return bytes
    }

    func testRefineRecoversVirtualCornersAndRadius() {
        let w = 400, h = 560, inset = 40
        let radius: CGFloat = 20
        let mask = self.roundedRectMask(w: w, h: h, inset: inset, radius: radius)

        guard let refined = CardBoundaryRefiner.refine(mask: mask, width: w, height: h) else {
            return XCTFail("refine returned nil")
        }

        // Virtual corners are the extrapolated SHARP corners = the rect corners.
        XCTAssertEqual(refined.quad.topLeft.x, CGFloat(inset) / CGFloat(w), accuracy: 0.02)
        XCTAssertEqual(refined.quad.topLeft.y, CGFloat(inset) / CGFloat(h), accuracy: 0.02)
        XCTAssertEqual(refined.quad.bottomRight.x, CGFloat(w - inset) / CGFloat(w), accuracy: 0.02)
        XCTAssertEqual(refined.quad.bottomRight.y, CGFloat(h - inset) / CGFloat(h), accuracy: 0.02)

        // Radius fraction ≈ radius / short side (= w - 2·inset = 320).
        XCTAssertEqual(refined.cornerRadiusFraction, radius / CGFloat(w - 2 * inset), accuracy: 0.012)
    }

    func testRadiusRobustToStrayPixel() {
        let w = 400, h = 560, inset = 40
        let radius: CGFloat = 20
        var mask = self.roundedRectMask(w: w, h: h, inset: inset, radius: radius)
        // A stray foreground speck just inside the top-left virtual corner, OFF
        // the 45° diagonal — the kind of mask noise that collapsed the old
        // nearest-pixel estimate to a tiny radius.
        mask[41 * w + 43] = 255

        guard let refined = CardBoundaryRefiner.refine(mask: mask, width: w, height: h) else {
            return XCTFail("refine returned nil")
        }
        // The bisector walk only samples the diagonal, so it ignores the speck
        // and keeps the true ~0.0625 radius (not a collapsed under-estimate).
        XCTAssertGreaterThan(refined.cornerRadiusFraction, 0.045)
    }

    func testFitLineHorizontal() {
        let points: [(CGFloat, CGFloat)] = (0 ... 10).map { (CGFloat($0), 5.0) }
        guard let line = CardBoundaryRefiner.fitLine(points) else { return XCTFail("nil") }
        // y = 5 → unit normal ~ (0, ±1).
        XCTAssertEqual(abs(line.a), 0, accuracy: 0.001)
        XCTAssertEqual(abs(line.b), 1, accuracy: 0.001)
    }

    func testIntersectAtOrigin() {
        // y=0 (a=0,b=1,c=0) ∩ x=0 (a=1,b=0,c=0) → origin.
        let p = CardBoundaryRefiner.intersect((0, 1, 0), (1, 0, 0))
        XCTAssertEqual(p?.0 ?? .nan, 0, accuracy: 0.001)
        XCTAssertEqual(p?.1 ?? .nan, 0, accuracy: 0.001)
    }
}
