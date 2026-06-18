@testable import Noble
import XCTest

final class CaptureGeometryTests: XCTestCase {
    // MARK: — Corner ordering

    func testOrdersShuffledCorners() {
        let tl = CGPoint(x: 0.2, y: 0.1)
        let tr = CGPoint(x: 0.8, y: 0.12)
        let br = CGPoint(x: 0.82, y: 0.9)
        let bl = CGPoint(x: 0.18, y: 0.88)

        let quad = CardQuad(unordered: [br, tl, bl, tr])
        XCTAssertNotNil(quad)
        XCTAssertEqual(quad?.topLeft, tl)
        XCTAssertEqual(quad?.topRight, tr)
        XCTAssertEqual(quad?.bottomRight, br)
        XCTAssertEqual(quad?.bottomLeft, bl)
    }

    func testRejectsDegenerateCorners() {
        let p = CGPoint(x: 0.5, y: 0.5)
        XCTAssertNil(CardQuad(unordered: [p, p, CGPoint(x: 0.6, y: 0.6), CGPoint(x: 0.4, y: 0.6)]))
        XCTAssertNil(CardQuad(unordered: [p, CGPoint(x: 0.6, y: 0.6)]))
    }

    func testVisionYFlip() {
        // Vision: bottom-left origin. A card near the TOP of the image has
        // HIGH y in Vision space and must land at LOW y in our space.
        let quad = CardQuad(
            visionTopLeft: CGPoint(x: 0.2, y: 0.9),
            topRight: CGPoint(x: 0.8, y: 0.9),
            bottomRight: CGPoint(x: 0.8, y: 0.4),
            bottomLeft: CGPoint(x: 0.2, y: 0.4)
        )
        XCTAssertEqual(quad.topLeft.y, 0.1, accuracy: 1e-9)
        XCTAssertEqual(quad.bottomLeft.y, 0.6, accuracy: 1e-9)
    }

    // MARK: — Metrics

    func testAxisAlignedQuadHasNoAngleDeviation() {
        let quad = CardQuad(
            topLeft: CGPoint(x: 0.2, y: 0.2),
            topRight: CGPoint(x: 0.8, y: 0.2),
            bottomRight: CGPoint(x: 0.8, y: 0.8),
            bottomLeft: CGPoint(x: 0.2, y: 0.8)
        )
        XCTAssertEqual(quad.maxCornerAngleDeviation, 0, accuracy: 0.01)
        XCTAssertEqual(quad.fillFraction, 0.36, accuracy: 0.001)
    }

    func testSkewedQuadReportsAngleDeviation() {
        // Strong keystone: top edge much narrower than bottom.
        let quad = CardQuad(
            topLeft: CGPoint(x: 0.35, y: 0.2),
            topRight: CGPoint(x: 0.65, y: 0.2),
            bottomRight: CGPoint(x: 0.9, y: 0.8),
            bottomLeft: CGPoint(x: 0.1, y: 0.8)
        )
        XCTAssertGreaterThan(quad.maxCornerAngleDeviation, 10)
    }

    /// A TRUE rectangle (90° corners in pixels) rotated 20° inside a tall
    /// 1000×2000 image. In normalized (unit-square) space the anisotropy makes
    /// its corners read a large false deviation; the aspect-corrected metric
    /// must recover ~0° — so the manual-corner guard doesn't mis-measure a
    /// legitimately rotated card.
    func testRotatedRectangleNeedsAspectCorrection() {
        // Corners = a 400×800px rect centred at (500,1000), rotated 20°, then
        // divided by (W=1000, H=2000).
        let quad = CardQuad(
            topLeft: CGPoint(x: 0.448870, y: 0.277859),
            topRight: CGPoint(x: 0.824747, y: 0.346263),
            bottomRight: CGPoint(x: 0.551130, y: 0.722141),
            bottomLeft: CGPoint(x: 0.175253, y: 0.653737)
        )
        // Naïve (unit-square) reading is badly distorted…
        XCTAssertGreaterThan(quad.maxCornerAngleDeviation, 15)
        // …but in the image's true pixel space the rectangle is square again.
        XCTAssertEqual(quad.maxCornerAngleDeviation(aspect: 1000.0 / 2000.0), 0, accuracy: 0.5)
    }

    func testMeanCornerDistance() {
        let a = CardQuad(
            topLeft: .zero,
            topRight: CGPoint(x: 1, y: 0),
            bottomRight: CGPoint(x: 1, y: 1),
            bottomLeft: CGPoint(x: 0, y: 1)
        )
        var b = a
        b.topLeft = CGPoint(x: 0.04, y: 0.03) // distance 0.05
        XCTAssertEqual(a.meanCornerDistance(to: b), 0.05 / 4, accuracy: 1e-9)
    }

    func testExpandedOutwardProtectsManualQuadBorder() {
        let quad = CardQuad(
            topLeft: CGPoint(x: 0.30, y: 0.20),
            topRight: CGPoint(x: 0.70, y: 0.20),
            bottomRight: CGPoint(x: 0.70, y: 0.80),
            bottomLeft: CGPoint(x: 0.30, y: 0.80)
        )

        let expanded = quad.expandedOutward(by: 0.05)

        XCTAssertLessThan(expanded.topLeft.x, quad.topLeft.x)
        XCTAssertLessThan(expanded.topLeft.y, quad.topLeft.y)
        XCTAssertGreaterThan(expanded.bottomRight.x, quad.bottomRight.x)
        XCTAssertGreaterThan(expanded.bottomRight.y, quad.bottomRight.y)
        XCTAssertGreaterThan(expanded.fillFraction, quad.fillFraction)
    }

    func testExpandedOutwardClampsToFrame() {
        let quad = CardQuad(
            topLeft: CGPoint(x: 0.01, y: 0.02),
            topRight: CGPoint(x: 0.99, y: 0.02),
            bottomRight: CGPoint(x: 0.99, y: 0.98),
            bottomLeft: CGPoint(x: 0.01, y: 0.98)
        )

        let expanded = quad.expandedOutward(by: 0.10)

        for corner in expanded.corners {
            XCTAssertGreaterThanOrEqual(corner.x, 0)
            XCTAssertLessThanOrEqual(corner.x, 1)
            XCTAssertGreaterThanOrEqual(corner.y, 0)
            XCTAssertLessThanOrEqual(corner.y, 1)
        }
        XCTAssertEqual(expanded.topLeft.x, 0, accuracy: 0.0001)
        XCTAssertEqual(expanded.bottomRight.y, 1, accuracy: 0.0001)
    }

    // MARK: — Aspect-fill mapping

    func testAspectFillCenterMapsToCenter() {
        let center = AspectFillMapper.viewPoint(
            fromNormalized: CGPoint(x: 0.5, y: 0.5),
            imageSize: CGSize(width: 1080, height: 1920),
            viewSize: CGSize(width: 390, height: 844)
        )
        XCTAssertEqual(center.x, 195, accuracy: 0.5)
        XCTAssertEqual(center.y, 422, accuracy: 0.5)
    }

    func testAspectFillWiderImageCropsHorizontally() {
        // Image 2:1 in a square view → scale by height, x overflows evenly.
        let view = CGSize(width: 100, height: 100)
        let image = CGSize(width: 200, height: 100)
        let left = AspectFillMapper.viewPoint(fromNormalized: CGPoint(x: 0, y: 0), imageSize: image, viewSize: view)
        let right = AspectFillMapper.viewPoint(fromNormalized: CGPoint(x: 1, y: 1), imageSize: image, viewSize: view)
        XCTAssertEqual(left.x, -50, accuracy: 0.001)
        XCTAssertEqual(left.y, 0, accuracy: 0.001)
        XCTAssertEqual(right.x, 150, accuracy: 0.001)
        XCTAssertEqual(right.y, 100, accuracy: 0.001)
    }
}
