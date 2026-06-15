import SwiftUI
import UIKit

/// `.loading` state for `IdentifyCardView` — a premium "scanning the card"
/// experience: the real captured front, a sweeping scan line, and step labels
/// that cycle while the network call is in flight. The labels are pure theater
/// (the call duration is unknown) and hold on the last step rather than looping.
///
/// All animation lives here on purpose: when the parent flips away from
/// `.loading`, this view is torn down and its `.task` loops + the scan
/// animation are cancelled automatically — no manual stop flags needed.
struct IdentifyScanningView: View {
    let entity: CardEntity

    private static let steps = [
        "DETECTING CARD",
        "READING NAMEPLATE",
        "MATCHING 10M+ CARDS",
        "RANKING MATCHES"
    ]

    @State private var stepIndex = 0
    @State private var cardImage: UIImage?

    var body: some View {
        VStack(spacing: Spacing.xl) {
            Spacer()

            self.cardView

            VStack(spacing: Spacing.s) {
                EyebrowText(Self.steps[self.stepIndex], color: .nobleOrange, size: 12)
                    .animation(.easeInOut(duration: 0.25), value: self.stepIndex)
                    .frame(height: 18) // fixed height so the layout never jumps
                Text("Usually under 3 seconds")
                    .font(.inter(13, weight: .medium))
                    .foregroundStyle(Color.nobleMuted)
            }

            Spacer()
        }
        .frame(maxWidth: .infinity)
        .task { await self.decodeCardImage() }
        .task { await self.cycleLabels() }
        .onAppear { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
    }

    private var cardView: some View {
        Group {
            if let cardImage {
                Image(uiImage: cardImage)
                    .resizable()
                    .scaledToFill()
            } else {
                // Same-sized placeholder so layout is stable during decode.
                Color.nobleSurface
            }
        }
        .frame(width: 200, height: 280)
        .clipShape(DiagonalCutShape(cut: 18))
        .overlay(
            DiagonalCutShape(cut: 18)
                .stroke(Color.nobleOrange.opacity(0.35), lineWidth: 1)
        )
        .modifier(ScanLineEffect())
        // Re-clip after the sweep so the scan line can't bleed into the cut
        // corners; the shadow stays outside the clip as an ambient glow.
        .clipShape(DiagonalCutShape(cut: 18))
        .shadow(color: Color.nobleOrange.opacity(0.25), radius: 24)
    }

    // MARK: — Lifecycle helpers

    /// Decode + force-rasterize off the main actor so the first paint doesn't
    /// hitch the sheet present (mirrors ProcessingView's off-main work). The
    /// bytes are read on the main actor (CardStore is @MainActor); only the
    /// expensive decode of the Sendable `Data` is offloaded.
    @MainActor
    private func decodeCardImage() async {
        guard let data = CardStore.loadImageData(relativePath: entity.rectifiedFrontPath) else { return }
        self.cardImage = await Task.detached(priority: .userInitiated) { () -> UIImage? in
            guard let image = UIImage(data: data) else { return nil }
            let renderer = UIGraphicsImageRenderer(size: image.size)
            return renderer.image { _ in image.draw(at: .zero) }
        }.value
    }

    /// Advance the step labels as theater, then stop on the last one. Cancelled
    /// automatically when the view is torn down (results arrived / error).
    @MainActor
    private func cycleLabels() async {
        while self.stepIndex < Self.steps.count - 1 {
            try? await Task.sleep(for: .milliseconds(700))
            if Task.isCancelled { return }
            withAnimation(.easeInOut(duration: 0.25)) {
                self.stepIndex += 1
            }
        }
    }
}
