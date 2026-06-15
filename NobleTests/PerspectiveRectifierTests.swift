import CoreGraphics
@testable import Noble
import XCTest

/// The rectifier must orient a sideways-photographed card to PORTRAIT (the long
/// physical edge becomes the height) — otherwise landscape captures rectify to a
/// landscape texture or get rejected by the aspect gate. Validated on the golden
/// set; this locks the pure relabel logic.
final class PerspectiveRectifierTests: XCTestCase {
    private func edges(_ q: CardQuad, w: CGFloat, h: CGFloat) -> (top: CGFloat, side: CGFloat) {
        func px(_ p: CGPoint) -> CGPoint {
            CGPoint(x: p.x * w, y: p.y * h)
        }
        let tl = px(q.topLeft), tr = px(q.topRight), br = px(q.bottomRight), bl = px(q.bottomLeft)
        let top = (hypot(tr.x - tl.x, tr.y - tl.y) + hypot(br.x - bl.x, br.y - bl.y)) / 2
        let side = (hypot(bl.x - tl.x, bl.y - tl.y) + hypot(br.x - tr.x, br.y - tr.y)) / 2
        return (top, side)
    }

    func testLandscapeQuadRotatedToPortrait() {
        let landscape = CardQuad(
            topLeft: CGPoint(x: 0.1, y: 0.4), topRight: CGPoint(x: 0.9, y: 0.4),
            bottomRight: CGPoint(x: 0.9, y: 0.6), bottomLeft: CGPoint(x: 0.1, y: 0.6)
        )
        let before = self.edges(landscape, w: 1000, h: 1000)
        XCTAssertGreaterThan(before.top, before.side, "fixture must start landscape")

        let rotated = PerspectiveRectifier.rotatedToPortrait(landscape, imageW: 1000, imageH: 1000)
        let after = self.edges(rotated, w: 1000, h: 1000)
        XCTAssertLessThan(after.top, after.side, "after rotation the top edge must be the SHORT side (portrait)")
    }

    func testPortraitQuadUnchanged() {
        let portrait = CardQuad(
            topLeft: CGPoint(x: 0.4, y: 0.1), topRight: CGPoint(x: 0.6, y: 0.1),
            bottomRight: CGPoint(x: 0.6, y: 0.9), bottomLeft: CGPoint(x: 0.4, y: 0.9)
        )
        let rotated = PerspectiveRectifier.rotatedToPortrait(portrait, imageW: 1000, imageH: 1000)
        XCTAssertEqual(rotated, portrait, "already-portrait quad must be left unchanged")
    }
}
