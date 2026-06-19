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
    let id: UUID
    let mode: CaptureMode
    let front: CaptureSideOutput
    let back: CaptureSideOutput?
    let holderType: HolderType
    let manualFrontQuadHint: CardQuad?
    let manualBackQuadHint: CardQuad?

    var frontFrames: [UIImage] {
        self.front.frames
    }

    var frontQuadHint: CardQuad? {
        self.front.quadHint
    }

    var backFrames: [UIImage]? {
        self.back?.frames
    }

    var backQuadHint: CardQuad? {
        self.back?.quadHint
    }

    var frontManualQuadHint: CardQuad? {
        self.manualFrontQuadHint
    }

    var backManualQuadHint: CardQuad? {
        self.manualBackQuadHint
    }

    var videoFieldOfView: Float? {
        self.front.videoFieldOfView ?? self.back?.videoFieldOfView
    }

    init(
        id: UUID = UUID(),
        mode: CaptureMode,
        front: CaptureSideOutput,
        back: CaptureSideOutput?,
        holderType: HolderType,
        manualFrontQuadHint: CardQuad? = nil,
        manualBackQuadHint: CardQuad? = nil
    ) {
        self.id = id
        self.mode = mode
        self.front = front
        self.back = back
        self.holderType = holderType
        self.manualFrontQuadHint = manualFrontQuadHint
        self.manualBackQuadHint = manualBackQuadHint
    }

    init(
        id: UUID = UUID(),
        frontFrames: [UIImage],
        frontQuadHint: CardQuad?,
        backFrames: [UIImage]?,
        backQuadHint: CardQuad?,
        holderType: HolderType,
        videoFieldOfView: Float? = nil,
        manualFrontQuadHint: CardQuad? = nil,
        manualBackQuadHint: CardQuad? = nil
    ) {
        let front = CaptureSideOutput(
            side: .front,
            frames: frontFrames,
            selectedFrame: frontFrames.first ?? UIImage(),
            quadHint: frontQuadHint,
            videoFieldOfView: videoFieldOfView,
            qualityReport: .empty
        )
        let back = backFrames.map {
            CaptureSideOutput(
                side: .back,
                frames: $0,
                selectedFrame: $0.first ?? UIImage(),
                quadHint: backQuadHint,
                videoFieldOfView: videoFieldOfView,
                qualityReport: .empty
            )
        }
        self.init(
            id: id,
            mode: backFrames == nil ? .frontOnly : .frontAndBack,
            front: front,
            back: back,
            holderType: holderType,
            manualFrontQuadHint: manualFrontQuadHint,
            manualBackQuadHint: manualBackQuadHint
        )
    }

    func replacingManualQuad(_ quad: CardQuad, for side: CaptureSide) -> CaptureResult {
        CaptureResult(
            id: self.id,
            mode: self.mode,
            front: self.front,
            back: self.back,
            holderType: self.holderType,
            manualFrontQuadHint: side == .front ? quad : self.manualFrontQuadHint,
            manualBackQuadHint: side == .back ? quad : self.manualBackQuadHint
        )
    }
}

/// Which side is being captured.
enum CaptureSide: String {
    case front = "FRONT"
    case back = "BACK"
}

/// Stable guided capture: the guide helps framing, but full-resolution
/// post-processing is the only authority for the final card boundary.
@MainActor
@Observable
final class CaptureFlowViewModel {
    enum Phase: Equatable {
        case aiming // framing a side, waiting for the shutter
        case capturing // burst in flight
        case flipPrompt // front done — offer to scan the back
    }

    private(set) var phase: Phase = .aiming
    private(set) var side: CaptureSide = .front
    private(set) var frontPreview: UIImage?
    private(set) var liveAnalysis: LiveCaptureAnalysis?
    /// Set once capture is complete (both sides, or front-only on skip).
    /// CameraView observes its `id` and hands the result up via `onCaptured`.
    private(set) var result: CaptureResult?
    var captureError: String?
    var captureMode: CaptureMode = .frontAndBack

    private var frontOutput: CaptureSideOutput?
    private var backOutput: CaptureSideOutput?

    var frontStill: UIImage? {
        self.frontOutput?.selectedFrame
    }

    var backStill: UIImage? {
        self.backOutput?.selectedFrame
    }

    var canCapture: Bool {
        self.phase == .aiming
    }

    var captureHint: String {
        if self.phase == .capturing { return "CAPTURING…" }
        if self.liveAnalysis?.isCaptureReady == true { return "READY · HOLD STEADY" }
        if self.liveAnalysis?.quad != nil { return "GOOD · TAP TO CAPTURE" }
        return self.liveAnalysis?.report.hint ?? "FIND THE CARD"
    }

    private weak var controller: CameraController?

    func attach(to controller: CameraController, liveAnalysisEnabled: Bool = true) {
        self.controller = controller
        if liveAnalysisEnabled {
            controller.onAnalysis = { [weak self] analysis in
                self?.liveAnalysis = analysis
            }
        } else {
            controller.onAnalysis = nil
            self.liveAnalysis = nil
        }
    }

    func detach() {
        self.controller?.onAnalysis = nil
        self.liveAnalysis = nil
    }

    // MARK: — Capture

    /// Guided shutter for the current side. It stays permissive: a shaky live
    /// quad is only a hint, then the still pipeline decides accept/rescue/retake.
    func captureManually() {
        guard self.phase == .aiming else { return }
        Task { await self.capture() }
    }

    private func capture() async {
        guard let controller, self.phase == .aiming else { return }
        self.phase = .capturing
        UIImpactFeedbackGenerator(style: .heavy).impactOccurred()

        do {
            let analysis = self.liveAnalysis
            let burstCount = max(3, min(5, analysis?.report.recommendedBurstCount ?? 3))
            let frames = try await controller.captureBurst(count: burstCount)
            let sideOutput = CaptureSideOutput(
                side: self.side,
                frames: frames,
                selectedFrame: frames.first ?? UIImage(),
                quadHint: analysis?.quad,
                videoFieldOfView: controller.videoFieldOfView,
                qualityReport: analysis?.report ?? .empty
            )
            UINotificationFeedbackGenerator().notificationOccurred(.success)

            switch self.side {
            case .front:
                self.frontOutput = sideOutput
                self.frontPreview = sideOutput.selectedFrame
                if self.captureMode == .frontOnly {
                    self.result = self.makeResult()
                } else {
                    self.side = .back
                    self.phase = .flipPrompt
                }
            case .back:
                self.backOutput = sideOutput
                self.result = self.makeResult()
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

    /// From the flip prompt: skip the back (front only) → straight to processing.
    /// All corner detection + frontalization is now fully automatic downstream;
    /// there is no manual corner step.
    func skipBack() {
        guard self.phase == .flipPrompt else { return }
        self.captureMode = .frontOnly
        self.result = self.makeResult()
    }

    /// Restart everything (e.g. "retake").
    func resetFlow() {
        self.frontOutput = nil
        self.backOutput = nil
        self.frontPreview = nil
        self.liveAnalysis = nil
        self.result = nil
        self.side = .front
        self.phase = .aiming
    }

    private func makeResult() -> CaptureResult? {
        guard let frontOutput else { return nil }
        return CaptureResult(
            mode: self.captureMode,
            front: frontOutput,
            back: self.backOutput,
            holderType: .raw
        )
    }
}
