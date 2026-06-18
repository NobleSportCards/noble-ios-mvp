@testable import Noble
import UIKit
import XCTest

/// Synthetic ground-truth gate for the OpenCV detection + metric warp. A 63×88
/// card is projected through a known pinhole camera at a matrix of poses, so the
/// four corners are EXACT ground truth. We render the card as a filled quad on a
/// contrasting background, then assert the detector recovers the corners to a few
/// pixels (no undershoot ⇒ no edge-clip) and the rectifier warps to the canonical
/// portrait ratio. This is the gate that must pass before the OpenCV path can
/// become the default over the Vision pipeline.
final class OpenCVSyntheticGateTests: XCTestCase {
    private let deg = Double.pi / 180

    // Small intrinsics so the card fills a reasonably-sized test canvas.
    private let f = 800.0, cx = 450.0, cy = 600.0
    private let canvas = CGSize(width: 900, height: 1200)

    /// Projects a 63×88 card at (yaw, pitch, roll), returns the 4 image-pixel
    /// corners (TL, TR, BR, BL) — the exact ground truth.
    private func projectCard(yaw: Double, pitch: Double, roll: Double) -> [CGPoint] {
        let w = 63.0, h = 88.0, d = 120.0
        let local: [[Double]] = [
            [-w / 2, -h / 2, 0], [w / 2, -h / 2, 0], [w / 2, h / 2, 0], [-w / 2, h / 2, 0]
        ]
        func mul(_ m: [[Double]], _ v: [Double]) -> [Double] {
            [
                m[0][0] * v[0] + m[0][1] * v[1] + m[0][2] * v[2],
                m[1][0] * v[0] + m[1][1] * v[1] + m[1][2] * v[2],
                m[2][0] * v[0] + m[2][1] * v[1] + m[2][2] * v[2]
            ]
        }
        func matmul(_ a: [[Double]], _ b: [[Double]]) -> [[Double]] {
            var r = [[Double]](repeating: [0, 0, 0], count: 3)
            for i in 0 ..< 3 {
                for j in 0 ..< 3 {
                    for k in 0 ..< 3 {
                        r[i][j] += a[i][k] * b[k][j]
                    }
                }
            }
            return r
        }
        let rY = [[cos(yaw), 0, sin(yaw)], [0, 1, 0], [-sin(yaw), 0, cos(yaw)]]
        let rX = [[1, 0, 0], [0, cos(pitch), -sin(pitch)], [0, sin(pitch), cos(pitch)]]
        let rZ = [[cos(roll), -sin(roll), 0], [sin(roll), cos(roll), 0], [0, 0, 1]]
        let r = matmul(rX, matmul(rY, rZ))
        return local.map { c in
            let rc = mul(r, c)
            let z = rc[2] + d
            return CGPoint(x: self.f * rc[0] / z + self.cx, y: self.f * rc[1] / z + self.cy)
        }
    }

    private func render(_ corners: [CGPoint]) -> UIImage {
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        return UIGraphicsImageRenderer(size: self.canvas, format: format).image { ctx in
            UIColor(white: 0.82, alpha: 1).setFill()
            ctx.fill(CGRect(origin: .zero, size: self.canvas))
            let path = UIBezierPath()
            path.move(to: corners[0])
            corners.dropFirst().forEach { path.addLine(to: $0) }
            path.close()
            UIColor(red: 0.11, green: 0.17, blue: 0.5, alpha: 1).setFill()
            path.fill()
        }
    }

    private func shoelaceArea(_ c: [CGPoint]) -> CGFloat {
        var a: CGFloat = 0
        for i in 0 ..< c.count {
            let j = (i + 1) % c.count
            a += c[i].x * c[j].y - c[j].x * c[i].y
        }
        return abs(a) / 2
    }

    func testDetectionAccuracyAcrossPoseMatrix() {
        // Both-axis and single-axis tilts, mild → strong; all clear, well-lit.
        let poses: [(String, Double, Double, Double)] = [
            ("frontal", 0, 0, 0),
            ("yaw15", 15, 0, 0),
            ("pitch15", 0, 15, 0),
            ("yaw20pitch15", 20, 15, 0),
            ("yaw25pitch20", 25, 20, 0),
            ("yaw18pitch12roll8", 18, 12, 8),
            ("strong yaw30pitch22", 30, 22, 0),
            ("roll-only12", 0, 0, 12)
        ]
        var worstRMS = 0.0, worstMax = 0.0
        for (label, y, p, r) in poses {
            let gt = self.projectCard(yaw: y * self.deg, pitch: p * self.deg, roll: r * self.deg)
            let image = self.render(gt)
            let detected = OpenCVCardPipeline.detectCardQuad(image)
            XCTAssertEqual(detected.count, 4, "\(label): detection failed")
            guard detected.count == 4 else { continue }

            // Corner localization error (px at this ~590px-tall card resolution).
            var sumSq = 0.0, maxErr = 0.0
            for i in 0 ..< 4 {
                let e = Double(hypot(detected[i].x - gt[i].x, detected[i].y - gt[i].y))
                sumSq += e * e
                maxErr = max(maxErr, e)
            }
            let rms = (sumSq / 4).squareRoot()
            worstRMS = max(worstRMS, rms)
            worstMax = max(worstMax, maxErr)
            XCTAssertLessThan(rms, 5.0, "\(label): RMS corner error \(rms)px too high")
            XCTAssertLessThan(maxErr, 12.0, "\(label): max corner error \(maxErr)px too high")

            // No UNDERSHOOT: the detected quad must enclose ≥97% of the true card
            // area — undershooting would crop the card edge in the warp.
            let areaRatio = self.shoelaceArea(detected) / self.shoelaceArea(gt)
            XCTAssertGreaterThan(Double(areaRatio), 0.97, "\(label): detected quad undershoots the card (clips edge)")
        }
        print(
            "synthetic gate: worst RMS \(String(format: "%.2f", worstRMS))px, worst max \(String(format: "%.2f", worstMax))px"
        )
    }

    func testRectifyMatrixProducesCanonicalPortrait() throws {
        let poses: [(Double, Double)] = [(0, 0), (15, 0), (0, 15), (20, 15), (25, 20)]
        for (y, p) in poses {
            let gt = self.projectCard(yaw: y * self.deg, pitch: p * self.deg, roll: 0)
            let image = self.render(gt)
            let result = try XCTUnwrap(
                OpenCVCardPipeline.rectify(image, videoFieldOfView: nil),
                "rectify failed at yaw \(y) pitch \(p)"
            )
            // No measured intrinsics ⇒ canonical snap; output is portrait.
            XCTAssertEqual(result.aspect, 63.0 / 88.0, accuracy: 0.001)
            XCTAssertEqual(result.image.size.width / result.image.size.height, 63.0 / 88.0, accuracy: 0.02)
            XCTAssertGreaterThan(result.image.size.height, result.image.size.width)
        }
    }
}
