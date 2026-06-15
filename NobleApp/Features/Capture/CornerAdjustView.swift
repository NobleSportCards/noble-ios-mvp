import SwiftUI
import UIKit

/// Pro-grade corner confirmation: shows the captured still with the 4 detected
/// card corners as draggable handles (with a magnifier loupe), so the user
/// GUARANTEES a perfect, fully fronto-parallel crop before the 3D is built —
/// the auto-detection only pre-fills the handles. Always shown (front, then
/// back). On confirm the 4 corners (original-still normalized space) drive the
/// homography in `PerspectiveRectifier.rectify(…, manualQuad:)`.
struct CornerAdjustView: View {
    let image: UIImage
    let autoCorners: CardQuad?
    let side: String
    let onConfirm: (CardQuad) -> Void
    let onCancel: () -> Void

    /// Corners in normalized image space, order TL, TR, BR, BL.
    @State private var corners: [CGPoint]
    @State private var dragging: Int?

    init(
        image: UIImage,
        autoCorners: CardQuad?,
        side: String,
        onConfirm: @escaping (CardQuad) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.image = image
        self.autoCorners = autoCorners
        self.side = side
        self.onConfirm = onConfirm
        self.onCancel = onCancel
        _corners = State(initialValue: Self.initialCorners(autoCorners))
    }

    var body: some View {
        ZStack {
            Color.nobleBlack.ignoresSafeArea()

            VStack(spacing: 0) {
                self.topBar

                // Interactive card region — inset BETWEEN the bars so no corner
                // handle can land under the title or the action buttons (a
                // full-height card would otherwise bury its top/bottom corners).
                GeometryReader { geo in
                    let fitted = Self.fittedRect(imageSize: self.image.size, in: geo.size)
                    ZStack(alignment: .topLeading) {
                        Image(uiImage: self.image)
                            .resizable()
                            .scaledToFit()

                        // The card quad.
                        Path { p in
                            let pts = self.corners.map { self.viewPoint($0, fitted) }
                            p.move(to: pts[0])
                            for i in 1 ..< 4 {
                                p.addLine(to: pts[i])
                            }
                            p.closeSubpath()
                        }
                        .stroke(Color.nobleOrange, style: StrokeStyle(lineWidth: 2.5, lineJoin: .round))

                        // Handles (visual only — one shared drag gesture below
                        // moves the nearest one, in the named image space).
                        ForEach(0 ..< 4, id: \.self) { i in
                            Circle()
                                .fill(.white)
                                .overlay(Circle().stroke(Color.nobleOrange, lineWidth: 3))
                                .frame(width: self.dragging == i ? 32 : 26, height: self.dragging == i ? 32 : 26)
                                .position(self.viewPoint(self.corners[i], fitted))
                        }

                        // Magnifier loupe while dragging — floated to the OPPOSITE
                        // half from the grabbed corner so it never hides the finger.
                        if let d = self.dragging {
                            let cornerY = self.viewPoint(self.corners[d], fitted).y
                            let loupeY = cornerY < geo.size.height / 2 ? geo.size.height - 92 : 92
                            MagnifierLoupe(image: self.image, point: self.corners[d])
                                .position(x: geo.size.width / 2, y: loupeY)
                                .allowsHitTesting(false)
                                .transition(.scale.combined(with: .opacity))
                        }
                    }
                    .frame(width: geo.size.width, height: geo.size.height)
                    .contentShape(Rectangle())
                    .coordinateSpace(.named(Self.space))
                    .gesture(
                        DragGesture(minimumDistance: 0, coordinateSpace: .named(Self.space))
                            .onChanged { v in
                                // Only grab a corner if the gesture STARTS near a
                                // handle — a stray tap elsewhere must not yank one.
                                if self.dragging == nil {
                                    let near = self.nearestCorner(to: v.startLocation, fitted)
                                    guard near.distance <= Self.grabRadius else { return }
                                    self.dragging = near.index
                                }
                                guard let active = self.dragging else { return }
                                self.corners[active] = self.clampNorm(self.normPoint(v.location, fitted))
                            }
                            .onEnded { _ in
                                if self.dragging != nil {
                                    UISelectionFeedbackGenerator().selectionChanged()
                                }
                                self.dragging = nil
                            }
                    )
                }

                self.bottomBar
            }
        }
    }

    private var topBar: some View {
        VStack(spacing: 4) {
            DisplayText("ADJUST · \(self.side)", size: 22)
            EyebrowText("DRAG THE CORNERS ONTO THE CARD", color: .nobleMuted)
        }
        .padding(.top, Spacing.l)
    }

    private var bottomBar: some View {
        VStack(spacing: Spacing.m) {
            Button {
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                self.onConfirm(self.quad)
            } label: {
                Text("LOOKS PERFECT")
                    .font(.inter(15, weight: .black))
                    .tracking(1.5)
                    .foregroundStyle(Color.nobleBlack)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, Spacing.l)
                    .background(Color.nobleOrange)
                    .clipShape(Capsule())
            }
            .buttonStyle(.plain)

            HStack(spacing: Spacing.xl) {
                Button("Reset to auto") {
                    withAnimation(.smooth) { self.corners = Self.initialCorners(self.autoCorners) }
                }
                .font(.inter(14, weight: .bold))
                .foregroundStyle(Color.nobleMuted)

                Button("Retake", action: self.onCancel)
                    .font(.inter(14, weight: .bold))
                    .foregroundStyle(Color.nobleMuted.opacity(0.7))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, Spacing.xl)
        .padding(.bottom, Spacing.xxl)
    }

    /// The confirmed quad. Corner ROLES are re-derived from position (TL = min
    /// x+y, BR = max x+y, …) so that dragging one handle across another can't
    /// hand the rectifier a self-intersecting "bow-tie" quad — the winding is
    /// always a proper convex TL→TR→BR→BL. Falls back to the raw drag order
    /// only if the points are degenerate (coincident).
    private var quad: CardQuad {
        CardQuad(unordered: self.corners) ?? CardQuad(
            topLeft: self.corners[0],
            topRight: self.corners[1],
            bottomRight: self.corners[2],
            bottomLeft: self.corners[3]
        )
    }

    // MARK: — Geometry

    private static func initialCorners(_ auto: CardQuad?) -> [CGPoint] {
        if let auto { return [auto.topLeft, auto.topRight, auto.bottomRight, auto.bottomLeft] }
        // Default: a centered portrait rectangle the user nudges.
        return [
            CGPoint(x: 0.2, y: 0.12), CGPoint(x: 0.8, y: 0.12),
            CGPoint(x: 0.8, y: 0.88), CGPoint(x: 0.2, y: 0.88)
        ]
    }

    /// `scaledToFit` placement of the image within `container`.
    private static func fittedRect(imageSize: CGSize, in container: CGSize) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0 else { return CGRect(origin: .zero, size: container) }
        let scale = min(container.width / imageSize.width, container.height / imageSize.height)
        let size = CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
        return CGRect(
            x: (container.width - size.width) / 2,
            y: (container.height - size.height) / 2,
            width: size.width,
            height: size.height
        )
    }

    private func viewPoint(_ n: CGPoint, _ fitted: CGRect) -> CGPoint {
        CGPoint(x: fitted.minX + n.x * fitted.width, y: fitted.minY + n.y * fitted.height)
    }

    private func normPoint(_ v: CGPoint, _ fitted: CGRect) -> CGPoint {
        CGPoint(x: (v.x - fitted.minX) / fitted.width, y: (v.y - fitted.minY) / fitted.height)
    }

    private func clampNorm(_ p: CGPoint) -> CGPoint {
        CGPoint(x: min(1.05, max(-0.05, p.x)), y: min(1.05, max(-0.05, p.y)))
    }

    /// The corner whose on-screen handle is closest to `p` (a point in the named
    /// image space) plus that distance — so a single drag grabs the right corner
    /// and a far-away touch can be ignored.
    private func nearestCorner(to p: CGPoint, _ fitted: CGRect) -> (index: Int, distance: CGFloat) {
        var best = 0
        var bestDist = CGFloat.greatestFiniteMagnitude
        for i in 0 ..< 4 {
            let vp = self.viewPoint(self.corners[i], fitted)
            let d = hypot(vp.x - p.x, vp.y - p.y)
            if d < bestDist { bestDist = d; best = i }
        }
        return (best, bestDist)
    }

    /// How close (in points) a touch must start to a handle to grab it.
    private static let grabRadius: CGFloat = 64
    static let space = "cardAdjustImage"
}

/// A circular magnifier that zooms the image around a normalized point, with a
/// crosshair — so a fingertip can place a corner to the pixel.
struct MagnifierLoupe: View {
    let image: UIImage
    let point: CGPoint // normalized (0…1) in image space
    var diameter: CGFloat = 132
    /// Fraction of the image width shown across the loupe (smaller = more zoom).
    var span: CGFloat = 0.16

    var body: some View {
        let aspect = self.image.size.width / max(1, self.image.size.height)
        let dispW = self.diameter / self.span
        let dispH = dispW / aspect
        ZStack {
            Image(uiImage: self.image)
                .resizable()
                .frame(width: dispW, height: dispH)
                .offset(x: self.diameter / 2 - self.point.x * dispW, y: self.diameter / 2 - self.point.y * dispH)
                .frame(width: self.diameter, height: self.diameter, alignment: .topLeading)
                .clipShape(Circle())

            // Crosshair.
            Path { p in
                p.move(to: CGPoint(x: self.diameter / 2, y: self.diameter / 2 - 12))
                p.addLine(to: CGPoint(x: self.diameter / 2, y: self.diameter / 2 + 12))
                p.move(to: CGPoint(x: self.diameter / 2 - 12, y: self.diameter / 2))
                p.addLine(to: CGPoint(x: self.diameter / 2 + 12, y: self.diameter / 2))
            }
            .stroke(Color.nobleOrange, lineWidth: 1.5)

            Circle().strokeBorder(.white, lineWidth: 3)
        }
        .frame(width: self.diameter, height: self.diameter)
        .background(Circle().fill(Color.nobleBlack))
        .shadow(color: .black.opacity(0.5), radius: 12)
    }
}
