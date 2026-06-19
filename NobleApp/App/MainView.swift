import SwiftUI
import UIKit

struct MainView: View {
    @StateObject private var scanProcessing = ScanProcessingCenter.shared
    @State private var selectedTab: MainTab = MainView.initialTab()
    @State private var showCamera = false
    @State private var showProcessing = false
    @State private var scannedEntity: CardEntity?
    /// Staged across cover transitions so each handoff (camera → processing,
    /// processing → detail) happens after the previous cover fully dismisses
    /// — never two full-screen covers animating at once, and no timers.
    @State private var pendingCapture: CaptureResult?
    @State private var showCardDetail: CardMock?
    @State private var showPortfolio = false
    @State private var showAuction: AuctionListing?
    @State private var showLive = false

    private let launchArgs = ProcessInfo.processInfo.arguments

    private static func initialTab() -> MainTab {
        let args = ProcessInfo.processInfo.arguments
        if args.contains("--tab-market") || args.contains("--tab-search") { return .market }
        if args.contains("--tab-activity") || args.contains("--tab-inbox") { return .activity }
        if args.contains("--tab-profile") { return .profile }
        return .home
    }

    var body: some View {
        TabView(selection: self.$selectedTab) {
            Tab(MainTab.home.title, systemImage: MainTab.home.systemImage, value: MainTab.home) {
                FeedView(onAddCard: { self.showCamera = true })
            }
            Tab(MainTab.market.title, systemImage: MainTab.market.systemImage, value: MainTab.market) {
                MarketplaceView()
            }
            Tab(MainTab.activity.title, systemImage: MainTab.activity.systemImage, value: MainTab.activity) {
                ActivityView(onAddCard: { self.showCamera = true })
            }
            Tab(MainTab.profile.title, systemImage: MainTab.profile.systemImage, value: MainTab.profile) {
                ProfileView()
            }
        }
        .tint(.white)
        .background(Color.nobleBlack)
        .animation(nil, value: self.selectedTab)
        .transaction(value: self.selectedTab) { txn in
            txn.animation = nil
        }
        .fullScreenCover(isPresented: self.$showCamera, onDismiss: {
            // Hand off to processing only once the camera cover is fully
            // gone. The work continues from the shared processing center, so
            // the user can keep browsing while the 3D assets are built.
            if let pending = self.pendingCapture {
                self.pendingCapture = nil
                self.scanProcessing.start(pending)
            }
        }) {
            CameraView(
                onCaptured: { result in
                    self.pendingCapture = result
                    self.showCamera = false
                },
                onDismiss: { self.showCamera = false }
            )
        }
        .fullScreenCover(isPresented: self.$showProcessing) {
            ProcessingView(
                center: self.scanProcessing,
                onComplete: { entity in
                    self.scannedEntity = entity
                    self.showProcessing = false
                    self.scanProcessing.clearCompleted()
                },
                onRetake: {
                    self.showProcessing = false
                    self.showCamera = true
                },
                onMinimize: {
                    self.showProcessing = false
                }
            )
        }
        .sheet(item: self.$showCardDetail) { card in
            NavigationStack {
                CardDetailView(card: card)
            }
            .presentationBackground(Color.nobleBlack)
        }
        .sheet(item: self.$scannedEntity) { entity in
            NavigationStack {
                CardDetailView(card: entity.makeDisplayMock(), entity: entity)
            }
            .presentationBackground(Color.nobleBlack)
        }
        .sheet(isPresented: self.$showPortfolio) {
            NavigationStack { PortfolioView() }
                .presentationBackground(Color.nobleBlack)
        }
        .sheet(item: self.$showAuction) { listing in
            NavigationStack {
                AuctionDetailView(listing: listing, onOpenLive: { self.showLive = true })
            }
            .presentationBackground(Color.nobleBlack)
        }
        .fullScreenCover(isPresented: self.$showLive) {
            LiveDropView(onClose: { self.showLive = false })
        }
        .overlay(alignment: .bottom) {
            if let info = self.scanProcessing.bannerInfo, !self.showProcessing {
                ScanProcessingStatusBanner(info: info) {
                    self.openProcessingStatus()
                }
                .padding(.horizontal, Spacing.l)
                .padding(.bottom, 86)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.25), value: self.scanProcessing.bannerInfo?.id)
        .task {
            if let hard = self.launchArgs.first(where: { $0.hasPrefix("--mock-hard-") }) {
                // Device validation: real "hard" captures → REAL pipeline.
                try? await Task.sleep(for: .milliseconds(300))
                let index = Int(hard.dropFirst("--mock-hard-".count)) ?? 1
                if let capture = CaptureResult.mockHard(index: index) {
                    self.scanProcessing.start(capture)
                    self.showProcessing = true
                }
            } else if self.launchArgs.contains("--mock-capture") {
                // Simulator validation: bundled photos → REAL pipeline.
                try? await Task.sleep(for: .milliseconds(300))
                if let capture = CaptureResult.mockFromBundle() {
                    self.scanProcessing.start(capture)
                    self.showProcessing = true
                }
            } else if self.launchArgs.contains("--show-card-detail") {
                try? await Task.sleep(for: .milliseconds(300))
                self.showCardDetail = MockDataProvider.cards[0]
            } else if self.launchArgs.contains("--show-camera") {
                try? await Task.sleep(for: .milliseconds(300))
                self.showCamera = true
            } else if self.launchArgs.contains("--show-portfolio") {
                try? await Task.sleep(for: .milliseconds(300))
                self.showPortfolio = true
            } else if self.launchArgs.contains("--show-auction") {
                try? await Task.sleep(for: .milliseconds(300))
                self.showAuction = AuctionMockProvider.marketListings[0]
            } else if self.launchArgs.contains("--show-live") {
                try? await Task.sleep(for: .milliseconds(300))
                self.showLive = true
            }
        }
    }

    private func openProcessingStatus() {
        if let entity = self.scanProcessing.completedEntity {
            self.scannedEntity = entity
            self.scanProcessing.clearCompleted()
        } else {
            self.showProcessing = true
        }
    }
}

private struct ScanProcessingStatusBanner: View {
    let info: ScanProcessingBannerInfo
    let onOpen: () -> Void

    var body: some View {
        Button(action: self.onOpen) {
            VStack(spacing: 10) {
                HStack(spacing: 12) {
                    Image(systemName: self.iconName)
                        .font(.system(size: 18, weight: .black))
                        .foregroundStyle(self.iconColor)
                        .frame(width: 26, height: 26)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(self.info.title)
                            .font(.inter(12, weight: .black))
                            .tracking(0.8)
                            .foregroundStyle(.white)
                            .lineLimit(1)

                        Text(self.info.detail)
                            .font(.inter(12, weight: .bold))
                            .foregroundStyle(Color.white.opacity(0.68))
                            .lineLimit(1)
                    }

                    Spacer()

                    Text(self.info.actionTitle)
                        .font(.inter(11, weight: .black))
                        .tracking(1.0)
                        .foregroundStyle(Color.nobleBlack)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(Color.nobleOrange)
                        .clipShape(Capsule())
                }

                GeometryReader { geometry in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.12))
                        Capsule()
                            .fill(Color.nobleOrange)
                            .frame(width: geometry.size.width * self.info.progress)
                    }
                }
                .frame(height: 3)
            }
            .padding(14)
            .background(Color.nobleSurface.opacity(0.98))
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(Color.white.opacity(0.10), lineWidth: 1)
            }
            .shadow(color: Color.black.opacity(0.28), radius: 24, y: 10)
        }
        .buttonStyle(.plain)
    }

    private var iconName: String {
        switch self.info.phase {
        case .processing, .saving:
            "cube.transparent"
        case .readyForReview:
            "checkmark.seal.fill"
        case .completed:
            "sparkles"
        case .failed:
            "exclamationmark.triangle.fill"
        }
    }

    private var iconColor: Color {
        switch self.info.phase {
        case .failed:
            .red
        default:
            .nobleOrange
        }
    }
}

#Preview {
    MainView()
}
