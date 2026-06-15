import CoreGraphics
import Foundation

/// Sub-pixel card-edge localization on the FULL-RES rectified image — the
/// precision core. `VNDetectDocumentSegmentation`'s mask is only ~144×256, so
/// its corners carry ±2–4px error that becomes a clipped border or a holder/
/// table sliver once scaled to the 2100px texture. This refiner instead uses the
/// *thousands* of real edge pixels: for each (already roughly axis-aligned) card
/// edge it AVERAGES the perpendicular COLOUR-gradient profile across many
/// scanlines — the straight card edge reinforces at a consistent offset while
/// inner art / wood-grain / glare cancels out — then takes the sub-pixel peak
/// CLOSEST to the seed and shifts the seed line (good orientation from the TLS
/// seg fit) by that offset. Edges with no clear gradient (e.g. a white border on
/// a light table) keep the seed — never worse; the always-on manual corner step
/// is the guarantee for those.
///
/// Colour (not just luma) gradient because a card edge usually differs in HUE
/// from the background even when luma matches. Pure + UIKit-free so the macOS
/// calibration harness compiles it directly (zero divergence vs. device), and
/// deterministic (fixed sampling, no RNG) so the SHA cache + harness↔device
/// parity hold.
struct EdgeRefinementResult: Equatable {
    let quad: CardQuad // refined corners, normalized top-left
    let cornerRadiusFraction: CGFloat
    let confidence: Float // mean per-edge edge-strength (0 = every edge kept the seed)
    let perEdgeConfidence: [Float] // [top, right, bottom, left]
}

enum CardEdgeRefiner {
    // Tunables (calibrate on the golden set / device).
    static let scanlines = 96
    static let bandFraction: CGFloat = 0.025 // ± perpendicular search depth (frac of short side)
    static let edgeMarginFraction: CGFloat = 0.12 // skip near corners (fillets)
    static let minGradient: CGFloat = 8 // min averaged colour-gradient peak
    static let minProminence: Float = 1.4 // peak / mean — below this, keep the seed edge
    static let maxOrientationCorrectionDegrees: CGFloat = 2.0 // beyond this, keep seed tilt (noise)

    nonisolated(unsafe) static var debug = false
    private static func dbg(_ s: String) {
        if self.debug { FileHandle.standardError.write(s.data(using: .utf8)!) }
    }

    // MARK: — Public

    /// Convenience: extracts RGBA (CoreGraphics only) and refines.
    static func refine(cgImage cg: CGImage, seed: CardQuad, seedRadius: CGFloat) -> EdgeRefinementResult? {
        guard let (rgba, w, h) = rgbaBytes(cg) else { return nil }
        return self.refine(rgba: rgba, width: w, height: h, seed: seed, seedRadius: seedRadius)
    }

    /// `rgba`: row-major premultiplied RGBA, row 0 = top. `seed`: approximate
    /// card quad (normalized top-left). Returns nil only when the seed is
    /// degenerate or the refined quad is implausible (caller keeps the seed).
    static func refine(
        rgba: [UInt8], width: Int, height: Int, seed: CardQuad, seedRadius: CGFloat
    ) -> EdgeRefinementResult? {
        guard width > 32, height > 32, rgba.count >= width * height * 4 else { return nil }
        let w = CGFloat(width), h = CGFloat(height)
        let band = max(4, self.bandFraction * min(w, h))
        var ns = max(9, Int((2 * band).rounded()))
        if ns % 2 == 0 { ns += 1 }

        func px(_ p: CGPoint) -> CGPoint {
            CGPoint(x: p.x * w, y: p.y * h)
        }
        let tl = px(seed.topLeft), tr = px(seed.topRight), br = px(seed.bottomRight), bl = px(seed.bottomLeft)
        let centroid = CGPoint(x: (tl.x + tr.x + br.x + bl.x) / 4, y: (tl.y + tr.y + br.y + bl.y) / 4)

        /// Refine one edge: AVERAGE the perpendicular colour-gradient across all
        /// scanlines, take the sub-pixel peak closest to the seed, and shift the
        /// seed line by that offset. POSITION-ONLY (keeps the seed's reliable TLS
        /// orientation) → can never introduce tilt, so it is strictly never-worse.
        /// Low-contrast edges with no clear gradient keep the seed exactly. (The
        /// always-on manual corner step is the guarantee for the residual tilt.)
        func refineEdge(
            _ a: CGPoint,
            _ b: CGPoint,
            _ label: String
        ) -> (line: (a: CGFloat, b: CGFloat, c: CGFloat), conf: Float)? {
            let ex = b.x - a.x, ey = b.y - a.y
            let elen = hypot(ex, ey)
            guard elen > 1 else { return nil }
            var nx = -ey / elen, ny = ex / elen // outward normal
            let mid = CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
            if (centroid.x - mid.x) * nx + (centroid.y - mid.y) * ny > 0 { nx = -nx; ny = -ny }
            guard let seedLine = lineThrough((a.x, a.y), (b.x, b.y)) else { return nil }

            var avg = [CGFloat](repeating: 0, count: ns)
            let m0 = self.edgeMarginFraction, m1 = 1 - self.edgeMarginFraction
            for s in 0 ..< self.scanlines {
                let t = m0 + (m1 - m0) * (CGFloat(s) + 0.5) / CGFloat(self.scanlines)
                let ox = a.x + ex * t, oy = a.y + ey * t
                var pr = [CGFloat](repeating: 0, count: ns)
                var pg = [CGFloat](repeating: 0, count: ns)
                var pb = [CGFloat](repeating: 0, count: ns)
                for i in 0 ..< ns {
                    let d = -band + 2 * band * CGFloat(i) / CGFloat(ns - 1)
                    let c = self.sampleRGB(rgba, width, height, ox + nx * d, oy + ny * d)
                    pr[i] = c.0; pg[i] = c.1; pb[i] = c.2
                }
                for i in 1 ..< (ns - 1) {
                    avg[i] += (abs(pr[i + 1] - pr[i - 1]) + abs(pg[i + 1] - pg[i - 1]) + abs(pb[i + 1] - pb[i - 1])) / 3
                }
            }
            let inv = 1 / CGFloat(self.scanlines)
            for i in 0 ..< ns {
                avg[i] *= inv
            }
            let meanAll = avg.reduce(0, +) / CGFloat(ns)

            // Strong averaged-gradient peak CLOSEST to the seed (δ≈0).
            let center = (ns - 1) / 2
            var pk = -1
            var bestDist = Int.max
            for i in 2 ... (ns - 3)
                where avg[i] >= self.minGradient && avg[i] >= avg[i - 1] && avg[i] >= avg[i + 1]
                && Float(avg[i] / (meanAll + 1)) >= self.minProminence
            {
                let dist = abs(i - center)
                if dist < bestDist { bestDist = dist; pk = i }
            }
            guard pk >= 2, pk <= ns - 3 else {
                Self.dbg("    edge[\(label)] no peak → seed\n")
                return (seedLine, 0)
            }
            let pa = avg[pk - 1], pbv = avg[pk], pc = avg[pk + 1]
            let den = pa - 2 * pbv + pc
            let frac: CGFloat = abs(den) > 1e-6 ? max(-1, min(1, 0.5 * (pa - pc) / den)) : 0
            let delta = -band + 2 * band * (CGFloat(pk) + frac) / CGFloat(ns - 1)
            // Shift the seed line by δ along the outward normal (position only).
            let dotN = seedLine.a * nx + seedLine.b * ny
            Self
                .dbg(
                    "    edge[\(label)] δ=\(String(format: "%.1f", delta)) strength=\(String(format: "%.2f", Float(pbv / (meanAll + 1)) / 3))\n"
                )
            return ((seedLine.a, seedLine.b, seedLine.c - dotN * delta), min(1, Float(pbv / (meanAll + 1)) / 3))
        }

        guard let top = refineEdge(tl, tr, "T"), let right = refineEdge(tr, br, "R"),
              let bottom = refineEdge(br, bl, "B"), let left = refineEdge(bl, tl, "L") else { return nil }

        guard let cTL = CardBoundaryRefiner.intersect(top.line, left.line),
              let cTR = CardBoundaryRefiner.intersect(top.line, right.line),
              let cBR = CardBoundaryRefiner.intersect(bottom.line, right.line),
              let cBL = CardBoundaryRefiner.intersect(bottom.line, left.line) else { return nil }

        func norm(_ p: (CGFloat, CGFloat)) -> CGPoint {
            CGPoint(x: p.0 / w, y: p.1 / h)
        }
        let quad = CardQuad(topLeft: norm(cTL), topRight: norm(cTR), bottomRight: norm(cBR), bottomLeft: norm(cBL))
        guard quad.corners.allSatisfy({ $0.x > -0.1 && $0.x < 1.1 && $0.y > -0.1 && $0.y < 1.1 }),
              quad.maxCornerAngleDeviation < 14 else { return nil }

        let perEdge = [top.conf, right.conf, bottom.conf, left.conf]
        return EdgeRefinementResult(
            quad: quad, cornerRadiusFraction: seedRadius,
            confidence: perEdge.reduce(0, +) / Float(perEdge.count), perEdgeConfidence: perEdge
        )
    }

    // MARK: — Helpers

    /// Normalized line `a·x + b·y + c = 0` (a²+b²=1) through two points.
    static func lineThrough(
        _ p1: (CGFloat, CGFloat),
        _ p2: (CGFloat, CGFloat)
    ) -> (a: CGFloat, b: CGFloat, c: CGFloat)? {
        let dx = p2.0 - p1.0, dy = p2.1 - p1.1
        let len = hypot(dx, dy)
        guard len > 1e-6 else { return nil }
        let a = -dy / len, b = dx / len
        return (a, b, -(a * p1.0 + b * p1.1))
    }

    static func sampleRGB(
        _ rgba: [UInt8],
        _ w: Int,
        _ h: Int,
        _ x: CGFloat,
        _ y: CGFloat
    ) -> (CGFloat, CGFloat, CGFloat) {
        let x0 = Int(floor(x)), y0 = Int(floor(y))
        guard x0 >= 0, y0 >= 0, x0 + 1 < w, y0 + 1 < h else {
            let cx = min(max(Int(x.rounded()), 0), w - 1), cy = min(max(Int(y.rounded()), 0), h - 1)
            let o = (cy * w + cx) * 4
            return (CGFloat(rgba[o]), CGFloat(rgba[o + 1]), CGFloat(rgba[o + 2]))
        }
        let fx = x - CGFloat(x0), fy = y - CGFloat(y0)
        func ch(_ k: Int) -> CGFloat {
            let o00 = (y0 * w + x0) * 4 + k, o10 = (y0 * w + x0 + 1) * 4 + k
            let o01 = ((y0 + 1) * w + x0) * 4 + k, o11 = ((y0 + 1) * w + x0 + 1) * 4 + k
            let top = CGFloat(rgba[o00]) * (1 - fx) + CGFloat(rgba[o10]) * fx
            let bot = CGFloat(rgba[o01]) * (1 - fx) + CGFloat(rgba[o11]) * fx
            return top * (1 - fy) + bot * fy
        }
        return (ch(0), ch(1), ch(2))
    }

    static func rgbaBytes(_ cg: CGImage) -> ([UInt8], Int, Int)? {
        let w = cg.width, h = cg.height
        guard w > 0, h > 0 else { return nil }
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(
            data: &bytes, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        return (bytes, w, h)
    }
}
