import Foundation
import UIKit

enum CloudCardProcessingError: Error, Equatable {
    case notConfigured
    case invalidImages
    case invalidResponse
    case serverRejected(String)
}

/// Client for Noble's cloud boundary reconstruction service.
///
/// The cloud path is intentionally asset-focused, not identity-focused: it only
/// selects frames, reconstructs the physical card boundary, returns rectified
/// textures/cutouts, and reports hard quality metrics. Metadata identification
/// remains out of scope for this service.
struct CloudCardProcessingService {
    private let endpoint: URL
    private let apiKey: String?
    private let session: URLSession
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    init(endpoint: URL, apiKey: String? = nil, session: URLSession = .shared) {
        self.endpoint = endpoint
        self.apiKey = apiKey?.isEmpty == true ? nil : apiKey
        self.session = session
    }

    static func configured(bundle: Bundle = .main, session: URLSession = .shared) -> CloudCardProcessingService? {
        guard let raw = bundle.object(forInfoDictionaryKey: "NobleCloudProcessingURL") as? String else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("$("), let url = URL(string: trimmed) else {
            return nil
        }
        let keyRaw = bundle.object(forInfoDictionaryKey: "NobleCloudProcessingAPIKey") as? String
        let key = keyRaw?.trimmingCharacters(in: .whitespacesAndNewlines)
        return CloudCardProcessingService(
            endpoint: url,
            apiKey: (key?.isEmpty == false && key?.hasPrefix("$(") == false) ? key : nil,
            session: session
        )
    }

    func process(_ capture: CaptureResult) async throws -> ProcessedCardAsset {
        let requestBody = try Self.makeRequest(from: capture)
        var request = URLRequest(url: self.endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("noble-ios-mvp", forHTTPHeaderField: "X-Noble-Client")
        if let apiKey {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = try self.encoder.encode(requestBody)

        let (data, response) = try await self.session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw CloudCardProcessingError.invalidResponse
        }
        guard (200 ... 299).contains(http.statusCode) else {
            let message = String(data: data.prefix(512), encoding: .utf8) ?? "HTTP \(http.statusCode)"
            throw CloudCardProcessingError.serverRejected(message)
        }

        let payload = try self.decoder.decode(CloudProcessResponse.self, from: data)
        return try payload.asset(for: capture)
    }

    private static func makeRequest(from capture: CaptureResult) throws -> CloudProcessRequest {
        let front = try self.sideRequest(
            capture.front,
            side: .front,
            liveQuadHint: capture.frontQuadHint,
            manualQuadHint: capture.frontManualQuadHint
        )
        let back = try capture.back.map {
            try self.sideRequest(
                $0,
                side: .back,
                liveQuadHint: $0.quadHint,
                manualQuadHint: capture.backManualQuadHint
            )
        }
        return CloudProcessRequest(
            version: 1,
            captureID: capture.id.uuidString,
            captureMode: capture.mode.rawValue,
            holderType: capture.holderType.rawValue,
            front: front,
            back: back,
            policy: CloudQualityPolicy()
        )
    }

    private static func sideRequest(
        _ output: CaptureSideOutput,
        side: CaptureSide,
        liveQuadHint: CardQuad?,
        manualQuadHint: CardQuad?
    ) throws -> CloudSideRequest {
        let frames = output.frames.prefix(5).compactMap { image -> String? in
            image.normalizedUp()?.jpegData(compressionQuality: 0.92)?.base64EncodedString()
        }
        guard !frames.isEmpty else { throw CloudCardProcessingError.invalidImages }
        return CloudSideRequest(
            side: side.rawValue,
            framesJPEGBase64: Array(frames),
            selectedFrameIndex: 0,
            liveQuadHint: liveQuadHint,
            manualQuadHint: manualQuadHint,
            videoFieldOfView: output.videoFieldOfView.map(Double.init),
            qualityReport: output.qualityReport
        )
    }
}

private struct CloudProcessRequest: Codable {
    let version: Int
    let captureID: String
    let captureMode: String
    let holderType: String
    let front: CloudSideRequest
    let back: CloudSideRequest?
    let policy: CloudQualityPolicy
}

private struct CloudSideRequest: Codable {
    let side: String
    let framesJPEGBase64: [String]
    let selectedFrameIndex: Int
    let liveQuadHint: CardQuad?
    let manualQuadHint: CardQuad?
    let videoFieldOfView: Double?
    let qualityReport: CaptureQualityReport
}

private struct CloudQualityPolicy: Codable {
    var outputHeight: Int = Int(PerspectiveRectifier.outputHeight)
    var canonicalAspect: Double = Double(PerspectiveRectifier.canonicalCardAspect)
    var maxAutoAcceptedSkewDegrees: Double = 0.75
    var maxRetakeSkewDegrees: Double = 2
    var maxRGBContaminationScore: Double = 0.035
    var minEdgeCompletenessScore: Double = 0.97
    var preserveCompleteOuterBorder: Bool = true
}

private struct CloudProcessResponse: Codable {
    let version: Int
    let source: String
    let front: CloudProcessedSide
    let back: CloudProcessedSide?
    let diagnostic: [String: String]?

    func asset(for capture: CaptureResult) throws -> ProcessedCardAsset {
        let frontAsset = try self.front.asset(
            fallback: capture.front,
            fallbackOriginal: capture.front.selectedFrame
        )
        let backAsset = try self.back?.asset(
            fallback: capture.back,
            fallbackOriginal: capture.back?.selectedFrame
        )
        let bundle = DiagnosticBundle(
            selectedFrameIndex: frontAsset.report.selectedFrameIndex,
            frontReport: frontAsset.report,
            backReport: backAsset?.report,
            createdAt: .now
        )
        return ProcessedCardAsset(
            originalFront: frontAsset.original,
            rectifiedFront: frontAsset.rectified,
            originalBack: backAsset?.original,
            rectifiedBack: backAsset?.rectified,
            cutoutFront: frontAsset.cutout,
            cutoutBack: backAsset?.cutout,
            cornerRadiusFraction: CGFloat(frontAsset.report.cornerRadiusFraction),
            frontReport: frontAsset.report,
            backReport: backAsset?.report,
            diagnosticBundle: bundle
        )
    }
}

private struct CloudProcessedSide: Codable {
    let side: String
    let originalJPEGBase64: String?
    let rectifiedJPEGBase64: String
    let cutoutPNGBase64: String?
    let report: ProcessingQualityReport

    func asset(fallback: CaptureSideOutput?, fallbackOriginal: UIImage?) throws -> SideAsset {
        guard let rectified = Self.image(from: self.rectifiedJPEGBase64) else {
            throw CloudCardProcessingError.invalidResponse
        }
        let original = self.originalJPEGBase64.flatMap(Self.image(from:))
            ?? fallbackOriginal?.normalizedUp()
            ?? fallback?.frames.first?.normalizedUp()
            ?? rectified
        return SideAsset(
            original: original,
            rectified: rectified,
            cutout: self.cutoutPNGBase64.flatMap(Self.image(from:)),
            report: self.report
        )
    }

    private static func image(from base64: String) -> UIImage? {
        guard let data = Data(base64Encoded: base64) else { return nil }
        return UIImage(data: data)?.normalizedUp()
    }
}

private struct SideAsset {
    let original: UIImage
    let rectified: UIImage
    let cutout: UIImage?
    let report: ProcessingQualityReport
}
