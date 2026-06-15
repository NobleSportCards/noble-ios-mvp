@testable import Noble
import UIKit
import XCTest

/// Identification preprocessing must be DETERMINISTIC: the same capture has
/// to produce identical upload bytes, or the SHA-256 cache key drifts and a
/// re-scan would spend a credit instead of hitting the cache.
final class IdentificationImagePrepTests: XCTestCase {
    /// A synthetic "card on a surface": a portrait card-aspect rectangle on a
    /// warm background, so white balance / crop paths actually exercise.
    private func sampleJPEG() -> Data {
        let size = CGSize(width: 520, height: 720)
        let image = UIGraphicsImageRenderer(size: size).image { ctx in
            UIColor(red: 0.55, green: 0.42, blue: 0.30, alpha: 1).setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            UIColor(red: 0.20, green: 0.45, blue: 0.80, alpha: 1).setFill()
            ctx.fill(CGRect(x: 90, y: 70, width: 340, height: 580))
            UIColor.white.setFill()
            ctx.fill(CGRect(x: 150, y: 250, width: 220, height: 60))
        }
        return image.jpegData(compressionQuality: 0.9)!
    }

    func testPrepareIsDeterministic() {
        let input = self.sampleJPEG()
        guard let first = IdentificationImagePrep.prepare(input),
              let second = IdentificationImagePrep.prepare(input)
        else { return XCTFail("prepare returned nil") }

        XCTAssertEqual(
            XimilarService.sha256(first), XimilarService.sha256(second),
            "Identical input must yield identical bytes so the cache key is stable"
        )
    }

    func testPrepareCapsLongSide() throws {
        // A large input should be resized to <= maxDimension on the long side.
        let size = CGSize(width: 2600, height: 3600)
        let big = try XCTUnwrap(UIGraphicsImageRenderer(size: size).image { ctx in
            UIColor.darkGray.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
        }.jpegData(compressionQuality: 0.9))

        guard let out = IdentificationImagePrep.prepare(big), let image = UIImage(data: out) else {
            return XCTFail("prepare returned nil")
        }
        XCTAssertLessThanOrEqual(
            max(image.size.width, image.size.height),
            IdentificationImagePrep.maxDimension + 1
        )
    }

    func testFlattenOnWhiteDecodesToOpaqueImage() throws {
        let size = CGSize(width: 200, height: 280)
        let format = UIGraphicsImageRendererFormat.default()
        format.opaque = false
        let png = try XCTUnwrap(UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            UIColor.red.withAlphaComponent(0.8).setFill()
            ctx.fill(CGRect(x: 20, y: 20, width: 160, height: 240))
        }.pngData())

        let flattened = IdentificationImagePrep.flattenOnWhite(png)
        XCTAssertNotNil(flattened)
        XCTAssertNotNil(flattened.flatMap { UIImage(data: $0) })
    }
}
