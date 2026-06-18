import Accelerate
import CoreImage
import CoreVideo
import Foundation

/// Real, per-frame quality checks replacing the old static pills.
/// Works on a small grayscale thumbnail (cheap: ~128×170 px) rendered
/// once per analyzed frame; all four gates read from it + quad geometry.
struct QualityVerdict: Equatable {
    var lighting = false
    var focus = false
    var angle = false
    var framing = false

    var allPass: Bool {
        self.lighting && self.focus && self.angle && self.framing
    }

    /// Most relevant user-facing hint for the first failing gate.
    var hint: String? {
        if !self.framing { return "MOVE CLOSER · FILL THE FRAME" }
        if !self.lighting { return "FIND BRIGHTER · EVEN LIGHT" }
        if !self.angle { return "HOLD PHONE FLAT OVER CARD" }
        if !self.focus { return "HOLD STEADY · FOCUSING" }
        return nil
    }
}

final class CaptureQualityGate {
    // Tunables — calibrated against the golden set as it grows (plan §7).
    private let minMeanLuma: Double = 0.22
    private let maxMeanLuma: Double = 0.88
    private let maxClippedFraction: Double = 0.06
    private let minSharpness: Double = 0.0010
    private let maxAngleDeviation: CGFloat = 10
    private let minFill: CGFloat = 0.18
    private let maxFill: CGFloat = 0.64

    private let ciContext = CIContext(options: [.cacheIntermediates: false])
    private let thumbWidth = 128

    func evaluate(pixelBuffer: CVPixelBuffer, quad: CardQuad?) -> QualityVerdict {
        let report = self.evaluateReport(pixelBuffer: pixelBuffer, quad: quad, confidence: 0)
        var verdict = QualityVerdict()
        verdict.angle = report.anglePass
        verdict.framing = report.framingPass
        verdict.lighting = report.lightingPass
        verdict.focus = report.focusPass
        return verdict
    }

    func evaluateReport(
        pixelBuffer: CVPixelBuffer,
        quad: CardQuad?,
        confidence: Float
    ) -> CaptureQualityReport {
        guard let quad else { return .empty }

        let angleDeviation = Double(quad.maxCornerAngleDeviation)
        let fill = Double(quad.fillFraction)

        guard let stats = grayStats(pixelBuffer: pixelBuffer, region: quad.boundingBox) else {
            return CaptureQualityReport(
                blurScore: 0,
                meanLuma: 0,
                clippedFraction: 1,
                glareRatio: 1,
                fillRatio: fill,
                angleDeviationDegrees: angleDeviation,
                cornerConfidence: Double(confidence),
                skewDegrees: angleDeviation,
                state: .searching
            )
        }

        var report = CaptureQualityReport(
            blurScore: stats.laplacianVariance,
            meanLuma: stats.mean,
            clippedFraction: stats.clippedFraction,
            glareRatio: stats.glareFraction,
            fillRatio: fill,
            angleDeviationDegrees: angleDeviation,
            cornerConfidence: Double(confidence),
            skewDegrees: angleDeviation,
            state: .searching
        )
        report.state = report.allLiveGatesPass ? .accepted : .searching
        return report
    }

    // MARK: — Grayscale stats

    struct GrayStats {
        let mean: Double
        let clippedFraction: Double
        let glareFraction: Double
        let laplacianVariance: Double
    }

    /// Renders `region` (normalized, top-left origin) of the buffer into a
    /// tiny gray bitmap and computes mean luma, highlight clipping and
    /// variance-of-Laplacian sharpness in one pass each.
    private func grayStats(pixelBuffer: CVPixelBuffer, region: CGRect) -> GrayStats? {
        let srcW = CGFloat(CVPixelBufferGetWidth(pixelBuffer))
        let srcH = CGFloat(CVPixelBufferGetHeight(pixelBuffer))
        guard srcW > 0, srcH > 0 else { return nil }

        // Clamp region and convert to CI coordinates (bottom-left origin).
        let clamped = region.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard clamped.width > 0.05, clamped.height > 0.05 else { return nil }
        let cropRect = CGRect(
            x: clamped.minX * srcW,
            y: (1 - clamped.maxY) * srcH,
            width: clamped.width * srcW,
            height: clamped.height * srcH
        )

        var image = CIImage(cvPixelBuffer: pixelBuffer).cropped(to: cropRect)
        let scale = CGFloat(thumbWidth) / cropRect.width
        image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))

        let outW = Int(cropRect.width * scale)
        let outH = Int(cropRect.height * scale)
        guard outW > 8, outH > 8 else { return nil }

        var pixels = [UInt8](repeating: 0, count: outW * outH)
        self.ciContext.render(
            image,
            toBitmap: &pixels,
            rowBytes: outW,
            bounds: CGRect(x: image.extent.minX, y: image.extent.minY, width: CGFloat(outW), height: CGFloat(outH)),
            format: .L8,
            colorSpace: CGColorSpaceCreateDeviceGray()
        )

        return Self.stats(gray: pixels, width: outW, height: outH)
    }

    /// Pure math on a gray byte buffer — exposed for unit testing.
    static func stats(gray: [UInt8], width: Int, height: Int) -> GrayStats? {
        guard width > 2, height > 2, gray.count >= width * height else { return nil }

        var sum = 0.0
        var clipped = 0
        var glare = 0
        for value in gray {
            sum += Double(value)
            if value >= 250 { clipped += 1 }
            if value >= 238 { glare += 1 }
        }
        let count = Double(width * height)
        let mean = (sum / count) / 255.0
        let clippedFraction = Double(clipped) / count
        let glareFraction = Double(glare) / count

        // Variance of the 4-neighbour Laplacian, on normalized values.
        var lapSum = 0.0
        var lapSqSum = 0.0
        var lapCount = 0.0
        for y in 1 ..< (height - 1) {
            let row = y * width
            for x in 1 ..< (width - 1) {
                let c = Double(gray[row + x])
                let lap = (4 * c
                    - Double(gray[row + x - 1])
                    - Double(gray[row + x + 1])
                    - Double(gray[row - width + x])
                    - Double(gray[row + width + x])) / 255.0
                lapSum += lap
                lapSqSum += lap * lap
                lapCount += 1
            }
        }
        guard lapCount > 0 else { return nil }
        let lapMean = lapSum / lapCount
        let variance = max(0, lapSqSum / lapCount - lapMean * lapMean)

        return GrayStats(
            mean: mean,
            clippedFraction: clippedFraction,
            glareFraction: glareFraction,
            laplacianVariance: variance
        )
    }
}
