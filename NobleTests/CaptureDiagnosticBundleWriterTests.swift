@testable import Noble
import UIKit
import XCTest

@MainActor
final class CaptureDiagnosticBundleWriterTests: XCTestCase {
    func testCheckerboardCompositePreservesImageSizeAndFlattensAlpha() throws {
        let source = Self.image(size: CGSize(width: 80, height: 120), alpha: 0.45)

        let composite = try XCTUnwrap(CaptureDiagnosticBundleWriter.checkerboardComposite(source))

        XCTAssertEqual(composite.size.width, 80, accuracy: 0.1)
        XCTAssertEqual(composite.size.height, 120, accuracy: 0.1)
        XCTAssertNotNil(composite.jpegData(compressionQuality: 0.9), "Debug checker previews should be opaque/shareable.")
    }

    func testContactSheetBuildsFromAvailableImagesOnly() throws {
        let front = Self.image(size: CGSize(width: 120, height: 180), alpha: 1)
        let sheet = try XCTUnwrap(
            CaptureDiagnosticBundleWriter.contactSheet([
                ("front", front),
                ("missing", nil)
            ])
        )

        XCTAssertGreaterThan(sheet.size.width, 0)
        XCTAssertGreaterThan(sheet.size.height, 0)
        XCTAssertNotNil(sheet.jpegData(compressionQuality: 0.9))
    }

    private static func image(size: CGSize, alpha: CGFloat) -> UIImage {
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = alpha >= 1
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.clear.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            UIColor(red: 0.18, green: 0.42, blue: 0.95, alpha: alpha).setFill()
            context.fill(CGRect(x: 8, y: 10, width: size.width - 16, height: size.height - 20))
        }
    }
}
