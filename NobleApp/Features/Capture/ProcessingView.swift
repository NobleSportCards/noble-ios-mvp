import SwiftUI
import UIKit
import SceneKit

struct DiagonalCutShape: Shape {
    let cut: CGFloat

    init(cut: CGFloat = 24) {
        self.cut = cut
    }

    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: self.cut, y: 0))
        path.addLine(to: CGPoint(x: rect.maxX, y: 0))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - self.cut))
        path.addLine(to: CGPoint(x: rect.maxX - self.cut, y: rect.maxY))
        path.addLine(to: CGPoint(x: 0, y: rect.maxY))
        path.addLine(to: CGPoint(x: 0, y: self.cut))
        path.closeSubpath()
        return path
    }
}

struct NobleStarShape: Shape {
    private let points: [CGPoint] = [
        CGPoint(x: 0.50, y: 0.06),
        CGPoint(x: 0.60, y: 0.38),
        CGPoint(x: 0.82, y: 0.18),
        CGPoint(x: 0.62, y: 0.43),
        CGPoint(x: 0.96, y: 0.50),
        CGPoint(x: 0.62, y: 0.57),
        CGPoint(x: 0.82, y: 0.82),
        CGPoint(x: 0.57, y: 0.62),
        CGPoint(x: 0.50, y: 0.96),
        CGPoint(x: 0.43, y: 0.62),
        CGPoint(x: 0.18, y: 0.82),
        CGPoint(x: 0.38, y: 0.57),
        CGPoint(x: 0.04, y: 0.50),
        CGPoint(x: 0.38, y: 0.43),
        CGPoint(x: 0.18, y: 0.18),
        CGPoint(x: 0.43, y: 0.38)
    ]

    func path(in rect: CGRect) -> Path {
        var path = Path()
        guard let first = self.points.first else { return path }

        path.move(to: CGPoint(x: rect.minX + first.x * rect.width, y: rect.minY + first.y * rect.height))
        for point in self.points.dropFirst() {
            path.addLine(to: CGPoint(x: rect.minX + point.x * rect.width, y: rect.minY + point.y * rect.height))
        }
        path.closeSubpath()
        return path
    }
}

struct Noble3DLogoLoader: View {
    let progress: Double

    var body: some View {
        NobleLogoSceneView(progress: self.progress)
        .frame(width: 172, height: 172)
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}

struct NobleLogoSceneView: UIViewRepresentable {
    let progress: Double

    func makeUIView(context: Context) -> SCNView {
        let view = SCNView(frame: .zero)
        view.backgroundColor = .clear
        view.scene = Self.makeScene()
        view.isOpaque = false
        view.allowsCameraControl = false
        view.antialiasingMode = .multisampling4X
        view.preferredFramesPerSecond = 60
        view.rendersContinuously = true
        return view
    }

    func updateUIView(_ view: SCNView, context: Context) {
        view.scene?.rootNode.childNode(withName: "noble-star", recursively: true)?.scale = SCNVector3(
            1 + Float(self.progress) * 0.035,
            1 + Float(self.progress) * 0.035,
            1 + Float(self.progress) * 0.035
        )
    }

    static func dismantleUIView(_ view: SCNView, coordinator: ()) {
        view.scene?.rootNode.enumerateChildNodes { node, _ in
            node.removeAllActions()
            node.geometry = nil
        }
        view.scene = nil
    }

    private static func makeScene() -> SCNScene {
        let scene = SCNScene()
        scene.background.contents = UIColor.clear

        let camera = SCNCamera()
        camera.fieldOfView = 38
        camera.zNear = 0.01
        camera.zFar = 20

        let cameraNode = SCNNode()
        cameraNode.camera = camera
        cameraNode.position = SCNVector3(0, 0.03, 3.4)
        scene.rootNode.addChildNode(cameraNode)

        let ambient = SCNLight()
        ambient.type = .ambient
        ambient.intensity = 380
        ambient.color = UIColor(white: 0.78, alpha: 1)

        let ambientNode = SCNNode()
        ambientNode.light = ambient
        scene.rootNode.addChildNode(ambientNode)

        let key = SCNLight()
        key.type = .directional
        key.intensity = 760
        key.color = UIColor(white: 1.0, alpha: 1)

        let keyNode = SCNNode()
        keyNode.light = key
        keyNode.eulerAngles = SCNVector3(-0.65, 0.52, 0.18)
        scene.rootNode.addChildNode(keyNode)

        let rim = SCNLight()
        rim.type = .directional
        rim.intensity = 280
        rim.color = UIColor(red: 1.0, green: 0.58, blue: 0.28, alpha: 1)

        let rimNode = SCNNode()
        rimNode.light = rim
        rimNode.eulerAngles = SCNVector3(0.42, -0.88, 0.1)
        scene.rootNode.addChildNode(rimNode)

        let logoNode = Self.makeLogoNode()
        logoNode.name = "noble-star"
        logoNode.eulerAngles = SCNVector3(-0.12, -0.34, 0.02)
        scene.rootNode.addChildNode(logoNode)

        let spin = SCNAction.rotateBy(x: 0, y: CGFloat.pi * 2, z: 0, duration: 5.4)
        spin.timingMode = .easeInEaseOut

        let pitchUp = SCNAction.rotateBy(x: 0.18, y: 0, z: 0.02, duration: 1.8)
        pitchUp.timingMode = .easeInEaseOut
        let pitchDown = SCNAction.rotateBy(x: -0.18, y: 0, z: -0.02, duration: 1.8)
        pitchDown.timingMode = .easeInEaseOut

        let floatUp = SCNAction.moveBy(x: 0, y: 0.035, z: 0, duration: 1.5)
        floatUp.timingMode = .easeInEaseOut
        let floatDown = SCNAction.moveBy(x: 0, y: -0.035, z: 0, duration: 1.5)
        floatDown.timingMode = .easeInEaseOut

        logoNode.runAction(.repeatForever(spin))
        logoNode.runAction(.repeatForever(.sequence([pitchUp, pitchDown])))
        logoNode.runAction(.repeatForever(.sequence([floatUp, floatDown])))

        return scene
    }

    private static func makeLogoNode() -> SCNNode {
        let shape = SCNShape(path: Self.starPath(), extrusionDepth: 0.24)
        shape.chamferRadius = 0.018

        let face = SCNMaterial()
        face.lightingModel = .physicallyBased
        face.diffuse.contents = UIColor(white: 0.015, alpha: 1)
        face.metalness.contents = 0.12
        face.roughness.contents = 0.48
        face.specular.contents = UIColor(white: 0.16, alpha: 1)

        let side = SCNMaterial()
        side.lightingModel = .physicallyBased
        side.diffuse.contents = UIColor(white: 0.022, alpha: 1)
        side.metalness.contents = 0.08
        side.roughness.contents = 0.62
        side.specular.contents = UIColor(white: 0.12, alpha: 1)

        shape.materials = [face, side, side, face, side]

        let node = SCNNode(geometry: shape)
        let bounds = shape.boundingBox
        let center = SCNVector3(
            (bounds.min.x + bounds.max.x) * 0.5,
            (bounds.min.y + bounds.max.y) * 0.5,
            (bounds.min.z + bounds.max.z) * 0.5
        )
        node.pivot = SCNMatrix4MakeTranslation(center.x, center.y, center.z)
        node.scale = SCNVector3(0.92, 0.92, 0.92)
        return node
    }

    private static func starPath() -> UIBezierPath {
        let points: [CGPoint] = [
            CGPoint(x: 0.50, y: 0.06),
            CGPoint(x: 0.60, y: 0.38),
            CGPoint(x: 0.82, y: 0.18),
            CGPoint(x: 0.62, y: 0.43),
            CGPoint(x: 0.96, y: 0.50),
            CGPoint(x: 0.62, y: 0.57),
            CGPoint(x: 0.82, y: 0.82),
            CGPoint(x: 0.57, y: 0.62),
            CGPoint(x: 0.50, y: 0.96),
            CGPoint(x: 0.43, y: 0.62),
            CGPoint(x: 0.18, y: 0.82),
            CGPoint(x: 0.38, y: 0.57),
            CGPoint(x: 0.04, y: 0.50),
            CGPoint(x: 0.38, y: 0.43),
            CGPoint(x: 0.18, y: 0.18),
            CGPoint(x: 0.43, y: 0.38)
        ]
        let scale: CGFloat = 1.72
        let path = UIBezierPath()
        guard let first = points.first else { return path }

        path.move(to: CGPoint(x: (first.x - 0.5) * scale, y: (0.5 - first.y) * scale))
        for point in points.dropFirst() {
            path.addLine(to: CGPoint(x: (point.x - 0.5) * scale, y: (0.5 - point.y) * scale))
        }
        path.close()
        return path
    }
}

enum ScanProcessingPhase {
    case processing
    case readyForReview
    case saving
    case completed
    case failed
}

struct ScanProcessingBannerInfo {
    let id: UUID
    let phase: ScanProcessingPhase
    let progress: Double
    let title: String
    let detail: String
    let actionTitle: String
}

private struct ScanProcessingJob {
    let id: UUID
    var capture: CaptureResult
    var rescueCapture: CaptureResult?
    var phase: ScanProcessingPhase = .processing
    var progress: Double = 0
    var stepLabel = "PREPARING"
    var stepDetail = "Reading the capture."
    var completedSteps: [String] = []
    var qualityFailure: ProcessingQualityFailure?
    var pendingProcessedAsset: ProcessedCardAsset?
    var pendingCapture: CaptureResult?
    var entity: CardEntity?
    var errorMessage: String?
    var isSaving = false
}

@MainActor
final class ScanProcessingCenter: ObservableObject {
    static let shared = ScanProcessingCenter()

    @Published fileprivate var job: ScanProcessingJob?

    private var task: Task<Void, Never>?

    var bannerInfo: ScanProcessingBannerInfo? {
        guard let job else { return nil }
        let actionTitle: String = switch job.phase {
        case .processing, .saving:
            "VIEW"
        case .readyForReview:
            "REVIEW"
        case .completed:
            "OPEN"
        case .failed:
            "CHECK"
        }
        return ScanProcessingBannerInfo(
            id: job.id,
            phase: job.phase,
            progress: job.progress,
            title: job.stepLabel,
            detail: job.stepDetail,
            actionTitle: actionTitle
        )
    }

    var completedEntity: CardEntity? {
        guard self.job?.phase == .completed else { return nil }
        return self.job?.entity
    }

    private init() {}

    func start(_ capture: CaptureResult) {
        if self.job?.id == capture.id,
           self.job?.phase != .completed,
           self.job?.phase != .failed
        {
            return
        }

        self.task?.cancel()
        self.job = ScanProcessingJob(id: capture.id, capture: capture)
        self.task = Task(priority: .utility) { [weak self] in
            await self?.runPipeline(capture)
        }
    }

    func cancel() {
        self.task?.cancel()
        self.task = nil
        self.job = nil
    }

    func clearCompleted() {
        guard self.job?.phase == .completed || self.job?.phase == .failed else { return }
        self.job = nil
    }

    func applyManualRescue(_ quad: CardQuad, for side: CaptureSide) {
        guard let job else { return }
        let protectedQuad = quad.expandedOutward(by: 0.026)
        let source = job.rescueCapture ?? job.capture
        let capture = source.replacingManualQuad(protectedQuad, for: side)

        self.task?.cancel()
        self.job = ScanProcessingJob(
            id: capture.id,
            capture: job.capture,
            rescueCapture: capture,
            stepLabel: "REPROCESSING",
            stepDetail: "Applying your corner adjustment."
        )
        self.task = Task(priority: .utility) { [weak self] in
            await self?.runPipeline(capture)
        }
    }

    func continueWithCurrentScan() async -> CardEntity? {
        guard let current = self.job,
              current.phase == .readyForReview,
              !current.isSaving,
              let processed = current.pendingProcessedAsset,
              let capture = current.pendingCapture
        else { return nil }

        let wasAutoAccepted = current.qualityFailure?.state == .accepted
        withAnimation(.easeInOut(duration: 0.2)) {
            self.job?.phase = .saving
            self.job?.isSaving = true
            self.job?.qualityFailure = nil
            self.job?.progress = 0.72
            self.job?.stepLabel = "SAVING SCAN"
            self.job?.stepDetail = "Preparing the approved card files."
        }

        let entity = await self.persistAndComplete(
            processed: processed,
            capture: capture,
            allowQualityOverride: !wasAutoAccepted
        )
        self.job?.isSaving = false
        return entity
    }

    private func runPipeline(_ capture: CaptureResult) async {
        guard !CardStore.hasPersisted(captureID: capture.id) else {
            self.fail("This scan was already saved.")
            return
        }

        self.applyProgress(.init(
            0.02,
            "PREPARING SCAN",
            detail: self.captureFrameSummary(capture)
        ))

        let processed = await CardProcessingPipeline.processCloudPreferred(capture) { [weak self] update in
            self?.applyProgress(update)
        }

        guard !Task.isCancelled else { return }

        let review = Self.reviewState(for: processed, capture: capture)
        if review.state == .accepted {
            self.applyProgress(.init(
                0.92,
                "READY TO REVIEW",
                detail: "Check the processed card before saving."
            ))
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        } else {
            self.applyProgress(.init(
                0.92,
                "PLEASE REVIEW",
                detail: "Check the processed edge and choose how to continue."
            ))
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
        }

        withAnimation(.easeInOut(duration: 0.25)) {
            self.job?.phase = .readyForReview
            self.job?.progress = 1
            self.job?.pendingProcessedAsset = processed
            self.job?.pendingCapture = capture
            self.job?.qualityFailure = review
        }
    }

    private func captureFrameSummary(_ capture: CaptureResult) -> String {
        let front = Self.frameSummary(count: capture.frontFrames.count, side: "front")
        guard let backFrames = capture.backFrames else {
            return "\(front) captured."
        }
        let back = Self.frameSummary(count: backFrames.count, side: "back")
        return "\(front) and \(back) captured."
    }

    private static func frameSummary(count: Int, side: String) -> String {
        count == 1 ? "1 \(side) image" : "\(count) \(side) frames"
    }

    private func persistAndComplete(
        processed: ProcessedCardAsset,
        capture: CaptureResult,
        allowQualityOverride: Bool
    ) async -> CardEntity? {
        self.applyProgress(.init(
            0.80,
            "ENCODING IMAGES",
            detail: "Preparing textures and cutouts off the main thread."
        ))

        let encoded: EncodedProcessedAsset
        do {
            encoded = try await Self.encodeForPersistence(processed)
        } catch {
            assertionFailure("Failed to encode capture: \(error)")
            self.fail("The processed images could not be encoded.")
            return nil
        }

        self.applyProgress(.init(
            0.88,
            "SAVING TO COLLECTION",
            detail: "Writing the approved scan to local storage."
        ))

        let persisted: CardEntity?
        do {
            persisted = try CardStore.persistCapture(captureID: capture.id) {
                let entity = CardEntity(id: capture.id, holderType: capture.holderType)
                entity.captureMode = capture.mode
                entity.frontImagePath = try CardStore.saveData(
                    encoded.originalFrontJPEG, name: "front.jpg", cardID: entity.id
                )
                entity.rectifiedFrontPath = try CardStore.saveData(
                    encoded.rectifiedFrontJPEG, name: "front_rect.jpg", cardID: entity.id
                )
                if let back = encoded.originalBackJPEG, let rectBack = encoded.rectifiedBackJPEG {
                    entity.backImagePath = try CardStore.saveData(back, name: "back.jpg", cardID: entity.id)
                    entity.rectifiedBackPath = try CardStore.saveData(rectBack, name: "back_rect.jpg", cardID: entity.id)
                }
                if let cutoutFront = encoded.cutoutFrontPNG {
                    entity.cutoutFrontPath = try CardStore.saveData(cutoutFront, name: "front_cutout.png", cardID: entity.id)
                }
                if let cutoutBack = encoded.cutoutBackPNG {
                    entity.cutoutBackPath = try CardStore.saveData(cutoutBack, name: "back_cutout.png", cardID: entity.id)
                }
                entity.cornerRadiusFraction = Double(processed.cornerRadiusFraction)
                entity.usedCropFallback = processed.frontReport.usedCropFallback
                entity.frontCaptureQualityJSON = Self.encode(
                    capture.front.qualityReport.mergedForPersistence(with: processed.frontReport)
                )
                entity.backCaptureQualityJSON = capture.back.flatMap { side in
                    processed.backReport.flatMap { Self.encode(side.qualityReport.mergedForPersistence(with: $0)) }
                }
                entity.frontProcessingQualityJSON = Self.encode(processed.frontReport)
                entity.backProcessingQualityJSON = processed.backReport.flatMap { Self.encode($0) }
                entity.qualityState = Self.overallQualityState(for: processed, capture: capture)
                return entity
            }
        } catch {
            assertionFailure("Failed to persist capture: \(error)")
            self.fail("The scan could not be saved.")
            return nil
        }

        guard let entity = persisted else {
            self.fail("This scan was already saved.")
            return nil
        }

        CaptureDiagnosticBundleWriter.persist(processed: processed, cardID: entity.id)

        if entity.qualityState == .accepted {
            Task { await Self.autoIdentify(entity) }
        }

        self.applyProgress(.init(
            1.0,
            allowQualityOverride ? "SAVED FOR REVIEW" : "3D READY",
            detail: "You can open the preview now."
        ))

        UINotificationFeedbackGenerator().notificationOccurred(.success)
        withAnimation(.easeInOut(duration: 0.25)) {
            self.job?.phase = .completed
            self.job?.entity = entity
            self.job?.pendingProcessedAsset = nil
            self.job?.pendingCapture = nil
        }
        return entity
    }

    private func applyProgress(_ update: CardProcessingProgressUpdate) {
        withAnimation(.easeInOut(duration: 0.25)) {
            self.job?.progress = max(self.job?.progress ?? 0, update.fraction)
            self.job?.stepLabel = update.title
            self.job?.stepDetail = update.detail
            if update.fraction >= 0.12,
               self.job?.completedSteps.contains(update.title) == false
            {
                self.job?.completedSteps.append(update.title)
            }
        }
    }

    private func fail(_ message: String) {
        withAnimation(.easeInOut(duration: 0.25)) {
            self.job?.phase = .failed
            self.job?.stepLabel = "PROCESSING PAUSED"
            self.job?.stepDetail = message
            self.job?.errorMessage = message
        }
        UINotificationFeedbackGenerator().notificationOccurred(.error)
    }

    private static func overallQualityState(for processed: ProcessedCardAsset, capture: CaptureResult) -> CaptureQualityState {
        let states = [
            processed.frontReport.acceptanceState,
            capture.mode == .frontAndBack ? processed.backReport?.acceptanceState : nil
        ].compactMap { $0 }

        if states.contains(.needsRetake) { return .needsRetake }
        if states.contains(.needsRescue) { return .needsRescue }
        return .accepted
    }

    /// Runs identification automatically after a scan. Off the critical path:
    /// the network call suspends on the main actor (URLSession runs off-main),
    /// so the UI stays responsive. Marks `.suggested` (candidates ready, to be
    /// confirmed by the user) or `.failed`; never auto-applies a match. Cached
    /// by image hash → a re-scan of the same capture spends 0 credits.
    @MainActor
    private static func autoIdentify(_ entity: CardEntity) async {
        guard entity.identificationStatus == .pending else { return }

        let jpeg: Data
        if let cutout = CardStore.loadImageData(relativePath: entity.cutoutFrontPath),
           let flattened = IdentificationImagePrep.flattenOnWhite(cutout)
        {
            jpeg = flattened
        } else if let rect = CardStore.loadImageData(relativePath: entity.rectifiedFrontPath) {
            jpeg = rect
        } else {
            return
        }

        do {
            let result = try await XimilarService.shared.identify(frontJPEG: jpeg)
            entity.identificationRawJSON = result.rawJSON
            entity.identificationStatus = .suggested
        } catch {
            entity.identificationStatus = .failed
        }
        try? CardStore.context.save()
    }

    private static func encode(_ value: some Encodable) -> Data? {
        try? JSONEncoder().encode(value)
    }

    private static func encodeForPersistence(_ processed: ProcessedCardAsset) async throws -> EncodedProcessedAsset {
        try await Task.detached(priority: .utility) {
            guard let originalFrontJPEG = processed.originalFront.jpegData(compressionQuality: 0.88),
                  let rectifiedFrontJPEG = processed.rectifiedFront.jpegData(compressionQuality: 0.88)
            else {
                throw CocoaError(.fileWriteUnknown)
            }

            let originalBackJPEG = try processed.originalBack.map { image in
                guard let data = image.jpegData(compressionQuality: 0.88) else {
                    throw CocoaError(.fileWriteUnknown)
                }
                return data
            }
            let rectifiedBackJPEG = try processed.rectifiedBack.map { image in
                guard let data = image.jpegData(compressionQuality: 0.88) else {
                    throw CocoaError(.fileWriteUnknown)
                }
                return data
            }

            return EncodedProcessedAsset(
                originalFrontJPEG: originalFrontJPEG,
                rectifiedFrontJPEG: rectifiedFrontJPEG,
                originalBackJPEG: originalBackJPEG,
                rectifiedBackJPEG: rectifiedBackJPEG,
                cutoutFrontPNG: processed.cutoutFront?.pngData(),
                cutoutBackPNG: processed.cutoutBack?.pngData()
            )
        }.value
    }

    private static func reviewState(
        for processed: ProcessedCardAsset,
        capture: CaptureResult
    ) -> ProcessingQualityFailure {
        let side = ProcessedAssetPersistenceGate.blockingSide(
            front: processed.frontReport,
            back: processed.backReport,
            mode: capture.mode
        ) ?? .front
        let report = side == .front ? processed.frontReport : (processed.backReport ?? processed.frontReport)
        let previewImage = if side == .front {
            processed.cutoutFront ?? processed.rectifiedFront
        } else {
            processed.cutoutBack ?? processed.rectifiedBack
        }
        let sourceImage = Self.reviewImage(for: side, capture: capture)
        let initialQuad = Self.initialReviewQuad(for: side, capture: capture)
        return ProcessingQualityFailure(
            side: side,
            state: report.acceptanceState,
            report: report,
            previewImage: previewImage,
            sourceImage: sourceImage,
            initialQuad: initialQuad
        )
    }

    private static func reviewImage(for side: CaptureSide, capture: CaptureResult) -> UIImage? {
        let output = side == .front ? capture.front : capture.back
        return output?.frames.first?.normalizedUp()
            ?? output?.selectedFrame.normalizedUp()
    }

    private static func initialReviewQuad(for side: CaptureSide, capture: CaptureResult) -> CardQuad? {
        let manual = switch side {
        case .front:
            capture.frontManualQuadHint
        case .back:
            capture.backManualQuadHint
        }
        if let manual {
            return manual
        }

        if let image = self.reviewImage(for: side, capture: capture),
           let auto = PerspectiveRectifier.autoQuad(for: image)
        {
            return auto
        }

        switch side {
        case .front:
            return capture.frontQuadHint
        case .back:
            return capture.backQuadHint
        }
    }
}

/// Observes the active scan job. The heavy processing is owned by
/// `ScanProcessingCenter`, so this view can be dismissed/minimized without
/// cancelling the work.
struct ProcessingView: View {
    @ObservedObject var center: ScanProcessingCenter
    let onComplete: (CardEntity) -> Void
    let onRetake: () -> Void
    let onMinimize: () -> Void

    @State private var rescueRequest: ProcessingQualityFailure?

    var body: some View {
        ZStack {
            Color.nobleOrange.ignoresSafeArea()
            HalftonePattern(dotSize: 2, spacing: 14, color: .nobleBlack.opacity(0.10))
                .ignoresSafeArea()

            if let rescueRequest, let sourceImage = rescueRequest.sourceImage {
                CornerAdjustView(
                    side: rescueRequest.side,
                    image: sourceImage,
                    initialQuad: rescueRequest.initialQuad,
                    onCancel: {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            self.rescueRequest = nil
                        }
                    },
                    onApply: { quad in
                        self.center.applyManualRescue(quad, for: rescueRequest.side)
                        withAnimation(.easeInOut(duration: 0.2)) {
                            self.rescueRequest = nil
                        }
                    }
                )
                .transition(.opacity)
            } else if let job = self.center.job,
                      job.phase == .readyForReview,
                      let qualityFailure = job.qualityFailure
            {
                ProcessingQualityFailureView(
                    failure: qualityFailure,
                    onContinue: ProcessingReviewActionPolicy.shouldShowAcceptAction(
                        hasProcessedAsset: job.pendingProcessedAsset != nil,
                        state: qualityFailure.state
                    ) ? {
                        Task {
                            if let entity = await self.center.continueWithCurrentScan() {
                                self.onComplete(entity)
                            }
                        }
                    } : nil,
                    onAdjust: qualityFailure.canAdjust ? {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            self.rescueRequest = qualityFailure
                        }
                    } : nil,
                    onRetake: {
                        self.center.cancel()
                        self.onRetake()
                    }
                )
            } else {
                self.progressContent(job: self.center.job)
            }
        }
        .onChange(of: self.center.job?.id) { _, _ in
            self.rescueRequest = nil
        }
    }

    private func progressContent(job: ScanProcessingJob?) -> some View {
        let progress = job?.progress ?? 0
        let label = job?.stepLabel ?? "PREPARING"
        let detail = job?.stepDetail ?? "Reading the capture."
        let steps = job?.completedSteps ?? []
        let phase = job?.phase ?? .processing

        return VStack(spacing: Spacing.xl) {
            Spacer()

            ScriptText(phase == .completed ? "ready" : "rendering", size: 32, color: .nobleBlack, rotation: -2)

            Noble3DLogoLoader(progress: progress)

            VStack(alignment: .leading, spacing: -10) {
                DisplayText(phase == .completed ? "3D" : "BUILDING", size: 56, color: .nobleBlack)
                DisplayText(phase == .completed ? "READY" : "YOUR 3D", size: 56, color: .nobleBlack)
            }

            EyebrowText(label, color: .nobleBlack, size: 11)
                .animation(.easeInOut(duration: 0.2), value: label)

            Text(detail)
                .font(.inter(14, weight: .black))
                .foregroundStyle(Color.nobleBlack.opacity(0.72))
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .frame(maxWidth: 280)
                .animation(.easeInOut(duration: 0.2), value: detail)

            self.progressBar(progress)
                .padding(.horizontal, Spacing.xxl)

            self.progressSteps(steps)
                .padding(.horizontal, Spacing.xxl)

            if phase == .completed, let entity = job?.entity {
                Button(action: { self.onComplete(entity) }) {
                    Text("OPEN 3D")
                        .font(.inter(15, weight: .black))
                        .tracking(1.4)
                        .foregroundStyle(Color.nobleOrange)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, Spacing.l)
                        .background(Color.nobleBlack)
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                .padding(.horizontal, Spacing.xxl)
            } else if phase == .processing || phase == .saving {
                Button(action: self.onMinimize) {
                    HStack(spacing: 8) {
                        Image(systemName: "rectangle.compress.vertical")
                        Text("KEEP BROWSING")
                    }
                    .font(.inter(14, weight: .black))
                    .tracking(1.0)
                    .foregroundStyle(Color.nobleBlack)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, Spacing.m)
                    .background(Color.white.opacity(0.54))
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                .padding(.horizontal, Spacing.xxl)
            }

            Spacer()
        }
        .padding(.horizontal, Spacing.xl)
    }

    private func progressBar(_ progress: Double) -> some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.nobleBlack.opacity(0.15)).frame(height: 4)
                Capsule().fill(Color.nobleBlack).frame(width: geometry.size.width * progress, height: 4)
            }
        }
        .frame(height: 4)
    }

    private func progressSteps(_ steps: [String]) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            ForEach(Array(steps.suffix(4).enumerated()), id: \.offset) { _, step in
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 12, weight: .black))
                    Text(step)
                        .font(.inter(11, weight: .black))
                        .lineLimit(1)
                }
                .foregroundStyle(Color.nobleBlack.opacity(0.58))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(minHeight: 74, alignment: .top)
        .animation(.easeInOut(duration: 0.2), value: steps)
    }
}

private struct EncodedProcessedAsset {
    let originalFrontJPEG: Data
    let rectifiedFrontJPEG: Data
    let originalBackJPEG: Data?
    let rectifiedBackJPEG: Data?
    let cutoutFrontPNG: Data?
    let cutoutBackPNG: Data?
}

enum ProcessingReviewActionPolicy {
    static func shouldShowAcceptAction(
        hasProcessedAsset: Bool,
        state _: CaptureQualityState
    ) -> Bool {
        hasProcessedAsset
    }
}

private struct ProcessingQualityFailure: Equatable {
    let side: CaptureSide
    let state: CaptureQualityState
    let report: ProcessingQualityReport
    let headline: String
    let detail: String
    let previewImage: UIImage?
    let sourceImage: UIImage?
    let initialQuad: CardQuad?

    init(
        side: CaptureSide,
        state: CaptureQualityState,
        report: ProcessingQualityReport,
        previewImage: UIImage?,
        sourceImage: UIImage?,
        initialQuad: CardQuad?
    ) {
        self.side = side
        self.state = state
        self.report = report
        self.headline = Self.headline(state: state, report: report)
        self.detail = Self.detail(state: state, report: report)
        self.previewImage = previewImage
        self.sourceImage = sourceImage
        self.initialQuad = initialQuad
    }

    static func == (lhs: ProcessingQualityFailure, rhs: ProcessingQualityFailure) -> Bool {
        lhs.side == rhs.side
            && lhs.state == rhs.state
            && lhs.headline == rhs.headline
            && lhs.detail == rhs.detail
    }

    var canAdjust: Bool {
        guard self.sourceImage != nil else { return false }
        if self.state == .needsRescue { return true }
        if self.report.usedCropFallback || !self.report.cutoutSucceeded { return true }
        if self.report.retakeReason == "backgroundSliver" { return true }
        if !(0.706 ... 0.726).contains(self.report.aspect) { return true }
        if self.report.alphaBBoxAspect > 0, !(0.706 ... 0.726).contains(self.report.alphaBBoxAspect) { return true }
        return false
    }

    var title: String {
        switch self.state {
        case .needsRetake:
            return "REVIEW"
        case .needsRescue:
            return "CHECK"
        case .accepted, .searching:
            return "READY"
        }
    }

    var titleSecondLine: String {
        switch self.state {
        case .accepted, .searching:
            return "TO SAVE"
        case .needsRetake, .needsRescue:
            return "THE CARD"
        }
    }

    var message: String {
        switch self.state {
        case .needsRetake:
            return "Review the \(self.side.rawValue.lowercased()) scan. Accept it if the card looks right, or adjust it first."
        case .needsRescue:
            return "Review the \(self.side.rawValue.lowercased()) edge. Accept it if the full card is visible."
        case .accepted, .searching:
            return "Your processed scan is ready. Accept it to continue to the 3D preview."
        }
    }

    private static func headline(state: CaptureQualityState, report: ProcessingQualityReport) -> String {
        if state == .accepted {
            return "Processed preview ready"
        }
        if !report.cutoutSucceeded {
            return "Transparent cutout needs a look"
        }
        if report.retakeReason == "blur" {
            return "Photo may be soft"
        }
        if report.retakeReason == "ghosting" {
            return "Capture alignment may have motion"
        }
        if report.usedCropFallback {
            return "Card edge needs visual review"
        }
        return "Card edge needs visual review"
    }

    private static func detail(state: CaptureQualityState, report: ProcessingQualityReport) -> String {
        if state == .accepted {
            return "Check the front and border, then continue if it looks right."
        }
        if !report.cutoutSucceeded {
            return "The card is saved only after you approve this preview."
        }
        if report.retakeReason == "blur" {
            return "Accept it if the texture is usable, or retake with steadier focus."
        }
        if report.retakeReason == "ghosting" {
            return "Accept it if the texture is usable, or retake with a steadier phone position."
        }
        return "Accept it if the full card is visible, adjust if the edge is off, or retake for a cleaner scan."
    }
}

private struct ProcessingQualityFailureView: View {
    let failure: ProcessingQualityFailure
    let onContinue: (() -> Void)?
    let onAdjust: (() -> Void)?
    let onRetake: () -> Void

    var body: some View {
        VStack(spacing: Spacing.l) {
            Spacer()

            ScriptText("again", size: 34, color: .nobleBlack, rotation: -2)

            if let previewImage = failure.previewImage {
                ZStack {
                    CheckerboardPreviewBackground()
                    Image(uiImage: previewImage)
                        .resizable()
                        .scaledToFit()
                        .padding(10)
                }
                .frame(width: 156, height: 218)
                .clipShape(RoundedRectangle(cornerRadius: Radius.card))
                .overlay(
                    RoundedRectangle(cornerRadius: Radius.card)
                        .stroke(Color.nobleBlack.opacity(0.55), lineWidth: 1)
                )
                .shadow(color: Color.nobleBlack.opacity(0.22), radius: 14, y: 8)
            } else {
                Image(systemName: "viewfinder.trianglebadge.exclamationmark")
                    .font(.system(size: 74, weight: .black))
                    .foregroundStyle(Color.nobleBlack)
                    .symbolRenderingMode(.hierarchical)
            }

            VStack(alignment: .leading, spacing: -10) {
                DisplayText(self.failure.title, size: 50, color: .nobleBlack)
                DisplayText(self.failure.titleSecondLine, size: 50, color: .nobleBlack)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(alignment: .leading, spacing: Spacing.s) {
                Text(self.failure.message)
                    .font(.inter(17, weight: .black))
                    .foregroundStyle(Color.nobleBlack)
                Text(self.failure.headline.uppercased())
                    .font(.inter(12, weight: .black))
                    .tracking(1.0)
                    .foregroundStyle(Color.nobleBlack.opacity(0.74))
                Text(self.failure.detail)
                    .font(.inter(13, weight: .bold))
                    .foregroundStyle(Color.nobleBlack.opacity(0.65))
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if let onContinue {
                Button(action: onContinue) {
                    Text("ACCEPT SCAN")
                        .font(.inter(15, weight: .black))
                        .tracking(1.4)
                        .foregroundStyle(Color.nobleOrange)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, Spacing.l)
                        .background(Color.nobleBlack)
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            }

            if let onAdjust {
                Button(action: onAdjust) {
                    Text("ADJUST CORNERS")
                        .font(.inter(15, weight: .black))
                        .tracking(1.4)
                        .foregroundStyle(Color.nobleBlack)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, Spacing.l)
                        .background(Color.white.opacity(0.86))
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            }

            Button(action: self.onRetake) {
                Text("RETAKE SCAN")
                    .font(.inter(15, weight: .black))
                    .tracking(1.4)
                    .foregroundStyle(Color.nobleBlack)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, Spacing.l)
                    .background(Color.white.opacity(0.48))
                    .overlay(
                        Capsule()
                            .stroke(Color.nobleBlack.opacity(0.28), lineWidth: 1)
                    )
                    .clipShape(Capsule())
            }
            .buttonStyle(.plain)

            Spacer()
        }
        .padding(.horizontal, Spacing.xl)
    }
}

private struct CheckerboardPreviewBackground: View {
    private let size: CGFloat = 12

    var body: some View {
        Canvas { context, canvasSize in
            for row in stride(from: CGFloat(0), to: canvasSize.height, by: self.size) {
                for col in stride(from: CGFloat(0), to: canvasSize.width, by: self.size) {
                    let isDark = (Int(row / self.size) + Int(col / self.size)).isMultiple(of: 2)
                    context.fill(
                        Path(CGRect(x: col, y: row, width: self.size, height: self.size)),
                        with: .color(isDark ? Color.nobleBlack.opacity(0.16) : Color.white.opacity(0.22))
                    )
                }
            }
        }
        .background(Color.nobleOrange.opacity(0.35))
    }
}

private extension CardEntity {
    /// Convenience for the two-phase init in the pipeline above: paths are
    /// filled right after creation, before insert. The id is derived from
    /// the capture so the `@Attribute(.unique)` constraint is a final
    /// backstop against duplicate inserts (even across relaunches).
    convenience init(id: UUID, holderType: HolderType) {
        self.init(
            id: id,
            holderType: holderType,
            frontImagePath: "",
            rectifiedFrontPath: ""
        )
    }
}
