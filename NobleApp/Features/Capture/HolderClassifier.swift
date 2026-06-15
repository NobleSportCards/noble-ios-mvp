import CoreImage
import UIKit
import Vision

/// Heuristic holder suggestion from the RECTIFIED front texture (S3 v1 —
/// no ML). The user always confirms in the holder picker; this only
/// preselects. Signals:
///   1. Label band — graded slabs have a bright, low-variance band across
///      the top ~12–22% (the PSA/BGS label window).
///   2. Aspect — a slab face (card + label) is distinctly taller (~0.59)
///      than a bare card (0.714).
///   3. Inner rectangle — a card-in-case shows a second rectangle inset
///      within the face (case lip / card edge inside a one-touch).
enum HolderClassifier {
    struct Suggestion: Equatable {
        let holder: HolderType
        let confidence: Double // 0…1, heuristic
    }

    static func suggest(rectifiedFront image: UIImage) -> Suggestion {
        guard let normalized = image.normalizedUp(), let cg = normalized.cgImage else {
            return Suggestion(holder: .raw, confidence: 0.2)
        }

        let aspect = CGFloat(cg.width) / CGFloat(cg.height)
        let gray = self.downsampledGray(cg, maxWidth: 96)

        var slabScore = 0.0
        var caseScore = 0.0

        // Signal 1 — label band.
        if let gray, hasLabelBand(gray: gray.pixels, width: gray.width, height: gray.height) {
            slabScore += 0.5
        }

        // Signal 2 — aspect. Slab faces (incl. label) sit well under 0.66.
        if aspect < 0.66 {
            slabScore += 0.35
        } else if aspect > 0.69 {
            slabScore -= 0.2
        }

        // Signal 3 — inner rectangle (case lip) on the rectified face.
        if self.hasInnerRectangle(cg) {
            caseScore += 0.45
        }

        if slabScore >= 0.5 {
            return Suggestion(holder: .gradedSlab, confidence: min(0.95, 0.5 + slabScore / 2))
        }
        if caseScore >= 0.4 {
            // Can't reliably tell one-touch from toploader optically yet —
            // suggest one-touch (more common for showcased cards).
            return Suggestion(holder: .oneTouch, confidence: 0.55)
        }
        return Suggestion(holder: .raw, confidence: 0.6)
    }

    // MARK: — Signals (pure math is internal for tests)

    /// A label band = some horizontal strip in the top quarter whose mean
    /// luminance is far above the face below it AND whose variance is low
    /// (white label paper with sparse text).
    static func hasLabelBand(gray: [UInt8], width: Int, height: Int) -> Bool {
        guard width > 8, height > 16, gray.count >= width * height else { return false }

        func rowMean(_ y: Int) -> Double {
            let row = y * width
            var sum = 0
            for x in 0 ..< width {
                sum += Int(gray[row + x])
            }
            return Double(sum) / Double(width)
        }

        // Mean luminance of the lower 60% (the card art region).
        var bodySum = 0.0
        var bodyRows = 0
        for y in Int(Double(height) * 0.4) ..< height {
            bodySum += rowMean(y)
            bodyRows += 1
        }
        guard bodyRows > 0 else { return false }
        let bodyMean = bodySum / Double(bodyRows)

        // Look for a ≥6%-tall contiguous bright run within the top 25%.
        let bandThreshold = max(150.0, bodyMean + 40)
        var run = 0
        let topLimit = Int(Double(height) * 0.25)
        let neededRun = max(2, Int(Double(height) * 0.06))
        for y in 0 ..< topLimit {
            if rowMean(y) >= bandThreshold {
                run += 1
                if run >= neededRun { return true }
            } else {
                run = 0
            }
        }
        return false
    }

    /// Looks for a second, inset rectangle on the rectified face (case lip).
    private static func hasInnerRectangle(_ cg: CGImage) -> Bool {
        self.innerCardRect(cg) != nil
    }

    /// The inset card-face rectangle inside a holder (case lip / card edge),
    /// in NORMALIZED top-left coordinates — reused to crop the holder/label
    /// band before identification (independent of holder format). nil when
    /// the face already fills the frame (a raw card).
    static func innerCardRect(_ cg: CGImage) -> CGRect? {
        let request = VNDetectRectanglesRequest()
        request.minimumAspectRatio = 0.55
        request.maximumAspectRatio = 0.85
        request.minimumSize = 0.5
        request.minimumConfidence = 0.5
        request.maximumObservations = 3
        request.quadratureTolerance = 12

        let handler = VNImageRequestHandler(cgImage: cg, orientation: .up)
        guard (try? handler.perform([request])) != nil,
              let results = request.results, !results.isEmpty else { return nil }

        // Largest inset rectangle that is a meaningful sub-region of the face
        // (the card inside the case), not the whole frame.
        let inset = results
            .filter { obs in
                let area = obs.boundingBox.width * obs.boundingBox.height
                return area > 0.5 && area < 0.93
            }
            .max { lhs, rhs in
                (lhs.boundingBox.width * lhs.boundingBox.height)
                    < (rhs.boundingBox.width * rhs.boundingBox.height)
            }
        guard let inset else { return nil }

        // VNRectangleObservation.boundingBox is normalized bottom-left.
        let bb = inset.boundingBox
        return CGRect(x: bb.minX, y: 1 - bb.maxY, width: bb.width, height: bb.height)
    }

    // MARK: — Helpers

    private static func downsampledGray(
        _ cg: CGImage,
        maxWidth: Int
    ) -> (pixels: [UInt8], width: Int, height: Int)? {
        let scale = CGFloat(maxWidth) / CGFloat(cg.width)
        let w = maxWidth
        let h = max(8, Int(CGFloat(cg.height) * scale))

        var pixels = [UInt8](repeating: 0, count: w * h)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        guard let context = CGContext(
            data: &pixels,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return nil }

        context.interpolationQuality = .low
        // CGContext.draw of a CGImage yields top-first rows in memory —
        // row 0 of `pixels` is the TOP of the image (no flip needed).
        context.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        return (pixels, w, h)
    }
}
