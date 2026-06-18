@testable import Noble
import UIKit
import XCTest

/// Smoke tests for the OpenCV (C++) bridge: the framework links, the version is
/// readable, and a CGImage round-trips through cv::Mat (RGBA↔BGR) without losing
/// dimensions. These also lock the default-OFF feature flag.
final class OpenCVBridgeTests: XCTestCase {
    private func solidImage(w: Int, h: Int) -> UIImage {
        let rect = CGRect(x: 0, y: 0, width: w, height: h)
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        return UIGraphicsImageRenderer(bounds: rect, format: format).image { ctx in
            UIColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1).setFill()
            ctx.fill(rect)
        }
    }

    func testOpenCVLinkedAndVersioned() {
        XCTAssertTrue(OpenCVCardPipeline.isAvailable, "OpenCV should link in the test host app")
        XCTAssertTrue(
            OpenCVCardPipeline.version.hasPrefix("4"),
            "expected an OpenCV 4.x runtime, got \(OpenCVCardPipeline.version)"
        )
    }

    func testIdentityRoundTripPreservesSize() throws {
        let image = self.solidImage(w: 120, h: 80)
        let out = try XCTUnwrap(OpenCVCardPipeline.identityRoundTrip(image))
        XCTAssertEqual(out.cgImage?.width, 120)
        XCTAssertEqual(out.cgImage?.height, 80)
    }

    func testOpenCVPipelineOnByDefault() {
        // After the on-device A/B, the OpenCV (Vision-seeded) path is the default.
        // No `--vision-pipeline` arg in the test runner → enabled.
        XCTAssertTrue(OpenCVCardPipeline.isEnabled)
    }

    /// A low-contrast gradient with a couple of patches — gives CLAHE something
    /// to act on while staying deterministic.
    private func gradientImage(w: Int, h: Int) -> UIImage {
        let rect = CGRect(x: 0, y: 0, width: w, height: h)
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        return UIGraphicsImageRenderer(size: rect.size, format: format).image { ctx in
            let cg = ctx.cgContext
            let colors = [UIColor(white: 0.42, alpha: 1).cgColor, UIColor(white: 0.58, alpha: 1).cgColor]
            let grad = CGGradient(
                colorsSpace: CGColorSpaceCreateDeviceRGB(),
                colors: colors as CFArray,
                locations: [0, 1]
            )!
            cg.drawLinearGradient(grad, start: .zero, end: CGPoint(x: w, y: h), options: [])
            UIColor(red: 0.5, green: 0.3, blue: 0.2, alpha: 1).setFill()
            ctx.fill(CGRect(x: w / 4, y: h / 4, width: w / 3, height: h / 3))
        }
    }

    func testVividGradeDeterministicAndPreservesSize() throws {
        let image = self.gradientImage(w: 100, h: 140)
        let a = try XCTUnwrap(OpenCVCardPipeline.vividGrade(image))
        let b = try XCTUnwrap(OpenCVCardPipeline.vividGrade(image))
        XCTAssertEqual(a.cgImage?.width, 100)
        XCTAssertEqual(a.cgImage?.height, 140)
        // Deterministic output is required so the SHA-256 image cache is stable.
        XCTAssertEqual(a.pngData(), b.pngData(), "vividGrade must be deterministic")
    }
}
