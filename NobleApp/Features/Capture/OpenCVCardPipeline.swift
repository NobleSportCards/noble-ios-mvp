import CoreGraphics
import Foundation
import UIKit

/// Swift façade over the OpenCV (C++) bridge. The OpenCV detection/warp path is
/// gated behind a feature flag so the proven Vision/CoreImage pipeline stays the
/// default until OpenCV is shown ≥ Vision on the synthetic + golden gates and on
/// device. Every entry point fails soft (returns nil) so callers fall back to the
/// Swift pipeline — never a regression.
enum OpenCVCardPipeline {
    /// True when the OpenCV framework linked and the bridge responds — lets call
    /// sites degrade gracefully if OpenCV is somehow unavailable.
    static let isAvailable: Bool = !OpenCVBridge.openCVVersion().isEmpty

    /// OpenCV runtime version, for diagnostics / the `ximilar`-style logger.
    static var version: String {
        let v = OpenCVBridge.openCVVersion()
        return v.isEmpty ? "unavailable" : v
    }

    /// The OpenCV (Vision-seeded) rectification is the DEFAULT after the on-device
    /// A/B on the golden set: it consistently produces a more upright / better-
    /// squared card than the legacy CIPerspectiveCorrection warp on angled
    /// captures (the cornerSubPix sub-pixel corners + exact homography remove the
    /// 3–4° residual tilt Vision left), and matches it on clean ones. It always
    /// seeds from the user-confirmed quad or Vision's ML detection, and falls back
    /// to the full Vision pipeline when neither is available — never a regression.
    /// Force the legacy Vision warp with `--vision-pipeline` (A/B / safety).
    static var isEnabled: Bool {
        !ProcessInfo.processInfo.arguments.contains("--vision-pipeline")
    }

    /// Smoke test of the bridge (RGBA→BGR→RGBA round-trip through cv::Mat).
    /// Returns nil if OpenCV is unavailable or the conversion fails.
    static func identityRoundTrip(_ image: UIImage) -> UIImage? {
        guard self.isAvailable else { return nil }
        return OpenCVBridge.identityRoundTrip(image)
    }

    /// Deterministic "vivid colour" grade — LAB-CLAHE local contrast on the L
    /// channel + a gentle bounded HSV saturation bump — for vivid, faithful card
    /// colour without oversaturating or shifting hue. nil if OpenCV is unavailable.
    static func vividGrade(_ image: UIImage, clipLimit: Double = 2.0, saturation: Double = 1.08) -> UIImage? {
        guard self.isAvailable else { return nil }
        return OpenCVBridge.vividGrade(image, clipLimit: clipLimit, saturation: saturation)
    }

    /// Aligns an already-rectified burst frame onto the selected reference using
    /// OpenCV ECC homography. Returns nil when the homography fails to converge.
    static func alignForMerge(reference: UIImage, moving: UIImage) -> (image: UIImage, residual: Double)? {
        guard self.isAvailable,
              let result = OpenCVBridge.align(forMergeReference: reference, moving: moving),
              let image = result["image"] as? UIImage,
              let residual = result["residual"] as? NSNumber
        else { return nil }
        return (image, residual.doubleValue)
    }

    /// Result of the OpenCV detect → rectify path.
    struct Rectification {
        let image: UIImage
        /// The detected card corners in the SOURCE image's pixel space (TL,TR,BR,BL).
        let cornersPx: [CGPoint]
        /// The width/height the card was warped to (metric-recovered, reconciled
        /// with the canonical card ratio).
        let aspect: CGFloat
    }

    private static let canonicalCardAspect = 63.0 / 88.0

    /// Detected card corners (TL,TR,BR,BL) in the image's pixel space, or empty
    /// when no confident quad is found. Exposed for the façade + tests.
    static func detectCardQuad(_ image: UIImage) -> [CGPoint] {
        guard self.isAvailable else { return [] }
        return OpenCVBridge.detectCardQuad(image).map(\.cgPointValue)
    }

    /// Card detection restricted to a normalized `roi`; corners are in FULL-image
    /// pixel space. Exposed for the façade + tests (ROI-offset mapping).
    static func detectCardQuad(_ image: UIImage, roi: CGRect) -> [CGPoint] {
        guard self.isAvailable else { return [] }
        return OpenCVBridge.detectCardQuad(
            image, roiX: roi.minX, roiY: roi.minY, roiW: roi.width, roiH: roi.height
        ).map(\.cgPointValue)
    }

    /// Detects the card (OpenCV multi-strategy + sub-pixel corners), recovers its
    /// true aspect (reusing `AspectRecovery` with camera intrinsics), and warps it
    /// fronto-parallel + centered (Lanczos). Returns nil when OpenCV is
    /// unavailable or no confident quad is found — the caller then falls back to
    /// the Vision/CoreImage pipeline (never a regression).
    static func rectify(
        _ image: UIImage,
        videoFieldOfView fov: Float?,
        outHeight: CGFloat = 2100,
        gutter: CGFloat = PerspectiveRectifier.gutterMargin
    ) -> Rectification? {
        guard self.isAvailable,
              let normalized = image.normalizedUp(), let cg = normalized.cgImage
        else { return nil }

        let oriented = UIImage(cgImage: cg, scale: 1, orientation: .up)
        let detected = OpenCVBridge.detectCardQuad(oriented).map(\.cgPointValue)
        guard detected.count == 4 else { return nil }
        // Relabel a landscape-detected card to portrait (long physical edge → the
        // texture height), mirroring the Vision path's rotatedToPortrait — else a
        // sideways card warps rotated + squashed onto the portrait destination.
        let pts = Self.orientedToPortrait(detected)

        let imageSizePx = CGSize(width: cg.width, height: cg.height)
        let intrinsics = PerspectiveRectifier.intrinsics(videoFieldOfView: fov, imageSize: imageSizePx)
        let aspect = Self.decidedAspect(cornersPx: pts, intrinsics: intrinsics)

        let portraitCorners = pts.map { NSValue(cgPoint: $0) }
        guard let warped = OpenCVBridge.warpCard(
            oriented,
            corners: portraitCorners,
            aspect: aspect,
            outHeight: Double(outHeight),
            gutter: Double(gutter)
        ) else { return nil }

        return Rectification(image: warped, cornersPx: pts, aspect: CGFloat(aspect))
    }

    /// Live-pipeline entry (HYBRID): Vision's robust ML detection finds the card,
    /// then OpenCV sub-pixel-refines the corners (`cornerSubPix`) and does the
    /// metric Lanczos warp. Device testing showed OpenCV-from-scratch contour
    /// detection isn't reliable on busy real card art (it fell back), so we seed
    /// from the user-confirmed `manualQuad` or Vision's detection instead.
    /// Returns nil (→ `PerspectiveRectifier.rectify` keeps the full Vision path)
    /// when neither a manual quad nor a Vision detection is available. Used only
    /// under `isEnabled` (the `--opencv-pipeline` flag).
    static func rectifyForPipeline(
        normalizedCG cg: CGImage,
        manualQuad: CardQuad?,
        videoFieldOfView fov: Float?,
        boundaryMode: CardBoundaryMode = .outerCard
    ) -> RectificationOutput? {
        guard self.isAvailable else { return nil }
        let oriented = UIImage(cgImage: cg, scale: 1, orientation: .up)
        let imageSizePx = CGSize(width: cg.width, height: cg.height)

        // Seed corners (pixel space): the user-confirmed quad, or — crucially —
        // the physical OUTER card edge. The default product rule for raw scans is
        // "never use an internal art/text rectangle as the card"; inner extraction
        // is reserved for explicit holder/slab modes where that is intentional.
        let seedPts: [CGPoint]
        if let manualQuad {
            seedPts = manualQuad.scaled(to: imageSizePx)
        } else if let vision = PerspectiveRectifier.detectPreciseCorners(cg)?.quad {
            let visionPts = vision.scaled(to: imageSizePx)
            switch boundaryMode {
            case .outerCard:
                seedPts = visionPts
            case .innerCardInHolder:
                seedPts = Self.cardEdgeSeed(oriented, visionBBox: vision.boundingBox, fallback: visionPts)
            }
        } else {
            return nil
        }

        // OpenCV sub-pixel refinement of the seed (never-worse: a diverged corner
        // is kept at the seed inside the bridge).
        let refined = OpenCVBridge.refineCorners(oriented, seed: seedPts.map { NSValue(cgPoint: $0) })
        let rawPts = refined.count == 4 ? refined.map(\.cgPointValue) : seedPts

        let pts = Self.orientedToPortrait(rawPts)
        let intrinsics = PerspectiveRectifier.intrinsics(videoFieldOfView: fov, imageSize: imageSizePx)
        let aspect = Self.decidedAspect(cornersPx: pts, intrinsics: intrinsics)
        let corners = pts.map { NSValue(cgPoint: $0) }
        let gutter = Double(PerspectiveRectifier.conservativeGutterMargin)
        guard let warped = OpenCVBridge.warpCard(
            oriented, corners: corners, aspect: aspect, outHeight: 2100, gutter: gutter
        ) else { return nil }

        let destination = PerspectiveRectifier.destinationQuad(margin: PerspectiveRectifier.conservativeGutterMargin)
        let source = boundaryMode == .outerCard ? "opencvOuterCardConservative" : "opencvInnerCardInHolder"
        return RectificationOutput(
            image: warped,
            usedCropFallback: false,
            cornerRadiusFraction: PerspectiveRectifier.canonicalCornerRadiusFraction,
            preciseCorners: destination,
            boundaryFit: PerspectiveRectifier.boundaryFit(
                corners: destination,
                radius: PerspectiveRectifier.canonicalCornerRadiusFraction,
                source: source
            )
        )
    }

    /// Card-vs-holder area ratio that confirms an ROI detection is the INNER card
    /// (smaller than the holder outline) rather than the holder again or a speck.
    /// Toploader card/outline ≈ 0.73–0.82; graded-slab card-window/face ≈ 0.5; a
    /// raw card ≈ 1.0 (no holder ⇒ Vision already found the card, keep it).
    private static let innerCardAreaRatio: ClosedRange<CGFloat> = 0.45 ... 0.99

    /// Detects the CARD's own edge by cropping to Vision's bbox (expanded 8%) and
    /// running OpenCV detection there — inside the holder region the card window is
    /// the dominant rectangle. Returns it only when it sits convincingly INSIDE the
    /// Vision quad (the holder outline); otherwise the Vision `fallback` corners.
    private static func cardEdgeSeed(
        _ image: UIImage, visionBBox: CGRect, fallback: [CGPoint]
    ) -> [CGPoint] {
        let roi = visionBBox
            .insetBy(dx: -visionBBox.width * 0.08, dy: -visionBBox.height * 0.08)
            .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard roi.width > 0, roi.height > 0 else { return fallback }
        let card = OpenCVBridge.detectCardQuad(
            image, roiX: roi.minX, roiY: roi.minY, roiW: roi.width, roiH: roi.height
        ).map(\.cgPointValue)
        guard card.count == 4 else { return fallback }
        let visionArea = Self.polygonArea(fallback)
        guard visionArea > 0, Self.innerCardAreaRatio.contains(Self.polygonArea(card) / visionArea) else {
            return fallback
        }
        return card
    }

    /// Shoelace area of a 4-point polygon.
    private static func polygonArea(_ pts: [CGPoint]) -> CGFloat {
        guard pts.count == 4 else { return 0 }
        var a: CGFloat = 0
        for i in 0 ..< 4 {
            let j = (i + 1) % 4
            a += pts[i].x * pts[j].y - pts[j].x * pts[i].y
        }
        return abs(a) / 2
    }

    /// Snap to the canonical card ratio unless measured intrinsics + a
    /// well-conditioned (focal-robust) pose confidently recover a non-standard shape.
    private static func decidedAspect(cornersPx pts: [CGPoint], intrinsics: CameraIntrinsics) -> Double {
        if let m = AspectRecovery.recoverFocalRobust(cornersPx: pts, intrinsics: intrinsics),
           (0.5 ... 0.95).contains(m), abs(m - self.canonicalCardAspect) > 0.03
        {
            return m
        }
        return self.canonicalCardAspect
    }

    /// Relabels corner roles by 90° when the card is landscape (top/bottom edge
    /// pair longer than the left/right pair), so the long physical edge maps to
    /// the texture height. Mirrors `PerspectiveRectifier.rotatedToPortrait`.
    private static func orientedToPortrait(_ c: [CGPoint]) -> [CGPoint] {
        func d(_ a: CGPoint, _ b: CGPoint) -> CGFloat {
            hypot(a.x - b.x, a.y - b.y)
        }
        let topLen = (d(c[0], c[1]) + d(c[3], c[2])) / 2 // TL-TR, BL-BR
        let sideLen = (d(c[0], c[3]) + d(c[1], c[2])) / 2 // TL-BL, TR-BR
        guard topLen > sideLen else { return c }
        return [c[3], c[0], c[1], c[2]] // newTL=BL, TR=TL, BR=TR, BL=BR
    }
}
