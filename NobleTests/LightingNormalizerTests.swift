import CoreImage
@testable import Noble
import UIKit
import XCTest

final class LightingNormalizerTests: XCTestCase {
    private let ctx = CIContext(options: [.cacheIntermediates: false])

    /// (max−min)/255 of luma over a small render — the lighting non-uniformity.
    private func lumaRange(_ ci: CIImage) -> Double {
        let extent = ci.extent
        let w = 48
        let h = 64
        let scaled = ci.transformed(by: CGAffineTransform(
            scaleX: CGFloat(w) / extent.width, y: CGFloat(h) / extent.height
        ))
        var px = [UInt8](repeating: 0, count: w * h)
        self.ctx.render(
            scaled, toBitmap: &px, rowBytes: w, bounds: CGRect(x: 0, y: 0, width: w, height: h),
            format: .L8, colorSpace: CGColorSpaceCreateDeviceGray()
        )
        let mn = px.min().map(Int.init) ?? 0
        let mx = px.max().map(Int.init) ?? 0
        return Double(mx - mn) / 255.0
    }

    private func gradientImage() -> CIImage {
        let size = CGSize(width: 300, height: 420)
        let img = UIGraphicsImageRenderer(size: size).image { ctx in
            for x in 0 ..< 300 {
                let v = CGFloat(x) / 300.0
                UIColor(red: 0.45 + 0.17 * v, green: 0.45 + 0.17 * v, blue: 0.45 + 0.17 * v, alpha: 1).setFill()
                ctx.cgContext.fill(CGRect(x: x, y: 0, width: 1, height: 420))
            }
        }
        return CIImage(cgImage: img.cgImage!)
    }

    func testGradientIsFlattened() {
        let gradient = self.gradientImage()
        let before = self.lumaRange(gradient)
        let after = self.lumaRange(LightingNormalizer.flatField(gradient))
        XCTAssertLessThan(after, before * 0.6, "flat-field must reduce the lighting gradient")
    }

    func testEvenImageStaysFlat() throws {
        let size = CGSize(width: 200, height: 280)
        let flat = UIGraphicsImageRenderer(size: size).image { ctx in
            UIColor(white: 0.5, alpha: 1).setFill()
            ctx.cgContext.fill(CGRect(origin: .zero, size: size))
        }
        let out = try LightingNormalizer.flatField(CIImage(cgImage: XCTUnwrap(flat.cgImage)))
        XCTAssertLessThan(self.lumaRange(out), 0.05)
    }

    func testDeterministic() throws {
        let gradient = self.gradientImage()
        let a = try XCTUnwrap(self.ctx.createCGImage(LightingNormalizer.flatField(gradient), from: gradient.extent))
        let b = try XCTUnwrap(self.ctx.createCGImage(LightingNormalizer.flatField(gradient), from: gradient.extent))
        XCTAssertEqual(UIImage(cgImage: a).pngData(), UIImage(cgImage: b).pngData())
    }
}
