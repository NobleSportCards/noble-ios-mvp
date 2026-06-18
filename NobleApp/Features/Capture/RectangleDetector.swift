import CoreVideo
import Foundation
import Vision

/// Wraps `VNDetectRectanglesRequest` for live card detection plus a
/// stability tracker that decides when the quad has settled enough to
/// auto-capture. All methods are synchronous and expected to run on the
/// camera analysis queue — results are handed back as plain values.
final class RectangleDetector {
    struct Result {
        let quad: CardQuad?
        let imageSize: CGSize
        let confidence: Float
    }

    /// Cards are 2.5"×3.5" (0.714); PSA slabs ~0.716; toploaders ~0.745.
    /// Range is generous because perspective squeezes the apparent ratio.
    private let request: VNDetectRectanglesRequest = {
        let request = VNDetectRectanglesRequest()
        request.minimumAspectRatio = 0.55
        request.maximumAspectRatio = 0.85
        request.minimumSize = 0.25
        request.minimumConfidence = 0.6
        request.maximumObservations = 1
        request.quadratureTolerance = 20
        return request
    }()

    /// Detects the most prominent card-like rectangle in a pixel buffer.
    /// The buffer must already be upright (the video connection applies
    /// the 90° rotation) — orientation `.up` keeps Vision aligned with it.
    func detect(in pixelBuffer: CVPixelBuffer) -> Result {
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let size = CGSize(width: width, height: height)

        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: .up)
        do {
            try handler.perform([self.request])
        } catch {
            return Result(quad: nil, imageSize: size, confidence: 0)
        }

        guard let observation = request.results?.first else {
            return Result(quad: nil, imageSize: size, confidence: 0)
        }

        let quad = CardQuad(
            visionTopLeft: observation.topLeft,
            topRight: observation.topRight,
            bottomRight: observation.bottomRight,
            bottomLeft: observation.bottomLeft
        )
        return Result(quad: quad, imageSize: size, confidence: observation.confidence)
    }

    /// One-shot, higher-effort detection on a captured still (CGImage).
    func detect(in cgImage: CGImage) -> CardQuad? {
        let still = VNDetectRectanglesRequest()
        still.minimumAspectRatio = 0.55
        still.maximumAspectRatio = 0.85
        still.minimumSize = 0.2
        still.minimumConfidence = 0.5
        still.maximumObservations = 1
        still.quadratureTolerance = 25

        let handler = VNImageRequestHandler(cgImage: cgImage, orientation: .up)
        guard (try? handler.perform([still])) != nil,
              let observation = still.results?.first else { return nil }
        return CardQuad(
            visionTopLeft: observation.topLeft,
            topRight: observation.topRight,
            bottomRight: observation.bottomRight,
            bottomLeft: observation.bottomLeft
        )
    }

    /// ML document-edge detection on a still (Neural Engine). Far more
    /// robust than the rectangle detector to uneven lighting, busy
    /// backgrounds and slight tilt, and crucially it returns the document's
    /// OUTER boundary — so rounded card corners aren't cropped at the
    /// straight-edge tangents the way `VNDetectRectanglesRequest` does.
    /// Used as the PRIMARY still detector, with `detect(in:)` as fallback.
    func detectDocument(in cgImage: CGImage) -> CardQuad? {
        guard let observation = detectDocumentObservation(in: cgImage) else { return nil }
        return CardQuad(
            visionTopLeft: observation.topLeft,
            topRight: observation.topRight,
            bottomRight: observation.bottomRight,
            bottomLeft: observation.bottomLeft
        )
    }

    /// Same as `detectDocument` but returns the full observation, so the caller
    /// can read `globalSegmentationMask` for sub-pixel boundary refinement.
    func detectDocumentObservation(in cgImage: CGImage) -> VNRectangleObservation? {
        let request = VNDetectDocumentSegmentationRequest()
        let handler = VNImageRequestHandler(cgImage: cgImage, orientation: .up)
        guard (try? handler.perform([request])) != nil,
              let observation = request.results?.first,
              observation.confidence > 0.5
        else { return nil }
        return observation
    }
}

/// Tracks quad stability across analyzed frames: `isStable` becomes true
/// after `requiredFrames` consecutive detections whose mean corner drift
/// stays below `driftThreshold` (normalized units, ≈1.5% of frame).
struct QuadStabilityTracker {
    private(set) var stableFrameCount = 0
    private var lastQuad: CardQuad?
    private(set) var displayQuad: CardQuad?
    private var lostFrameCount = 0

    let requiredFrames: Int
    let driftThreshold: CGFloat
    let holdFrames: Int
    let smoothing: CGFloat

    init(
        requiredFrames: Int = 8,
        driftThreshold: CGFloat = 0.015,
        holdFrames: Int = 6,
        smoothing: CGFloat = 0.28
    ) {
        self.requiredFrames = requiredFrames
        self.driftThreshold = driftThreshold
        self.holdFrames = holdFrames
        self.smoothing = smoothing
    }

    var isStable: Bool {
        self.stableFrameCount >= self.requiredFrames
    }

    /// Progress toward stability (0…1) — drives the capture ring UI.
    var progress: Double {
        min(1, Double(self.stableFrameCount) / Double(self.requiredFrames))
    }

    mutating func update(with quad: CardQuad?) {
        guard let quad else {
            self.lostFrameCount += 1
            self.stableFrameCount = 0
            if self.lostFrameCount > self.holdFrames {
                self.reset()
            }
            return
        }
        self.lostFrameCount = 0
        if let last = lastQuad, last.meanCornerDistance(to: quad) <= driftThreshold {
            self.stableFrameCount += 1
        } else {
            self.stableFrameCount = 1
        }
        self.lastQuad = quad
        self.displayQuad = self.displayQuad.map { Self.interpolate(from: $0, to: quad, alpha: self.smoothing) } ?? quad
    }

    mutating func reset() {
        self.stableFrameCount = 0
        self.lastQuad = nil
        self.displayQuad = nil
        self.lostFrameCount = 0
    }

    private static func interpolate(from a: CardQuad, to b: CardQuad, alpha: CGFloat) -> CardQuad {
        func mix(_ p: CGPoint, _ q: CGPoint) -> CGPoint {
            CGPoint(x: p.x + (q.x - p.x) * alpha, y: p.y + (q.y - p.y) * alpha)
        }
        return CardQuad(
            topLeft: mix(a.topLeft, b.topLeft),
            topRight: mix(a.topRight, b.topRight),
            bottomRight: mix(a.bottomRight, b.bottomRight),
            bottomLeft: mix(a.bottomLeft, b.bottomLeft)
        )
    }
}
