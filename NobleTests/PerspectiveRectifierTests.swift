import CoreGraphics
@testable import Noble
import XCTest

/// The rectifier must orient a sideways-photographed card to PORTRAIT (the long
/// physical edge becomes the height) — otherwise landscape captures rectify to a
/// landscape texture or get rejected by the aspect gate. Validated on the golden
/// set; this locks the pure relabel logic.
final class PerspectiveRectifierTests: XCTestCase {
    private func boundingBox(_ points: [CGPoint]) -> CGRect {
        guard let minX = points.map(\.x).min(),
              let maxX = points.map(\.x).max(),
              let minY = points.map(\.y).min(),
              let maxY = points.map(\.y).max()
        else { return .zero }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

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

    func testManualAndROIPathsUseConservativeMargin() {
        XCTAssertGreaterThanOrEqual(
            PerspectiveRectifier.conservativeGutterMargin,
            0.085,
            "Manual/ROI paths need enough source breathing room to recover a slightly inward side edge."
        )
        XCTAssertEqual(
            PerspectiveRectifier.outputMargin(for: "manualOuterCardSafe"),
            PerspectiveRectifier.conservativeGutterMargin,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            PerspectiveRectifier.outputMargin(for: "mlROIRefinedOuterCard"),
            PerspectiveRectifier.conservativeGutterMargin,
            accuracy: 0.0001
        )
        XCTAssertEqual(
            PerspectiveRectifier.outputMargin(for: "mlSegOuterCard"),
            PerspectiveRectifier.segmentationGutterMargin,
            accuracy: 0.0001
        )
        XCTAssertGreaterThan(
            PerspectiveRectifier.segmentationGutterMargin,
            PerspectiveRectifier.gutterMargin,
            "Segmentation paths still need warp breathing room because masks can be slightly inside the real card edge."
        )
        XCTAssertLessThan(
            PerspectiveRectifier.segmentationGutterMargin,
            PerspectiveRectifier.conservativeGutterMargin,
            "A polygon-authoritative path should preserve border pixels without falling back to the full manual/ROI review gutter."
        )
    }

    func testOnlyTrustedSegmentationSourcesUseCompositeRefinement() {
        XCTAssertTrue(PerspectiveRectifier.allowsCompositeRefinement(for: "mlSegOuterCard"))
        XCTAssertTrue(PerspectiveRectifier.allowsCompositeRefinement(for: "twoPassOuterCard"))

        XCTAssertFalse(PerspectiveRectifier.allowsCompositeRefinement(for: "manualOuterCardSafe"))
        XCTAssertFalse(PerspectiveRectifier.allowsCompositeRefinement(for: "mlROIRefinedOuterCard"))
        XCTAssertFalse(PerspectiveRectifier.allowsCompositeRefinement(for: "visionOuterCardConservative"))
    }

    func testConservativePathsCanAttemptGuardedRefinementAfterInitialWarp() {
        XCTAssertTrue(PerspectiveRectifier.attemptsCompositeRefinement(for: "mlROIRefinedOuterCard"))
        XCTAssertTrue(PerspectiveRectifier.attemptsCompositeRefinement(for: "visionOuterCardConservative"))
        XCTAssertTrue(PerspectiveRectifier.attemptsCompositeRefinement(for: "fallbackOuterCard"))
        XCTAssertTrue(PerspectiveRectifier.attemptsCompositeRefinement(for: "manualOuterCardSafe"))

        XCTAssertFalse(
            PerspectiveRectifier.attemptsCompositeRefinement(for: "mlSegOuterCard"),
            "True segmentation must preserve its polygon as matte authority instead of replacing it with composite corners."
        )
        XCTAssertFalse(PerspectiveRectifier.attemptsCompositeRefinement(for: "manualOuterCard"))
    }

    func testAutoQuadUsesStillImageForManualPrefill() throws {
        let image = try XCTUnwrap(UIImage(named: "golden_user_back"))
        let quad = try XCTUnwrap(PerspectiveRectifier.autoQuad(for: image))
        let fill = quad.boundingBox.width * quad.boundingBox.height

        XCTAssertGreaterThan(fill, 0.10)
        XCTAssertLessThan(fill, 0.98)
        XCTAssertLessThan(quad.maxCornerAngleDeviation(aspect: image.size.width / image.size.height), 45)
    }

    func testRefinementMustMatchExpectedGutter() {
        let expected = PerspectiveRectifier.destinationQuad(margin: PerspectiveRectifier.gutterMargin)
        XCTAssertTrue(PerspectiveRectifier.matchesExpectedGutter(expected, expectedMargin: PerspectiveRectifier.gutterMargin))

        let inner = CardQuad(
            topLeft: CGPoint(x: 0.14, y: 0.14),
            topRight: CGPoint(x: 0.86, y: 0.14),
            bottomRight: CGPoint(x: 0.86, y: 0.86),
            bottomLeft: CGPoint(x: 0.14, y: 0.86)
        )
        XCTAssertFalse(PerspectiveRectifier.matchesExpectedGutter(inner, expectedMargin: PerspectiveRectifier.gutterMargin))

        // If the first-pass seed sits slightly inside the real card, the second
        // pass may find a larger physical edge. That must be accepted here so we
        // do not fall back to the smaller virtual quad and cut off a side.
        let recoveredOuter = CardQuad(
            topLeft: CGPoint(x: 0.01, y: 0.01),
            topRight: CGPoint(x: 0.99, y: 0.01),
            bottomRight: CGPoint(x: 0.99, y: 0.99),
            bottomLeft: CGPoint(x: 0.01, y: 0.99)
        )
        XCTAssertTrue(PerspectiveRectifier.matchesExpectedGutter(recoveredOuter, expectedMargin: PerspectiveRectifier.gutterMargin))

        let fullFrame = CardQuad(
            topLeft: CGPoint(x: 0.0, y: 0.0),
            topRight: CGPoint(x: 1.0, y: 0.0),
            bottomRight: CGPoint(x: 1.0, y: 1.0),
            bottomLeft: CGPoint(x: 0.0, y: 1.0)
        )
        XCTAssertFalse(PerspectiveRectifier.isPlausibleOuterBoundary(
            fullFrame,
            imageSize: CGSize(width: 1503, height: 2100),
            expectedMargin: PerspectiveRectifier.gutterMargin
        ))
    }

    func testSegmentationPolygonMapsIntoExpectedRectifiedGutter() throws {
        let imageSize = CGSize(width: 3000, height: 4000)
        let sourceQuad = CardQuad(
            topLeft: CGPoint(x: 0.245, y: 0.122),
            topRight: CGPoint(x: 0.762, y: 0.094),
            bottomRight: CGPoint(x: 0.816, y: 0.886),
            bottomLeft: CGPoint(x: 0.198, y: 0.914)
        )
        func lerp(_ a: CGPoint, _ b: CGPoint, _ t: CGFloat) -> CGPoint {
            CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
        }
        let r: CGFloat = 0.055
        let polygon = [
            lerp(sourceQuad.topLeft, sourceQuad.topRight, r),
            lerp(sourceQuad.topLeft, sourceQuad.topRight, 1 - r),
            lerp(sourceQuad.topRight, sourceQuad.bottomRight, r),
            lerp(sourceQuad.topRight, sourceQuad.bottomRight, 1 - r),
            lerp(sourceQuad.bottomRight, sourceQuad.bottomLeft, r),
            lerp(sourceQuad.bottomRight, sourceQuad.bottomLeft, 1 - r),
            lerp(sourceQuad.bottomLeft, sourceQuad.topLeft, r),
            lerp(sourceQuad.bottomLeft, sourceQuad.topLeft, 1 - r)
        ]

        let mapped = try XCTUnwrap(
            PerspectiveRectifier.rectifiedAlphaPolygonForTesting(
                polygon,
                sourceQuad: sourceQuad,
                margin: PerspectiveRectifier.segmentationGutterMargin,
                imageSize: imageSize
            )
        )

        let box = self.boundingBox(mapped)
        let expected = try XCTUnwrap(
            PerspectiveRectifier.rectifiedPhysicalQuadForTesting(
                sourceQuad: sourceQuad,
                margin: PerspectiveRectifier.segmentationGutterMargin,
                imageSize: imageSize
            )
        ).boundingBox

        XCTAssertEqual(box.minX, expected.minX, accuracy: 0.020)
        XCTAssertEqual(box.minY, expected.minY, accuracy: 0.020)
        XCTAssertEqual(box.maxX, expected.maxX, accuracy: 0.020)
        XCTAssertEqual(box.maxY, expected.maxY, accuracy: 0.020)
        XCTAssertTrue(mapped.allSatisfy { $0.x > 0.004 && $0.x < 0.996 && $0.y > 0.004 && $0.y < 0.996 })
    }

    func testSegmentationPolygonRequiresOuterContourDetail() {
        let imageSize = CGSize(width: 3000, height: 4000)
        let sourceQuad = CardQuad(
            topLeft: CGPoint(x: 0.245, y: 0.122),
            topRight: CGPoint(x: 0.762, y: 0.094),
            bottomRight: CGPoint(x: 0.816, y: 0.886),
            bottomLeft: CGPoint(x: 0.198, y: 0.914)
        )
        let simplifiedHexagon = [
            CGPoint(x: 0.32, y: 0.12),
            CGPoint(x: 0.70, y: 0.10),
            CGPoint(x: 0.81, y: 0.48),
            CGPoint(x: 0.76, y: 0.88),
            CGPoint(x: 0.30, y: 0.91),
            CGPoint(x: 0.20, y: 0.50)
        ]

        XCTAssertNil(
            PerspectiveRectifier.rectifiedAlphaPolygonForTesting(
                simplifiedHexagon,
                sourceQuad: sourceQuad,
                margin: PerspectiveRectifier.segmentationGutterMargin,
                imageSize: imageSize
            ),
            "Final segmentation authority needs 8+ contour points so rounded corners and mild bow are not collapsed into a coarse crop."
        )
    }

    func testSegmentationPolygonRejectsExpandedROIMasNotCardBoundary() {
        let imageSize = CGSize(width: 3000, height: 4000)
        let sourceQuad = CardQuad(
            topLeft: CGPoint(x: 0.245, y: 0.122),
            topRight: CGPoint(x: 0.762, y: 0.094),
            bottomRight: CGPoint(x: 0.816, y: 0.886),
            bottomLeft: CGPoint(x: 0.198, y: 0.914)
        )
        let center = CGPoint(
            x: sourceQuad.corners.reduce(CGFloat(0)) { $0 + $1.x } / 4,
            y: sourceQuad.corners.reduce(CGFloat(0)) { $0 + $1.y } / 4
        )
        func expand(_ point: CGPoint) -> CGPoint {
            CGPoint(
                x: center.x + (point.x - center.x) * (1 + PerspectiveRectifier.segmentationGutterMargin),
                y: center.y + (point.y - center.y) * (1 + PerspectiveRectifier.segmentationGutterMargin)
            )
        }
        let expanded = sourceQuad.corners.map(expand)
        func mid(_ a: CGPoint, _ b: CGPoint) -> CGPoint {
            CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
        }
        let roiLikePolygon = [
            expanded[0], mid(expanded[0], expanded[1]),
            expanded[1], mid(expanded[1], expanded[2]),
            expanded[2], mid(expanded[2], expanded[3]),
            expanded[3], mid(expanded[3], expanded[0])
        ]

        XCTAssertNil(
            PerspectiveRectifier.rectifiedAlphaPolygonForTesting(
                roiLikePolygon,
                sourceQuad: sourceQuad,
                margin: PerspectiveRectifier.segmentationGutterMargin,
                imageSize: imageSize
            ),
            "A polygon that maps to the whole expanded ROI is table/search-region, not a safe card alpha."
        )
    }
}
