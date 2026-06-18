@testable import Noble
import XCTest
import UIKit

final class CloudCardProcessingServiceTests: XCTestCase {
    override func tearDown() {
        CloudURLProtocolMock.handler = nil
        super.tearDown()
    }

    func testCloudServiceSendsCaptureAndDecodesProcessedAsset() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CloudURLProtocolMock.self]
        let session = URLSession(configuration: configuration)
        let endpoint = URL(string: "https://noble.test/v1/card-processing/process")!
        let service = CloudCardProcessingService(endpoint: endpoint, apiKey: "unit-key", session: session)

        let frame = Self.makeImage(color: .systemGreen, size: CGSize(width: 64, height: 92))
        let capture = CaptureResult(
            frontFrames: [frame, frame],
            frontQuadHint: nil,
            backFrames: nil,
            backQuadHint: nil,
            holderType: .raw
        )

        let rectified = Self.makeImage(color: .systemOrange, size: CGSize(width: 1503, height: 2100))
        let cutout = Self.makeImage(color: .systemOrange, size: CGSize(width: 1503, height: 2100), opaque: false)
        let rectifiedBase64 = try XCTUnwrap(rectified.jpegData(compressionQuality: 0.9)?.base64EncodedString())
        let cutoutBase64 = try XCTUnwrap(cutout.pngData()?.base64EncodedString())

        CloudURLProtocolMock.handler = { request in
            XCTAssertEqual(request.url, endpoint)
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer unit-key")
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Noble-Client"), "noble-ios-mvp")

            let body = try XCTUnwrap(request.bodyDataForTesting())
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            XCTAssertEqual(json["captureMode"] as? String, CaptureMode.frontOnly.rawValue)
            let front = try XCTUnwrap(json["front"] as? [String: Any])
            let frames = try XCTUnwrap(front["framesJPEGBase64"] as? [String])
            XCTAssertEqual(frames.count, 2)

            let payload: [String: Any] = [
                "version": 1,
                "source": "unit-test",
                "front": [
                    "side": "FRONT",
                    "originalJPEGBase64": rectifiedBase64,
                    "rectifiedJPEGBase64": rectifiedBase64,
                    "cutoutPNGBase64": cutoutBase64,
                    "report": Self.reportPayload(candidateSource: "cloud/unit")
                ],
                "back": NSNull(),
                "diagnostic": ["provider": "unit"]
            ]
            let data = try JSONSerialization.data(withJSONObject: payload)
            let response = HTTPURLResponse(
                url: endpoint,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, data)
        }

        let asset = try await service.process(capture)

        XCTAssertEqual(asset.frontReport.candidateSource, "cloud/unit")
        XCTAssertEqual(asset.frontReport.acceptanceState, .accepted)
        XCTAssertNotNil(asset.cutoutFront)
        XCTAssertNil(asset.backReport)
    }

    func testConfiguredIgnoresUnresolvedBuildSettings() {
        let bundle = CloudConfigBundle(values: [
            "NobleCloudProcessingURL": "$(NOBLE_CLOUD_PROCESSING_URL)",
            "NobleCloudProcessingAPIKey": "$(NOBLE_CLOUD_PROCESSING_API_KEY)"
        ])

        XCTAssertNil(CloudCardProcessingService.configured(bundle: bundle))
    }

    func testCloudServiceSendsManualQuadHintSeparatelyFromLiveHint() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CloudURLProtocolMock.self]
        let session = URLSession(configuration: configuration)
        let endpoint = URL(string: "https://noble.test/v1/card-processing/process")!
        let service = CloudCardProcessingService(endpoint: endpoint, session: session)

        let frame = Self.makeImage(color: .systemBlue, size: CGSize(width: 64, height: 92))
        let liveQuad = CardQuad(
            topLeft: CGPoint(x: 0.20, y: 0.12),
            topRight: CGPoint(x: 0.80, y: 0.12),
            bottomRight: CGPoint(x: 0.80, y: 0.88),
            bottomLeft: CGPoint(x: 0.20, y: 0.88)
        )
        let manualQuad = CardQuad(
            topLeft: CGPoint(x: 0.14, y: 0.08),
            topRight: CGPoint(x: 0.86, y: 0.09),
            bottomRight: CGPoint(x: 0.84, y: 0.93),
            bottomLeft: CGPoint(x: 0.13, y: 0.92)
        )
        let capture = CaptureResult(
            frontFrames: [frame],
            frontQuadHint: liveQuad,
            backFrames: nil,
            backQuadHint: nil,
            holderType: .raw,
            manualFrontQuadHint: manualQuad
        )
        let rectified = Self.makeImage(color: .systemOrange, size: CGSize(width: 1503, height: 2100))
        let rectifiedBase64 = try XCTUnwrap(rectified.jpegData(compressionQuality: 0.9)?.base64EncodedString())

        CloudURLProtocolMock.handler = { request in
            let body = try XCTUnwrap(request.bodyDataForTesting())
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            let front = try XCTUnwrap(json["front"] as? [String: Any])
            let live = try XCTUnwrap(front["liveQuadHint"] as? [String: Any])
            let manual = try XCTUnwrap(front["manualQuadHint"] as? [String: Any])
            let liveTopLeft = try XCTUnwrap(live["topLeft"] as? [Double])
            let manualTopLeft = try XCTUnwrap(manual["topLeft"] as? [Double])

            XCTAssertEqual(liveTopLeft[0], 0.20, accuracy: 0.0001)
            XCTAssertEqual(manualTopLeft[0], 0.14, accuracy: 0.0001)

            let payload: [String: Any] = [
                "version": 1,
                "source": "unit-test",
                "front": [
                    "side": "FRONT",
                    "rectifiedJPEGBase64": rectifiedBase64,
                    "report": Self.reportPayload(candidateSource: "cloud/manualOuterCard")
                ],
                "back": NSNull()
            ]
            let data = try JSONSerialization.data(withJSONObject: payload)
            let response = HTTPURLResponse(url: endpoint, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, data)
        }

        let asset = try await service.process(capture)
        XCTAssertEqual(asset.frontReport.candidateSource, "cloud/manualOuterCard")
    }

    private static func makeImage(color: UIColor, size: CGSize, opaque: Bool = true) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = opaque
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            color.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
    }

    private static func reportPayload(candidateSource: String) -> [String: Any] {
        [
            "usedCropFallback": false,
            "skewDegrees": 0,
            "cornerRadiusFraction": 0.052,
            "aspect": 63.0 / 88.0,
            "cutoutSucceeded": true,
            "fallbackReason": NSNull(),
            "candidateSource": candidateSource,
            "candidateScore": 0.94,
            "manualRescueRequired": false,
            "retakeReason": NSNull(),
            "textureWidth": 1503,
            "textureHeight": 2100,
            "borderLossPx": 0,
            "transparentBorderErrorPx": 0,
            "selectedFrameIndex": 0,
            "frameSharpness": 0.004,
            "homographyResidual": 0.01,
            "mergeUsed": false,
            "mergeRejectedFrameCount": 0,
            "edgePreservationScore": 0.99,
            "backgroundSliverScore": 0,
            "outerBoundaryConfidence": 0.94,
            "ghostingScore": 0,
            "edgeCompletenessScore": 0.99,
            "opaqueBackgroundPixelCount": 0,
            "rgbContaminationScore": 0,
            "alphaBBoxAspect": 63.0 / 88.0,
            "frontBackLeakScore": 0
        ]
    }
}

private final class CloudURLProtocolMock: URLProtocol {
    static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let handler = Self.handler else {
            self.client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }

        do {
            let (response, data) = try handler(self.request)
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            self.client?.urlProtocol(self, didLoad: data)
            self.client?.urlProtocolDidFinishLoading(self)
        } catch {
            self.client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private final class CloudConfigBundle: Bundle, @unchecked Sendable {
    private let values: [String: Any]

    init(values: [String: Any]) {
        self.values = values
        super.init()
    }

    override func object(forInfoDictionaryKey key: String) -> Any? {
        self.values[key]
    }
}

private extension URLRequest {
    func bodyDataForTesting() -> Data? {
        if let httpBody {
            return httpBody
        }
        guard let stream = httpBodyStream else {
            return nil
        }
        stream.open()
        defer { stream.close() }

        var data = Data()
        let bufferSize = 4096
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { buffer.deallocate() }

        while stream.hasBytesAvailable {
            let count = stream.read(buffer, maxLength: bufferSize)
            if count < 0 {
                return nil
            }
            if count == 0 {
                break
            }
            data.append(buffer, count: count)
        }
        return data
    }
}
