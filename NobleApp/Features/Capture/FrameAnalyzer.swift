import AVFoundation
import CoreVideo
import Foundation

/// Real-time, low-cost analysis for the Pro guided capture mode. It runs on the
/// camera analysis queue and emits plain value types back to the main actor.
final class FrameAnalyzer: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    private let detector = RectangleDetector()
    private let gate = CaptureQualityGate()
    private var tracker = QuadStabilityTracker(requiredFrames: 8, driftThreshold: 0.015)
    private let onAnalysis: (LiveCaptureAnalysis) -> Void
    private var frameIndex = 0

    init(onAnalysis: @escaping (LiveCaptureAnalysis) -> Void) {
        self.onAnalysis = onAnalysis
    }

    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        self.frameIndex += 1
        // ~15fps analysis when the camera delivers 30fps. Detection is cheap,
        // but Vision every single frame is wasteful and hurts thermal headroom.
        guard self.frameIndex.isMultiple(of: 2),
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer)
        else { return }

        let detection = self.detector.detect(in: pixelBuffer)
        self.tracker.update(with: detection.quad)
        let displayQuad = self.tracker.displayQuad
        let report = self.gate.evaluateReport(
            pixelBuffer: pixelBuffer,
            quad: displayQuad,
            confidence: detection.confidence
        )
        let analysis = LiveCaptureAnalysis(
            quad: displayQuad,
            imageSize: detection.imageSize,
            report: report,
            stableProgress: self.tracker.progress,
            isStable: self.tracker.isStable
        )
        self.onAnalysis(analysis)
    }
}
