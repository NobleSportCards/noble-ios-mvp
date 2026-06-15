import CoreImage
import CoreImage.CIFilterBuiltins
import UIKit

/// Homomorphic flat-field lighting normalization for the rectified card
/// texture: estimates the low-frequency illumination (large blur of the luma)
/// and divides it out so the card lighting is HOMOGENEOUS, while preserving the
/// high-frequency art + colour. Flattens the shadow/brightness gradient that
/// the global white-balance/highlight passes leave untouched.
///
/// The 3D holographic shimmer is re-synthesized by the viewer's shader
/// (`CardFinish` → MeshPhysicalMaterial), NOT baked into this texture, so a
/// captured glare/shadow gradient is pure defect and removing it is a clean
/// win. Deterministic (fixed parameters, no auto-adjust) so the downstream
/// hash/cache stays stable. Self-limiting: skips when the lighting is already
/// even, and clamps the correction gain so it can never blow up noise.
enum LightingNormalizer {
    private static let ciContext = CIContext(options: [.cacheIntermediates: false])

    // Tunables (calibrate on the golden set / device).
    static let blurFraction: CGFloat = 0.18
    static let gradientSkipThreshold: CGFloat = 0.12 // (max−min)/mean of L̂
    static let gainClampLow: CGFloat = 0.55
    static let gainClampHigh: CGFloat = 1.85

    static func flatField(_ image: CIImage) -> CIImage {
        let extent = image.extent
        guard extent.width > 8, extent.height > 8 else { return image }
        let shortSide = min(extent.width, extent.height)

        // Luma (Rec.709) into all channels.
        let luma = CIFilter.colorMatrix()
        luma.inputImage = image
        let lumaVec = CIVector(x: 0.2126, y: 0.7152, z: 0.0722, w: 0)
        luma.rVector = lumaVec
        luma.gVector = lumaVec
        luma.bVector = lumaVec
        luma.aVector = CIVector(x: 0, y: 0, z: 0, w: 1)
        guard let lumaImage = luma.outputImage else { return image }

        // Illumination estimate L̂: big box blur → light gaussian (kills box
        // ringing / halos), on a clamped luma so the blur doesn't bleed in
        // dark off-image pixels at the border.
        let radius = max(40, min(220, shortSide * self.blurFraction))
        let box = CIFilter.boxBlur()
        box.inputImage = lumaImage.clampedToExtent()
        box.radius = Float(radius)
        guard let boxOut = box.outputImage?.cropped(to: extent) else { return image }
        let gauss = CIFilter.gaussianBlur()
        gauss.inputImage = boxOut.clampedToExtent()
        gauss.radius = Float(radius * 0.5)
        guard let illumination = gauss.outputImage?.cropped(to: extent) else { return image }

        // Mean + significance gate: leave an already-even card untouched.
        guard let stats = illuminationStats(illumination, extent: extent), stats.mean > 0.02 else {
            return image
        }
        if stats.rangeRatio < self.gradientSkipThreshold { return image }
        let meanL = stats.mean

        // Clamp L̂ so the division gain (meanL / L̂) stays in [low, high].
        let clamp = CIFilter.colorClamp()
        clamp.inputImage = illumination
        let lo = CGFloat(meanL / self.gainClampHigh)
        let hi = CGFloat(meanL / self.gainClampLow)
        clamp.minComponents = CIVector(x: lo, y: lo, z: lo, w: 0)
        clamp.maxComponents = CIVector(x: hi, y: hi, z: hi, w: 1)
        guard let illuminationClamped = clamp.outputImage else { return image }

        // result = image / L̂ (every channel divided by the SAME gray L̂ →
        // chroma preserved), then re-expose by meanL.
        let divide = CIFilter.divideBlendMode()
        divide.inputImage = illuminationClamped // blend = denominator
        divide.backgroundImage = image // base = numerator
        guard let divided = divide.outputImage else { return image }

        let reExpose = CIFilter.colorMatrix()
        reExpose.inputImage = divided
        reExpose.rVector = CIVector(x: meanL, y: 0, z: 0, w: 0)
        reExpose.gVector = CIVector(x: 0, y: meanL, z: 0, w: 0)
        reExpose.bVector = CIVector(x: 0, y: 0, z: meanL, w: 0)
        reExpose.aVector = CIVector(x: 0, y: 0, z: 0, w: 1)
        guard let exposed = reExpose.outputImage else { return image }

        let clampOut = CIFilter.colorClamp()
        clampOut.inputImage = exposed
        clampOut.minComponents = CIVector(x: 0, y: 0, z: 0, w: 0)
        clampOut.maxComponents = CIVector(x: 1, y: 1, z: 1, w: 1)
        return clampOut.outputImage?.cropped(to: extent) ?? image
    }

    /// (mean, (max−min)/mean) of the illumination estimate, in the LINEAR
    /// working space (RGBAf, colorSpace nil) so `meanL` matches the space the
    /// divide/clamp operate in. Drives the gate + the gain clamp deterministically.
    static func illuminationStats(_ illumination: CIImage, extent: CGRect) -> (mean: CGFloat, rangeRatio: CGFloat)? {
        let w = 64
        let h = max(8, Int(64 * extent.height / extent.width))
        let scaled = illumination.transformed(by: CGAffineTransform(
            scaleX: CGFloat(w) / extent.width, y: CGFloat(h) / extent.height
        ))
        var pixels = [Float](repeating: 0, count: w * h * 4)
        self.ciContext.render(
            scaled, toBitmap: &pixels, rowBytes: w * 16,
            bounds: CGRect(x: 0, y: 0, width: w, height: h),
            format: .RGBAf, colorSpace: nil
        )
        var mn = Float.greatestFiniteMagnitude, mx: Float = 0, sum: Float = 0
        for i in 0 ..< (w * h) {
            let v = pixels[i * 4] // R == G == B (gray illumination)
            if v < mn { mn = v }
            if v > mx { mx = v }
            sum += v
        }
        let mean = Double(sum) / Double(w * h)
        guard mean > 0.001 else { return nil }
        return (CGFloat(mean), CGFloat(Double(mx - mn) / mean))
    }
}
