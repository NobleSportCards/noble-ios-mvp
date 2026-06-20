import CoreImage
import CoreImage.CIFilterBuiltins
import UIKit
import Vision

struct GlareReductionResult {
    let rectification: RectificationOutput
    let selectedFrameIndex: Int
    let frameSharpness: Double
    let candidateScore: Double
    let mergeUsed: Bool
    let mergeRejectedFrameCount: Int
    let homographyResidual: Double
    let ghostingScore: Double
}

/// Best-frame-first glare reduction. A clean single texture is preferred over a
/// risky multi-frame composite; extra frames are merged only when homographic
/// alignment and edge-difference gates say they are genuinely safe.
enum GlareReducer {
    private static let ciContext = CIContext(options: [.cacheIntermediates: false])
    private static let maxHomographyResidual = 0.018
    private static let maxGhostingScore = 0.035
    private static let glareAttemptThreshold = 0.035

    /// Rectifies, aligns and optionally composites captured frames. Falls back gracefully:
    /// frames whose rectification fails are dropped; with a single usable
    /// frame the output equals plain rectification.
    static func compositeRectified(
        frames: [UIImage],
        liveQuadHint: CardQuad?,
        manualQuad: CardQuad? = nil,
        videoFieldOfView: Float? = nil
    ) -> RectificationOutput {
        self.compositeRectifiedWithReport(
            frames: frames,
            liveQuadHint: liveQuadHint,
            manualQuad: manualQuad,
            videoFieldOfView: videoFieldOfView
        ).rectification
    }

    static func compositeRectifiedWithReport(
        frames: [UIImage],
        liveQuadHint: CardQuad?,
        manualQuad: CardQuad? = nil,
        videoFieldOfView: Float? = nil
    ) -> GlareReductionResult {
        guard !frames.isEmpty else {
            return GlareReductionResult(
                rectification: RectificationOutput(image: UIImage(), usedCropFallback: true),
                selectedFrameIndex: 0,
                frameSharpness: 0,
                candidateScore: 0,
                mergeUsed: false,
                mergeRejectedFrameCount: 0,
                homographyResidual: 0,
                ghostingScore: 0
            )
        }

        let sourceFrames: [(offset: Int, element: UIImage)]
        if manualQuad == nil {
            sourceFrames = Array(frames.enumerated())
        } else {
            sourceFrames = [(offset: 0, element: frames[0])]
        }

        let candidates = sourceFrames.map { index, frame in
            let output = PerspectiveRectifier.rectify(
                still: frame, liveQuadHint: liveQuadHint, manualQuad: manualQuad,
                videoFieldOfView: videoFieldOfView
            )
            let sharpness = self.sharpness(of: output.image)
            let aspect = output.image.size.height > 0 ? output.image.size.width / output.image.size.height : 0
            let score = self.frameScore(
                sharpness: sharpness,
                usedCropFallback: output.usedCropFallback,
                aspect: aspect,
                hasPreciseCorners: output.preciseCorners != nil
            )
            return Candidate(index: index, source: frame, output: output, sharpness: sharpness, score: score)
        }

        guard let best = candidates.max(by: { $0.score < $1.score }) else {
            return GlareReductionResult(
                rectification: RectificationOutput(image: frames[0], usedCropFallback: true),
                selectedFrameIndex: 0,
                frameSharpness: 0,
                candidateScore: 0,
                mergeUsed: false,
                mergeRejectedFrameCount: 0,
                homographyResidual: 0,
                ghostingScore: 0
            )
        }

        let merge = self.mergeIfSafe(best: best, candidates: candidates)
        let imageForFinalPass = merge.image ?? best.output.image
        let finalized = self.finalize(imageForFinalPass, fallback: best.output)
        let rectification = RectificationOutput(
            image: finalized.image,
            usedCropFallback: best.output.usedCropFallback,
            cornerRadiusFraction: finalized.cornerRadiusFraction,
            preciseCorners: finalized.preciseCorners,
            boundaryFit: finalized.boundaryFit,
            alphaBounds: finalized.alphaBounds,
            alphaPolygon: finalized.alphaPolygon,
            warpModel: finalized.warpModel,
            curvatureScore: finalized.curvatureScore
        )
        return GlareReductionResult(
            rectification: rectification,
            selectedFrameIndex: best.index,
            frameSharpness: best.sharpness,
            candidateScore: best.score,
            mergeUsed: merge.used,
            mergeRejectedFrameCount: merge.rejected,
            homographyResidual: merge.residual,
            ghostingScore: merge.ghosting
        )
    }

    static func frameScore(
        sharpness: Double,
        usedCropFallback: Bool,
        aspect: CGFloat,
        hasPreciseCorners: Bool
    ) -> Double {
        let aspectPenalty = abs(Double(aspect) - Double(PerspectiveRectifier.canonicalCardAspect)) * 2.5
        let fallbackPenalty = usedCropFallback ? 0.35 : 0
        let cornerBonus = hasPreciseCorners ? 0.04 : 0
        return sharpness + cornerBonus - aspectPenalty - fallbackPenalty
    }

    private struct Candidate {
        let index: Int
        let source: UIImage
        let output: RectificationOutput
        let sharpness: Double
        let score: Double
    }

    private static func mergeIfSafe(
        best: Candidate,
        candidates: [Candidate]
    ) -> (image: UIImage?, used: Bool, rejected: Int, residual: Double, ghosting: Double) {
        guard !best.output.usedCropFallback,
              self.glareRatio(of: best.output.image) >= self.glareAttemptThreshold
        else {
            return (nil, false, max(0, candidates.count - 1), 0, 0)
        }

        let reference = best.output.image
        let referenceSize = reference.size
        var accepted = [reference]
        var rejected = 0
        var residuals: [Double] = []
        var ghostingScores: [Double] = []

        for candidate in candidates where candidate.index != best.index && !candidate.output.usedCropFallback {
            let image = candidate.output.image
            guard abs(image.size.width - referenceSize.width) < 4,
                  abs(image.size.height - referenceSize.height) < 4,
                  let aligned = OpenCVCardPipeline.alignForMerge(reference: reference, moving: image)
            else {
                rejected += 1
                continue
            }

            let ghosting = self.ghostingScore(reference: reference, aligned: aligned.image)
            guard aligned.residual <= self.maxHomographyResidual,
                  ghosting <= self.maxGhostingScore
            else {
                rejected += 1
                ghostingScores.append(ghosting)
                residuals.append(aligned.residual)
                continue
            }

            accepted.append(aligned.image)
            residuals.append(aligned.residual)
            ghostingScores.append(ghosting)
        }

        guard accepted.count > 1 else {
            return (
                nil,
                false,
                rejected,
                residuals.min() ?? 0,
                ghostingScores.min() ?? 0
            )
        }

        guard let merged = self.glareMaskedComposite(reference: reference, alignedFrames: Array(accepted.dropFirst())) else {
            return (nil, false, rejected, residuals.max() ?? 0, ghostingScores.max() ?? 0)
        }
        return (
            merged,
            true,
            rejected,
            residuals.max() ?? 0,
            ghostingScores.max() ?? 0
        )
    }

    /// Runs the final composite through `refineComposite` (precise-corner
    /// detection on the clean image + optional upright deskew) so the saved/cut
    /// image is geometrically clean. Falls back to the plain composite when no
    /// boundary is detected (Simulator / low contrast) — never worse.
    private static func finalize(_ image: UIImage, fallback: RectificationOutput) -> RectificationOutput {
        let source = fallback.boundaryFit?.candidate?.source ?? "unknownBoundary"
        if PerspectiveRectifier.attemptsCompositeRefinement(for: source),
           let refined = PerspectiveRectifier.refineComposite(
               image,
               expectedMargin: PerspectiveRectifier.outputMargin(for: source)
           ) {
            return refined
        }
        return RectificationOutput(
            image: image,
            usedCropFallback: fallback.usedCropFallback,
            cornerRadiusFraction: fallback.cornerRadiusFraction,
            preciseCorners: fallback.preciseCorners,
            boundaryFit: fallback.boundaryFit,
            alphaBounds: fallback.alphaBounds,
            alphaPolygon: fallback.alphaPolygon,
            warpModel: fallback.warpModel,
            curvatureScore: fallback.curvatureScore
        )
    }

    /// Replaces only localized specular/highlight pixels with a darker aligned
    /// sample. This keeps text, borders and card grain from being globally
    /// darkened or doubled by a full-frame darken blend.
    static func glareMaskedComposite(reference: UIImage, alignedFrames: [UIImage]) -> UIImage? {
        guard var ref = self.rgbaBytes(reference), !alignedFrames.isEmpty else { return nil }
        let frames = alignedFrames.compactMap { self.rgbaBytes($0) }
            .filter { $0.width == ref.width && $0.height == ref.height }
        guard !frames.isEmpty else { return nil }

        var changed = 0
        for i in 0 ..< (ref.width * ref.height) {
            let o = i * 4
            let rr = Int(ref.bytes[o])
            let rg = Int(ref.bytes[o + 1])
            let rb = Int(ref.bytes[o + 2])
            let refLuma = 0.2126 * Double(rr) + 0.7152 * Double(rg) + 0.0722 * Double(rb)
            let refMax = max(rr, rg, rb)
            let refMin = min(rr, rg, rb)
            let clipped = refMax >= 246
            let flatHighlight = refLuma >= 224 && (refMax - refMin) <= 72
            guard clipped || flatHighlight else { continue }

            var bestBytes: (r: UInt8, g: UInt8, b: UInt8)?
            var bestLuma = refLuma
            for frame in frames {
                let r = Int(frame.bytes[o])
                let g = Int(frame.bytes[o + 1])
                let b = Int(frame.bytes[o + 2])
                let l = 0.2126 * Double(r) + 0.7152 * Double(g) + 0.0722 * Double(b)
                // Require a meaningful improvement so bright printed whites are
                // preserved instead of arbitrarily taken from another frame.
                if l < bestLuma - 5 {
                    bestLuma = l
                    bestBytes = (UInt8(r), UInt8(g), UInt8(b))
                }
            }

            if let bestBytes {
                ref.bytes[o] = bestBytes.r
                ref.bytes[o + 1] = bestBytes.g
                ref.bytes[o + 2] = bestBytes.b
                changed += 1
            }
        }

        guard changed > 0 else { return nil }
        return self.imageFromRGBA(ref.bytes, width: ref.width, height: ref.height)
    }

    static func sharpness(of image: UIImage) -> Double {
        self.grayStats(of: image)?.laplacianVariance ?? 0
    }

    static func glareRatio(of image: UIImage) -> Double {
        self.grayStats(of: image)?.glareFraction ?? 0
    }

    private static func grayStats(of image: UIImage, thumbWidth: Int = 128) -> CaptureQualityGate.GrayStats? {
        guard let normalized = image.normalizedUp(), let cg = normalized.cgImage else { return nil }
        let srcW = CGFloat(cg.width)
        let srcH = CGFloat(cg.height)
        guard srcW > 0, srcH > 0 else { return nil }

        let outW = thumbWidth
        let outH = max(8, Int((CGFloat(thumbWidth) * srcH / srcW).rounded()))
        var ci = CIImage(cgImage: cg)
        ci = ci.transformed(by: CGAffineTransform(scaleX: CGFloat(outW) / srcW, y: CGFloat(outH) / srcH))

        var pixels = [UInt8](repeating: 0, count: outW * outH)
        self.ciContext.render(
            ci,
            toBitmap: &pixels,
            rowBytes: outW,
            bounds: CGRect(x: 0, y: 0, width: outW, height: outH),
            format: .L8,
            colorSpace: CGColorSpaceCreateDeviceGray()
        )
        return CaptureQualityGate.stats(gray: pixels, width: outW, height: outH)
    }

    static func ghostingScore(reference: UIImage, aligned: UIImage) -> Double {
        guard let a = self.grayBytes(reference, width: 160),
              let b = self.grayBytes(aligned, width: 160),
              a.width == b.width, a.height == b.height
        else { return 1 }

        var total = 0.0
        var count = 0.0
        for y in 1 ..< (a.height - 1) {
            for x in 1 ..< (a.width - 1) {
                let idx = y * a.width + x
                let ea = abs(Int(a.bytes[idx + 1]) - Int(a.bytes[idx - 1]))
                    + abs(Int(a.bytes[idx + a.width]) - Int(a.bytes[idx - a.width]))
                let eb = abs(Int(b.bytes[idx + 1]) - Int(b.bytes[idx - 1]))
                    + abs(Int(b.bytes[idx + b.width]) - Int(b.bytes[idx - b.width]))
                if max(ea, eb) > 28 {
                    total += Double(abs(ea - eb)) / 510.0
                    count += 1
                }
            }
        }
        return count > 0 ? total / count : 0
    }

    private static func grayBytes(_ image: UIImage, width: Int) -> (bytes: [UInt8], width: Int, height: Int)? {
        guard let normalized = image.normalizedUp(), let cg = normalized.cgImage else { return nil }
        let srcW = CGFloat(cg.width)
        let srcH = CGFloat(cg.height)
        let outH = max(8, Int((CGFloat(width) * srcH / srcW).rounded()))
        var ci = CIImage(cgImage: cg)
        ci = ci.transformed(by: CGAffineTransform(scaleX: CGFloat(width) / srcW, y: CGFloat(outH) / srcH))

        var pixels = [UInt8](repeating: 0, count: width * outH)
        self.ciContext.render(
            ci,
            toBitmap: &pixels,
            rowBytes: width,
            bounds: CGRect(x: 0, y: 0, width: width, height: outH),
            format: .L8,
            colorSpace: CGColorSpaceCreateDeviceGray()
        )
        return (pixels, width, outH)
    }

    private static func rgbaBytes(_ image: UIImage) -> (bytes: [UInt8], width: Int, height: Int)? {
        guard let normalized = image.normalizedUp(), let cg = normalized.cgImage else { return nil }
        let width = cg.width
        let height = cg.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        guard let ctx = CGContext(
            data: &bytes,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
        return (bytes, width, height)
    }

    private static func imageFromRGBA(_ bytes: [UInt8], width: Int, height: Int) -> UIImage? {
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
              let cg = CGImage(
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bitsPerPixel: 32,
                  bytesPerRow: width * 4,
                  space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: false,
                  intent: .defaultIntent
              )
        else { return nil }
        return UIImage(cgImage: cg, scale: 1, orientation: .up)
    }
}
