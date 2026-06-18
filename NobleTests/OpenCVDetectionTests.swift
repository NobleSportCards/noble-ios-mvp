@testable import Noble
import UIKit
import XCTest

/// Exercises the OpenCV detection + metric warp path on a synthesized
/// perspective-distorted card (a convex quad of known corners on a contrasting
/// background). The detector must recover the corners to within a few pixels and
/// the rectifier must warp the card to the canonical portrait ratio.
final class OpenCVDetectionTests: XCTestCase {
    /// Draws a filled quad (the "card") on a contrasting background.
    private func cardImage(corners: [CGPoint], size: CGSize) -> UIImage {
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            UIColor(white: 0.85, alpha: 1).setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            let path = UIBezierPath()
            path.move(to: corners[0])
            corners.dropFirst().forEach { path.addLine(to: $0) }
            path.close()
            UIColor(red: 0.10, green: 0.16, blue: 0.52, alpha: 1).setFill()
            path.fill()
        }
    }

    private func insetQuad(_ corners: [CGPoint], fraction: CGFloat) -> [CGPoint] {
        let center = CGPoint(
            x: corners.map(\.x).reduce(0, +) / CGFloat(corners.count),
            y: corners.map(\.y).reduce(0, +) / CGFloat(corners.count)
        )
        return corners.map { point in
            CGPoint(
                x: center.x + (point.x - center.x) * fraction,
                y: center.y + (point.y - center.y) * fraction
            )
        }
    }

    private func shoelaceArea(_ points: [CGPoint]) -> CGFloat {
        guard points.count >= 3 else { return 0 }
        var area: CGFloat = 0
        for index in points.indices {
            let next = points[(index + 1) % points.count]
            area += points[index].x * next.y - next.x * points[index].y
        }
        return abs(area) * 0.5
    }

    /// A portrait card tilted in perspective (top edge nearer/narrower).
    private let groundTruth = [
        CGPoint(x: 250, y: 150), // TL
        CGPoint(x: 560, y: 200), // TR
        CGPoint(x: 600, y: 820), // BR
        CGPoint(x: 210, y: 770) // BL
    ]

    func testDetectsSyntheticCardCorners() {
        let image = self.cardImage(corners: self.groundTruth, size: CGSize(width: 800, height: 1000))
        let detected = OpenCVCardPipeline.detectCardQuad(image)
        XCTAssertEqual(detected.count, 4, "should detect a quad")
        for (i, gt) in self.groundTruth.enumerated() {
            let d = detected[i]
            XCTAssertEqual(d.x, gt.x, accuracy: 12, "corner \(i) x")
            XCTAssertEqual(d.y, gt.y, accuracy: 12, "corner \(i) y")
        }
    }

    func testRectifyProducesCanonicalPortrait() throws {
        let image = self.cardImage(corners: self.groundTruth, size: CGSize(width: 800, height: 1000))
        let result = try XCTUnwrap(
            OpenCVCardPipeline.rectify(image, videoFieldOfView: nil, outHeight: 2100),
            "rectify should succeed on a clear synthetic card"
        )
        // No measured intrinsics ⇒ snaps to the canonical card ratio.
        XCTAssertEqual(result.aspect, 63.0 / 88.0, accuracy: 0.001)
        // Output (card + symmetric gutter) keeps the same aspect, and is portrait.
        let outAspect = result.image.size.width / result.image.size.height
        XCTAssertEqual(outAspect, 63.0 / 88.0, accuracy: 0.02)
        XCTAssertGreaterThan(result.image.size.height, result.image.size.width)
    }

    func testRectifiesLandscapeCardToPortrait() throws {
        // A card held SIDEWAYS (wide quad). The rectifier must re-orient it to a
        // portrait texture (long edge → height), not squash it 90° rotated.
        let landscape = [
            CGPoint(x: 150, y: 250), // TL
            CGPoint(x: 820, y: 210), // TR  (long top edge)
            CGPoint(x: 860, y: 560), // BR
            CGPoint(x: 190, y: 600) // BL
        ]
        let image = self.cardImage(corners: landscape, size: CGSize(width: 1000, height: 800))
        let result = try XCTUnwrap(OpenCVCardPipeline.rectify(image, videoFieldOfView: nil, outHeight: 2100))
        // Output is portrait (taller than wide) and canonical aspect.
        XCTAssertGreaterThan(result.image.size.height, result.image.size.width)
        XCTAssertEqual(result.image.size.width / result.image.size.height, 63.0 / 88.0, accuracy: 0.02)
    }

    func testRectifyForPipelineWarpsManualQuad() throws {
        // The production flow always has user-confirmed corners; the pipeline
        // entry must warp straight from them (no re-detection) to a portrait card.
        let size = CGSize(width: 800, height: 1000)
        let image = self.cardImage(corners: self.groundTruth, size: size)
        func norm(_ p: CGPoint) -> CGPoint {
            CGPoint(x: p.x / size.width, y: p.y / size.height)
        }
        let quad = CardQuad(
            topLeft: norm(self.groundTruth[0]), topRight: norm(self.groundTruth[1]),
            bottomRight: norm(self.groundTruth[2]), bottomLeft: norm(self.groundTruth[3])
        )
        let cg = try XCTUnwrap(image.cgImage)
        let out = try XCTUnwrap(
            OpenCVCardPipeline.rectifyForPipeline(normalizedCG: cg, manualQuad: quad, videoFieldOfView: nil)
        )
        XCTAssertGreaterThan(out.image.size.height, out.image.size.width)
        XCTAssertEqual(out.image.size.width / out.image.size.height, 63.0 / 88.0, accuracy: 0.02)
        XCTAssertNotNil(out.preciseCorners, "OpenCV warp with gutter must hand off virtual outer-card bounds")
    }

    func testRoiDetectionMapsCornersToFullImageSpace() {
        // The ROI-cropped detection must return corners in FULL-image pixel space
        // (the offset-mapping bug guard). Card at groundTruth in an 800×1000 image;
        // search only the card's region; corners must still match groundTruth.
        let size = CGSize(width: 800, height: 1000)
        let image = self.cardImage(corners: self.groundTruth, size: size)
        let roi = CGRect(x: 0.20, y: 0.10, width: 0.60, height: 0.78) // covers the card
        let detected = OpenCVCardPipeline.detectCardQuad(image, roi: roi)
        XCTAssertEqual(detected.count, 4, "ROI detection should find the card")
        for (i, gt) in self.groundTruth.enumerated() {
            XCTAssertEqual(detected[i].x, gt.x, accuracy: 14, "ROI corner \(i) x in full-image space")
            XCTAssertEqual(detected[i].y, gt.y, accuracy: 14, "ROI corner \(i) y in full-image space")
        }
    }

    func testOuterCardWinsOverHighContrastInnerArtwork() {
        let size = CGSize(width: 800, height: 1000)
        let outer = self.groundTruth
        let inner = self.insetQuad(outer, fraction: 0.72)
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            UIColor(white: 0.64, alpha: 1).setFill()
            ctx.fill(CGRect(origin: .zero, size: size))

            let outerPath = UIBezierPath()
            outerPath.move(to: outer[0])
            outer.dropFirst().forEach { outerPath.addLine(to: $0) }
            outerPath.close()
            UIColor(white: 0.93, alpha: 1).setFill()
            outerPath.fill()

            let innerPath = UIBezierPath()
            innerPath.move(to: inner[0])
            inner.dropFirst().forEach { innerPath.addLine(to: $0) }
            innerPath.close()
            UIColor(red: 0.05, green: 0.08, blue: 0.52, alpha: 1).setFill()
            innerPath.fill()
        }

        let detected = OpenCVCardPipeline.detectCardQuad(image)
        XCTAssertEqual(detected.count, 4, "should detect the physical outer card")
        guard detected.count == 4 else { return }

        let detectedArea = self.shoelaceArea(detected)
        XCTAssertGreaterThan(
            detectedArea / self.shoelaceArea(outer),
            0.94,
            "detector chose an internal artwork rectangle and would crop the printed border"
        )
        XCTAssertGreaterThan(
            detectedArea / self.shoelaceArea(inner),
            1.55,
            "outer-card detection must preserve the full physical card, not the inner art"
        )
    }

    func testReturnsEmptyOnBlankImage() {
        // A featureless image has no card-like quad ⇒ no detection ⇒ caller falls
        // back to the Vision pipeline.
        let blank = UIGraphicsImageRenderer(size: CGSize(width: 400, height: 600)).image { ctx in
            UIColor(white: 0.8, alpha: 1).setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 400, height: 600))
        }
        XCTAssertTrue(OpenCVCardPipeline.detectCardQuad(blank).isEmpty)
        XCTAssertNil(OpenCVCardPipeline.rectify(blank, videoFieldOfView: nil))
    }
}
