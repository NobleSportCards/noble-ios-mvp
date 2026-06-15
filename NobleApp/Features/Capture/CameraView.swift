import SwiftUI
import UIKit

/// Free-photo capture: frame the card inside the guide and tap the shutter
/// (front, then back). No live detection/gates/auto-shutter — all precision
/// happens in the automatic post-processing pipeline. The 3D is always
/// rendered in a toploader, so there is no holder picker.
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
                Spacer()
                self.shutterButton
                    .padding(.bottom, Spacing.xxl)
            }
            .padding(.horizontal, Spacing.xl)

            if self.flow.phase == .flipPrompt {
                self.flipPromptOverlay
            }

            if self.flow.phase == .preparing {
                self.preparingOverlay
            }

            if self.flow.phase == .adjustFront, let still = flow.frontStill {
                CornerAdjustView(
                    image: still, autoCorners: self.flow.frontAutoQuad, side: "FRONT",
                    onConfirm: { self.flow.confirmFront($0) }, onCancel: { self.flow.resetFlow() }
                )
                .transition(.opacity)
            }

            if self.flow.phase == .adjustBack, let still = flow.backStill {
                CornerAdjustView(
                    image: still, autoCorners: self.flow.backAutoQuad, side: "BACK",
                    onConfirm: { self.flow.confirmBack($0) }, onCancel: { self.flow.resetFlow() }
                )
                .transition(.opacity)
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
            self.flow.phase == .capturing ? "CAPTURING…" : "CENTER THE CARD · TAP TO CAPTURE",
            color: .white
        )
        .padding(.horizontal, Spacing.m)
        .padding(.vertical, 6)
        .background(Color.nobleBlack.opacity(0.7))
        .clipShape(Capsule())
        .padding(.top, Spacing.l)
        .animation(.easeInOut(duration: 0.2), value: self.flow.phase)
    }

    // MARK: — Framing guide (static, non-blocking)

    private var framingGuide: some View {
        GeometryReader { geo in
            // Card aspect 2.5:3.5 ≈ 0.714; fit ~80% width, clamp to height.
            let cardAspect: CGFloat = 2.5 / 3.5
            let w = min(geo.size.width * 0.82, geo.size.height * 0.6 * cardAspect)
            let h = w / cardAspect
            RoundedRectangle(cornerRadius: 16)
                .strokeBorder(
                    Color.white.opacity(0.85),
                    style: StrokeStyle(lineWidth: 3, lineCap: .round, dash: [12, 9])
                )
                .frame(width: w, height: h)
                .position(x: geo.size.width / 2, y: geo.size.height / 2)
                .shadow(color: .black.opacity(0.35), radius: 8)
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
    }

    // MARK: — Preparing (detecting edges)

    private var preparingOverlay: some View {
        ZStack {
            Color.nobleBlack.opacity(0.92).ignoresSafeArea()
            VStack(spacing: Spacing.l) {
                ProgressView().tint(Color.nobleOrange).scaleEffect(1.4)
                EyebrowText("DETECTING EDGES…", color: .nobleMuted)
            }
        }
        .transition(.opacity)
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
