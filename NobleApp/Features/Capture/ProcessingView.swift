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

/// Runs the REAL processing pipeline over a `CaptureResult`:
/// rectify front → rectify back → save files → persist entity.
/// The visual language is unchanged — only the progress is now honest.
struct ProcessingView: View {
    let result: CaptureResult
    let onComplete: (CardEntity) -> Void
    let onRetake: () -> Void

    @State private var progress: Double = 0
    @State private var stepLabel = "PREPARING"
    @State private var qualityFailure: ProcessingQualityFailure?
    @State private var rescueCapture: CaptureResult?
    @State private var rescueRequest: ProcessingQualityFailure?
    @State private var pendingProcessedAsset: ProcessedCardAsset?
    @State private var pendingCapture: CaptureResult?
    @State private var isProcessing = false

    /// Pipeline is fast (~1–2s); keep the screen up a touch longer so the
    /// moment lands. Progress is real, the minimum duration is theater —
    /// honest theater.
    private let minimumDisplay: Duration = .seconds(2.2)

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
                        self.applyManualRescue(quad, for: rescueRequest.side)
                    }
                )
                .transition(.opacity)
            } else if let qualityFailure {
                ProcessingQualityFailureView(
                    failure: qualityFailure,
                    onContinue: qualityFailure.canContinue && self.pendingProcessedAsset != nil ? {
                        Task { await self.continueWithCurrentScan() }
                    } : nil,
                    onAdjust: qualityFailure.canAdjust ? {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            self.rescueRequest = qualityFailure
                        }
                    } : nil,
                    onRetake: self.onRetake
                )
            } else {
                VStack(spacing: Spacing.xl) {
                    Spacer()

                    ScriptText("rendering", size: 32, color: .nobleBlack, rotation: -2)

                    Noble3DLogoLoader(progress: self.progress)

                    VStack(alignment: .leading, spacing: -10) {
                        DisplayText("BUILDING", size: 56, color: .nobleBlack)
                        DisplayText("YOUR 3D", size: 56, color: .nobleBlack)
                    }

                    EyebrowText(self.stepLabel, color: .nobleBlack, size: 11)
                        .animation(.easeInOut(duration: 0.2), value: self.stepLabel)

                    self.progressBar
                        .padding(.horizontal, Spacing.xxl)

                    Spacer()
                }
                .padding(.horizontal, Spacing.xl)
            }
        }
        .task {
            await self.runPipeline()
        }
    }

    // MARK: — Components

    private var progressBar: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.nobleBlack.opacity(0.15)).frame(height: 4)
                Capsule().fill(Color.nobleBlack).frame(width: geometry.size.width * self.progress, height: 4)
            }
        }
        .frame(height: 4)
    }

    // MARK: — Real pipeline

    @MainActor
    private func runPipeline() async {
        guard !self.isProcessing else { return }
        self.isProcessing = true
        defer { self.isProcessing = false }

        let started = ContinuousClock.now
        let capture = self.rescueCapture ?? self.result

        // Idempotency: if this capture was already persisted (e.g. a
        // re-fired `.task`), bail before redoing any heavy image work.
        guard !CardStore.hasPersisted(captureID: capture.id) else { return }

        func advance(_ value: Double, _ label: String) {
            withAnimation(.easeInOut(duration: 0.25)) {
                self.progress = value
                self.stepLabel = label
            }
        }

        advance(0.1, "RECONSTRUCTING CARD · \(capture.frontFrames.count) FRAMES")

        let processed = await CardProcessingPipeline.processCloudPreferred(capture)

        advance(0.55, "VALIDATING EDGES · QUALITY GATES")

        if let failure = Self.qualityFailure(for: processed, capture: capture) {
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            withAnimation(.easeInOut(duration: 0.25)) {
                self.progress = 1
                self.stepLabel = "RETAKE REQUIRED"
                self.pendingProcessedAsset = processed
                self.pendingCapture = capture
                self.qualityFailure = failure
            }
            return
        }

        self.pendingProcessedAsset = nil
        self.pendingCapture = nil
        await self.persistAndComplete(
            processed: processed,
            capture: capture,
            started: started,
            allowQualityOverride: false
        )
    }

    @MainActor
    private func continueWithCurrentScan() async {
        guard !self.isProcessing,
              let processed = self.pendingProcessedAsset,
              let capture = self.pendingCapture
        else { return }

        self.isProcessing = true
        defer { self.isProcessing = false }

        let started = ContinuousClock.now
        withAnimation(.easeInOut(duration: 0.2)) {
            self.qualityFailure = nil
            self.rescueRequest = nil
            self.progress = 0.72
            self.stepLabel = "SAVING REVIEWED SCAN"
        }

        self.pendingProcessedAsset = nil
        self.pendingCapture = nil
        await self.persistAndComplete(
            processed: processed,
            capture: capture,
            started: started,
            allowQualityOverride: true
        )
    }

    @MainActor
    private func persistAndComplete(
        processed: ProcessedCardAsset,
        capture: CaptureResult,
        started: ContinuousClock.Instant,
        allowQualityOverride: Bool
    ) async {
        func advance(_ value: Double, _ label: String) {
            withAnimation(.easeInOut(duration: 0.25)) {
                self.progress = value
                self.stepLabel = label
            }
        }

        advance(0.8, "SAVING TO COLLECTION")

        // Persist files + entity on the main actor (CardStore is
        // @MainActor), idempotently keyed on the capture id: a second run
        // for this capture writes nothing and returns nil.
        let persisted: CardEntity?
        do {
            persisted = try CardStore.persistCapture(captureID: capture.id) {
                let entity = CardEntity(id: capture.id, holderType: capture.holderType)
                entity.captureMode = capture.mode
                entity.frontImagePath = try CardStore.saveImage(
                    processed.originalFront, name: "front.jpg", cardID: entity.id
                )
                entity.rectifiedFrontPath = try CardStore.saveImage(
                    processed.rectifiedFront, name: "front_rect.jpg", cardID: entity.id
                )
                if let back = processed.originalBack, let rectBack = processed.rectifiedBack {
                    entity.backImagePath = try CardStore.saveImage(back, name: "back.jpg", cardID: entity.id)
                    entity.rectifiedBackPath = try CardStore.saveImage(
                        rectBack, name: "back_rect.jpg", cardID: entity.id
                    )
                }
                if let cutoutFront = processed.cutoutFront {
                    entity.cutoutFrontPath = try CardStore.saveImagePNG(
                        cutoutFront, name: "front_cutout.png", cardID: entity.id
                    )
                }
                if let cutoutBack = processed.cutoutBack {
                    entity.cutoutBackPath = try CardStore.saveImagePNG(
                        cutoutBack, name: "back_cutout.png", cardID: entity.id
                    )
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
            return
        }

        // Another run already persisted this capture — it owns completion.
        guard let entity = persisted else { return }
        CaptureDiagnosticBundleWriter.persist(processed: processed, cardID: entity.id)

        // Automatic identification — fire-and-forget, off the critical path.
        // Sets identificationStatus to .suggested (candidates ready) or
        // .failed; never auto-applies a match (user confirms) and never blocks
        // the 3D handoff. Cached by image hash, so a re-scan spends 0 credits.
        if entity.qualityState == .accepted {
            Task { await Self.autoIdentify(entity) }
        }

        advance(1.0, allowQualityOverride ? "SAVED FOR REVIEW" : "DONE")

        // Respect the minimum display time before handing off.
        let elapsed = ContinuousClock.now - started
        if !allowQualityOverride, elapsed < self.minimumDisplay {
            try? await Task.sleep(for: self.minimumDisplay - elapsed)
        }

        UINotificationFeedbackGenerator().notificationOccurred(.success)
        self.onComplete(entity)
    }

    @MainActor
    private func applyManualRescue(_ quad: CardQuad, for side: CaptureSide) {
        let protectedQuad = quad.expandedOutward(by: 0.026)
        let capture = (self.rescueCapture ?? self.result).replacingManualQuad(protectedQuad, for: side)
        self.rescueCapture = capture
        self.rescueRequest = nil
        self.qualityFailure = nil
        self.progress = 0
        self.stepLabel = "REPROCESSING"
        Task { await self.runPipeline() }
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
    static func autoIdentify(_ entity: CardEntity) async {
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

    private static func qualityFailure(
        for processed: ProcessedCardAsset,
        capture: CaptureResult
    ) -> ProcessingQualityFailure? {
        guard let side = ProcessedAssetPersistenceGate.blockingSide(
            front: processed.frontReport,
            back: processed.backReport,
            mode: capture.mode
        ) else {
            return nil
        }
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

private struct ProcessingQualityFailure: Equatable {
    let side: CaptureSide
    let state: CaptureQualityState
    let reason: String
    let detail: String
    let previewImage: UIImage?
    let sourceImage: UIImage?
    let initialQuad: CardQuad?
    let allowContinue: Bool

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
        self.reason = report.retakeReason
            ?? report.fallbackReason
            ?? (state == .needsRescue ? "edgeQualityGate" : "qualityGate")
        self.detail = [
            "source \(report.candidateSource)",
            "score \(String(format: "%.2f", report.candidateScore))",
            "edge \(String(format: "%.2f", report.edgeCompletenessScore))",
            "skew \(String(format: "%.2f°", report.skewDegrees))",
            "bg \(String(format: "%.3f", report.backgroundSliverScore))"
        ].joined(separator: " · ")
        self.previewImage = previewImage
        self.sourceImage = sourceImage
        self.initialQuad = initialQuad
        self.allowContinue = Self.allowsContinue(state: state, report: report)
    }

    static func == (lhs: ProcessingQualityFailure, rhs: ProcessingQualityFailure) -> Bool {
        lhs.side == rhs.side
            && lhs.state == rhs.state
            && lhs.reason == rhs.reason
            && lhs.detail == rhs.detail
            && lhs.allowContinue == rhs.allowContinue
    }

    var canAdjust: Bool {
        self.state == .needsRescue && self.sourceImage != nil
    }

    var canContinue: Bool {
        self.allowContinue
    }

    private static func allowsContinue(state: CaptureQualityState, report: ProcessingQualityReport) -> Bool {
        guard state == .needsRescue else { return false }
        return report.allowsReviewedPersistence
    }

    var title: String {
        switch self.state {
        case .needsRetake:
            return "RETAKE"
        case .needsRescue:
            return "EDGE CHECK"
        case .accepted, .searching:
            return "CHECK"
        }
    }

    var message: String {
        switch self.state {
        case .needsRetake:
            return "\(self.side.rawValue) did not meet Noble's scan gate."
        case .needsRescue:
            return "\(self.side.rawValue) needs cleaner outer-edge confidence."
        case .accepted, .searching:
            return "\(self.side.rawValue) needs another scan."
        }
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
                DisplayText("THE CARD", size: 50, color: .nobleBlack)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(alignment: .leading, spacing: Spacing.s) {
                Text(self.failure.message)
                    .font(.inter(17, weight: .black))
                    .foregroundStyle(Color.nobleBlack)
                Text(self.failure.reason.uppercased())
                    .font(.mono(11))
                    .foregroundStyle(Color.nobleBlack.opacity(0.7))
                Text(self.failure.detail)
                    .font(.mono(10))
                    .foregroundStyle(Color.nobleBlack.opacity(0.65))
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if let onContinue {
                Button(action: onContinue) {
                    Text("USE THIS SCAN")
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
