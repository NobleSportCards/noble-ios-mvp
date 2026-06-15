import SwiftUI
import UIKit

/// S5 — identification confirmation sheet. Shows up to 3 candidates from
/// the identification service; the user confirms with one tap, or enters
/// details manually. We NEVER auto-apply a match (plan §4.5), and errors
/// never auto-retry (credit discipline).
struct IdentifyCardView: View {
    let entity: CardEntity
    var service: CardIdentificationService = XimilarService.shared

    @Environment(\.dismiss) private var dismiss

    private enum ViewState {
        case loading
        case candidates([IdentificationCandidate], fromCache: Bool)
        case failed(IdentificationError)
        case manual
    }

    @State private var state: ViewState = .loading
    /// Drives the staggered reveal of candidate rows (see `candidateList`).
    @State private var revealedCount = 0

    // Manual entry fields
    @State private var manualPlayer = ""
    @State private var manualYear = ""
    @State private var manualSet = ""
    @State private var manualNumber = ""

    var body: some View {
        NavigationStack {
            ZStack {
                Color.nobleBlack.ignoresSafeArea()

                switch self.state {
                case .loading:
                    IdentifyScanningView(entity: self.entity)
                case .candidates(let candidates, let fromCache):
                    self.candidateList(candidates, fromCache: fromCache)
                case .failed(let error):
                    IdentifyErrorView(
                        error: error,
                        onRetry: {
                            self.state = .loading
                            Task { await self.identify() }
                        },
                        onManual: { self.state = .manual }
                    )
                case .manual:
                    self.manualForm
                }
            }
            .navigationTitle("Identify Card")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Close") { self.dismiss() }
                        .tint(.white)
                }
            }
        }
        .task { await self.identify() }
    }

    // MARK: — States

    private func candidateList(_ candidates: [IdentificationCandidate], fromCache: Bool) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Spacing.l) {
                EyebrowText(
                    fromCache ? "RESULTS · CACHED (NO CREDITS USED)" : "IS THIS YOUR CARD?",
                    color: .nobleOrange
                )

                ForEach(Array(candidates.enumerated()), id: \.element.id) { index, candidate in
                    self.candidateRow(candidate, isBest: index == 0)
                        .opacity(index < self.revealedCount ? 1 : 0)
                        .offset(y: index < self.revealedCount ? 0 : 16)
                        .animation(.spring(response: 0.4, dampingFraction: 0.8), value: self.revealedCount)
                }

                Button {
                    self.state = .manual
                } label: {
                    Text("None of these — enter manually")
                        .font(.inter(14, weight: .bold))
                        .underline()
                        .foregroundStyle(Color.nobleMuted)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, Spacing.m)
                }
                .buttonStyle(.plain)
                .opacity(self.revealedCount > candidates.count ? 1 : 0)
                .animation(.easeIn(duration: 0.3), value: self.revealedCount)
            }
            .padding(Spacing.xl)
        }
        // Stagger the candidate rows in; re-runs if a retry yields a new set.
        .task(id: candidates.map(\.id)) {
            self.revealedCount = 0
            for index in candidates.indices {
                try? await Task.sleep(for: .milliseconds(80))
                if Task.isCancelled { return }
                self.revealedCount = index + 1
            }
            try? await Task.sleep(for: .milliseconds(80))
            if Task.isCancelled { return }
            self.revealedCount = candidates.count + 1 // reveal the manual fallback
        }
    }

    private func candidateRow(_ candidate: IdentificationCandidate, isBest: Bool) -> some View {
        Button {
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            self.apply(candidate)
        } label: {
            VStack(alignment: .leading, spacing: Spacing.s) {
                HStack {
                    if isBest {
                        NoblePill("BEST MATCH", style: .filledOrange, size: 8)
                    }
                    Spacer()
                    if let distance = candidate.distance {
                        Text(String(format: "d %.2f", distance))
                            .font(.mono(11))
                            .foregroundStyle(Color.nobleMuted)
                    }
                }

                Text(candidate.fullName)
                    .font(.inter(16, weight: .black))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.leading)

                HStack(spacing: Spacing.s) {
                    if let year = candidate.year { self.metaChip(String(year)) }
                    if let set = candidate.setName { self.metaChip(set) }
                    if let number = candidate.cardNumber { self.metaChip("#\(number)") }
                    if let sport = candidate.sport { self.metaChip(sport) }
                }
            }
            .padding(Spacing.l)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.nobleSurface)
            .overlay(
                RoundedRectangle(cornerRadius: Radius.card)
                    .strokeBorder(isBest ? Color.nobleOrange : Color.nobleBorder, lineWidth: isBest ? 2 : 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: Radius.card))
        }
        .buttonStyle(.plain)
    }

    private func metaChip(_ text: String) -> some View {
        Text(text)
            .font(.inter(11, weight: .bold))
            .foregroundStyle(Color.nobleMuted)
            .padding(.horizontal, Spacing.s)
            .padding(.vertical, 3)
            .background(Color.nobleElevated)
            .clipShape(Capsule())
    }

    private var manualForm: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Spacing.l) {
                EyebrowText("MANUAL ENTRY", color: .nobleOrange)

                self.manualField("PLAYER NAME", text: self.$manualPlayer, prompt: "e.g. Luka Dončić")
                self.manualField("YEAR", text: self.$manualYear, prompt: "e.g. 2018", keyboard: .numberPad)
                self.manualField("SET", text: self.$manualSet, prompt: "e.g. Donruss Optic")
                self.manualField("CARD NUMBER", text: self.$manualNumber, prompt: "e.g. 177")

                Button {
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                    self.applyManual()
                } label: {
                    Text("SAVE")
                        .font(.inter(14, weight: .black))
                        .tracking(1.5)
                        .foregroundStyle(Color.nobleBlack)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, Spacing.l)
                        .background(self.manualPlayer.isEmpty ? Color.nobleMuted : Color.nobleOrange)
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(self.manualPlayer.isEmpty)
            }
            .padding(Spacing.xl)
        }
    }

    private func manualField(
        _ label: String,
        text: Binding<String>,
        prompt: String,
        keyboard: UIKeyboardType = .default
    ) -> some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            EyebrowText(label, color: .nobleMuted, size: 10)
            TextField("", text: text, prompt: Text(prompt).foregroundStyle(Color.nobleMuted))
                .font(.inter(15, weight: .medium))
                .foregroundStyle(.white)
                .keyboardType(keyboard)
                .padding(Spacing.m)
                .background(Color.nobleSurface)
                .clipShape(RoundedRectangle(cornerRadius: Radius.sharp))
        }
    }

    // MARK: — Actions

    @MainActor
    private func identify() async {
        // Keep the scan screen up long enough for one full pass even when the
        // call returns instantly (cache hit) — theater, mirroring ProcessingView.
        let started = ContinuousClock.now
        let minimumDisplay: Duration = .seconds(1.2)
        func holdFloor() async {
            let elapsed = ContinuousClock.now - started
            if elapsed < minimumDisplay {
                try? await Task.sleep(for: minimumDisplay - elapsed)
            }
        }

        // Fast-path: automatic identification (post-scan) or a prior run may
        // already have candidates cached on the entity — show them instantly,
        // no API call, no credit.
        if self.entity.identificationStatus == .suggested,
           let raw = self.entity.identificationRawJSON,
           let candidates = try? XimilarService.parse(responseData: raw),
           !candidates.isEmpty
        {
            await holdFloor()
            withAnimation(.easeOut(duration: 0.35)) {
                self.state = .candidates(candidates, fromCache: true)
            }
            return
        }

        // Prefer the background-free cutout (composited on white) — removing
        // the surrounding environment is the biggest reliability win. Fall
        // back to the rectified front when no cutout was produced.
        let jpeg: Data
        if let cutout = CardStore.loadImageData(relativePath: entity.cutoutFrontPath),
           let flattened = IdentificationImagePrep.flattenOnWhite(cutout)
        {
            jpeg = flattened
        } else if let rect = CardStore.loadImageData(relativePath: entity.rectifiedFrontPath) {
            jpeg = rect
        } else {
            await holdFloor()
            self.state = .failed(.badImage)
            return
        }
        do {
            let result = try await service.identify(frontJPEG: jpeg)
            self.entity.identificationRawJSON = result.rawJSON
            self.entity.identificationStatus = .suggested
            try? CardStore.context.save()
            await holdFloor()
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            withAnimation(.easeOut(duration: 0.35)) {
                self.state = .candidates(result.candidates, fromCache: result.fromCache)
            }
        } catch let error as IdentificationError {
            await holdFloor()
            state = .failed(error)
        } catch {
            await holdFloor()
            self.state = .failed(.network(error.localizedDescription))
        }
    }

    @MainActor
    private func apply(_ candidate: IdentificationCandidate) {
        self.entity.playerName = candidate.playerName ?? candidate.fullName
        self.entity.year = candidate.year
        self.entity.setName = candidate.setName
        self.entity.cardNumber = candidate.cardNumber
        self.entity.parallel = candidate.subSet
        self.entity.sport = candidate.sport
        self.entity.identificationStatus = .confirmed
        try? CardStore.context.save()
        self.dismiss()
    }

    @MainActor
    private func applyManual() {
        self.entity.playerName = self.manualPlayer.isEmpty ? nil : self.manualPlayer
        self.entity.year = Int(self.manualYear)
        self.entity.setName = self.manualSet.isEmpty ? nil : self.manualSet
        self.entity.cardNumber = self.manualNumber.isEmpty ? nil : self.manualNumber
        self.entity.identificationStatus = .manual
        try? CardStore.context.save()
        self.dismiss()
    }
}
