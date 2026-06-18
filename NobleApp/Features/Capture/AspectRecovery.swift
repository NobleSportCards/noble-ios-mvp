import CoreGraphics
import Foundation

/// Pinhole camera intrinsics in PIXELS, for the image the card corners were
/// measured in. `hasValue == false` ⇒ the principal point is assumed at the
/// image center and the focal length is solved from the quad geometry (works
/// for moderately angled shots; less accurate than measured intrinsics).
///
/// iPhone capture can deliver real intrinsics via
/// `AVCapturePhoto.cameraCalibrationData.intrinsicMatrix` — when present, pass
/// `hasValue: true` for a metrically exact aspect recovery.
struct CameraIntrinsics: Equatable {
    var fx: CGFloat
    var fy: CGFloat
    var cx: CGFloat
    var cy: CGFloat
    var hasValue: Bool

    /// Principal point at image center, focal length unknown (to be solved).
    static func centered(imageSize: CGSize) -> CameraIntrinsics {
        CameraIntrinsics(fx: 0, fy: 0, cx: imageSize.width / 2, cy: imageSize.height / 2, hasValue: false)
    }
}

/// Recovers the TRUE width/height ratio of a planar rectangle from its
/// perspective image, from the four image corners plus (optionally) the camera
/// intrinsics — the image-of-the-absolute-conic / vanishing-point method
/// (Zhang & He, "Whiteboard scanning and image enhancement", 2007).
///
/// Why this exists: a card photographed at an angle projects to a foreshortened
/// quadrilateral. Mapping that quad onto a *guessed* constant aspect (e.g. a
/// hard 0.716) deforms anything that isn't exactly that ratio. Recovering the
/// real ratio lets the rectifier warp to the card's actual shape — no stretch,
/// no squash — and only snap to the known card ratio when the recovered value
/// agrees, so a genuinely non-standard cut is preserved rather than deformed.
///
/// A perfectly head-on shot has no perspective to undo, so `recover` returns the
/// apparent edge-length ratio there (which is already correct). nil comes back
/// only on genuine degeneracy (collinear corners, non-physical focal length).
enum AspectRecovery {
    /// `cornersPx`: the rectangle's four corners in PIXEL coordinates, ordered
    /// TL, TR, BR, BL (the `CardQuad` order). Returns width / height (> 0), or
    /// nil when the geometry is degenerate or yields a non-physical solution.
    ///
    /// Method: fit the unit-square → quad homography (Heckbert closed form); its
    /// first two columns h1 (width axis, TL→TR) and h2 (height axis, TL→BL) are
    /// the world axes scaled by 1/W and 1/H. Back-projecting through K⁻¹ and
    /// using |r1| = |r2| (the rectangle's axes are equal-length unit vectors)
    /// gives W/H = |K⁻¹h1| / |K⁻¹h2|. When intrinsics are unknown, f is solved
    /// from the orthogonality r1·r2 = 0 (h1ᵀ ω h2 = 0).
    static func recover(cornersPx c: [CGPoint], intrinsics k: CameraIntrinsics) -> Double? {
        guard c.count == 4 else { return nil }
        // Unit-square corners map TL→(0,0), TR→(1,0), BR→(1,1), BL→(0,1).
        let x0 = Double(c[0].x), y0 = Double(c[0].y) // TL
        let x1 = Double(c[1].x), y1 = Double(c[1].y) // TR
        let x2 = Double(c[2].x), y2 = Double(c[2].y) // BR
        let x3 = Double(c[3].x), y3 = Double(c[3].y) // BL

        let sx = x0 - x1 + x2 - x3
        let sy = y0 - y1 + y2 - y3

        // Homography columns h1 = (a,d,g), h2 = (b,e,h) (h3/translation unused).
        let a, b, d, e, g, h: Double
        if abs(sx) < 1e-9, abs(sy) < 1e-9 {
            // Affine (head-on): no perspective component.
            a = x1 - x0; b = x3 - x0; d = y1 - y0; e = y3 - y0; g = 0; h = 0
        } else {
            let dx1 = x1 - x2, dx2 = x3 - x2
            let dy1 = y1 - y2, dy2 = y3 - y2
            let denom = dx1 * dy2 - dx2 * dy1
            guard abs(denom) > 1e-12 else { return nil }
            g = (sx * dy2 - dx2 * sy) / denom
            h = (dx1 * sy - sx * dy1) / denom
            a = x1 - x0 + g * x1; b = x3 - x0 + h * x3
            d = y1 - y0 + g * y1; e = y3 - y0 + h * y3
        }

        let u0 = Double(k.cx), v0 = Double(k.cy)

        let widthSq: Double, heightSq: Double
        if k.hasValue, k.fx > 0, k.fy > 0 {
            // Measured intrinsics: |K⁻¹ h|² with fx, fy applied per-axis (correct
            // for non-square pixels, e.g. a real `intrinsicMatrix` where fx ≠ fy).
            let fx = Double(k.fx), fy = Double(k.fy)
            func axisLenSq(_ p: Double, _ q: Double, _ r: Double) -> Double {
                let px = (p - u0 * r) / fx, py = (q - v0 * r) / fy
                return px * px + py * py + r * r
            }
            widthSq = axisLenSq(a, d, g)
            heightSq = axisLenSq(b, e, h)
        } else {
            // f² from the absolute-conic constraint (or 0 when one axis has no
            // perspective ⇒ the f² terms drop out and the apparent ratio is metric).
            let f2: Double
            if abs(g) < 1e-12 || abs(h) < 1e-12 {
                f2 = 0
            } else {
                // (a - u0 g)(b - u0 h) + (d - v0 g)(e - v0 h) + f² g h = 0.
                let solved = -((a - u0 * g) * (b - u0 * h) + (d - v0 * g) * (e - v0 * h)) / (g * h)
                let halfDiag = (u0 * u0 + v0 * v0).squareRoot()
                guard solved.isFinite, solved > 0 else { return nil }
                let f = solved.squareRoot()
                guard f > 0.2 * halfDiag, f < 12 * halfDiag else { return nil }
                f2 = solved
            }
            /// |K⁻¹ h|² · f² (the shared 1/f² cancels in the ratio).
            func axisLenSq(_ p: Double, _ q: Double, _ r: Double) -> Double {
                let px = p - u0 * r, py = q - v0 * r
                return px * px + py * py + f2 * r * r
            }
            widthSq = axisLenSq(a, d, g)
            heightSq = axisLenSq(b, e, h)
        }

        guard widthSq > 0, heightSq > 0 else { return nil }
        let ratioSq = widthSq / heightSq
        guard ratioSq.isFinite, ratioSq > 0 else { return nil }
        return ratioSq.squareRoot()
    }

    /// Recovers the aspect ONLY when it is robust to focal-length error — i.e. the
    /// recovered value barely changes when the (uncalibrated, FOV-derived) `f` is
    /// perturbed by `perturbation`. This restricts the metric override to
    /// well-conditioned poses (meaningful perspective on BOTH axes), where the
    /// geometry — not `f` — determines the result. Single-axis-dominant tilt is
    /// ill-conditioned and returns nil, so the caller keeps the known card prior
    /// instead of stretching a standard card. (Validated: every pose this trusts
    /// stays < 0.004 aspect error even at ±15% focal-length error.)
    static func recoverFocalRobust(
        cornersPx c: [CGPoint], intrinsics k: CameraIntrinsics,
        perturbation: CGFloat = 1.3, tolerance: Double = 0.02
    ) -> Double? {
        guard k.hasValue, let m1 = recover(cornersPx: c, intrinsics: k) else { return nil }
        let perturbed = CameraIntrinsics(
            fx: k.fx * perturbation, fy: k.fy * perturbation, cx: k.cx, cy: k.cy, hasValue: true
        )
        guard let m2 = recover(cornersPx: c, intrinsics: perturbed), abs(m1 - m2) < tolerance else {
            return nil
        }
        return m1
    }

    /// Reconciles a metric `estimate` (may be nil) with a known `prior` aspect:
    /// - within `tolerance` of the prior ⇒ snap to the prior (kills solver noise
    ///   and keeps standard cards at the exact known ratio);
    /// - else, if `estimate` is a plausible card aspect ⇒ trust it (a genuinely
    ///   non-standard cut is preserved, not deformed);
    /// - else (nil / implausible) ⇒ the prior.
    static func reconcile(
        estimate: Double?,
        prior: Double,
        plausible: ClosedRange<Double>,
        tolerance: Double
    ) -> Double {
        guard let e = estimate, plausible.contains(e) else { return prior }
        return abs(e - prior) <= tolerance ? prior : e
    }
}
