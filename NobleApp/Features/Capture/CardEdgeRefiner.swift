import CoreGraphics
import Foundation

/// Sub-pixel card-edge localization on the FULL-RES rectified image — the
/// precision core. `VNDetectDocumentSegmentation`'s mask is only ~144×256, so
/// its corners carry ±2–4px error that becomes a clipped border or a holder/
/// table sliver once scaled to the 2100px texture. This refiner instead uses the
/// *thousands* of real edge pixels: for each (already roughly axis-aligned) card
/// edge it AVERAGES the perpendicular COLOUR-gradient profile across many
/// scanlines — the straight card edge reinforces at a consistent offset while
/// inner art / wood-grain / glare cancels out. It prefers a strong OUTSIDE edge
/// when the seed sits slightly inside the physical card, otherwise falls back to
/// the strongest sub-pixel peak closest to the seed. Edges with no clear
/// gradient (e.g. a white border on a light table) keep the seed — never worse.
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
    static let scanlines = 128
    static let bandFraction: CGFloat = 0.045 // ± perpendicular search depth (frac of short side)
    static let edgeMarginFraction: CGFloat = 0.12 // skip near corners (fillets)
    static let minGradient: CGFloat = 6 // min averaged colour-gradient peak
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
        /// scanlines, prefer an outside physical-edge peak when present, then
        /// fit the actual sampled edge pixels when they agree with the seed
        /// orientation. Low-confidence or over-rotated fits fall back to a
        /// position-only shift; low-contrast edges keep the seed exactly.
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
            var profiles: [[CGFloat]] = []
            profiles.reserveCapacity(self.scanlines)
            var profileOrigins: [CGPoint] = []
            profileOrigins.reserveCapacity(self.scanlines)
            let m0 = self.edgeMarginFraction, m1 = 1 - self.edgeMarginFraction
            for s in 0 ..< self.scanlines {
                let t = m0 + (m1 - m0) * (CGFloat(s) + 0.5) / CGFloat(self.scanlines)
                let ox = a.x + ex * t, oy = a.y + ey * t
                var pr = [CGFloat](repeating: 0, count: ns)
                var pg = [CGFloat](repeating: 0, count: ns)
                var pb = [CGFloat](repeating: 0, count: ns)
                var profile = [CGFloat](repeating: 0, count: ns)
                for i in 0 ..< ns {
                    let d = -band + 2 * band * CGFloat(i) / CGFloat(ns - 1)
                    let c = self.sampleRGB(rgba, width, height, ox + nx * d, oy + ny * d)
                    pr[i] = c.0; pg[i] = c.1; pb[i] = c.2
                }
                for i in 1 ..< (ns - 1) {
                    let gradient = (abs(pr[i + 1] - pr[i - 1]) + abs(pg[i + 1] - pg[i - 1]) + abs(pb[i + 1] - pb[i - 1])) / 3
                    profile[i] = gradient
                    avg[i] += gradient
                }
                profiles.append(profile)
                profileOrigins.append(CGPoint(x: ox, y: oy))
            }
            let inv = 1 / CGFloat(self.scanlines)
            for i in 0 ..< ns {
                avg[i] *= inv
            }
            let meanAll = avg.reduce(0, +) / CGFloat(ns)

            // Strong averaged-gradient peaks. A positive delta is outward from
            // the seed. When Vision/OpenCV lands a few pixels inside the card,
            // choosing that outside peak preserves the physical border; if no
            // such peak is strong, use the closest peak for the old never-worse
            // behavior.
            let center = (ns - 1) / 2
            var peaks: [(index: Int, delta: CGFloat, strength: CGFloat, distance: Int)] = []
            for i in 2 ... (ns - 3)
                where avg[i] >= self.minGradient && avg[i] >= avg[i - 1] && avg[i] >= avg[i + 1]
                && Float(avg[i] / (meanAll + 1)) >= self.minProminence
            {
                let pa = avg[i - 1], pbv = avg[i], pc = avg[i + 1]
                let den = pa - 2 * pbv + pc
                let frac: CGFloat = abs(den) > 1e-6 ? max(-1, min(1, 0.5 * (pa - pc) / den)) : 0
                let delta = -band + 2 * band * (CGFloat(i) + frac) / CGFloat(ns - 1)
                peaks.append((i, delta, pbv / (meanAll + 1), abs(i - center)))
            }
            guard let closest = peaks.min(by: {
                $0.distance == $1.distance ? $0.strength > $1.strength : $0.distance < $1.distance
            }) else {
                Self.dbg("    edge[\(label)] no peak → seed\n")
                return (seedLine, 0)
            }
            let outside = peaks
                .filter { $0.delta > 0.75 && $0.strength >= closest.strength * 0.92 }
                .max(by: { $0.strength == $1.strength ? $0.delta < $1.delta : $0.strength < $1.strength })
            let pk = (outside ?? closest).index
            let pa = avg[pk - 1], pbv = avg[pk], pc = avg[pk + 1]
            let den = pa - 2 * pbv + pc
            let frac: CGFloat = abs(den) > 1e-6 ? max(-1, min(1, 0.5 * (pa - pc) / den)) : 0
            let delta = -band + 2 * band * (CGFloat(pk) + frac) / CGFloat(ns - 1)
            // Shift the seed line by δ along the outward normal. When enough
            // per-scanline peaks agree, replace the shifted seed with a fitted
            // physical edge line. This recovers the subtle side-angle errors
            // that otherwise amputate a visible card border after homography.
            let dotN = seedLine.a * nx + seedLine.b * ny
            Self
                .dbg(
                    "    edge[\(label)] δ=\(String(format: "%.1f", delta)) strength=\(String(format: "%.2f", Float(pbv / (meanAll + 1)) / 3))\n"
                )
            let shifted = (seedLine.a, seedLine.b, seedLine.c - dotN * delta)
            let confidence = min(1, Float(pbv / (meanAll + 1)) / 3)
            let edgePoints = self.edgePoints(
                profiles: profiles,
                origins: profileOrigins,
                normal: (nx, ny),
                band: band,
                selectedIndex: pk,
                ns: ns,
                minGradient: self.minGradient,
                minProminence: self.minProminence
            )
            if confidence >= 0.18,
               edgePoints.count >= max(24, self.scanlines / 4),
               let fitted = CardBoundaryRefiner.fitLine(edgePoints),
               self.angleDeltaDegrees(seedLine, fitted) <= self.maxOrientationCorrectionDegrees,
               self.meanDistance(edgePoints, to: fitted) <= max(1.5, band * 0.10)
            {
                return (fitted, confidence)
            }

            return (shifted, confidence)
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

    private static func edgePoints(
        profiles: [[CGFloat]],
        origins: [CGPoint],
        normal: (CGFloat, CGFloat),
        band: CGFloat,
        selectedIndex: Int,
        ns: Int,
        minGradient: CGFloat,
        minProminence: Float
    ) -> [(CGFloat, CGFloat)] {
        guard profiles.count == origins.count, ns > 3 else { return [] }
        let lo = max(1, selectedIndex - 3)
        let hi = min(ns - 2, selectedIndex + 3)
        var points: [(CGFloat, CGFloat)] = []
        points.reserveCapacity(profiles.count)

        for (row, origin) in zip(profiles, origins) {
            let mean = row.reduce(CGFloat(0), +) / CGFloat(max(1, row.count))
            guard let best = (lo ... hi).max(by: { row[$0] < row[$1] }),
                  row[best] >= minGradient,
                  Float(row[best] / (mean + 1)) >= minProminence
            else { continue }

            let pa = row[max(0, best - 1)]
            let pb = row[best]
            let pc = row[min(ns - 1, best + 1)]
            let den = pa - 2 * pb + pc
            let frac: CGFloat = abs(den) > 1e-6 ? max(-1, min(1, 0.5 * (pa - pc) / den)) : 0
            let delta = -band + 2 * band * (CGFloat(best) + frac) / CGFloat(ns - 1)
            points.append((origin.x + normal.0 * delta, origin.y + normal.1 * delta))
        }

        return points
    }

    private static func angleDeltaDegrees(
        _ lhs: (a: CGFloat, b: CGFloat, c: CGFloat),
        _ rhs: (a: CGFloat, b: CGFloat, c: CGFloat)
    ) -> CGFloat {
        let dot = min(1, max(-1, abs(lhs.a * rhs.a + lhs.b * rhs.b)))
        return acos(dot) * 180 / .pi
    }

    private static func meanDistance(
        _ points: [(CGFloat, CGFloat)],
        to line: (a: CGFloat, b: CGFloat, c: CGFloat)
    ) -> CGFloat {
        guard !points.isEmpty else { return .greatestFiniteMagnitude }
        let total = points.reduce(CGFloat(0)) { partial, point in
            partial + abs(line.a * point.0 + line.b * point.1 + line.c)
        }
        return total / CGFloat(points.count)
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
