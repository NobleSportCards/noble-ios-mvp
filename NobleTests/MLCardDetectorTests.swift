@testable import Noble
import CoreML
import UIKit
import XCTest

final class MLCardDetectorTests: XCTestCase {
    func testModelLoadsFromAppBundle() {
        XCTAssertTrue(MLCardDetector.shared.isAvailable)
    }

    func testDetectsGoldenUserCardRegion() throws {
        let image = try XCTUnwrap(UIImage(named: "golden_user_back"))
        let cg = try XCTUnwrap(image.normalizedUp()?.cgImage)
        let detection = try XCTUnwrap(MLCardDetector.shared.detectBest(in: cg))

        XCTAssertGreaterThan(detection.confidence, 0.25)
        XCTAssertGreaterThan(detection.boundingBox.width * detection.boundingBox.height, 0.20)
        XCTAssertGreaterThan(detection.refinementROI().width, detection.boundingBox.width)
        XCTAssertGreaterThan(detection.refinementROI().height, detection.boundingBox.height)
    }

    func testDetectorRejectsEdgeTouchSeed() {
        let edgeTouch = MLCardDetector.Detection(
            boundingBox: CGRect(x: 0, y: 0.16, width: 0.58, height: 0.74),
            confidence: 0.91,
            label: "card"
        )

        XCTAssertNil(
            MLCardDetector.bestPlausibleSeedForTesting([edgeTouch]),
            "A bbox touching the still edge often means the physical card is clipped; it must not drive auto crop."
        )
    }

    func testDetectorRejectsAmbiguousDisjointSeeds() {
        let leftCard = MLCardDetector.Detection(
            boundingBox: CGRect(x: 0.08, y: 0.18, width: 0.33, height: 0.62),
            confidence: 0.86,
            label: "card"
        )
        let rightCard = MLCardDetector.Detection(
            boundingBox: CGRect(x: 0.56, y: 0.20, width: 0.32, height: 0.60),
            confidence: 0.81,
            label: "card"
        )

        XCTAssertNil(
            MLCardDetector.bestPlausibleSeedForTesting([leftCard, rightCard]),
            "Multiple disjoint card-like boxes should route to review/retake instead of silently choosing one ROI."
        )
    }

    func testDetectorAllowsOverlappingDuplicateSeeds() throws {
        let primary = MLCardDetector.Detection(
            boundingBox: CGRect(x: 0.20, y: 0.12, width: 0.52, height: 0.76),
            confidence: 0.78,
            label: "card"
        )
        let duplicate = MLCardDetector.Detection(
            boundingBox: CGRect(x: 0.22, y: 0.14, width: 0.50, height: 0.72),
            confidence: 0.76,
            label: "card"
        )

        let selected = try XCTUnwrap(MLCardDetector.bestPlausibleSeedForTesting([primary, duplicate]))
        XCTAssertEqual(selected, primary)
    }

    func testRectifierUsesMLROIAsPrimaryAutomaticSeed() throws {
        let image = try XCTUnwrap(UIImage(named: "golden_user_back"))
        let output = PerspectiveRectifier.rectify(still: image, liveQuadHint: nil)
        let source = try XCTUnwrap(output.boundaryFit?.candidate?.source)
        XCTAssertTrue(["mlSegOuterCard", "mlROIRefinedOuterCard"].contains(source), source)
        XCTAssertNotEqual(source, "mlBoxSeedOnly")
    }

    func testSegmenterIsOptionalButNeverReportsBoxOnlySegmentation() throws {
        let image = try XCTUnwrap(UIImage(named: "golden_user_back"))
        let cg = try XCTUnwrap(image.normalizedUp()?.cgImage)

        guard MLCardSegmenter.shared.isAvailable else {
            XCTAssertNil(MLCardSegmenter.shared.segmentBest(in: cg))
            return
        }

        let segmentation = try XCTUnwrap(MLCardSegmenter.shared.segmentBest(in: cg))
        XCTAssertEqual(segmentation.label, "card_visible_outer_boundary")
        XCTAssertEqual(segmentation.source, "mlSegOuterCard")
        XCTAssertGreaterThan(segmentation.polygon.count, 4)
    }

    func testDirectMultiArrayMaskProducesOuterBoundarySegmentation() throws {
        let mask = try MLMultiArray(shape: [1, 1, 64, 64], dataType: .float32)
        self.fillRectangle(mask, shape: [1, 1, 64, 64], xRange: 14 ..< 50, yRange: 8 ..< 56)

        let segmentation = try XCTUnwrap(
            MLCardSegmenter.segmentationForTesting(maskArray: mask, imageSize: CGSize(width: 1024, height: 1024))
        )

        XCTAssertEqual(segmentation.label, "card_visible_outer_boundary")
        XCTAssertEqual(segmentation.source, "mlSegOuterCard")
        XCTAssertGreaterThan(segmentation.polygon.count, 20)
        XCTAssertEqual(segmentation.boundary.topLeft.x, 14.0 / 64.0, accuracy: 0.04)
        XCTAssertEqual(segmentation.boundary.bottomRight.y, 55.0 / 64.0, accuracy: 0.04)
    }

    func testBoundaryPolygonTracesMaskContourWithoutAngularJumps() {
        let width = 80
        let height = 80
        var mask = [UInt8](repeating: 0, count: width * height)
        for y in 8 ..< 72 {
            for x in 16 ..< 64 {
                mask[y * width + x] = 255
            }
        }
        // Concave bite simulates a conservative/irregular segmentation edge.
        // The polygon must follow the real mask contour in order, not connect
        // boundary pixels by radial angle and jump across the card.
        for y in 30 ..< 44 {
            for x in 50 ..< 64 {
                mask[y * width + x] = 0
            }
        }

        let polygon = MLCardSegmenter.boundaryPolygonForTesting(mask: mask, width: width, height: height)

        XCTAssertGreaterThan(polygon.count, 80)
        XCTAssertFalse(self.polygonSelfIntersects(polygon))
        XCTAssertLessThanOrEqual(
            self.maxStepPixels(polygon, width: width, height: height),
            3.0,
            "Mask contour points should be chained around the boundary without jumping across the interior."
        )
    }

    func testRawYoloSegMultiArraysProduceOuterBoundarySegmentation() throws {
        let detections = try MLMultiArray(shape: [1, 9, 2], dataType: .float32)
        let prototypes = try MLMultiArray(shape: [1, 4, 64, 64], dataType: .float32)

        for y in 0 ..< 64 {
            for x in 0 ..< 64 {
                let inside = (14 ..< 50).contains(x) && (8 ..< 56).contains(y)
                self.set(prototypes, [0, 0, y, x], inside ? 1 : -1)
                self.set(prototypes, [0, 1, y, x], 0)
                self.set(prototypes, [0, 2, y, x], 0)
                self.set(prototypes, [0, 3, y, x], 0)
            }
        }

        // Tensor layout mirrors common Ultralytics CoreML raw segmentation:
        // [batch, attributes, candidates] where attributes are
        // cx, cy, w, h, class_score, mask_coefficients...
        self.set(detections, [0, 0, 0], 0.5)
        self.set(detections, [0, 1, 0], 0.5)
        self.set(detections, [0, 2, 0], 0.6)
        self.set(detections, [0, 3, 0], 0.8)
        self.set(detections, [0, 4, 0], 0.94)
        self.set(detections, [0, 5, 0], 10)
        self.set(detections, [0, 6, 0], 0)
        self.set(detections, [0, 7, 0], 0)
        self.set(detections, [0, 8, 0], 0)

        self.set(detections, [0, 4, 1], 0.1)

        let segmentation = try XCTUnwrap(
            MLCardSegmenter.yoloSegmentationForTesting(
                arrays: [detections, prototypes],
                imageSize: CGSize(width: 1024, height: 1024)
            )
        )

        XCTAssertEqual(segmentation.label, "card_visible_outer_boundary")
        XCTAssertEqual(segmentation.source, "mlSegOuterCard")
        XCTAssertGreaterThan(segmentation.confidence, 0.9)
        XCTAssertGreaterThan(segmentation.polygon.count, 20)
        XCTAssertEqual(segmentation.boundary.topRight.x, 49.0 / 64.0, accuracy: 0.04)
    }

    func testRawYoloSegAcceptsModerateConfidenceOuterMaskWhenGeometryIsClean() throws {
        let detections = try MLMultiArray(shape: [1, 9, 2], dataType: .float32)
        let prototypes = try MLMultiArray(shape: [1, 4, 64, 64], dataType: .float32)

        for y in 0 ..< 64 {
            for x in 0 ..< 64 {
                let inside = (13 ..< 51).contains(x) && (7 ..< 57).contains(y)
                self.set(prototypes, [0, 0, y, x], inside ? 1 : -1)
                self.set(prototypes, [0, 1, y, x], 0)
                self.set(prototypes, [0, 2, y, x], 0)
                self.set(prototypes, [0, 3, y, x], 0)
            }
        }

        self.set(detections, [0, 0, 0], 0.5)
        self.set(detections, [0, 1, 0], 0.5)
        self.set(detections, [0, 2, 0], 0.62)
        self.set(detections, [0, 3, 0], 0.82)
        self.set(detections, [0, 4, 0], 0.31)
        self.set(detections, [0, 5, 0], 10)
        self.set(detections, [0, 6, 0], 0)
        self.set(detections, [0, 7, 0], 0)
        self.set(detections, [0, 8, 0], 0)

        self.set(detections, [0, 4, 1], 0.1)

        let segmentation = try XCTUnwrap(
            MLCardSegmenter.yoloSegmentationForTesting(
                arrays: [detections, prototypes],
                imageSize: CGSize(width: 1024, height: 1024)
            )
        )

        XCTAssertEqual(segmentation.source, "mlSegOuterCard")
        XCTAssertGreaterThan(segmentation.polygon.count, 20)
        XCTAssertEqual(segmentation.boundary.topLeft.x, 13.0 / 64.0, accuracy: 0.04)
        XCTAssertEqual(segmentation.boundary.bottomRight.y, 56.0 / 64.0, accuracy: 0.04)
    }

    func testRawYoloSegChoosesCompleteOuterMaskOverHigherConfidenceInnerMask() throws {
        let detections = try MLMultiArray(shape: [1, 9, 2], dataType: .float32)
        let prototypes = try MLMultiArray(shape: [1, 4, 64, 64], dataType: .float32)

        for y in 0 ..< 64 {
            for x in 0 ..< 64 {
                let outer = (12 ..< 52).contains(x) && (6 ..< 58).contains(y)
                let inner = (22 ..< 43).contains(x) && (18 ..< 45).contains(y)
                self.set(prototypes, [0, 0, y, x], outer ? 1 : -1)
                self.set(prototypes, [0, 1, y, x], inner ? 1 : -1)
                self.set(prototypes, [0, 2, y, x], 0)
                self.set(prototypes, [0, 3, y, x], 0)
            }
        }

        // Candidate 0 is the tempting mistake: high confidence, but only an
        // internal art/text region. Candidate 1 is the physical outer card.
        self.set(detections, [0, 0, 0], 0.5)
        self.set(detections, [0, 1, 0], 0.5)
        self.set(detections, [0, 2, 0], 0.30)
        self.set(detections, [0, 3, 0], 0.42)
        self.set(detections, [0, 4, 0], 0.98)
        self.set(detections, [0, 5, 0], 0)
        self.set(detections, [0, 6, 0], 10)
        self.set(detections, [0, 7, 0], 0)
        self.set(detections, [0, 8, 0], 0)

        self.set(detections, [0, 0, 1], 0.5)
        self.set(detections, [0, 1, 1], 0.5)
        self.set(detections, [0, 2, 1], 0.62)
        self.set(detections, [0, 3, 1], 0.82)
        self.set(detections, [0, 4, 1], 0.72)
        self.set(detections, [0, 5, 1], 10)
        self.set(detections, [0, 6, 1], 0)
        self.set(detections, [0, 7, 1], 0)
        self.set(detections, [0, 8, 1], 0)

        let segmentation = try XCTUnwrap(
            MLCardSegmenter.yoloSegmentationForTesting(
                arrays: [detections, prototypes],
                imageSize: CGSize(width: 1024, height: 1024)
            )
        )

        XCTAssertEqual(segmentation.boundary.topLeft.x, 12.0 / 64.0, accuracy: 0.04)
        XCTAssertEqual(segmentation.boundary.bottomRight.y, 57.0 / 64.0, accuracy: 0.04)
    }

    func testBestSegmentationPrefersPlausibleOuterBoundaryOverTinyHighConfidenceMask() throws {
        let tiny = MLCardSegmenter.Segmentation(
            boundary: CardQuad(
                topLeft: CGPoint(x: 0.46, y: 0.43),
                topRight: CGPoint(x: 0.54, y: 0.43),
                bottomRight: CGPoint(x: 0.54, y: 0.55),
                bottomLeft: CGPoint(x: 0.46, y: 0.55)
            ),
            polygon: self.rectanglePolygon(x1: 0.46, y1: 0.43, x2: 0.54, y2: 0.55),
            confidence: 0.99,
            label: "card_visible_outer_boundary",
            source: "mlSegOuterCard"
        )
        let card = MLCardSegmenter.Segmentation(
            boundary: CardQuad(
                topLeft: CGPoint(x: 0.24, y: 0.14),
                topRight: CGPoint(x: 0.76, y: 0.14),
                bottomRight: CGPoint(x: 0.76, y: 0.86),
                bottomLeft: CGPoint(x: 0.24, y: 0.86)
            ),
            polygon: self.rectanglePolygon(x1: 0.24, y1: 0.14, x2: 0.76, y2: 0.86),
            confidence: 0.80,
            label: "card_visible_outer_boundary",
            source: "mlSegOuterCard"
        )

        let selected = try XCTUnwrap(
            MLCardSegmenter.bestSegmentationForTesting(
                [tiny, card],
                imageSize: CGSize(width: 1000, height: 1000)
            )
        )

        XCTAssertEqual(selected.boundary, card.boundary)
    }

    func testBestSegmentationRejectsSmallInternalRectangleAsCropAuthority() {
        let internalArtwork = MLCardSegmenter.Segmentation(
            boundary: CardQuad(
                topLeft: CGPoint(x: 0.40, y: 0.34),
                topRight: CGPoint(x: 0.60, y: 0.34),
                bottomRight: CGPoint(x: 0.60, y: 0.62),
                bottomLeft: CGPoint(x: 0.40, y: 0.62)
            ),
            polygon: self.rectanglePolygon(x1: 0.40, y1: 0.34, x2: 0.60, y2: 0.62),
            confidence: 0.99,
            label: "card_visible_outer_boundary",
            source: "mlSegOuterCard"
        )

        let selected = MLCardSegmenter.bestSegmentationForTesting(
            [internalArtwork],
            imageSize: CGSize(width: 1000, height: 1000)
        )

        XCTAssertNil(
            selected,
            "A small inner art/text rectangle must be rejected even when its model confidence is high."
        )
    }

    func testBestSegmentationRejectsFrameTouchingMaskAsCropAuthority() {
        let frameTouching = MLCardSegmenter.Segmentation(
            boundary: CardQuad(
                topLeft: CGPoint(x: 0.00, y: 0.023),
                topRight: CGPoint(x: 0.943, y: 0.102),
                bottomRight: CGPoint(x: 1.003, y: 0.935),
                bottomLeft: CGPoint(x: 0.00, y: 0.965)
            ),
            polygon: self.rectanglePolygon(x1: 0.00, y1: 0.023, x2: 1.003, y2: 0.965),
            confidence: 0.90,
            label: "card_visible_outer_boundary",
            source: "mlSegOuterCard"
        )

        let selected = MLCardSegmenter.bestSegmentationForTesting(
            [frameTouching],
            imageSize: CGSize(width: 1503, height: 2100)
        )

        XCTAssertNil(
            selected,
            "A high-confidence mask that touches or overflows the still frame is not safe outer-card crop authority."
        )
    }

    func testBestSegmentationRejectsFourPointBboxAsCropAuthority() {
        let rotatedBoxOnly = MLCardSegmenter.Segmentation(
            boundary: CardQuad(
                topLeft: CGPoint(x: 0.26, y: 0.12),
                topRight: CGPoint(x: 0.78, y: 0.18),
                bottomRight: CGPoint(x: 0.70, y: 0.88),
                bottomLeft: CGPoint(x: 0.18, y: 0.82)
            ),
            polygon: [
                CGPoint(x: 0.26, y: 0.12),
                CGPoint(x: 0.78, y: 0.18),
                CGPoint(x: 0.70, y: 0.88),
                CGPoint(x: 0.18, y: 0.82)
            ],
            confidence: 0.96,
            label: "card_visible_outer_boundary",
            source: "mlSegOuterCard"
        )

        let selected = MLCardSegmenter.bestSegmentationForTesting(
            [rotatedBoxOnly],
            imageSize: CGSize(width: 1200, height: 1600)
        )

        XCTAssertNil(
            selected,
            "A four-point rotated bbox can seed review, but final crop authority must be a mask/polygon contour."
        )
    }

    private func fillRectangle(
        _ array: MLMultiArray,
        shape: [Int],
        xRange: Range<Int>,
        yRange: Range<Int>
    ) {
        for y in 0 ..< shape[2] {
            for x in 0 ..< shape[3] {
                self.set(array, [0, 0, y, x], xRange.contains(x) && yRange.contains(y) ? 1 : 0)
            }
        }
    }

    private func set(_ array: MLMultiArray, _ indices: [Int], _ value: Float) {
        array[indices.map { NSNumber(value: $0) }] = NSNumber(value: value)
    }

    private func rectanglePolygon(x1: CGFloat, y1: CGFloat, x2: CGFloat, y2: CGFloat) -> [CGPoint] {
        let steps = 6
        var points: [CGPoint] = []
        for index in 0 ..< steps {
            let t = CGFloat(index) / CGFloat(steps)
            points.append(CGPoint(x: x1 + (x2 - x1) * t, y: y1))
        }
        for index in 0 ..< steps {
            let t = CGFloat(index) / CGFloat(steps)
            points.append(CGPoint(x: x2, y: y1 + (y2 - y1) * t))
        }
        for index in 0 ..< steps {
            let t = CGFloat(index) / CGFloat(steps)
            points.append(CGPoint(x: x2 - (x2 - x1) * t, y: y2))
        }
        for index in 0 ..< steps {
            let t = CGFloat(index) / CGFloat(steps)
            points.append(CGPoint(x: x1, y: y2 - (y2 - y1) * t))
        }
        return points
    }

    private func maxStepPixels(_ polygon: [CGPoint], width: Int, height: Int) -> CGFloat {
        guard polygon.count >= 2 else { return 0 }
        var maxStep: CGFloat = 0
        for index in polygon.indices {
            let a = polygon[index]
            let b = polygon[(index + 1) % polygon.count]
            maxStep = max(
                maxStep,
                hypot((a.x - b.x) * CGFloat(width), (a.y - b.y) * CGFloat(height))
            )
        }
        return maxStep
    }

    private func polygonSelfIntersects(_ polygon: [CGPoint]) -> Bool {
        guard polygon.count >= 5 else { return false }

        func ccw(_ a: CGPoint, _ b: CGPoint, _ c: CGPoint) -> Bool {
            (c.y - a.y) * (b.x - a.x) > (b.y - a.y) * (c.x - a.x)
        }

        func intersects(_ a: CGPoint, _ b: CGPoint, _ c: CGPoint, _ d: CGPoint) -> Bool {
            ccw(a, c, d) != ccw(b, c, d) && ccw(a, b, c) != ccw(a, b, d)
        }

        for i in polygon.indices {
            let a = polygon[i]
            let b = polygon[(i + 1) % polygon.count]
            guard i + 2 < polygon.count else { continue }
            for j in (i + 2) ..< polygon.count {
                if (j + 1) % polygon.count == i { continue }
                if i == 0, j == polygon.count - 1 { continue }
                let c = polygon[j]
                let d = polygon[(j + 1) % polygon.count]
                if intersects(a, b, c, d) { return true }
            }
        }
        return false
    }
}
