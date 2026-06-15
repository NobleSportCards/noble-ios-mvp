@testable import Noble
import UIKit
import XCTest

/// The cutout silhouette is now a clean geometric rounded rectangle (no ML
/// matte), so it must produce a filled, non-holed cutout deterministically —
/// including in CI / the Simulator, where the Neural Engine isn't available.
final class CardMatteServiceTests: XCTestCase {
    private func solidCard(_ w: Int, _ h: Int) -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: w, height: h)).image { ctx in
            UIColor(red: 0.2, green: 0.4, blue: 0.7, alpha: 1).setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        }
    }

    /// Renders an image's alpha into a top-left-origin byte grid.
    private func alphaGrid(_ image: UIImage) -> (a: [UInt8], w: Int, h: Int) {
        let cg = image.cgImage!
        let w = cg.width, h = cg.height
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        let ctx = CGContext(
            data: &bytes, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        return (bytes, w, h)
    }

    func testRawCutoutIsFilledRoundedRect() {
        guard let cutout = CardMatteService.makeCutout(from: solidCard(600, 840), holderType: .raw) else {
            return XCTFail("makeCutout returned nil (must work without a Neural Engine matte)")
        }
        XCTAssertEqual(cutout.cornerRadiusFraction, CardMatteService.cornerRadiusFraction, accuracy: 0.0001)

        let (a, w, h) = self.alphaGrid(cutout.image)
        func alpha(_ x: Int, _ y: Int) -> UInt8 {
            a[(y * w + x) * 4 + 3]
        }

        // Body fully opaque (no holes / missing pieces).
        XCTAssertGreaterThan(alpha(w / 2, h / 2), 250)
        XCTAssertGreaterThan(alpha(w / 2, 4), 250) // top-edge middle is opaque
        // Corner is transparent (rounded silhouette).
        XCTAssertLessThan(alpha(1, 1), 10)
    }

    /// Regression for the reported defect: when the card sits a few degrees
    /// skewed in the rectified frame, the rounded-QUAD cutout must FOLLOW the
    /// card's actual corners (no border clipped) rather than cut an axis-aligned
    /// rectangle that eats the protruding corner.
    func testQuadCutoutFollowsRotatedCornersWithoutClipping() throws {
        let w = 700, h = 980
        let theta = 4.0 * Double.pi / 180.0
        let center = CGPoint(x: 0.5, y: 0.5)
        func rotate(_ p: CGPoint) -> CGPoint {
            let dx = p.x - center.x, dy = p.y - center.y
            return CGPoint(
                x: center.x + dx * CGFloat(cos(theta)) - dy * CGFloat(sin(theta)),
                y: center.y + dx * CGFloat(sin(theta)) + dy * CGFloat(cos(theta))
            )
        }
        let quad = CardQuad(
            topLeft: rotate(CGPoint(x: 0.1, y: 0.1)), topRight: rotate(CGPoint(x: 0.9, y: 0.1)),
            bottomRight: rotate(CGPoint(x: 0.9, y: 0.9)), bottomLeft: rotate(CGPoint(x: 0.1, y: 0.9))
        )
        guard let cutout = CardMatteService.makeCutout(
            from: solidCard(w, h), cornerRadiusFraction: 0.05, preciseCorners: quad
        ) else { return XCTFail("quad cutout returned nil") }

        let (a, cw, ch) = self.alphaGrid(cutout.image)
        func alpha(_ x: Int, _ y: Int) -> UInt8 {
            a[(min(max(y, 0), ch - 1) * cw + min(max(x, 0), cw - 1)) * 4 + 3]
        }
        // Map a normalized (full-image) point into the cropped cutout's pixels.
        let xs = quad.corners.map(\.x), ys = quad.corners.map(\.y)
        let originX = try XCTUnwrap(xs.min()) * CGFloat(w), originY = try XCTUnwrap(ys.min()) * CGFloat(h)
        func crop(_ p: CGPoint) -> (Int, Int) {
            (Int(p.x * CGFloat(w) - originX), Int(p.y * CGFloat(h) - originY))
        }

        // Center is opaque.
        XCTAssertGreaterThan(alpha(cw / 2, ch / 2), 250)
        // A point just inside the ROTATED top-right corner is opaque — an
        // axis-aligned cutout would have clipped this (the defect).
        let inside = CGPoint(
            x: quad.topRight.x * 0.85 + center.x * 0.15,
            y: quad.topRight.y * 0.85 + center.y * 0.15
        )
        let (ix, iy) = crop(inside)
        XCTAssertGreaterThan(alpha(ix, iy), 200, "rounded-quad must follow the rotated corner (no clip)")
        // The cropped bbox's top-right pixel corner lies OUTSIDE the rotated
        // quad → it must be cut (proves the alpha is a quad, not the bbox rect).
        XCTAssertLessThan(alpha(cw - 2, 2), 10, "bbox corner outside the card must be transparent")
    }
}
