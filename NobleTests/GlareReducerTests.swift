@testable import Noble
import UIKit
import XCTest

final class GlareReducerTests: XCTestCase {
    func testFrameScorePrefersSharpNonFallbackCardAspect() {
        let clean = GlareReducer.frameScore(
            sharpness: 0.02,
            usedCropFallback: false,
            aspect: PerspectiveRectifier.canonicalCardAspect,
            hasPreciseCorners: true
        )
        let fallback = GlareReducer.frameScore(
            sharpness: 0.02,
            usedCropFallback: true,
            aspect: PerspectiveRectifier.canonicalCardAspect,
            hasPreciseCorners: true
        )
        let wrongAspect = GlareReducer.frameScore(
            sharpness: 0.02,
            usedCropFallback: false,
            aspect: 0.82,
            hasPreciseCorners: true
        )

        XCTAssertGreaterThan(clean, fallback)
        XCTAssertGreaterThan(clean, wrongAspect)
    }

    func testGhostingScoreDetectsShiftedEdges() throws {
        let reference = try self.stripedImage(offset: 0)
        let shifted = try self.stripedImage(offset: 9)
        let same = GlareReducer.ghostingScore(reference: reference, aligned: reference)
        let ghosted = GlareReducer.ghostingScore(reference: reference, aligned: shifted)

        XCTAssertLessThan(same, 0.001)
        XCTAssertGreaterThan(ghosted, same + 0.02)
    }

    func testGlareMaskedCompositeLeavesNonGlarePixelsUntouched() throws {
        let reference = self.patchImage(glare: true, normalRed: 80)
        let darker = self.patchImage(glare: false, normalRed: 30)
        let merged = try XCTUnwrap(GlareReducer.glareMaskedComposite(reference: reference, alignedFrames: [darker]))
        let refNormal = self.rgba(reference, x: 24, y: 24)
        let mergedNormal = self.rgba(merged, x: 24, y: 24)
        let mergedGlare = self.rgba(merged, x: 8, y: 8)

        XCTAssertEqual(mergedNormal.r, refNormal.r, "non-glare card pixels must stay from the best frame")
        XCTAssertLessThan(mergedGlare.r, 250, "localized glare should be replaced by the darker aligned sample")
    }

    func testSingleFramePreservesSegmentationAlphaPolygonForCutout() throws {
        try XCTSkipUnless(
            MLCardSegmenter.shared.isAvailable,
            "Requires the bundled outer-card segmenter."
        )
        let image = try XCTUnwrap(UIImage(named: "golden_user_back"))
        let result = GlareReducer.compositeRectifiedWithReport(
            frames: [image],
            liveQuadHint: nil
        )
        let source = try XCTUnwrap(result.rectification.boundaryFit?.candidate?.source)
        try XCTSkipUnless(source == "mlSegOuterCard", "This fixture did not use the segmenter path.")

        XCTAssertNotNil(
            result.rectification.alphaPolygon,
            "The segmenter polygon must survive finalization so the cutout matte does not fall back to weaker corners."
        )
    }

    private func stripedImage(offset: Int) throws -> UIImage {
        let size = CGSize(width: 320, height: 448)
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            UIColor.black.setFill()
            for x in stride(from: -40 + offset, through: Int(size.width) + 40, by: 36) {
                context.fill(CGRect(x: x, y: 0, width: 12, height: Int(size.height)))
            }
        }
    }

    private func patchImage(glare: Bool, normalRed: CGFloat) -> UIImage {
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: 32, height: 32), format: format).image { context in
            UIColor(red: normalRed / 255, green: 0.25, blue: 0.25, alpha: 1).setFill()
            context.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
            UIColor(
                red: glare ? 1 : 0.55,
                green: glare ? 1 : 0.45,
                blue: glare ? 1 : 0.35,
                alpha: 1
            ).setFill()
            context.fill(CGRect(x: 0, y: 0, width: 14, height: 14))
        }
    }

    private func rgba(_ image: UIImage, x: Int, y: Int) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
        let cg = image.cgImage!
        var px = [UInt8](repeating: 0, count: cg.width * cg.height * 4)
        let ctx = CGContext(
            data: &px,
            width: cg.width,
            height: cg.height,
            bitsPerComponent: 8,
            bytesPerRow: cg.width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
        let i = (y * cg.width + x) * 4
        return (px[i], px[i + 1], px[i + 2], px[i + 3])
    }
}
