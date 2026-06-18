@testable import Noble
import UIKit
import XCTest

final class TextureEnhancerTests: XCTestCase {
    private func sample() -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: 300, height: 420)).image { ctx in
            UIColor(red: 0.55, green: 0.45, blue: 0.35, alpha: 1).setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 300, height: 420))
            UIColor.white.setFill()
            ctx.fill(CGRect(x: 40, y: 60, width: 220, height: 120))
        }
    }

    func testEnhanceIsDeterministic() {
        let input = self.sample()
        guard let a = TextureEnhancer.enhance(input), let b = TextureEnhancer.enhance(input) else {
            return XCTFail("enhance returned nil")
        }
        XCTAssertEqual(a.pngData(), b.pngData(), "same input must enhance to identical bytes")
    }

    func testViewerFaithfulPreservesBasePixels() {
        let input = self.sample()
        guard let output = TextureEnhancer.viewerFaithful(input) else {
            return XCTFail("viewerFaithful returned nil")
        }
        let original = self.centerRGB(input)
        let faithful = self.centerRGB(output)

        XCTAssertEqual(faithful.r, original.r, accuracy: 0.015)
        XCTAssertEqual(faithful.g, original.g, accuracy: 0.015)
        XCTAssertEqual(faithful.b, original.b, accuracy: 0.015)
    }

    /// Center pixel RGB of an enhanced image.
    private func centerRGB(_ image: UIImage) -> (r: CGFloat, g: CGFloat, b: CGFloat) {
        let cg = image.cgImage!
        let w = cg.width, h = cg.height
        var px = [UInt8](repeating: 0, count: w * h * 4)
        let ctx = CGContext(
            data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        let i = ((h / 2) * w + w / 2) * 4
        return (CGFloat(px[i]) / 255, CGFloat(px[i + 1]) / 255, CGFloat(px[i + 2]) / 255)
    }

    /// Regression for "muito apagada": a strongly-coloured card (e.g. a blue
    /// Pokémon back) must stay vividly coloured — the grade must NOT neutralize
    /// the dominant colour (the old gray-world did, −35% saturation) or collapse
    /// brightness.
    func testStronglyBlueStaysBlue() {
        let blue = UIGraphicsImageRenderer(size: CGSize(width: 300, height: 420)).image { ctx in
            UIColor(red: 0.12, green: 0.20, blue: 0.62, alpha: 1).setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 300, height: 420))
            // A light near-neutral patch so white-patch WB has a reference.
            UIColor(white: 0.85, alpha: 1).setFill()
            ctx.fill(CGRect(x: 120, y: 30, width: 60, height: 40))
        }
        guard let out = TextureEnhancer.enhance(blue) else { return XCTFail("enhance returned nil") }
        let (r, g, b) = self.centerRGB(out)

        XCTAssertGreaterThan(b, r + 0.15, "blue must stay dominant (not neutralized)")
        XCTAssertGreaterThan(b, g + 0.08, "blue must stay dominant over green")
        XCTAssertGreaterThan(max(r, g, b) - min(r, g, b), 0.25, "must not desaturate a strongly-coloured card")
        XCTAssertGreaterThan(0.2126 * r + 0.7152 * g + 0.0722 * b, 0.12, "brightness must not collapse")
    }
}
