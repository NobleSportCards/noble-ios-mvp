import CoreImage
import UIKit
import Vision

/// Foreground segmentation (iOS 17+ `VNGenerateForegroundInstanceMaskRequest`)
/// used when rectangle detection fails: instead of a blind center crop, we
/// crop to the bounding box of whatever the system considers the salient
/// foreground object — usually the card/slab held over the table.
enum SegmentationService {
    /// Returns the foreground bounding box in NORMALIZED top-left-origin
    /// coordinates, or nil when no confident instance is found.
    static func foregroundBoundingBox(in cgImage: CGImage) -> CGRect? {
        let request = VNGenerateForegroundInstanceMaskRequest()
        let handler = VNImageRequestHandler(cgImage: cgImage, orientation: .up)
        guard (try? handler.perform([request])) != nil,
              let observation = request.results?.first,
              !observation.allInstances.isEmpty
        else { return nil }

        guard let maskBuffer = try? observation.generateScaledMaskForImage(
            forInstances: observation.allInstances,
            from: handler
        ) else { return nil }

        return self.boundingBox(ofMask: maskBuffer)
    }

    /// Scans a (Float32, single-channel) mask pixel buffer on a coarse grid
    /// and returns the normalized bbox of pixels above threshold.
    private static func boundingBox(ofMask buffer: CVPixelBuffer, threshold: Float = 0.5) -> CGRect? {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }

        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        guard width > 0, height > 0,
              let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)

        // Sample every Nth pixel — a bbox doesn't need per-pixel precision.
        let step = max(1, min(width, height) / 256)

        var minX = Int.max, maxX = Int.min, minY = Int.max, maxY = Int.min
        var hits = 0

        for y in stride(from: 0, to: height, by: step) {
            let row = base.advanced(by: y * bytesPerRow)
                .assumingMemoryBound(to: Float32.self)
            for x in stride(from: 0, to: width, by: step) {
                if row[x] >= threshold {
                    hits += 1
                    if x < minX { minX = x }
                    if x > maxX { maxX = x }
                    if y < minY { minY = y }
                    if y > maxY { maxY = y }
                }
            }
        }

        // Demand a meaningful foreground (≥2% of sampled area) to avoid
        // cropping to noise.
        let sampled = (width / step) * (height / step)
        guard hits > max(8, sampled / 50), maxX > minX, maxY > minY else { return nil }

        return CGRect(
            x: CGFloat(minX) / CGFloat(width),
            y: CGFloat(minY) / CGFloat(height),
            width: CGFloat(maxX - minX) / CGFloat(width),
            height: CGFloat(maxY - minY) / CGFloat(height)
        )
    }
}
