import CoreGraphics
@testable import Noble
import XCTest

/// `AspectRecovery` must recover a rectangle's true width/height ratio from its
/// perspective projection. We synthesize ground truth by projecting a known
/// rectangle through a known pinhole camera, so the expected aspect is exact.
///
/// Contract: with MEASURED intrinsics the recovery is exact at any pose; with an
/// ASSUMED principal point it is exact under both-axis tilt (the real handheld
/// case) and degrades gracefully (never wild) under ill-conditioned single-axis
/// tilt — which is why the rectifier widens its snap tolerance in that case.
final class AspectRecoveryTests: XCTestCase {
    private let deg = Double.pi / 180

    // MARK: — Synthetic projection (y-down world matches image space)

    private func matmul(_ a: [[Double]], _ b: [[Double]]) -> [[Double]] {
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

    private func project(
        w: Double, h: Double, yaw: Double, pitch: Double, roll: Double,
        tx: Double, ty: Double, d: Double, f: Double, cx: Double, cy: Double
    ) -> [CGPoint] {
        let local: [[Double]] = [
            [-w / 2, -h / 2, 0], // TL
            [w / 2, -h / 2, 0], // TR
            [w / 2, h / 2, 0], // BR
            [-w / 2, h / 2, 0] // BL
        ]
        let rY: [[Double]] = [[cos(yaw), 0, sin(yaw)], [0, 1, 0], [-sin(yaw), 0, cos(yaw)]]
        let rX: [[Double]] = [[1, 0, 0], [0, cos(pitch), -sin(pitch)], [0, sin(pitch), cos(pitch)]]
        let rZ: [[Double]] = [[cos(roll), -sin(roll), 0], [sin(roll), cos(roll), 0], [0, 0, 1]]
        let r = self.matmul(rX, self.matmul(rY, rZ))
        return local.map { c in
            let rc = [
                r[0][0] * c[0] + r[0][1] * c[1] + r[0][2] * c[2],
                r[1][0] * c[0] + r[1][1] * c[1] + r[1][2] * c[2],
                r[2][0] * c[0] + r[2][1] * c[1] + r[2][2] * c[2]
            ]
            let X = rc[0] + tx, Y = rc[1] + ty, Z = rc[2] + d
            return CGPoint(x: f * X / Z + cx, y: f * Y / Z + cy)
        }
    }

    private let f = 2000.0, cx = 1500.0, cy = 2000.0

    // MARK: — Measured intrinsics: exact at any pose / any aspect

    func testMeasuredIntrinsicsExactAcrossPoses() {
        let k = CameraIntrinsics(fx: CGFloat(f), fy: CGFloat(f), cx: CGFloat(cx), cy: CGFloat(cy), hasValue: true)
        let expected = 63.0 / 88.0
        let poses: [(String, Double, Double, Double)] = [
            ("frontal", 0, 0, 0),
            ("yaw20", 20 * self.deg, 0, 0),
            ("pitch25", 0, 25 * self.deg, 0),
            ("yaw20pitch20", 20 * self.deg, 20 * self.deg, 0),
            ("yaw30pitch15roll10", 30 * self.deg, 15 * self.deg, 10 * self.deg),
            ("steep", 35 * self.deg, 30 * self.deg, 0)
        ]
        for (label, yaw, pitch, roll) in poses {
            let corners = self.project(
                w: 63,
                h: 88,
                yaw: yaw,
                pitch: pitch,
                roll: roll,
                tx: 8,
                ty: -5,
                d: 300,
                f: self.f,
                cx: self.cx,
                cy: self.cy
            )
            let got = AspectRecovery.recover(cornersPx: corners, intrinsics: k)
            XCTAssertEqual(try XCTUnwrap(got), expected, accuracy: expected * 0.01, "pose \(label)")
        }
    }

    func testMeasuredIntrinsicsRecoversNonStandardAspects() {
        let k = CameraIntrinsics(fx: CGFloat(f), fy: CGFloat(f), cx: CGFloat(cx), cy: CGFloat(cy), hasValue: true)
        let shapes: [(String, Double, Double)] = [("wide", 100, 71), ("square", 80, 80), ("tall", 55, 100)]
        for (label, w, h) in shapes {
            let corners = self.project(
                w: w,
                h: h,
                yaw: 22 * self.deg,
                pitch: 18 * self.deg,
                roll: 0,
                tx: 5,
                ty: 0,
                d: 320,
                f: self.f,
                cx: self.cx,
                cy: self.cy
            )
            let got = AspectRecovery.recover(cornersPx: corners, intrinsics: k)
            XCTAssertEqual(try XCTUnwrap(got), w / h, accuracy: (w / h) * 0.01, "shape \(label)")
        }
    }

    // MARK: — Assumed principal point: exact under both-axis tilt

    func testAssumedIntrinsicsExactUnderBothAxisTilt() {
        let k = CameraIntrinsics(fx: 0, fy: 0, cx: CGFloat(cx), cy: CGFloat(cy), hasValue: false)
        let expected = 63.0 / 88.0
        let poses: [(String, Double, Double, Double)] = [
            ("yaw15pitch12", 15 * self.deg, 12 * self.deg, 0),
            ("yaw25pitch20", 25 * self.deg, 20 * self.deg, 0),
            ("yaw30pitch15roll8", 30 * self.deg, 15 * self.deg, 8 * self.deg),
            ("steep", 35 * self.deg, 30 * self.deg, 0)
        ]
        for (label, yaw, pitch, roll) in poses {
            let corners = self.project(
                w: 63,
                h: 88,
                yaw: yaw,
                pitch: pitch,
                roll: roll,
                tx: 8,
                ty: -5,
                d: 300,
                f: self.f,
                cx: self.cx,
                cy: self.cy
            )
            let got = AspectRecovery.recover(cornersPx: corners, intrinsics: k)
            XCTAssertEqual(try XCTUnwrap(got), expected, accuracy: expected * 0.02, "pose \(label)")
        }
    }

    func testAssumedIntrinsicsSingleAxisStaysPlausible() throws {
        // Ill-conditioned (pure yaw / pure pitch): not exact, but must stay a
        // finite, plausible card aspect (never nil/wild) so the reconcile step
        // can safely snap it to the canonical prior.
        let k = CameraIntrinsics(fx: 0, fy: 0, cx: CGFloat(cx), cy: CGFloat(cy), hasValue: false)
        for (label, yaw, pitch) in [("yaw20", 20 * self.deg, 0.0), ("pitch25", 0.0, 25 * self.deg)] {
            let corners = self.project(
                w: 63,
                h: 88,
                yaw: yaw,
                pitch: pitch,
                roll: 0,
                tx: 8,
                ty: -5,
                d: 300,
                f: self.f,
                cx: self.cx,
                cy: self.cy
            )
            let got = try? XCTUnwrap(AspectRecovery.recover(cornersPx: corners, intrinsics: k))
            let value = try XCTUnwrap(got, "single-axis \(label) should still return a value")
            XCTAssertEqual(value, 63.0 / 88.0, accuracy: 0.12, "single-axis \(label) within known limit")
        }
    }

    // MARK: — Degenerate input

    func testCollinearCornersReturnNil() {
        let k = CameraIntrinsics.centered(imageSize: CGSize(width: 3000, height: 4000))
        let line = [CGPoint(x: 0, y: 0), CGPoint(x: 100, y: 100), CGPoint(x: 200, y: 200), CGPoint(x: 300, y: 300)]
        XCTAssertNil(AspectRecovery.recover(cornersPx: line, intrinsics: k))
        XCTAssertNil(AspectRecovery.recover(cornersPx: [CGPoint(x: 0, y: 0)], intrinsics: k))
    }

    // MARK: — Reconciliation policy

    func testReconcileSnapsWithinToleranceAndPreservesOutside() {
        let prior = 63.0 / 88.0
        let plausible = 0.5 ... 0.95
        // Close to canonical → snap to the exact prior.
        XCTAssertEqual(
            AspectRecovery.reconcile(estimate: 0.73, prior: prior, plausible: plausible, tolerance: 0.03),
            prior
        )
        // Genuinely non-standard, within plausible band → preserved.
        XCTAssertEqual(
            AspectRecovery.reconcile(estimate: 0.60, prior: prior, plausible: plausible, tolerance: 0.03),
            0.60
        )
        // nil estimate → prior.
        XCTAssertEqual(
            AspectRecovery.reconcile(estimate: nil, prior: prior, plausible: plausible, tolerance: 0.03),
            prior
        )
        // Implausible (outside band) → prior.
        XCTAssertEqual(
            AspectRecovery.reconcile(estimate: 1.4, prior: prior, plausible: plausible, tolerance: 0.03),
            prior
        )
    }

    // MARK: — FOV → intrinsics (capture seam)

    func testIntrinsicsFromFieldOfView() {
        // A ~68° wide-lens FOV on a portrait still yields a plausible focal
        // length and a centered principal point, flagged as measured.
        let size = CGSize(width: 3024, height: 4032)
        let k = PerspectiveRectifier.intrinsics(videoFieldOfView: 68, imageSize: size)
        XCTAssertTrue(k.hasValue)
        XCTAssertEqual(k.cx, 1512, accuracy: 0.5)
        XCTAssertEqual(k.cy, 2016, accuracy: 0.5)
        // f = (longer/2)/tan(fov/2) = 2016 / tan(34°) ≈ 2989 px.
        XCTAssertEqual(k.fx, 2989, accuracy: 30)
        XCTAssertEqual(k.fx, k.fy)
    }

    func testIntrinsicsFallsBackToCenteredWithoutFOV() {
        let size = CGSize(width: 3024, height: 4032)
        for fov: Float? in [nil, 0, -5, 200] {
            let k = PerspectiveRectifier.intrinsics(videoFieldOfView: fov, imageSize: size)
            XCTAssertFalse(k.hasValue, "fov \(String(describing: fov)) should be ignored")
            XCTAssertEqual(k.cx, size.width / 2)
            XCTAssertEqual(k.cy, size.height / 2)
        }
    }

    // MARK: — Focal-robust gate (only trust the override on a stable pose)

    func testFocalRobustTrustsWellConditionedBothAxisTilt() throws {
        // Both-axis tilt is robust to focal-length error → the override may fire.
        let k = CameraIntrinsics(fx: CGFloat(f), fy: CGFloat(f), cx: CGFloat(cx), cy: CGFloat(cy), hasValue: true)
        let corners = self.project(
            w: 63, h: 88, yaw: 22 * self.deg, pitch: 18 * self.deg, roll: 0,
            tx: 8, ty: -5, d: 300, f: self.f, cx: self.cx, cy: self.cy
        )
        let m = try XCTUnwrap(AspectRecovery.recoverFocalRobust(cornersPx: corners, intrinsics: k))
        XCTAssertEqual(m, 63.0 / 88.0, accuracy: 0.01)
    }

    func testFocalRobustRejectsSingleAxisTilt() {
        // Single-axis-dominant tilt is ill-conditioned: an uncalibrated f could
        // stretch a standard card, so recoverFocalRobust must return nil (→ snap).
        let k = CameraIntrinsics(fx: CGFloat(f), fy: CGFloat(f), cx: CGFloat(cx), cy: CGFloat(cy), hasValue: true)
        for (label, yaw, pitch) in [("yaw40", 40 * self.deg, 5 * self.deg), ("pitch40", 5 * self.deg, 40 * self.deg)] {
            let corners = self.project(
                w: 63, h: 88, yaw: yaw, pitch: pitch, roll: 0,
                tx: 8, ty: -5, d: 300, f: self.f, cx: self.cx, cy: self.cy
            )
            XCTAssertNil(AspectRecovery.recoverFocalRobust(cornersPx: corners, intrinsics: k), "single-axis \(label)")
        }
    }

    func testFocalRobustNilWithoutMeasuredIntrinsics() {
        let k = CameraIntrinsics.centered(imageSize: CGSize(width: 3000, height: 4000))
        let corners = self.project(
            w: 63, h: 88, yaw: 22 * self.deg, pitch: 18 * self.deg, roll: 0,
            tx: 8, ty: -5, d: 300, f: self.f, cx: self.cx, cy: self.cy
        )
        XCTAssertNil(AspectRecovery.recoverFocalRobust(cornersPx: corners, intrinsics: k))
    }
}
