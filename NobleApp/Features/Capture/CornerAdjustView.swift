import SwiftUI
import UIKit

/// Post-processing rescue for cases where automation sees a plausible card but
/// cannot prove the outer boundary without clipping or table contamination.
struct CornerAdjustView: View {
    let side: CaptureSide
    let image: UIImage
    let initialQuad: CardQuad?
    let onCancel: () -> Void
    let onApply: (CardQuad) -> Void

    @State private var quad: CardQuad
    @State private var activeCorner: CornerKey?
    @State private var activeCornerPoint: CGPoint?
    @State private var selectedCorner: CornerKey = .topLeft

    private let borderProtectionExpansion: CGFloat = 0.018
    private let nudgeStepPx: CGFloat = 1
    private let largeNudgeStepPx: CGFloat = 8

    init(
        side: CaptureSide,
        image: UIImage,
        initialQuad: CardQuad?,
        onCancel: @escaping () -> Void,
        onApply: @escaping (CardQuad) -> Void
    ) {
        let normalized = image.normalizedUp() ?? image
        self.side = side
        self.image = normalized
        self.initialQuad = initialQuad
        self.onCancel = onCancel
        self.onApply = onApply
        self._quad = State(initialValue: initialQuad ?? Self.defaultQuad(for: normalized))
    }

    var body: some View {
        ZStack {
            Color.nobleBlack.ignoresSafeArea()

            VStack(spacing: Spacing.l) {
                self.topBar

                self.canvas
                    .clipShape(RoundedRectangle(cornerRadius: Radius.card))
                    .overlay(
                        RoundedRectangle(cornerRadius: Radius.card)
                            .stroke(Color.white.opacity(0.18), lineWidth: 1)
                    )
                    .padding(.horizontal, Spacing.m)

                self.protectBorderButton

                self.cornerControls

                self.actionRow
            }
            .padding(.horizontal, Spacing.l)
            .padding(.vertical, Spacing.l)
        }
    }

    private var topBar: some View {
        HStack {
            Button(action: self.onCancel) {
                Image(systemName: "xmark")
                    .font(.system(size: 17, weight: .black))
                    .foregroundStyle(Color.nobleOrange)
                    .frame(width: 44, height: 44)
                    .background(Color.white.opacity(0.08))
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)

            Spacer()

            VStack(spacing: 2) {
                EyebrowText("\(self.side.rawValue) EDGE REVIEW", color: .nobleOrange, size: 10)
                Text("Protect the full border")
                    .font(.inter(13, weight: .bold))
                    .foregroundStyle(Color.white.opacity(0.72))
            }

            Spacer()

            Button {
                self.quad = Self.defaultQuad(for: self.image)
            } label: {
                Image(systemName: "arrow.counterclockwise")
                    .font(.system(size: 17, weight: .black))
                    .foregroundStyle(Color.nobleOrange)
                    .frame(width: 44, height: 44)
                    .background(Color.white.opacity(0.08))
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
        }
    }

    private var protectBorderButton: some View {
        Button {
            withAnimation(.spring(response: 0.24, dampingFraction: 0.82)) {
                self.quad = self.quad.expandedOutward(by: self.borderProtectionExpansion)
            }
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        } label: {
            HStack(spacing: Spacing.s) {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 14, weight: .black))
                Text("PROTECT BORDER")
                    .font(.inter(12, weight: .black))
                    .tracking(1.1)
            }
            .foregroundStyle(Color.nobleOrange)
            .frame(maxWidth: .infinity)
            .padding(.vertical, Spacing.s)
            .background(Color.nobleOrange.opacity(0.10))
            .overlay(Capsule().stroke(Color.nobleOrange.opacity(0.42), lineWidth: 1))
            .clipShape(Capsule())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, Spacing.m)
    }

    private var canvas: some View {
        GeometryReader { proxy in
            let frame = Self.aspectFitFrame(imageSize: self.image.size, in: proxy.size)
            let quadPoints = self.quad.corners.map { Self.screenPoint($0, frame: frame) }

            ZStack {
                Image(uiImage: self.image)
                    .resizable()
                    .scaledToFit()
                    .frame(width: proxy.size.width, height: proxy.size.height)

                self.quadPath(in: frame)
                    .fill(Color.nobleOrange.opacity(0.14))

                self.quadPath(in: frame)
                    .stroke(
                        Color.nobleOrange,
                        style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round)
                    )
                    .shadow(color: Color.nobleOrange.opacity(0.35), radius: 8)

                ForEach(CornerKey.allCases) { key in
                    let point = Self.screenPoint(key.point(in: self.quad), frame: frame)
                    ZStack {
                        Circle()
                            .fill(
                                key == self.selectedCorner
                                    ? Color.nobleOrange.opacity(0.32)
                                    : Color.nobleOrange.opacity(0.18)
                            )
                            .frame(width: key == self.selectedCorner ? 60 : 52, height: key == self.selectedCorner ? 60 : 52)
                        Circle()
                            .fill(Color.nobleOrange)
                            .frame(width: 30, height: 30)
                            .overlay(Circle().stroke(Color.white, lineWidth: 3))
                            .shadow(color: Color.black.opacity(0.35), radius: 8, y: 3)
                    }
                    .contentShape(Circle())
                    .position(point)
                    .onTapGesture {
                        self.selectedCorner = key
                        self.activeCorner = key
                        self.activeCornerPoint = point
                    }
                        .gesture(
                            DragGesture(minimumDistance: 0, coordinateSpace: .named("cornerCanvas"))
                                .onChanged { value in
                                    let normalized = Self.normalizedPoint(value.location, frame: frame)
                                    self.quad = key.replacing(in: self.quad, with: normalized)
                                    self.selectedCorner = key
                                    self.activeCorner = key
                                    self.activeCornerPoint = Self.screenPoint(normalized, frame: frame)
                                }
                                .onEnded { _ in
                                    self.activeCorner = nil
                                    self.activeCornerPoint = nil
                                }
                        )
                }

                let magnifiedCorner = self.activeCorner ?? self.selectedCorner
                let magnifiedPoint = self.activeCornerPoint ?? Self.screenPoint(magnifiedCorner.point(in: self.quad), frame: frame)
                CornerMagnifierView(
                    image: self.image,
                    canvasSize: proxy.size,
                    focus: magnifiedPoint,
                    quadPoints: quadPoints,
                    label: magnifiedCorner.shortLabel
                )
                .position(Self.magnifierPosition(for: magnifiedPoint, in: proxy.size))
                .transition(.opacity.combined(with: .scale(scale: 0.96)))
                .allowsHitTesting(false)
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .coordinateSpace(name: "cornerCanvas")
            .background(Color.black)
        }
    }

    private var cornerControls: some View {
        VStack(spacing: Spacing.s) {
            HStack(spacing: Spacing.xs) {
                ForEach(CornerKey.allCases) { key in
                    Button {
                        self.selectedCorner = key
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    } label: {
                        Text(key.shortLabel)
                            .font(.mono(11).weight(.black))
                            .foregroundStyle(key == self.selectedCorner ? Color.nobleBlack : Color.nobleOrange)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 9)
                            .background(key == self.selectedCorner ? Color.nobleOrange : Color.nobleOrange.opacity(0.10))
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }

            HStack(spacing: Spacing.s) {
                self.nudgeButton(systemName: "arrow.left", dx: -self.nudgeStepPx, dy: 0)
                self.nudgeButton(systemName: "arrow.up", dx: 0, dy: -self.nudgeStepPx)
                self.nudgeButton(systemName: "arrow.down", dx: 0, dy: self.nudgeStepPx)
                self.nudgeButton(systemName: "arrow.right", dx: self.nudgeStepPx, dy: 0)
                self.nudgeButton(systemName: "arrow.up.left.and.arrow.down.right", dx: 0, dy: 0, expands: true)
            }

            HStack(spacing: Spacing.s) {
                self.nudgeButton(systemName: "arrow.left.to.line.compact", dx: -self.largeNudgeStepPx, dy: 0)
                self.nudgeButton(systemName: "arrow.up.to.line.compact", dx: 0, dy: -self.largeNudgeStepPx)
                self.nudgeButton(systemName: "arrow.down.to.line.compact", dx: 0, dy: self.largeNudgeStepPx)
                self.nudgeButton(systemName: "arrow.right.to.line.compact", dx: self.largeNudgeStepPx, dy: 0)
            }
            .opacity(0.86)
        }
        .padding(.horizontal, Spacing.m)
    }

    private func nudgeButton(systemName: String, dx: CGFloat, dy: CGFloat, expands: Bool = false) -> some View {
        Button {
            if expands {
                self.quad = self.quad.expandedOutward(by: self.borderProtectionExpansion)
            } else {
                self.nudgeSelectedCorner(dxPixels: dx, dyPixels: dy)
            }
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        } label: {
            Image(systemName: systemName)
                .font(.system(size: 14, weight: .black))
                .foregroundStyle(Color.nobleOrange)
                .frame(maxWidth: .infinity)
                .frame(height: 38)
                .background(Color.white.opacity(0.075))
                .overlay(
                    RoundedRectangle(cornerRadius: Radius.sharp)
                        .stroke(Color.white.opacity(0.11), lineWidth: 1)
                )
                .clipShape(RoundedRectangle(cornerRadius: Radius.sharp))
        }
        .buttonStyle(.plain)
    }

    private func nudgeSelectedCorner(dxPixels: CGFloat, dyPixels: CGFloat) {
        let pixelSize = Self.pixelSize(for: self.image)
        guard pixelSize.width > 0, pixelSize.height > 0 else { return }
        let corner = self.selectedCorner
        let point = corner.point(in: self.quad)
        let next = CGPoint(
            x: min(0.995, max(0.005, point.x + dxPixels / pixelSize.width)),
            y: min(0.995, max(0.005, point.y + dyPixels / pixelSize.height))
        )
        self.quad = corner.replacing(in: self.quad, with: next)
    }

    private var actionRow: some View {
        HStack(spacing: Spacing.m) {
            Button(action: self.onCancel) {
                Text("BACK")
                    .font(.inter(13, weight: .black))
                    .tracking(1.2)
                    .foregroundStyle(Color.white.opacity(0.82))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, Spacing.m)
                    .overlay(Capsule().stroke(Color.white.opacity(0.26), lineWidth: 1))
            }
            .buttonStyle(.plain)

            Button {
                self.onApply(self.quad)
            } label: {
                Text("REPROCESS")
                    .font(.inter(13, weight: .black))
                    .tracking(1.2)
                    .foregroundStyle(Color.nobleBlack)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, Spacing.m)
                    .background(Color.nobleOrange)
                    .clipShape(Capsule())
            }
            .buttonStyle(.plain)
        }
    }

    private func quadPath(in frame: CGRect) -> Path {
        let points = self.quad.corners.map { Self.screenPoint($0, frame: frame) }
        var path = Path()
        guard let first = points.first else { return path }
        path.move(to: first)
        points.dropFirst().forEach { path.addLine(to: $0) }
        path.closeSubpath()
        return path
    }

    private static func defaultQuad(for image: UIImage) -> CardQuad {
        let imageAspect = max(0.1, image.size.width / max(1, image.size.height))
        let cardAspect = CGFloat(63.0 / 88.0)
        var heightFraction: CGFloat = 0.82
        var widthFraction = heightFraction * cardAspect / imageAspect
        if widthFraction > 0.86 {
            widthFraction = 0.86
            heightFraction = widthFraction * imageAspect / cardAspect
        }
        let x0 = (1 - widthFraction) / 2
        let y0 = (1 - heightFraction) / 2
        let x1 = x0 + widthFraction
        let y1 = y0 + heightFraction
        return CardQuad(
            topLeft: CGPoint(x: x0, y: y0),
            topRight: CGPoint(x: x1, y: y0),
            bottomRight: CGPoint(x: x1, y: y1),
            bottomLeft: CGPoint(x: x0, y: y1)
        )
    }

    private static func aspectFitFrame(imageSize: CGSize, in available: CGSize) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0,
              available.width > 0, available.height > 0 else {
            return CGRect(origin: .zero, size: available)
        }
        let scale = min(available.width / imageSize.width, available.height / imageSize.height)
        let width = imageSize.width * scale
        let height = imageSize.height * scale
        return CGRect(
            x: (available.width - width) / 2,
            y: (available.height - height) / 2,
            width: width,
            height: height
        )
    }

    private static func pixelSize(for image: UIImage) -> CGSize {
        if let cg = image.cgImage {
            return CGSize(width: cg.width, height: cg.height)
        }
        let scale = max(1, image.scale)
        return CGSize(width: image.size.width * scale, height: image.size.height * scale)
    }

    private static func screenPoint(_ point: CGPoint, frame: CGRect) -> CGPoint {
        CGPoint(
            x: frame.minX + point.x * frame.width,
            y: frame.minY + point.y * frame.height
        )
    }

    private static func normalizedPoint(_ point: CGPoint, frame: CGRect) -> CGPoint {
        guard frame.width > 0, frame.height > 0 else { return .zero }
        return CGPoint(
            x: min(0.995, max(0.005, (point.x - frame.minX) / frame.width)),
            y: min(0.995, max(0.005, (point.y - frame.minY) / frame.height))
        )
    }

    private static func magnifierPosition(for focus: CGPoint, in canvasSize: CGSize) -> CGPoint {
        let size: CGFloat = CornerMagnifierView.size
        let padding: CGFloat = 16
        let x = focus.x < canvasSize.width * 0.5
            ? canvasSize.width - size / 2 - padding
            : size / 2 + padding
        let preferredY = focus.y - size * 0.88
        let fallbackY = focus.y + size * 0.88
        let rawY = preferredY < size / 2 + padding ? fallbackY : preferredY
        return CGPoint(
            x: min(canvasSize.width - size / 2 - padding, max(size / 2 + padding, x)),
            y: min(canvasSize.height - size / 2 - padding, max(size / 2 + padding, rawY))
        )
    }
}

private enum CornerKey: CaseIterable, Identifiable {
    case topLeft
    case topRight
    case bottomRight
    case bottomLeft

    var id: String {
        switch self {
        case .topLeft: "topLeft"
        case .topRight: "topRight"
        case .bottomRight: "bottomRight"
        case .bottomLeft: "bottomLeft"
        }
    }

    var shortLabel: String {
        switch self {
        case .topLeft: "TL"
        case .topRight: "TR"
        case .bottomRight: "BR"
        case .bottomLeft: "BL"
        }
    }

    func point(in quad: CardQuad) -> CGPoint {
        switch self {
        case .topLeft: quad.topLeft
        case .topRight: quad.topRight
        case .bottomRight: quad.bottomRight
        case .bottomLeft: quad.bottomLeft
        }
    }

    func replacing(in quad: CardQuad, with point: CGPoint) -> CardQuad {
        switch self {
        case .topLeft:
            CardQuad(topLeft: point, topRight: quad.topRight, bottomRight: quad.bottomRight, bottomLeft: quad.bottomLeft)
        case .topRight:
            CardQuad(topLeft: quad.topLeft, topRight: point, bottomRight: quad.bottomRight, bottomLeft: quad.bottomLeft)
        case .bottomRight:
            CardQuad(topLeft: quad.topLeft, topRight: quad.topRight, bottomRight: point, bottomLeft: quad.bottomLeft)
        case .bottomLeft:
            CardQuad(topLeft: quad.topLeft, topRight: quad.topRight, bottomRight: quad.bottomRight, bottomLeft: point)
        }
    }
}

private struct CornerMagnifierView: View {
    static let size: CGFloat = 132
    private let zoom: CGFloat = 2.9

    let image: UIImage
    let canvasSize: CGSize
    let focus: CGPoint
    let quadPoints: [CGPoint]
    let label: String

    var body: some View {
        ZStack {
            Color.black

            Image(uiImage: self.image)
                .resizable()
                .scaledToFit()
                .frame(
                    width: self.canvasSize.width * self.zoom,
                    height: self.canvasSize.height * self.zoom
                )
                .offset(
                    x: (self.canvasSize.width / 2 - self.focus.x) * self.zoom,
                    y: (self.canvasSize.height / 2 - self.focus.y) * self.zoom
                )

            self.zoomedQuadPath
                .stroke(
                    Color.black.opacity(0.78),
                    style: StrokeStyle(lineWidth: 6, lineCap: .round, lineJoin: .round)
                )

            self.zoomedQuadPath
                .stroke(
                    Color.nobleOrange,
                    style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round)
                )

            Circle()
                .stroke(Color.white.opacity(0.38), lineWidth: 1)
                .frame(width: Self.size - 18, height: Self.size - 18)

            Path { path in
                let center = CGPoint(x: Self.size / 2, y: Self.size / 2)
                path.move(to: CGPoint(x: center.x - 20, y: center.y))
                path.addLine(to: CGPoint(x: center.x + 20, y: center.y))
                path.move(to: CGPoint(x: center.x, y: center.y - 20))
                path.addLine(to: CGPoint(x: center.x, y: center.y + 20))
            }
            .stroke(Color.nobleOrange, style: StrokeStyle(lineWidth: 2, lineCap: .round))

            Circle()
                .fill(Color.nobleOrange)
                .frame(width: 7, height: 7)

            Text(self.label)
                .font(.mono(10).weight(.black))
                .foregroundStyle(Color.nobleBlack)
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .background(Color.nobleOrange)
                .clipShape(Capsule())
                .offset(y: Self.size / 2 - 22)
        }
        .frame(width: Self.size, height: Self.size)
        .clipShape(Circle())
        .overlay(Circle().stroke(Color.nobleOrange, lineWidth: 3))
        .shadow(color: Color.black.opacity(0.45), radius: 18, y: 10)
    }

    private var zoomedQuadPath: Path {
        let points = self.quadPoints.map { point in
            CGPoint(
                x: Self.size / 2 + (point.x - self.focus.x) * self.zoom,
                y: Self.size / 2 + (point.y - self.focus.y) * self.zoom
            )
        }

        var path = Path()
        guard let first = points.first else { return path }
        path.move(to: first)
        points.dropFirst().forEach { path.addLine(to: $0) }
        path.closeSubpath()
        return path
    }
}
