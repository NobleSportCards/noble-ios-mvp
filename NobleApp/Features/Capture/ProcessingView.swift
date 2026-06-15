import SwiftUI
import UIKit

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

/// Runs the REAL processing pipeline over a `CaptureResult`:
/// rectify front → rectify back → save files → persist entity.
/// The visual language is unchanged — only the progress is now honest.
struct ProcessingView: View {
    let result: CaptureResult
    let onComplete: (CardEntity) -> Void

    @State private var progress: Double = 0
    @State private var stepLabel = "PREPARING"
    @State private var thumbnail: UIImage?

    /// Pipeline is fast (~1–2s); keep the screen up a touch longer so the
    /// moment lands. Progress is real, the minimum duration is theater —
    /// honest theater.
    private let minimumDisplay: Duration = .seconds(2.2)

    var body: some View {
        ZStack {
            Color.nobleOrange.ignoresSafeArea()
            HalftonePattern(dotSize: 2, spacing: 14, color: .nobleBlack.opacity(0.10))
                .ignoresSafeArea()

            VStack(spacing: Spacing.xl) {
                Spacer()

                ScriptText("rendering", size: 32, color: .nobleBlack, rotation: -2)

                self.cardThumbnail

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
        .task {
            await self.runPipeline()
        }
    }

    // MARK: — Components

    @ViewBuilder
    private var cardThumbnail: some View {
        if let image = thumbnail ?? result.frontFrames.first?.normalizedUp() {
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: 180, height: 252)
                .clipShape(DiagonalCutShape(cut: 18))
                .overlay(
                    DiagonalCutShape(cut: 18)
                        .stroke(Color.nobleBlack.opacity(0.15), lineWidth: 1)
                )
                .modifier(ShimmerEffect())
        }
    }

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
        let started = ContinuousClock.now

        // Idempotency: if this capture was already persisted (e.g. a
        // re-fired `.task`), bail before redoing any heavy image work.
        guard !CardStore.hasPersisted(captureID: self.result.id) else { return }

        func advance(_ value: Double, _ label: String) {
            withAnimation(.easeInOut(duration: 0.25)) {
                self.progress = value
                self.stepLabel = label
            }
        }

        advance(0.1, "REMOVING GLARE · \(self.result.frontFrames.count) FRAMES")

        // Heavy image work happens off the main actor.
        let capture = self.result
        let processed: ProcessedCapture? = await Task.detached(priority: .userInitiated) {
            process(capture)
        }.value

        guard let processed else {
            // Rectifier never throws in practice (it always falls back),
            // but guard anyway: return to camera silently is worse than a
            // crash log in a prototype — keep the entity-less exit visible.
            assertionFailure("Processing produced no output")
            return
        }

        advance(0.55, "RECTIFYING · BACK")
        self.thumbnail = processed.rectifiedFront

        advance(0.8, "SAVING TO COLLECTION")

        // Persist files + entity on the main actor (CardStore is
        // @MainActor), idempotently keyed on the capture id: a second run
        // for this capture writes nothing and returns nil.
        let persisted: CardEntity?
        do {
            persisted = try CardStore.persistCapture(captureID: capture.id) {
                let entity = CardEntity(id: capture.id, holderType: capture.holderType)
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
                entity.usedCropFallback = processed.usedCropFallback
                return entity
            }
        } catch {
            assertionFailure("Failed to persist capture: \(error)")
            return
        }

        // Another run already persisted this capture — it owns completion.
        guard let entity = persisted else { return }

        // Automatic identification — fire-and-forget, off the critical path.
        // Sets identificationStatus to .suggested (candidates ready) or
        // .failed; never auto-applies a match (user confirms) and never blocks
        // the 3D handoff. Cached by image hash, so a re-scan spends 0 credits.
        Task { await Self.autoIdentify(entity) }

        advance(1.0, "DONE")

        // Respect the minimum display time before handing off.
        let elapsed = ContinuousClock.now - started
        if elapsed < self.minimumDisplay {
            try? await Task.sleep(for: self.minimumDisplay - elapsed)
        }

        UINotificationFeedbackGenerator().notificationOccurred(.success)
        self.onComplete(entity)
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
}

// MARK: — Off-main processing

private struct ProcessedCapture {
    let originalFront: UIImage
    let rectifiedFront: UIImage
    let originalBack: UIImage?
    let rectifiedBack: UIImage?
    let usedCropFallback: Bool
    let cutoutFront: UIImage?
    let cutoutBack: UIImage?
    let cornerRadiusFraction: CGFloat
}

private func process(_ capture: CaptureResult) -> ProcessedCapture {
    // S4 anti-glare: every burst frame is rectified into the same canonical
    // space, then min-composited (the darkest pixel wins = glare-free).
    let front = GlareReducer.compositeRectified(
        frames: capture.frontFrames,
        liveQuadHint: capture.frontQuadHint,
        manualQuad: capture.frontManualQuad
    )

    var rectBack: RectificationOutput?
    if let backFrames = capture.backFrames, !backFrames.isEmpty {
        rectBack = GlareReducer.compositeRectified(
            frames: backFrames,
            liveQuadHint: capture.backQuadHint,
            manualQuad: capture.backManualQuad
        )
    }

    let originalFront = capture.frontFrames.first
    let originalBack = capture.backFrames?.first

    // Studio enhancement (deterministic): white balance + gentle contrast +
    // glare rolloff + mild sharpen. The enhanced texture becomes BOTH the
    // displayed 3D face and the cutout RGB. nil → keep the un-enhanced image.
    let frontTexture = TextureEnhancer.enhance(front.image) ?? front.image
    let backTexture = rectBack.map { TextureEnhancer.enhance($0.image) ?? $0.image }

    // Background-free RGBA cutouts: remove the environment ("rebarbas") and
    // recover the card's rounded silhouette + corner radius. nil = keep the
    // opaque image (never worse than before). The front's radius drives the
    // viewer geometry for both faces.
    let frontCutout = CardMatteService.makeCutout(
        from: frontTexture, holderType: capture.holderType,
        cornerRadiusFraction: front.cornerRadiusFraction,
        preciseCorners: front.preciseCorners
    )
    let backCutout = backTexture.flatMap {
        CardMatteService.makeCutout(
            from: $0, holderType: capture.holderType,
            cornerRadiusFraction: rectBack?.cornerRadiusFraction ?? 0,
            preciseCorners: rectBack?.preciseCorners
        )
    }

    return ProcessedCapture(
        originalFront: originalFront?.normalizedUp() ?? originalFront ?? frontTexture,
        rectifiedFront: frontTexture,
        originalBack: originalBack?.normalizedUp() ?? originalBack,
        rectifiedBack: backTexture,
        usedCropFallback: front.usedCropFallback,
        cutoutFront: frontCutout?.image,
        cutoutBack: backCutout?.image,
        cornerRadiusFraction: frontCutout?.cornerRadiusFraction ?? 0
    )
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
