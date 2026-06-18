import SwiftUI

struct CardDetailView: View {
    let card: CardMock
    /// Present when showing a REAL scanned card from the user's collection.
    /// Mock-only sections (market chart, comments, fake pills) hide, and
    /// pricing follows D4: no number without a source — so no number yet.
    var entity: CardEntity?
    @Environment(\.dismiss) private var dismiss
    @State private var showHint = true
    @State private var scrollPosition: ScrollPosition = .init()
    @State private var isInteractingWithSplat = false
    @State private var isLiked = false
    @State private var isBookmarked = false

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                self.splatViewer
                self.engagementBar
                self.metadata
            }
        }
        .scrollIndicators(.hidden)
        .scrollPosition(self.$scrollPosition)
        .scrollDisabled(self.isInteractingWithSplat)
        .contentMargins(.bottom, 96, for: .scrollContent)
        .scrollEdgeEffectStyle(.soft, for: [.top, .bottom])
        .background(Color.nobleBlack.ignoresSafeArea())
        .safeAreaInset(edge: .top, spacing: 0) {
            self.headerBar
        }
        .overlay(alignment: .bottom) {
            self.actionBar
        }
        .toolbar(.hidden, for: .navigationBar)
        .onAppear {
            self.scrollPosition.scrollTo(edge: .top)
        }
        .task {
            if ProcessInfo.processInfo.arguments.contains("--scrolled-card") {
                try? await Task.sleep(for: .milliseconds(800))
                withAnimation(.smooth(duration: 1.2)) {
                    self.scrollPosition.scrollTo(y: 280)
                }
            }
            if ProcessInfo.processInfo.arguments.contains("--scrolled-market") {
                try? await Task.sleep(for: .milliseconds(800))
                withAnimation(.smooth(duration: 1.4)) {
                    self.scrollPosition.scrollTo(y: 1100)
                }
            }
            try? await Task.sleep(for: .seconds(3))
            withAnimation(.easeOut(duration: 0.4)) { self.showHint = false }
        }
    }

    // MARK: — Header (top, glass background, scroll edge soft fade applied to scroll)

    private var headerBar: some View {
        HStack {
            Button { self.dismiss() } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 17, weight: .black))
            }
            .buttonStyle(.glass)
            .tint(.white)

            Spacer()

            Button {} label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 17, weight: .black))
            }
            .buttonStyle(.glass)
            .tint(.white)
        }
        .padding(.horizontal, Spacing.l)
        .padding(.vertical, Spacing.s)
    }

    // MARK: — Splat viewer

    private var splatViewer: some View {
        ZStack {
            RadialGradient(
                colors: [Color.nobleYellow.opacity(0.22), .clear],
                center: .center, startRadius: 90, endRadius: 420
            )

            if let entity {
                // Rebuild when finish/holder changes — both live in the HTML
                // scene graph/material setup.
                CardViewerView(payload: ViewerPayload(entity: entity))
                    .id("\(entity.finishRaw)-\(entity.holderTypeRaw)")
            } else {
                CardViewerView(card: self.card)
            }

            if self.showHint {
                VStack {
                    Spacer()
                    EyebrowText("DRAG · PINCH ZOOM · DOUBLE-TAP", color: .white, size: 10)
                        .padding(.horizontal, Spacing.m)
                        .padding(.vertical, 6)
                        .glassEffect(.regular.tint(.nobleOrange), in: .capsule)
                        .padding(.bottom, Spacing.xl)
                        .transition(.opacity)
                }
            }
        }
        .containerRelativeFrame(.vertical) { length, _ in length * 0.84 }
        .visualEffect { content, geometry in
            let frame = geometry.frame(in: .scrollView(axis: .vertical))
            let scrollDistance = max(0, -frame.minY)
            let progress = min(1.0, scrollDistance / 280.0)
            let scale = 1.0 - progress * 0.50
            let lift = -progress * 60
            let opacity = 1.0 - progress * 0.35
            return content
                .scaleEffect(scale, anchor: .top)
                .offset(y: lift)
                .opacity(opacity)
        }
        .simultaneousGesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    if !self.isInteractingWithSplat { self.isInteractingWithSplat = true }
                }
                .onEnded { _ in
                    self.isInteractingWithSplat = false
                }
        )
    }

    // MARK: — Engagement bar

    private var engagementBar: some View {
        HStack(spacing: 0) {
            self.engagementItem(
                icon: self.isLiked ? "flame.fill" : "flame",
                count: self.derivedLikes + (self.isLiked ? 1 : 0),
                tintActive: self.isLiked,
                burstTrigger: self.isLiked,
                burstStyle: .toggle
            ) {
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                self.isLiked.toggle()
            }

            self.engagementItem(
                icon: "bubble.left",
                count: self.derivedComments,
                burstTrigger: self.commentTapTrigger,
                burstStyle: .tap
            ) {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                self.commentTapTrigger.toggle()
            }

            self.engagementItem(icon: "eye", count: self.derivedViews, interactive: false) {}

            Spacer(minLength: 0)

            self.iconAction(
                icon: "paperplane",
                tintActive: false,
                burstTrigger: self.shareTapTrigger,
                burstStyle: .tap
            ) {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                self.shareTapTrigger.toggle()
            }
            .padding(.trailing, Spacing.l)

            self.iconAction(
                icon: self.isBookmarked ? "bookmark.fill" : "bookmark",
                tintActive: self.isBookmarked,
                burstTrigger: self.isBookmarked,
                burstStyle: .toggle
            ) {
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                self.isBookmarked.toggle()
            }
        }
        .padding(.horizontal, Spacing.xl)
        .padding(.top, Spacing.s)
        .padding(.bottom, Spacing.l)
    }

    @State private var commentTapTrigger = false
    @State private var shareTapTrigger = false

    private func engagementItem(
        icon: String,
        count: Int,
        tintActive: Bool = false,
        interactive: Bool = true,
        burstTrigger: Bool = false,
        burstStyle: EngagementBurst.Style = .toggle,
        action: @escaping () -> Void = {}
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(tintActive ? Color.nobleOrange : Color.white.opacity(0.9))
                    .engagementBurst(burstStyle, trigger: burstTrigger)
                Text(self.formatCompact(count))
                    .font(.mono(13))
                    .foregroundStyle(Color.white.opacity(0.9))
                    .contentTransition(.numericText(value: Double(count)))
            }
            .padding(.trailing, Spacing.xl)
        }
        .buttonStyle(.plain)
        .allowsHitTesting(interactive)
    }

    private func iconAction(
        icon: String,
        tintActive: Bool,
        burstTrigger: Bool = false,
        burstStyle: EngagementBurst.Style = .toggle,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(tintActive ? Color.nobleOrange : Color.white.opacity(0.9))
                .engagementBurst(burstStyle, trigger: burstTrigger)
        }
        .buttonStyle(.plain)
    }

    private var derivedLikes: Int {
        max(40, Int(self.card.market.lastSale / 100))
    }

    private var derivedComments: Int {
        max(3, Int(self.card.market.lastSale / 1500))
    }

    private var derivedViews: Int {
        max(120, Int(self.card.market.lastSale * 0.4))
    }

    private func formatCompact(_ n: Int) -> String {
        if n >= 1_000_000 { return String(format: "%.1fM", Double(n) / 1_000_000) }
        if n >= 10000 { return String(format: "%.1fK", Double(n) / 1000) }
        if n >= 1000 {
            let f = NumberFormatter()
            f.numberStyle = .decimal
            f.locale = Locale(identifier: "en_US")
            return f.string(from: NSNumber(value: n)) ?? "\(n)"
        }
        return "\(n)"
    }

    // MARK: — Metadata

    private var metadata: some View {
        VStack(alignment: .leading, spacing: Spacing.l) {
            EyebrowText(self.eyebrowTitle, color: .nobleOrange)

            self.playerNameStack

            self.pillsRow

            self.stats.padding(.vertical, Spacing.m)

            if let entity {
                self.identifySection(entity)
                self.finishPicker(entity)
                self.holderPicker(entity)
            }

            if entity == nil {
                MarketSection(card: self.card)
                    .padding(.bottom, Spacing.s)
            } else {
                self.pricingPlaceholder
                    .padding(.bottom, Spacing.s)
            }

            if let note = card.note {
                self.story(note: note)
            }

            if entity == nil {
                self.comments
            }
        }
        .padding(.horizontal, Spacing.xl)
        .padding(.top, Spacing.xl)
    }

    private var eyebrowTitle: String {
        if let entity { return entity.displayTitle.uppercased() }
        return "\(String(self.card.year)) \(self.card.brand.uppercased())"
    }

    @State private var showIdentifySheet = false

    /// S5 — identification entry point. One explicit tap to spend credits;
    /// identified cards show their status and allow re-running.
    @ViewBuilder
    private func identifySection(_ entity: CardEntity) -> some View {
        switch entity.identificationStatus {
        case .pending, .failed, .suggested:
            Button {
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                self.showIdentifySheet = true
            } label: {
                HStack {
                    Image(systemName: "sparkle.magnifyingglass")
                        .font(.system(size: 16, weight: .black))
                    Text("IDENTIFY THIS CARD")
                        .font(.inter(14, weight: .black))
                        .tracking(1.5)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 13, weight: .black))
                }
                .foregroundStyle(Color.nobleBlack)
                .padding(Spacing.l)
                .background(Color.nobleOrange)
                .clipShape(RoundedRectangle(cornerRadius: Radius.card))
            }
            .buttonStyle(.plain)
            .sheet(isPresented: self.$showIdentifySheet) {
                IdentifyCardView(entity: entity)
                    .presentationBackground(Color.nobleBlack)
            }
        case .confirmed, .manual:
            HStack(spacing: Spacing.s) {
                NoblePill(
                    entity.identificationStatus == .confirmed ? "✓ IDENTIFIED" : "✓ MANUAL ENTRY",
                    style: .filledGreen
                )
                Spacer()
                Button {
                    self.showIdentifySheet = true
                } label: {
                    Text("Re-identify")
                        .font(.inter(12, weight: .bold))
                        .underline()
                        .foregroundStyle(Color.nobleMuted)
                }
                .buttonStyle(.plain)
            }
            .sheet(isPresented: self.$showIdentifySheet) {
                IdentifyCardView(entity: entity)
                    .presentationBackground(Color.nobleBlack)
            }
        }
    }

    /// S4 foil presets — pick a finish and the 3D material answers live.
    private func finishPicker(_ entity: CardEntity) -> some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            EyebrowText("FINISH", color: .nobleMuted)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Spacing.s) {
                    ForEach(CardFinish.allCases, id: \.self) { finish in
                        Button {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            entity.finish = finish
                            try? CardStore.context.save()
                        } label: {
                            NoblePill(
                                finish.displayName,
                                style: entity.finish == finish ? .filledOrange : .outlined
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    /// Presentation preset — the captured card stays clean; this only changes
    /// the synthetic 3D holder wrapped around it.
    private func holderPicker(_ entity: CardEntity) -> some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            EyebrowText("PRESENTATION", color: .nobleMuted)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Spacing.s) {
                    ForEach(HolderType.allCases, id: \.self) { holder in
                        Button {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            entity.holderType = holder
                            try? CardStore.context.save()
                        } label: {
                            NoblePill(
                                holder.pillLabel,
                                style: entity.holderType == holder ? .filledOrange : .outlined
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    /// D4 made visible: while identification/pricing aren't wired (S5–S6),
    /// say so — never a number without a source.
    private var pricingPlaceholder: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            EyebrowText("MARKET VALUE", color: .nobleMuted)
            Text(
                "Not priced yet. Identification and transparent comps arrive with the next update — Noble never shows a value without showing where it came from."
            )
            .font(.inter(14, weight: .regular))
            .foregroundStyle(Color.nobleMuted)
            .lineSpacing(3)
            .padding(Spacing.l)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.nobleSurface)
            .clipShape(RoundedRectangle(cornerRadius: Radius.card))
        }
    }

    private var playerNameStack: some View {
        let name = self.entity?.displayPlayerName ?? self.card.playerName
        let words = name.split(separator: " ").map { String($0).uppercased() }
        return VStack(alignment: .leading, spacing: -10) {
            ForEach(Array(words.enumerated()), id: \.offset) { _, word in
                DisplayText(word, size: 64)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var pillsRow: some View {
        if let entity {
            HStack(spacing: Spacing.s) {
                NoblePill(entity.holderType.pillLabel, style: .filledOrange)
                NoblePill("3D SCAN", style: .filledYellow)
                if entity.qualityState == .needsRetake || entity.usedCropFallback {
                    NoblePill("RECAPTURE SUGGESTED", style: .outlined)
                } else if entity.qualityState == .needsRescue {
                    NoblePill("REVIEW CROP", style: .outlined)
                }
            }
        } else {
            HStack(spacing: Spacing.s) {
                if let grade = card.grade {
                    NoblePill(grade, style: .filledOrange)
                }
                NoblePill("ROOKIE", style: .filledYellow)
                NoblePill("MINT", style: .outlined)
            }
        }
    }

    private var stats: some View {
        StatBlock(items: self.entity.map(self.entityStats) ?? self.mockStats)
    }

    private var mockStats: [StatItem] {
        [
            StatItem("EST. VALUE", "$\(self.formatPrice(self.card.estimatedValue))"),
            StatItem(
                "30-DAY",
                self.formatTrend(self.card.trend30d),
                color: self.card.trend30d >= 0 ? .nobleSuccess : .nobleLive
            ),
            StatItem("GRADE", self.card.grade ?? "—")
        ]
    }

    private func entityStats(_ entity: CardEntity) -> [StatItem] {
        let formatter = DateFormatter()
        formatter.dateFormat = "MMM d"
        return [
            StatItem("EST. VALUE", "—", color: .nobleMuted),
            StatItem("SIDES", entity.rectifiedBackPath == nil ? "FRONT" : "BOTH"),
            StatItem("SCANNED", formatter.string(from: entity.createdAt))
        ]
    }

    private func story(note: String) -> some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            EyebrowText("YOUR STORY", color: .nobleMuted)
            Text(note)
                .font(.inter(15, weight: .regular))
                .foregroundStyle(.white)
                .lineSpacing(4)
                .padding(Spacing.l)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.nobleSurface)
                .clipShape(RoundedRectangle(cornerRadius: Radius.card))
        }
    }

    private var comments: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            EyebrowText("COMMENTS", color: .nobleMuted)
            ForEach(MockDataProvider.comments(for: self.card.id).prefix(3)) { comment in
                HStack(alignment: .top, spacing: Spacing.s) {
                    Text(comment.authorHandle)
                        .font(.inter(14, weight: .black))
                        .foregroundStyle(Color.nobleOrange)
                    Text(comment.body)
                        .font(.inter(14, weight: .regular))
                        .foregroundStyle(.white)
                    Spacer()
                }
            }
            Text("View all comments")
                .font(.inter(13, weight: .medium))
                .foregroundStyle(Color.nobleMuted)
                .underline()
        }
        .padding(.top, Spacing.s)
    }

    // MARK: — Floating Liquid Glass action bar

    private var actionBar: some View {
        GlassEffectContainer(spacing: Spacing.s) {
            HStack(spacing: Spacing.s) {
                Button {} label: {
                    Text(self.entity == nil ? "PLACE BID" : "SHOWCASE")
                        .font(.inter(14, weight: .black))
                        .tracking(1.5)
                        .textCase(.uppercase)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .tint(.nobleOrange)
                .controlSize(.large)

                Button {} label: {
                    Image(systemName: "square.and.arrow.up")
                        .font(.system(size: 17, weight: .black))
                }
                .buttonStyle(.glass)
                .tint(.nobleOrange)
                .controlSize(.large)
            }
        }
        .padding(.horizontal, Spacing.l)
        .padding(.bottom, Spacing.s)
    }

    // MARK: — Formatters

    private func formatPrice(_ value: Decimal) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.locale = Locale(identifier: "en_US")
        formatter.minimumFractionDigits = 0
        formatter.maximumFractionDigits = 0
        return formatter.string(from: value as NSDecimalNumber) ?? "0"
    }

    private func formatTrend(_ value: Double) -> String {
        let arrow = value >= 0 ? "▲" : "▼"
        return "\(arrow) \(String(format: "%.1f", abs(value) * 100))%"
    }
}

#Preview {
    NavigationStack {
        CardDetailView(card: MockDataProvider.cards[0])
    }
}
