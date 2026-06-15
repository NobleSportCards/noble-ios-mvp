import Foundation
import Observation
import UIKit

/// What CameraView hands to ProcessingView when the user finishes:
/// anti-glare burst frames per side; rectification, glare compositing and all
/// precision work happen later in processing (GlareReducer / PerspectiveRectifier).
///
/// `Identifiable` so it drives `.fullScreenCover(item:)` — the presented
/// view's identity is tied to this stable `id`, which is what stops the
/// processing screen from re-mounting (and re-running the save pipeline)
/// when the parent's state changes. The `id` is also the idempotency key
/// for persistence (one capture → at most one `CardEntity`).
struct CaptureResult: Identifiable {
    let id = UUID()
    let frontFrames: [UIImage]
    let frontQuadHint: CardQuad?
    let backFrames: [UIImage]?
    let backQuadHint: CardQuad?
    let holderType: HolderType
    /// User-confirmed card corners (original-still normalized space) from the
    /// always-on corner-adjust step. When set, they are the DEFINITIVE quad the
    /// rectifier warps from — guaranteeing a perfect fronto-parallel crop.
    var frontManualQuad: CardQuad?
    var backManualQuad: CardQuad?
}

/// Which side is being captured.
enum CaptureSide: String {
    case front = "FRONT"
    case back = "BACK"
}

/// Free-photo capture: the user frames the card and taps the shutter (front,
/// then back). There is NO real-time detection, quality gating or auto-shutter
/// — all precision happens later in the automatic post-processing pipeline.
/// The 3D is always rendered in a toploader (the default look); the user never
/// picks a holder.
@MainActor
@Observable
final class CaptureFlowViewModel {
    enum Phase: Equatable {
        case aiming // framing a side, waiting for the shutter
        case capturing // burst in flight
        case flipPrompt // front done — offer to scan the back
        case preparing // detecting card edges before the adjust step
        case adjustFront // confirm/adjust the front corners
        case adjustBack // confirm/adjust the back corners
    }

    private(set) var phase: Phase = .aiming
    private(set) var side: CaptureSide = .front
    private(set) var frontPreview: UIImage?
    /// Pre-detected corners for the always-on corner-adjust step (pre-fill).
    private(set) var frontAutoQuad: CardQuad?
    private(set) var backAutoQuad: CardQuad?
    private var frontManualQuad: CardQuad?
    private var backManualQuad: CardQuad?
    /// Set once capture is complete (both sides, or front-only on skip).
    /// CameraView observes its `id` and hands the result up via `onCaptured`.
    private(set) var result: CaptureResult?
    var captureError: String?

    private var frontFrames: [UIImage] = []
    private var backFrames: [UIImage] = []
    private let burstCount = 3

    var frontStill: UIImage? {
        self.frontFrames.first
    }

    var backStill: UIImage? {
        self.backFrames.first
    }

    private weak var controller: CameraController?

    func attach(to controller: CameraController) {
        self.controller = controller
    }

    func detach() {}

    // MARK: — Capture

    /// Manual shutter for the current side.
    func captureManually() {
        guard self.phase == .aiming else { return }
        Task { await self.capture() }
    }

    private func capture() async {
        guard let controller, self.phase == .aiming else { return }
        self.phase = .capturing
        UIImpactFeedbackGenerator(style: .heavy).impactOccurred()

        do {
            let frames = try await controller.captureBurst(count: self.burstCount)
            UINotificationFeedbackGenerator().notificationOccurred(.success)

            switch self.side {
            case .front:
                self.frontFrames = frames
                self.frontPreview = frames.first
                self.side = .back
                self.phase = .flipPrompt
            case .back:
                self.backFrames = frames
                self.beginAdjust()
            }
        } catch {
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            self.captureError = error.localizedDescription
            self.phase = .aiming
        }
    }

    /// From the flip prompt: proceed to capture the back.
    func startBackCapture() {
        guard self.phase == .flipPrompt else { return }
        self.phase = .aiming
    }

    /// From the flip prompt: skip the back (front only).
    func skipBack() {
        guard self.phase == .flipPrompt else { return }
        self.beginAdjust()
    }

    // MARK: — Corner adjust (always-on)

    /// Capture done → detect the front corners, then show the adjust step.
    private func beginAdjust() {
        self.side = .front
        self.phase = .preparing
        Task {
            self.frontAutoQuad = await Self.autoQuad(self.frontFrames.first)
            self.phase = .adjustFront
        }
    }

    /// User confirmed the FRONT corners → adjust the back (if any), else finish.
    func confirmFront(_ quad: CardQuad) {
        guard self.phase == .adjustFront else { return }
        self.frontManualQuad = quad
        guard !self.backFrames.isEmpty else { self.result = self.makeResult(); return }
        self.side = .back
        self.phase = .preparing
        Task {
            self.backAutoQuad = await Self.autoQuad(self.backFrames.first)
            self.phase = .adjustBack
        }
    }

    /// User confirmed the BACK corners → finish.
    func confirmBack(_ quad: CardQuad) {
        guard self.phase == .adjustBack else { return }
        self.backManualQuad = quad
        self.result = self.makeResult()
    }

    private static func autoQuad(_ image: UIImage?) async -> CardQuad? {
        guard let image else { return nil }
        return await Task.detached { PerspectiveRectifier.autoQuad(for: image) }.value
    }

    /// Restart everything (e.g. "retake").
    func resetFlow() {
        self.frontFrames = []
        self.backFrames = []
        self.frontPreview = nil
        self.frontAutoQuad = nil
        self.backAutoQuad = nil
        self.frontManualQuad = nil
        self.backManualQuad = nil
        self.result = nil
        self.side = .front
        self.phase = .aiming
    }

    private func makeResult() -> CaptureResult? {
        guard !self.frontFrames.isEmpty else { return nil }
        // Holder is ALWAYS toploader (the default 3D render); no picker.
        // Manual quads (from the always-on adjust step) are the definitive crop.
        return CaptureResult(
            frontFrames: self.frontFrames,
            frontQuadHint: nil,
            backFrames: self.backFrames.isEmpty ? nil : self.backFrames,
            backQuadHint: nil,
            holderType: .toploader,
            frontManualQuad: self.frontManualQuad,
            backManualQuad: self.backManualQuad
        )
    }
}
