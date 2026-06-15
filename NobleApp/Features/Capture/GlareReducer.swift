import CoreImage
import CoreImage.CIFilterBuiltins
import UIKit
import Vision

/// Multi-frame glare removal + alignment (S4). Every burst frame is
/// independently perspective-rectified into the SAME canonical card space
/// (rectification *is* the coarse alignment). Residual hand-jitter / detector
/// noise between frames is then removed with a SUB-PIXEL translational
/// registration (without it the min-composite ghosts → the "tremido" look),
/// and finally the frames are composited with a per-pixel MIN of luminance via
/// `CIDarkenBlendMode` — specular highlights move between frames, so the
/// darkest pixel at each position is the glare-free one.
enum GlareReducer {
    private static let ciContext = CIContext(options: [.cacheIntermediates: false])

    /// Rectifies, aligns and composites a burst. Falls back gracefully:
    /// frames whose rectification fails are dropped; with a single usable
    /// frame the output equals plain rectification.
    static func compositeRectified(
        frames: [UIImage],
        liveQuadHint: CardQuad?,
        manualQuad: CardQuad? = nil
    ) -> RectificationOutput {
        guard !frames.isEmpty else {
            return RectificationOutput(image: UIImage(), usedCropFallback: true)
        }

        // Rectify every frame; keep only quad-based results for blending
        // (fallback crops aren't aligned, blending them would ghost). Carry the
        // first detected corner radius through for the cutout.
        var rectified: [UIImage] = []
        var fallbackResult: RectificationOutput?
        var cornerRadiusFraction: CGFloat = 0
        for frame in frames {
            let output = PerspectiveRectifier.rectify(still: frame, liveQuadHint: liveQuadHint, manualQuad: manualQuad)
            if output.usedCropFallback {
                if fallbackResult == nil { fallbackResult = output }
            } else {
                rectified.append(output.image)
                if cornerRadiusFraction == 0 { cornerRadiusFraction = output.cornerRadiusFraction }
            }
        }

        guard let first = rectified.first else {
            // No frame produced a quad-based rectification.
            return fallbackResult ?? RectificationOutput(image: frames[0], usedCropFallback: true)
        }
        guard rectified.count > 1 else {
            return self.finalize(first, radius: cornerRadiusFraction)
        }

        // All frames share the canonical size (same detected subject), but
        // guard against stragglers whose aspect differed slightly.
        let referenceSize = first.size
        let usable = rectified.filter {
            abs($0.size.width - referenceSize.width) < 4
                && abs($0.size.height - referenceSize.height) < 4
        }
        guard usable.count > 1, let referenceCG = usable.first?.cgImage else {
            return self.finalize(first, radius: cornerRadiusFraction)
        }

        // Sub-pixel align each frame onto the reference, then min-composite.
        let aligned = self.aligned(usable, referenceCG: referenceCG)
        var accumulated = aligned[0]
        for image in aligned.dropFirst() {
            let filter = CIFilter.darkenBlendMode()
            filter.inputImage = image
            filter.backgroundImage = accumulated
            if let output = filter.outputImage {
                accumulated = output
            }
        }

        let extent = CGRect(origin: .zero, size: referenceSize)
        guard let cg = ciContext.createCGImage(accumulated, from: extent) else {
            return self.finalize(first, radius: cornerRadiusFraction)
        }
        return self.finalize(
            UIImage(cgImage: cg, scale: 1, orientation: .up), radius: cornerRadiusFraction
        )
    }

    /// Runs the final composite through `refineComposite` (precise-corner
    /// detection on the clean image + optional upright deskew) so the saved/cut
    /// image is geometrically clean. Falls back to the plain composite when no
    /// boundary is detected (Simulator / low contrast) — never worse.
    private static func finalize(_ image: UIImage, radius: CGFloat) -> RectificationOutput {
        PerspectiveRectifier.refineComposite(image)
            ?? RectificationOutput(image: image, usedCropFallback: false, cornerRadiusFraction: radius)
    }

    /// Translational sub-pixel registration of each rectified frame onto the
    /// reference. Clamped to extent so a shifted frame doesn't introduce a
    /// transparent (→ dark) sliver at the moved edge. Falls back to the
    /// unaligned frame if registration fails.
    private static func aligned(_ images: [UIImage], referenceCG: CGImage) -> [CIImage] {
        images.map { image -> CIImage in
            guard let cg = image.cgImage else { return CIImage(cgImage: referenceCG).clampedToExtent() }
            let base = CIImage(cgImage: cg)
            let request = VNTranslationalImageRegistrationRequest(targetedCGImage: cg)
            let handler = VNImageRequestHandler(cgImage: referenceCG, options: [:])
            guard (try? handler.perform([request])) != nil,
                  let observation = request.results?.first as? VNImageTranslationAlignmentObservation
            else {
                return base.clampedToExtent()
            }
            return base.transformed(by: observation.alignmentTransform).clampedToExtent()
        }
    }
}
