import SwiftUI
import UIKit

/// Pro guided capture: the live guide helps framing, while the full-resolution
/// processing pipeline decides whether the scan is accepted, rescued, or retaken.
struct CameraView: View {
    let onCaptured: (CaptureResult) -> Void
    let onDismiss: () -> Void

    @State private var controller = CameraController()
    @State private var flow = CaptureFlowViewModel()

    var body: some View {
        ZStack {
            if self.controller.permissionStatus == .authorized {
                CameraPreview(session: self.controller.session)
                    .ignoresSafeArea()
                self.framingGuide
            } else {
                Color.nobleBlack.ignoresSafeArea()
                self.permissionPrompt
            }

            VStack(spacing: 0) {
                self.topBar
                self.hintPill
                self.modeSegment
                    .padding(.top, Spacing.m)
                self.gateRow
                    .padding(.top, Spacing.m)
                Spacer()
                self.shutterButton
                    .padding(.bottom, Spacing.xxl)
            }
            .padding(.horizontal, Spacing.xl)

            if self.flow.phase == .flipPrompt {
                self.flipPromptOverlay
            }
        }
        .animation(.smooth(duration: 0.25), value: self.flow.phase)
        .task {
            await self.controller.requestPermissionAndStart()
            self.flow.attach(to: self.controller)
        }
        .onChange(of: self.flow.result?.id) { _, newID in
            if newID != nil, let result = flow.result {
                self.onCaptured(result)
            }
        }
        .onDisappear {
            self.flow.detach()
            self.controller.stop()
        }
        .alert(
            "Capture Failed",
            isPresented: .init(
                get: { self.flow.captureError != nil },
                set: { if !$0 { self.flow.captureError = nil } }
            ),
            actions: {
                Button("OK", role: .cancel) { self.flow.captureError = nil }
            },
            message: { Text(self.flow.captureError ?? "") }
        )
    }

    // MARK: — Permission

    @ViewBuilder
    private var permissionPrompt: some View {
        if self.controller.permissionStatus == .denied {
            VStack(spacing: Spacing.l) {
                Image(systemName: "camera.fill")
                    .font(.system(size: 64, weight: .bold))
                    .foregroundStyle(Color.nobleOrange)
                DisplayText("CAMERA OFF", size: 36)
                Text("Enable camera in Settings → Noble")
                    .font(.inter(15, weight: .medium))
                    .foregroundStyle(Color.nobleMuted)
            }
        }
    }

    // MARK: — Top

    private var topBar: some View {
        HStack {
            Button(action: self.onDismiss) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 22, weight: .black))
                    .foregroundStyle(.white)
            }
            Spacer()
            DisplayText(self.flow.side == .front ? "SCAN · FRONT" : "SCAN · BACK", size: 18)
            Spacer()
            Image(systemName: "questionmark.circle")
                .font(.system(size: 22, weight: .regular))
                .foregroundStyle(.white)
        }
        .padding(.top, Spacing.s)
    }

    private var hintPill: some View {
        EyebrowText(
            self.flow.captureHint,
            color: self.flow.liveAnalysis?.isCaptureReady == true ? .nobleSuccess : .white
        )
            .padding(.horizontal, Spacing.m)
            .padding(.vertical, 6)
            .background(Color.nobleBlack.opacity(0.7))
            .clipShape(Capsule())
            .padding(.top, Spacing.l)
            .animation(.easeInOut(duration: 0.2), value: self.flow.phase)
    }

    private var modeSegment: some View {
        HStack(spacing: 0) {
            ForEach(CaptureMode.allCases, id: \.self) { mode in
                Button {
                    guard self.flow.side == .front, self.flow.phase == .aiming else { return }
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    self.flow.captureMode = mode
                } label: {
                    Text(mode.displayName)
                        .font(.inter(11, weight: .black))
                        .tracking(1.2)
                        .foregroundStyle(self.flow.captureMode == mode ? Color.nobleBlack : Color.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(self.flow.captureMode == mode ? Color.nobleOrange : Color.clear)
                }
                .buttonStyle(.plain)
                .disabled(self.flow.side != .front || self.flow.phase != .aiming)
            }
        }
        .background(Color.nobleBlack.opacity(0.64))
        .clipShape(Capsule())
    }

    private var gateRow: some View {
        let report = self.flow.liveAnalysis?.report ?? .empty
        return HStack(spacing: 7) {
            self.gateChip("LIGHT", pass: report.lightingPass)
            self.gateChip("FOCUS", pass: report.focusPass)
            self.gateChip("ANGLE", pass: report.anglePass)
            self.gateChip("FRAME", pass: report.framingPass)
            self.gateChip("GLARE", pass: report.glarePass)
        }
        .frame(maxWidth: .infinity)
    }

    private func gateChip(_ label: String, pass: Bool) -> some View {
        Text(label)
            .font(.mono(9))
            .foregroundStyle(pass ? Color.nobleBlack : Color.white.opacity(0.72))
            .padding(.horizontal, 7)
            .padding(.vertical, 5)
            .background(pass ? Color.nobleSuccess : Color.nobleBlack.opacity(0.62))
            .clipShape(Capsule())
    }

    // MARK: — Framing guide (stable, non-blocking)

    private var framingGuide: some View {
        GeometryReader { geo in
            ZStack {
                let cardAspect: CGFloat = 2.5 / 3.5
                let w = min(geo.size.width * 0.82, geo.size.height * 0.6 * cardAspect)
                let h = w / cardAspect
                RoundedRectangle(cornerRadius: 16)
                    .strokeBorder(
                        Color.white.opacity(0.62),
                        style: StrokeStyle(lineWidth: 3, lineCap: .round)
                    )
                    .frame(width: w, height: h)
                    .position(x: geo.size.width / 2, y: geo.size.height / 2)
                    .shadow(color: .black.opacity(0.35), radius: 8)

                if let analysis = self.flow.liveAnalysis, let quad = analysis.quad {
                    let points = AspectFillMapper.viewPoints(
                        fromQuad: quad,
                        imageSize: analysis.imageSize,
                        viewSize: geo.size
                    )
                    Path { path in
                        guard let first = points.first else { return }
                        path.move(to: first)
                        points.dropFirst().forEach { path.addLine(to: $0) }
                        path.closeSubpath()
                    }
                    .stroke(
                        analysis.isCaptureReady ? Color.nobleSuccess : Color.nobleOrange,
                        style: StrokeStyle(lineWidth: 4, lineCap: .round, lineJoin: .round)
                    )
                    .shadow(
                        color: (analysis.isCaptureReady ? Color.nobleSuccess : Color.nobleOrange).opacity(0.55),
                        radius: 10
                    )
                    .animation(.easeOut(duration: 0.18), value: analysis.quad)
                }
            }
        }
        .allowsHitTesting(false)
        .ignoresSafeArea()
    }

    // MARK: — Shutter

    private var shutterButton: some View {
        Button {
            UIImpactFeedbackGenerator(style: .heavy).impactOccurred()
            self.flow.captureManually()
        } label: {
            ZStack {
                Circle()
                    .strokeBorder(.white, lineWidth: 4)
                    .frame(width: 88, height: 88)
                Circle()
                    .fill(.white)
                    .frame(width: 72, height: 72)
                if self.flow.phase == .capturing {
                    ProgressView()
                        .tint(Color.nobleBlack)
                }
            }
        }
        .buttonStyle(.plain)
        .disabled(self.flow.phase == .capturing)
        .opacity(self.flow.phase == .capturing ? 0.82 : 1)
    }

    // MARK: — Flip prompt

    private var flipPromptOverlay: some View {
        ZStack {
            Color.nobleBlack.opacity(0.88).ignoresSafeArea()

            VStack(spacing: Spacing.xl) {
                if let preview = flow.frontPreview {
                    Image(uiImage: preview)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 150, height: 210)
                        .clipShape(RoundedRectangle(cornerRadius: Radius.card))
                        .rotation3DEffect(.degrees(12), axis: (x: 0, y: 1, z: 0))
                        .shadow(color: Color.nobleOrange.opacity(0.4), radius: 30)
                }

                VStack(alignment: .center, spacing: -8) {
                    DisplayText("FRONT", size: 48, color: .nobleSuccess)
                    DisplayText("CAPTURED", size: 48)
                }

                EyebrowText("NOW FLIP THE CARD", color: .nobleOrange)

                VStack(spacing: Spacing.m) {
                    Button {
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                        self.flow.startBackCapture()
                    } label: {
                        Text("SCAN THE BACK")
                            .font(.inter(15, weight: .black))
                            .tracking(1.5)
                            .foregroundStyle(Color.nobleBlack)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, Spacing.l)
                            .background(Color.nobleOrange)
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)

                    Button {
                        self.flow.skipBack()
                    } label: {
                        Text("Skip — front only")
                            .font(.inter(14, weight: .bold))
                            .underline()
                            .foregroundStyle(Color.nobleMuted)
                    }
                    .buttonStyle(.plain)

                    Button {
                        self.flow.resetFlow()
                    } label: {
                        Text("Retake front")
                            .font(.inter(13, weight: .medium))
                            .foregroundStyle(Color.nobleMuted.opacity(0.7))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, Spacing.xxl)
            }
            .padding(.horizontal, Spacing.xl)
        }
        .transition(.opacity)
    }
}
