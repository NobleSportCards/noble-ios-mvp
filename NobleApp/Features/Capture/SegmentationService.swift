import CoreImage
import UIKit
import Vision

/// Foreground segmentation (iOS 17+ `VNGenerateForegroundInstanceMaskRequest`)
/// used when rectangle detection fails: instead of a blind center crop, we
/// crop to the bounding box of whatever the system considers the salient
/// foreground object — usually the card/slab held over the table.
enum SegmentationService {
    struct ForegroundBoundary {
        let boundary: RefinedBoundary
        let boundingBox: CGRect
    }

    /// Returns a refined foreground boundary in normalized top-left-origin
    /// coordinates. This is a rescue/fallback signal, not production model
    /// authority: the foreground mask may include hands/sleeves, so the
    /// processing quality gate must still force review unless later passes
    /// prove a clean outer card.
    static func foregroundBoundary(in cgImage: CGImage) -> ForegroundBoundary? {
        guard let maskBuffer = self.foregroundMaskBuffer(in: cgImage),
              let (mask, width, height) = self.maskBytes(maskBuffer),
              self.hasMeaningfulForeground(mask: mask, width: width, height: height),
              let boundary = CardBoundaryRefiner.refine(mask: mask, width: width, height: height),
              let boundingBox = self.boundingBox(mask: mask, width: width, height: height)
        else { return nil }

        return ForegroundBoundary(boundary: boundary, boundingBox: boundingBox)
    }

    /// Returns the foreground bounding box in NORMALIZED top-left-origin
    /// coordinates, or nil when no confident instance is found.
    static func foregroundBoundingBox(in cgImage: CGImage) -> CGRect? {
        guard let maskBuffer = self.foregroundMaskBuffer(in: cgImage) else { return nil }
        return self.boundingBox(ofMask: maskBuffer)
    }

    private static func foregroundMaskBuffer(in cgImage: CGImage) -> CVPixelBuffer? {
        let request = VNGenerateForegroundInstanceMaskRequest()
        let handler = VNImageRequestHandler(cgImage: cgImage, orientation: .up)
        guard (try? handler.perform([request])) != nil,
              let observation = request.results?.first,
              !observation.allInstances.isEmpty
        else { return nil }

        return try? observation.generateScaledMaskForImage(
            forInstances: observation.allInstances,
            from: handler
        )
    }

    /// Scans a (Float32, single-channel) mask pixel buffer on a coarse grid
    /// and returns the normalized bbox of pixels above threshold.
    private static func boundingBox(ofMask buffer: CVPixelBuffer, threshold: Float = 0.5) -> CGRect? {
        guard let (mask, width, height) = self.maskBytes(buffer) else { return nil }
        return self.boundingBox(mask: mask, width: width, height: height, threshold: UInt8(threshold * 255))
    }

    private static func boundingBox(
        mask: [UInt8], width: Int, height: Int, threshold: UInt8 = 128
    ) -> CGRect? {
        guard width > 0, height > 0, mask.count >= width * height else { return nil }

        // Sample every Nth pixel — a bbox doesn't need per-pixel precision.
        let step = max(1, min(width, height) / 256)

        var minX = Int.max, maxX = Int.min, minY = Int.max, maxY = Int.min
        var hits = 0

        for y in stride(from: 0, to: height, by: step) {
            let row = y * width
            for x in stride(from: 0, to: width, by: step) where mask[row + x] >= threshold {
                hits += 1
                if x < minX { minX = x }
                if x > maxX { maxX = x }
                if y < minY { minY = y }
                if y > maxY { maxY = y }
            }
        }

        let sampled = (width / step) * (height / step)
        guard hits > max(8, sampled / 50), maxX > minX, maxY > minY else { return nil }

        return CGRect(
            x: CGFloat(minX) / CGFloat(width),
            y: CGFloat(minY) / CGFloat(height),
            width: CGFloat(maxX - minX) / CGFloat(width),
            height: CGFloat(maxY - minY) / CGFloat(height)
        )
    }

    private static func hasMeaningfulForeground(mask: [UInt8], width: Int, height: Int) -> Bool {
        guard width > 0, height > 0, mask.count >= width * height else { return false }
        let step = max(1, min(width, height) / 256)
        var hits = 0
        var sampled = 0
        for y in stride(from: 0, to: height, by: step) {
            let row = y * width
            for x in stride(from: 0, to: width, by: step) {
                sampled += 1
                if mask[row + x] >= 128 { hits += 1 }
            }
        }
        let fraction = Double(hits) / Double(max(1, sampled))
        return fraction >= 0.025 && fraction <= 0.94
    }

    private static func maskBytes(_ buffer: CVPixelBuffer) -> ([UInt8], Int, Int)? {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }

        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        guard width > 0, height > 0,
              let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        let format = CVPixelBufferGetPixelFormatType(buffer)
        var out = [UInt8](repeating: 0, count: width * height)

        switch format {
        case kCVPixelFormatType_OneComponent32Float:
            for y in 0 ..< height {
                let row = base.advanced(by: y * bytesPerRow).assumingMemoryBound(to: Float32.self)
                for x in 0 ..< width {
                    let value = row[x]
                    out[y * width + x] = value >= 1 ? 255 : (value <= 0 ? 0 : UInt8(value * 255))
                }
            }
        case kCVPixelFormatType_OneComponent8:
            for y in 0 ..< height {
                let row = base.advanced(by: y * bytesPerRow).assumingMemoryBound(to: UInt8.self)
                for x in 0 ..< width {
                    out[y * width + x] = row[x]
                }
            }
        default:
            return nil
        }
        return (out, width, height)
    }
}
