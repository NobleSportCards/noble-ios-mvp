import SwiftUI
import WebKit

/// Everything the 3D viewer needs, decoupled from where it came from
/// (mock content or the user's real collection).
struct ViewerPayload {
    let frontJPEG: Data?
    let backJPEG: Data?
    let holderType: HolderType
    let finish: CardFinish
    let accentHex: UInt32
    let playerName: String
    let cardNumber: String
    /// Bundled mock assets ship horizontally pre-flipped backs (legacy
    /// scraper output); live captures don't.
    let backPreflipped: Bool
    /// Background-free RGBA cutouts (PNG) + estimated corner radius. When a
    /// front cutout is present the viewer renders a rounded, transparent
    /// silhouette; otherwise it falls back to the opaque rectified image.
    let frontCutoutPNG: Data?
    let backCutoutPNG: Data?
    let cornerRadiusFraction: Double

    /// Mock content: bundled slab photography (front + `_back` asset).
    init(mock card: CardMock) {
        func jpegData(forAsset name: String?) -> Data? {
            guard let name, let image = UIImage(named: name) else { return nil }
            return image.jpegData(compressionQuality: 0.85)
        }

        if let captured = card.capturedImageData, !captured.isEmpty {
            // Legacy captured mocks (pre-S2 flow) — front only.
            self.frontJPEG = captured
            self.backJPEG = nil
        } else {
            self.frontJPEG = jpegData(forAsset: card.imageAssetName)
            self.backJPEG = jpegData(forAsset: card.imageAssetName.map { "\($0)_back" })
        }
        self.holderType = .gradedSlab
        self.finish = Self.finish(forMockStyle: card.style)
        self.accentHex = card.imageColorHex
        self.playerName = card.playerName
        self.cardNumber = card.cardNumber
        self.backPreflipped = true
        // Showcase content keeps the legacy opaque BoxGeometry look.
        self.frontCutoutPNG = nil
        self.backCutoutPNG = nil
        self.cornerRadiusFraction = 0
    }

    /// Mock cards inherit a finish from their art style, so the showcase
    /// content benefits from the S4 materials too.
    private static func finish(forMockStyle style: CardArtStyle) -> CardFinish {
        switch style {
        case .chrome: .chrome
        case .prizm: .prizm
        case .optic: .refractor
        case .vintage: .base
        case .pokemonHolo: .holo
        }
    }

    /// Real collection: rectified captures + the holder the user picked.
    @MainActor
    init(entity: CardEntity) {
        self.frontJPEG = CardStore.loadImageData(relativePath: entity.rectifiedFrontPath)
        self.backJPEG = CardStore.loadImageData(relativePath: entity.rectifiedBackPath)
        self.holderType = entity.holderType
        self.finish = entity.finish
        self.accentHex = 0xFF4F1F
        self.playerName = entity.displayPlayerName
        self.cardNumber = entity.cardNumber ?? "—"
        self.backPreflipped = false
        self.frontCutoutPNG = CardStore.loadImageData(relativePath: entity.cutoutFrontPath)
        self.backCutoutPNG = CardStore.loadImageData(relativePath: entity.cutoutBackPath)
        self.cornerRadiusFraction = entity.cornerRadiusFraction
    }
}

/// The interactive card viewer (Three.js r160 bundled offline in a
/// WKWebView — D1). One instance max, detail screen only (CLAUDE.md).
struct CardViewerView: View {
    let payload: ViewerPayload

    @State private var isReady = false

    init(payload: ViewerPayload) {
        self.payload = payload
    }

    init(card: CardMock) {
        self.init(payload: ViewerPayload(mock: card))
    }

    var body: some View {
        ZStack {
            if !self.isReady {
                LoadingPlaceholder()
                    .transition(.opacity)
            }

            ThreeViewerWebView(payload: self.payload)
                .opacity(self.isReady ? 1 : 0)
        }
        .task {
            self.isReady = false
            try? await Task.sleep(for: .milliseconds(950))
            withAnimation(.smooth(duration: 0.45)) {
                self.isReady = true
            }
        }
    }
}

// MARK: — Loading placeholder

private struct LoadingPlaceholder: View {
    @State private var pulse = false

    var body: some View {
        ZStack {
            Color.nobleBlack

            AsteriskMark(size: 28, color: .nobleOrange)
                .opacity(self.pulse ? 0.95 : 0.45)
                .scaleEffect(self.pulse ? 1.0 : 0.85)
                .rotationEffect(.degrees(self.pulse ? 0 : -22))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            withAnimation(.easeInOut(duration: 0.95).repeatForever(autoreverses: true)) {
                self.pulse = true
            }
        }
    }
}

// MARK: — WebView wrapper

private struct ThreeViewerWebView: UIViewRepresentable {
    let payload: ViewerPayload

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.allowsLinkPreview = false
        webView.scrollView.isScrollEnabled = false
        webView.scrollView.bounces = false
        webView.scrollView.backgroundColor = .clear
        webView.scrollView.delaysContentTouches = false
        webView.scrollView.pinchGestureRecognizer?.isEnabled = false
        webView.navigationDelegate = context.coordinator

        self.loadHTML(into: webView)
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {}

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        coordinator.gyro.stop()
    }

    private func loadHTML(into webView: WKWebView) {
        guard
            let htmlURL = Bundle.main.url(forResource: "viewer", withExtension: "html"),
            let template = try? String(contentsOf: htmlURL, encoding: .utf8),
            let threeURL = Bundle.main.url(forResource: "three.min", withExtension: "js"),
            let threeJS = try? String(contentsOf: threeURL, encoding: .utf8)
        else {
            assertionFailure("viewer.html / three.min.js missing from bundle")
            return
        }

        func dataURL(_ data: Data?) -> String {
            guard let data, !data.isEmpty else { return "" }
            return "data:image/jpeg;base64,\(data.base64EncodedString())"
        }

        func pngDataURL(_ data: Data?) -> String {
            guard let data, !data.isEmpty else { return "" }
            return "data:image/png;base64,\(data.base64EncodedString())"
        }

        let colorHex = String(format: "%06X", payload.accentHex)

        let html = template
            .replacingOccurrences(of: "{{THREE_JS}}", with: threeJS)
            .replacingOccurrences(of: "{{COLOR}}", with: colorHex)
            .replacingOccurrences(of: "{{PLAYER}}", with: self.payload.playerName)
            .replacingOccurrences(of: "{{NUMBER}}", with: self.payload.cardNumber)
            .replacingOccurrences(of: "{{HOLDER}}", with: self.payload.holderType.rawValue)
            .replacingOccurrences(of: "{{FINISH}}", with: self.payload.finish.rawValue)
            .replacingOccurrences(of: "{{BACK_PREFLIPPED}}", with: self.payload.backPreflipped ? "true" : "false")
            .replacingOccurrences(of: "{{IMAGE_URL}}", with: dataURL(self.payload.frontJPEG))
            .replacingOccurrences(of: "{{BACK_IMAGE_URL}}", with: dataURL(self.payload.backJPEG))
            .replacingOccurrences(of: "{{FRONT_CUTOUT_URL}}", with: pngDataURL(self.payload.frontCutoutPNG))
            .replacingOccurrences(of: "{{BACK_CUTOUT_URL}}", with: pngDataURL(self.payload.backCutoutPNG))
            .replacingOccurrences(of: "{{CORNER_R}}", with: String(format: "%.4f", self.payload.cornerRadiusFraction))

        webView.loadHTMLString(html, baseURL: nil)
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        let gyro = GyroBridge()

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            self.gyro.start(webView: webView)
        }
    }
}
