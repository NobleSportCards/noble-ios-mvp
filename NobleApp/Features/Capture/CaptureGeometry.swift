import CoreGraphics
import Foundation

/// A detected card quadrilateral in NORMALIZED image coordinates with a
/// TOP-LEFT origin (y grows downward), corners ordered TL, TR, BR, BL.
/// Vision delivers bottom-left-origin points; convert at the boundary
/// (see `init(visionPoints:)`) so everything downstream shares one space.
struct CardQuad: Codable, Equatable {
    var topLeft: CGPoint
    var topRight: CGPoint
    var bottomRight: CGPoint
    var bottomLeft: CGPoint

    var corners: [CGPoint] {
        [self.topLeft, self.topRight, self.bottomRight, self.bottomLeft]
    }

    /// Builds from 4 unordered normalized points already in top-left-origin
    /// space. Ordering: sum (x+y) is smallest at TL and largest at BR;
    /// difference (x−y) is largest at TR and smallest at BL. Robust for
    /// convex quads up to ~45° rotation — beyond that a card is sideways
    /// and detection should be rejected anyway.
    init?(unordered points: [CGPoint]) {
        guard points.count == 4 else { return nil }
        guard let tl = points.min(by: { $0.x + $0.y < $1.x + $1.y }),
              let br = points.max(by: { $0.x + $0.y < $1.x + $1.y }),
              let tr = points.max(by: { $0.x - $0.y < $1.x - $1.y }),
              let bl = points.min(by: { $0.x - $0.y < $1.x - $1.y })
        else { return nil }
        let ordered = [tl, tr, br, bl]
        // Degenerate if any two picked corners coincide.
        for i in 0 ..< 4 {
            for j in (i + 1) ..< 4 where ordered[i] == ordered[j] {
                return nil
            }
        }
        self.topLeft = tl
        self.topRight = tr
        self.bottomRight = br
        self.bottomLeft = bl
    }

    init(topLeft: CGPoint, topRight: CGPoint, bottomRight: CGPoint, bottomLeft: CGPoint) {
        self.topLeft = topLeft
        self.topRight = topRight
        self.bottomRight = bottomRight
        self.bottomLeft = bottomLeft
    }

    /// Converts Vision's normalized, bottom-left-origin points (e.g. from
    /// `VNRectangleObservation`) into top-left-origin space.
    init(visionTopLeft: CGPoint, topRight: CGPoint, bottomRight: CGPoint, bottomLeft: CGPoint) {
        // Vision's "topLeft" is top-left in IMAGE terms but with y measured
        // from the bottom — flip y only.
        self.init(
            topLeft: CGPoint(x: visionTopLeft.x, y: 1 - visionTopLeft.y),
            topRight: CGPoint(x: topRight.x, y: 1 - topRight.y),
            bottomRight: CGPoint(x: bottomRight.x, y: 1 - bottomRight.y),
            bottomLeft: CGPoint(x: bottomLeft.x, y: 1 - bottomLeft.y)
        )
    }

    // MARK: — Metrics

    /// Bounding box in normalized top-left space.
    var boundingBox: CGRect {
        let xs = self.corners.map(\.x)
        let ys = self.corners.map(\.y)
        guard let minX = xs.min(), let maxX = xs.max(),
              let minY = ys.min(), let maxY = ys.max() else { return .zero }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    /// Fraction of the frame area covered by the bounding box (0…1).
    var fillFraction: CGFloat {
        self.boundingBox.width * self.boundingBox.height
    }

    /// Aspect ratio width/height of the bounding box. A portrait card in
    /// a portrait frame lands near `(2.5/3.5) ÷ frameAspect` — callers
    /// compare against expected ranges, this is just raw geometry.
    var aspectRatio: CGFloat {
        guard self.boundingBox.height > 0 else { return 0 }
        return self.boundingBox.width / self.boundingBox.height
    }

    /// Max deviation (in degrees) of the 4 interior angles from 90°, evaluated
    /// in NORMALIZED space (the frame treated as a unit square). A head-on,
    /// axis-aligned card is ~0°; strong perspective skew pushes this up.
    /// On a non-square image this slightly distorts the angles of a *rotated*
    /// quad — prefer `maxCornerAngleDeviation(aspect:)` when the pixel size is
    /// known (axis-aligned rectangles read ~0° in either space).
    var maxCornerAngleDeviation: CGFloat {
        self.maxCornerAngleDeviation(aspect: 1)
    }

    /// `maxCornerAngleDeviation` evaluated in the image's true PIXEL space.
    /// `aspect` is imageWidth / imageHeight. Normalized coordinates squash the
    /// frame to a unit square, so a rotated/skewed quad's interior angles read
    /// differently than they do in pixels; scaling x by the aspect restores the
    /// true geometry. Use this on a non-square still (e.g. the manual-corner
    /// guard) so a legitimately rotated card isn't mis-measured.
    func maxCornerAngleDeviation(aspect: CGFloat) -> CGFloat {
        let s = (aspect > 0 && aspect.isFinite) ? aspect : 1
        func angle(at vertex: CGPoint, from a: CGPoint, to b: CGPoint) -> CGFloat {
            let v1 = CGVector(dx: (a.x - vertex.x) * s, dy: a.y - vertex.y)
            let v2 = CGVector(dx: (b.x - vertex.x) * s, dy: b.y - vertex.y)
            let dot = v1.dx * v2.dx + v1.dy * v2.dy
            let m1 = sqrt(v1.dx * v1.dx + v1.dy * v1.dy)
            let m2 = sqrt(v2.dx * v2.dx + v2.dy * v2.dy)
            guard m1 > 0, m2 > 0 else { return 0 }
            let cos = max(-1, min(1, dot / (m1 * m2)))
            return acos(cos) * 180 / .pi
        }
        let a0 = angle(at: topLeft, from: bottomLeft, to: topRight)
        let a1 = angle(at: topRight, from: topLeft, to: bottomRight)
        let a2 = angle(at: bottomRight, from: topRight, to: bottomLeft)
        let a3 = angle(at: bottomLeft, from: bottomRight, to: topLeft)
        return [a0, a1, a2, a3].map { abs($0 - 90) }.max() ?? 0
    }

    /// Mean corner distance to another quad (normalized units) — used by
    /// the stability tracker.
    func meanCornerDistance(to other: CardQuad) -> CGFloat {
        let pairs = zip(corners, other.corners)
        let total = pairs.reduce(CGFloat(0)) { acc, pair in
            acc + hypot(pair.0.x - pair.1.x, pair.0.y - pair.1.y)
        }
        return total / 4
    }

    /// Expands the quad a small amount away from its centroid. This is used for
    /// manual rescue only: if the user's points land a few pixels inside the
    /// physical edge, downstream rectification gets protective source context
    /// instead of silently cutting card border.
    func expandedOutward(by fraction: CGFloat, clampedTo bounds: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1)) -> CardQuad {
        guard fraction.isFinite, fraction > 0 else { return self }
        let center = CGPoint(
            x: self.corners.reduce(CGFloat(0)) { $0 + $1.x } / 4,
            y: self.corners.reduce(CGFloat(0)) { $0 + $1.y } / 4
        )

        func expand(_ point: CGPoint) -> CGPoint {
            let expanded = CGPoint(
                x: center.x + (point.x - center.x) * (1 + fraction),
                y: center.y + (point.y - center.y) * (1 + fraction)
            )
            return CGPoint(
                x: min(bounds.maxX, max(bounds.minX, expanded.x)),
                y: min(bounds.maxY, max(bounds.minY, expanded.y))
            )
        }

        return CardQuad(
            topLeft: expand(self.topLeft),
            topRight: expand(self.topRight),
            bottomRight: expand(self.bottomRight),
            bottomLeft: expand(self.bottomLeft)
        )
    }

    /// Scales normalized corners into a pixel space of the given size
    /// (top-left origin).
    func scaled(to size: CGSize) -> [CGPoint] {
        self.corners.map { CGPoint(x: $0.x * size.width, y: $0.y * size.height) }
    }
}

/// Pure aspect-fill mapping between an image space and a view space —
/// mirrors `AVLayerVideoGravity.resizeAspectFill` so the overlay quad
/// lands exactly on the card shown by the preview layer.
enum AspectFillMapper {
    /// Maps a normalized top-left-origin image point into view coordinates,
    /// given the image's pixel size and the view's point size.
    static func viewPoint(
        fromNormalized p: CGPoint,
        imageSize: CGSize,
        viewSize: CGSize
    ) -> CGPoint {
        guard imageSize.width > 0, imageSize.height > 0,
              viewSize.width > 0, viewSize.height > 0 else { return .zero }
        let scale = max(viewSize.width / imageSize.width, viewSize.height / imageSize.height)
        let scaledW = imageSize.width * scale
        let scaledH = imageSize.height * scale
        let offsetX = (viewSize.width - scaledW) / 2
        let offsetY = (viewSize.height - scaledH) / 2
        return CGPoint(
            x: p.x * scaledW + offsetX,
            y: p.y * scaledH + offsetY
        )
    }

    static func viewPoints(
        fromQuad quad: CardQuad,
        imageSize: CGSize,
        viewSize: CGSize
    ) -> [CGPoint] {
        quad.corners.map {
            self.viewPoint(fromNormalized: $0, imageSize: imageSize, viewSize: viewSize)
        }
    }
}
