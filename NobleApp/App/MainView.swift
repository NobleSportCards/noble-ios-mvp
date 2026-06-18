import SwiftUI
import UIKit

struct MainView: View {
    @State private var selectedTab: MainTab = MainView.initialTab()
    @State private var showCamera = false
    @State private var captureResult: CaptureResult?
    @State private var scannedEntity: CardEntity?
    /// Staged across cover transitions so each handoff (camera → processing,
    /// processing → detail) happens after the previous cover fully dismisses
    /// — never two full-screen covers animating at once, and no timers.
    @State private var pendingCapture: CaptureResult?
    @State private var pendingScanned: CardEntity?
    @State private var reopenCameraAfterProcessing = false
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
            // gone (avoids two covers transitioning simultaneously).
            if let pending = self.pendingCapture {
                self.pendingCapture = nil
                self.captureResult = pending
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
        // `item:` binds the processing screen's identity to this capture, so
        // a parent state change can no longer re-mount it and re-fire its
        // save pipeline (the duplicate-card bug). Completion stages the new
        // entity and dismisses; the detail sheet opens from onDismiss.
        .fullScreenCover(item: self.$captureResult, onDismiss: {
            if let entity = self.pendingScanned {
                self.pendingScanned = nil
                self.scannedEntity = entity
            } else if self.reopenCameraAfterProcessing {
                self.reopenCameraAfterProcessing = false
                self.showCamera = true
            }
        }) { result in
            ProcessingView(
                result: result,
                onComplete: { entity in
                    self.pendingScanned = entity
                    self.captureResult = nil
                },
                onRetake: {
                    self.reopenCameraAfterProcessing = true
                    self.captureResult = nil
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
        .task {
            if let hard = self.launchArgs.first(where: { $0.hasPrefix("--mock-hard-") }) {
                // Device validation: real "hard" captures → REAL pipeline.
                try? await Task.sleep(for: .milliseconds(300))
                let index = Int(hard.dropFirst("--mock-hard-".count)) ?? 1
                self.captureResult = CaptureResult.mockHard(index: index)
            } else if self.launchArgs.contains("--mock-capture") {
                // Simulator validation: bundled photos → REAL pipeline.
                try? await Task.sleep(for: .milliseconds(300))
                self.captureResult = CaptureResult.mockFromBundle()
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
}

#Preview {
    MainView()
}
