import CoreGraphics
import UIKit

/// Turns a rectified (fronto-parallel) card image into a clean, background
/// free RGBA cutout.
///
/// A trading card is a rounded rectangle, and the rectifier already delivers
/// it axis-aligned and filling the frame (with a small `captureMargin`
/// border). So the silhouette is a CLEAN synthetic rounded rectangle sized to
/// the card — NOT a traced ML foreground matte. The earlier matte approach
/// came out ragged/holed (the white card border vs. a light table is low
/// contrast), and `min(matte, rect)` preserved those holes → "missing
/// pieces". The geometric rounded rect has no holes, is deterministic, and —
/// crucially — works in the Simulator (no Neural Engine), so the 3D path is
/// finally testable without a device.
///
/// Returns `nil` only when the input can't be decoded; the caller then keeps
/// the opaque rectified image (never worse than before).
enum CardMatteService {
    struct Cutout {
        /// RGBA image cropped to the card bounds (straight alpha).
        let image: UIImage
        /// Corner radius as a fraction of the card's short side.
        let cornerRadiusFraction: CGFloat
    }

    /// Card corner radius as a fraction of the short side. A modern card's
    /// ~1/8" radius on a 2.5" width ≈ 0.05. Tunable; detecting a vintage
    /// sharp cut is a future refinement.
    static let cornerRadiusFraction: CGFloat = 0.05
    /// Inset (per side) used for the frame-inset path (raw cards), to land on
    /// the card edge just inside the rectifier's outward margin so no thin
    /// background sliver survives. Tunable — calibrate on device.
    static let frameInsetFraction: CGFloat = 0.015
    /// Inset when the boundary was refined (the card already fills the frame
    /// edge-to-edge via precise virtual corners, so only a sliver is trimmed).
    static let refinedInsetFraction: CGFloat = 0.0015
    /// Transparent margin (fraction of the card bbox) kept around the rounded-
    /// quad cutout so the silhouette reads as a clean, isolated card.
    static let cutoutBboxMargin: CGFloat = 0.02

    static func makeCutout(
        from rectified: UIImage,
        holderType _: HolderType = .toploader,
        cornerRadiusFraction detectedRadius: CGFloat = 0,
        preciseCorners: CardQuad? = nil
    ) -> Cutout? {
        guard let normalized = rectified.normalizedUp(), let cg = normalized.cgImage else { return nil }
        let width = cg.width
        let height = cg.height
        guard width > 16, height > 16 else { return nil }

        // Precise path: the rectifier detected the card's actual corners in this
        // image. Cut a rounded QUAD that follows them exactly — immune to the
        // residual skew that made the axis-aligned rounded-rect clip the border.
        if let corners = preciseCorners,
           let quadCutout = makeQuadCutout(
               cg: cg,
               width: width,
               height: height,
               corners: corners,
               detectedRadius: detectedRadius
           )
        {
            return quadCutout
        }

        // When the rectifier refined the boundary (virtual corners), the card
        // fills the frame precisely → minimal inset + the DETECTED radius. Else
        // undo the coarse capture margin and use the default radius.
        let refined = detectedRadius > 0
        let inset = refined ? self.refinedInsetFraction : self.frameInsetFraction
        let radiusFraction = refined ? detectedRadius : self.cornerRadiusFraction

        let rect = self.cardRect(width: width, height: height, insetFraction: inset)
        guard rect.width >= 16, rect.height >= 16 else { return nil }

        let radiusPx = radiusFraction * min(rect.width, rect.height)
        let alpha = self.roundedRectAlpha(width: width, height: height, rect: rect, radiusPx: radiusPx)

        guard let cutoutCG = self.composite(
            rgb: cg, alpha: alpha, width: width, height: height, crop: rect
        ) else { return nil }

        return Cutout(
            image: UIImage(cgImage: cutoutCG, scale: 1, orientation: .up),
            cornerRadiusFraction: radiusFraction
        )
    }

    // MARK: — Rounded-quad cutout (follows the detected card corners)

    /// Builds the cutout from the card's 4 precise corners (rounded-quad alpha),
    /// cropped to their bounding box. Follows the card even when it's a few
    /// degrees skewed in the rectified frame, so no border is clipped.
    private static func makeQuadCutout(
        cg: CGImage, width: Int, height: Int, corners: CardQuad, detectedRadius: CGFloat
    ) -> Cutout? {
        let pts = corners.scaled(to: CGSize(width: width, height: height)) // [TL, TR, BR, BL]
        guard pts.count == 4 else { return nil }
        let topEdge = hypot(pts[1].x - pts[0].x, pts[1].y - pts[0].y)
        let leftEdge = hypot(pts[3].x - pts[0].x, pts[3].y - pts[0].y)
        let shortSide = min(topEdge, leftEdge)
        guard shortSide >= 16 else { return nil }

        let radiusFraction = detectedRadius > 0 ? detectedRadius : self.cornerRadiusFraction
        let radiusPx = radiusFraction * shortSide
        let alpha = self.roundedQuadAlpha(width: width, height: height, corners: pts, radiusPx: radiusPx)

        let xs = pts.map(\.x), ys = pts.map(\.y)
        guard let minX = xs.min(), let maxX = xs.max(), let minY = ys.min(), let maxY = ys.max() else { return nil }
        let raw = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        // Keep a small transparent margin so the silhouette reads as isolated.
        let bbox = raw.insetBy(dx: -raw.width * self.cutoutBboxMargin, dy: -raw.height * self.cutoutBboxMargin).integral
        guard bbox.width >= 16, bbox.height >= 16 else { return nil }

        guard let cutoutCG = self.composite(
            rgb: cg, alpha: alpha, width: width, height: height, crop: bbox
        ) else { return nil }
        return Cutout(
            image: UIImage(cgImage: cutoutCG, scale: 1, orientation: .up),
            cornerRadiusFraction: radiusFraction
        )
    }

    /// Filled, anti-aliased rounded-quadrilateral alpha following 4 corners
    /// (top-left pixel space, ordered TL, TR, BR, BL) with tangent-arc fillets.
    private static func roundedQuadAlpha(
        width: Int, height: Int, corners: [CGPoint], radiusPx: CGFloat
    ) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: width * height)
        let gray = CGColorSpaceCreateDeviceGray()
        guard corners.count == 4, let ctx = CGContext(
            data: &bytes, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: width,
            space: gray, bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return bytes }

        // CGContext is y-up (origin bottom-left); flip the top-left corners.
        let h = CGFloat(height)
        let pts = corners.map { CGPoint(x: $0.x, y: h - $0.y) }
        let edges = (0 ..< 4).map { hypot(pts[($0 + 1) % 4].x - pts[$0].x, pts[($0 + 1) % 4].y - pts[$0].y) }
        let radius = max(0, min(radiusPx, (edges.min() ?? 0) / 2))

        ctx.move(to: CGPoint(x: (pts[3].x + pts[0].x) / 2, y: (pts[3].y + pts[0].y) / 2))
        for i in 0 ..< 4 {
            ctx.addArc(tangent1End: pts[i], tangent2End: pts[(i + 1) % 4], radius: radius)
        }
        ctx.closePath()
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.fillPath()
        return bytes
    }

    // MARK: — Card rectangle (pixels, top-left origin)

    private static func cardRect(width: Int, height: Int, insetFraction: CGFloat) -> CGRect {
        // The cutout is always the WHOLE photographed card. We do NOT crop to a
        // holder's inner rectangle: with toploader as the default holder, a free
        // photo is usually a raw card, and an inner-rect crop would eat the card
        // art. The toploader case is virtual geometry rendered AROUND this card.
        // The card fills the (refined) rectified frame, so just trim the inset.
        let full = CGRect(x: 0, y: 0, width: width, height: height)
        return full.insetBy(
            dx: insetFraction * CGFloat(width),
            dy: insetFraction * CGFloat(height)
        ).integral
    }

    // MARK: — Clean rounded-rect alpha (filled, anti-aliased)

    private static func roundedRectAlpha(width: Int, height: Int, rect: CGRect, radiusPx: CGFloat) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: width * height)
        let gray = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(
            data: &bytes, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: width,
            space: gray, bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return bytes }

        ctx.setFillColor(gray: 1, alpha: 1)
        // CGContext draws y-up (origin bottom-left); flip the top-left rect so
        // the filled rows land at rect.minY…maxY in memory.
        let flipped = CGRect(
            x: rect.minX, y: CGFloat(height) - rect.maxY,
            width: rect.width, height: rect.height
        )
        let radius = min(radiusPx, min(rect.width, rect.height) / 2)
        ctx.addPath(CGPath(
            roundedRect: flipped, cornerWidth: radius, cornerHeight: radius, transform: nil
        ))
        ctx.fillPath()
        return bytes
    }

    // MARK: — Composite

    /// Builds a straight-alpha RGBA CGImage (RGB from the source, A from the
    /// rounded-rect mask) and crops it to the card bounds.
    private static func composite(
        rgb cg: CGImage, alpha: [UInt8], width: Int, height: Int, crop: CGRect
    ) -> CGImage? {
        let rgbSpace = CGColorSpaceCreateDeviceRGB()
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        guard let ctx = CGContext(
            data: &rgba, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: width * 4,
            space: rgbSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        // Opaque source → A=255, so RGB stays straight after we overwrite A.
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))

        for i in 0 ..< (width * height) {
            rgba[i * 4 + 3] = alpha[i]
        }

        guard let provider = CGDataProvider(data: Data(rgba) as CFData),
              let full = CGImage(
                  width: width, height: height,
                  bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                  space: rgbSpace,
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
              )
        else { return nil }

        let cropRect = crop.integral.intersection(CGRect(x: 0, y: 0, width: width, height: height))
        guard cropRect.width >= 1, cropRect.height >= 1 else { return full }
        return full.cropping(to: cropRect) ?? full
    }
}
