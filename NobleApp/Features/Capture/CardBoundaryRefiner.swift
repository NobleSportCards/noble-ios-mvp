import CoreVideo
import Foundation
import Vision

/// Sub-pixel refinement of the card boundary from the document-segmentation
/// confidence mask. The raw document-seg quad can sit a few pixels inside the
/// true edge (and noisily), which is what leaves the cutout border clipped and
/// uneven. This fits straight lines to the 4 card edges (excluding the rounded
/// corner fillets), intersects adjacent lines into precise "virtual corners"
/// that ENCLOSE the rounded corners — so the homography fills the frame with
/// the whole card, edges parallel to the frame — and measures the corner
/// radius. The geometry is pure + unit-testable; only the mask read uses Vision.
struct RefinedBoundary: Equatable {
    let quad: CardQuad // virtual corners, normalized top-left
    let cornerRadiusFraction: CGFloat // r / short side
    let confidence: Float
}

enum CardBoundaryRefiner {
    /// Reads a document-seg observation's mask and refines. Returns nil when
    /// there's no mask or the fit is unreliable (caller keeps the raw quad).
    static func refine(observation: VNRectangleObservation) -> RefinedBoundary? {
        guard let maskObservation = observation.globalSegmentationMask,
              let (bytes, width, height) = maskBytes(maskObservation.pixelBuffer)
        else { return nil }
        return self.refine(mask: bytes, width: width, height: height)
    }

    // MARK: — Pure geometry (unit-testable)

    /// `mask`: row-major confidence 0…255, row 0 = top. Returns virtual corners
    /// in NORMALIZED top-left coordinates (0…1) over the mask extent.
    static func refine(mask: [UInt8], width: Int, height: Int) -> RefinedBoundary? {
        guard width > 24, height > 24, mask.count >= width * height else { return nil }
        let thr: UInt8 = 128

        var rowFirst = [Int](repeating: -1, count: height)
        var rowLast = [Int](repeating: -1, count: height)
        var colFirst = [Int](repeating: -1, count: width)
        var colLast = [Int](repeating: -1, count: width)
        var minX = width, maxX = -1, minY = height, maxY = -1

        for y in 0 ..< height {
            let base = y * width
            for x in 0 ..< width where mask[base + x] >= thr {
                if rowFirst[y] < 0 { rowFirst[y] = x }
                rowLast[y] = x
                if colFirst[x] < 0 { colFirst[x] = y }
                colLast[x] = y
                if x < minX { minX = x }
                if x > maxX { maxX = x }
                if y < minY { minY = y }
                if y > maxY { maxY = y }
            }
        }
        guard maxX - minX > 16, maxY - minY > 16 else { return nil }
        let bw = CGFloat(maxX - minX)
        let bh = CGFloat(maxY - minY)

        // Exclude the outer ~14% of each side — those are the rounded fillets,
        // which would bias a straight-edge fit inward.
        let exX = Int(0.14 * bw)
        let exY = Int(0.14 * bh)

        var top: [(CGFloat, CGFloat)] = []
        var bottom: [(CGFloat, CGFloat)] = []
        for x in (minX + exX) ... (maxX - exX) where colFirst[x] >= 0 {
            top.append((CGFloat(x), CGFloat(colFirst[x])))
            bottom.append((CGFloat(x), CGFloat(colLast[x])))
        }
        var left: [(CGFloat, CGFloat)] = []
        var right: [(CGFloat, CGFloat)] = []
        for y in (minY + exY) ... (maxY - exY) where rowFirst[y] >= 0 {
            left.append((CGFloat(rowFirst[y]), CGFloat(y)))
            right.append((CGFloat(rowLast[y]), CGFloat(y)))
        }
        guard top.count > 8, bottom.count > 8, left.count > 8, right.count > 8 else { return nil }

        guard let lineTop = fitLine(top), let lineBottom = fitLine(bottom),
              let lineLeft = fitLine(left), let lineRight = fitLine(right) else { return nil }

        guard let tl = intersect(lineTop, lineLeft), let tr = intersect(lineTop, lineRight),
              let br = intersect(lineBottom, lineRight), let bl = intersect(lineBottom, lineLeft)
        else { return nil }

        func norm(_ p: (CGFloat, CGFloat)) -> CGPoint {
            CGPoint(x: p.0 / CGFloat(width), y: p.1 / CGFloat(height))
        }
        let quad = CardQuad(topLeft: norm(tl), topRight: norm(tr), bottomRight: norm(br), bottomLeft: norm(bl))

        // Reject an implausible fit (corners far outside the frame).
        let corners = [quad.topLeft, quad.topRight, quad.bottomRight, quad.bottomLeft]
        guard corners.allSatisfy({ $0.x > -0.08 && $0.x < 1.08 && $0.y > -0.08 && $0.y < 1.08 }) else {
            return nil
        }

        let radiusPx = self.cornerRadius(
            mask: mask, width: width, height: height, corners: [tl, tr, br, bl], shortSide: min(bw, bh)
        )
        // Trust the estimate only when it lands in the plausible interior of
        // the real trading-card range. If it pins to an edge that's a SIGNAL
        // the detection was unreliable (noisy mask, glare, bad corners) → use a
        // typical card radius instead of shipping a clamp-pinned value (the
        // 0.03/0.07 extremes that produced the over/under-rounded corners).
        let rawFraction = radiusPx / min(bw, bh)
        let fraction: CGFloat = (rawFraction > 0.035 && rawFraction < 0.065) ? rawFraction : 0.05
        return RefinedBoundary(quad: quad, cornerRadiusFraction: fraction, confidence: 0.9)
    }

    /// Total-least-squares (orthogonal) line fit. Returns `(a, b, c)` for
    /// `a·x + b·y + c = 0` with `a² + b² = 1` (the normal is `(a, b)`).
    static func fitLine(_ points: [(CGFloat, CGFloat)]) -> (a: CGFloat, b: CGFloat, c: CGFloat)? {
        let n = CGFloat(points.count)
        guard n >= 2 else { return nil }
        var sx: CGFloat = 0, sy: CGFloat = 0
        for p in points {
            sx += p.0
            sy += p.1
        }
        let mx = sx / n, my = sy / n
        var sxx: CGFloat = 0, syy: CGFloat = 0, sxy: CGFloat = 0
        for p in points {
            let dx = p.0 - mx, dy = p.1 - my
            sxx += dx * dx
            syy += dy * dy
            sxy += dx * dy
        }
        // Major-axis angle of the scatter; the normal is perpendicular to it.
        let theta = 0.5 * atan2(2 * sxy, sxx - syy)
        let a = -sin(theta)
        let b = cos(theta)
        let c = -(a * mx + b * my)
        return (a, b, c)
    }

    /// Intersection of two lines in `a·x + b·y + c = 0` form, or nil if parallel.
    static func intersect(
        _ l1: (a: CGFloat, b: CGFloat, c: CGFloat),
        _ l2: (a: CGFloat, b: CGFloat, c: CGFloat)
    ) -> (CGFloat, CGFloat)? {
        let det = l1.a * l2.b - l2.a * l1.b
        guard abs(det) > 1e-9 else { return nil }
        let x = (l1.b * l2.c - l2.b * l1.c) / det
        let y = (l2.a * l1.c - l1.a * l2.c) / det
        return (x, y)
    }

    /// Corner fillet radius via a BISECTOR WALK: from each virtual corner, step
    /// along the 45° corner diagonal into the card (the rectified card is
    /// axis-aligned, so the bisectors are tl→(+,+), tr→(−,+), br→(−,−),
    /// bl→(+,−)) and take the first foreground pixel — the fillet's closest
    /// point to the corner, `d`. For a 90° quarter-circle `r = d·2.414`.
    /// Sampling only the diagonal makes this robust to stray foreground specks
    /// OFF the bisector (the old nearest-pixel scan collapsed the radius on a
    /// single speck → the inconsistent 0.017 vs 0.05). Median of the 4 corners;
    /// falls back to a typical card radius if a walk finds nothing.
    private static func cornerRadius(
        mask: [UInt8], width: Int, height: Int, corners: [(CGFloat, CGFloat)], shortSide: CGFloat
    ) -> CGFloat {
        let dirs: [(CGFloat, CGFloat)] = [(1, 1), (-1, 1), (-1, -1), (1, -1)]
        let inv = 1 / CGFloat(2).squareRoot()
        let maxStep = 0.25 * shortSide

        var radii: [CGFloat] = []
        for (index, corner) in corners.enumerated() {
            let ux = dirs[index].0 * inv, uy = dirs[index].1 * inv
            var step: CGFloat = 0
            while step <= maxStep {
                let x = Int((corner.0 + ux * step).rounded())
                let y = Int((corner.1 + uy * step).rounded())
                if x >= 0, x < width, y >= 0, y < height, mask[y * width + x] >= 128 {
                    radii.append(step * 2.414)
                    break
                }
                step += 1
            }
        }
        guard !radii.isEmpty else { return 0.045 * shortSide }
        radii.sort()
        return radii[radii.count / 2]
    }

    // MARK: — Mask read (device)

    private static func maskBytes(_ buffer: CVPixelBuffer) -> ([UInt8], Int, Int)? {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        guard width > 0, height > 0, let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        let format = CVPixelBufferGetPixelFormatType(buffer)

        var out = [UInt8](repeating: 0, count: width * height)
        switch format {
        case kCVPixelFormatType_OneComponent32Float:
            for y in 0 ..< height {
                let row = base.advanced(by: y * bytesPerRow).assumingMemoryBound(to: Float32.self)
                for x in 0 ..< width {
                    let v = row[x]
                    out[y * width + x] = v >= 1 ? 255 : (v <= 0 ? 0 : UInt8(v * 255))
                }
            }
        case kCVPixelFormatType_OneComponent8:
            for y in 0 ..< height {
                let row = base.advanced(by: y * bytesPerRow).assumingMemoryBound(to: UInt8.self)
                for x in 0 ..< width {
                    out[y * width + x] = row[x]
                }
            }
        default:
            return nil
        }
        return (out, width, height)
    }
}
