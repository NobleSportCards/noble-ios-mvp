import CoreGraphics
import CoreML
import CoreVideo
import Foundation
import Vision

/// Lightweight CoreML detector trained only to find the physical card region.
/// It is intentionally not a crop authority: its bounding box is used as an ROI
/// hint for OpenCV/Vision boundary refinement, so table pixels from the box do
/// not become part of the final card asset.
final class MLCardDetector {
    struct Detection: Equatable {
        let boundingBox: CGRect
        let confidence: Float
        let label: String

        var area: CGFloat {
            max(0, self.boundingBox.width) * max(0, self.boundingBox.height)
        }

        var minImageMargin: CGFloat {
            min(
                min(self.boundingBox.minX, self.boundingBox.minY),
                min(1 - self.boundingBox.maxX, 1 - self.boundingBox.maxY)
            )
        }

        func refinementROI(padding: CGFloat = 0.10) -> CGRect {
            self.boundingBox
                .insetBy(dx: -self.boundingBox.width * padding, dy: -self.boundingBox.height * padding)
                .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        }

        func isPlausibleROISeed() -> Bool {
            self.area >= MLCardDetector.minimumSeedArea &&
                self.area <= MLCardDetector.maximumSeedArea &&
                self.minImageMargin > MLCardDetector.minimumSeedMargin &&
                self.boundingBox.width > 0.05 &&
                self.boundingBox.height > 0.05
        }
    }

    static let shared = MLCardDetector()

    private let model: VNCoreMLModel?
    private static let minimumConfidence: Float = 0.25
    private static let minimumSeedArea: CGFloat = 0.018
    private static let maximumSeedArea: CGFloat = 0.94
    private static let minimumSeedMargin: CGFloat = 0.004
    private static let ambiguousOverlapThreshold: CGFloat = 0.55

    init(bundle: Bundle = .main) {
        self.model = Self.loadModel(bundle: bundle)
    }

    var isAvailable: Bool {
        self.model != nil
    }

    func detectBest(in cgImage: CGImage) -> Detection? {
        guard let model else { return nil }

        let request = VNCoreMLRequest(model: model)
        request.imageCropAndScaleOption = .scaleFill

        let handler = VNImageRequestHandler(cgImage: cgImage, orientation: .up)
        guard (try? handler.perform([request])) != nil else { return nil }

        let detections = (request.results ?? [])
            .compactMap(Self.detection(from:))
            .filter { detection in
                detection.confidence >= Self.minimumConfidence &&
                    detection.boundingBox.width > 0.05 &&
                    detection.boundingBox.height > 0.05
            }

        return Self.bestPlausibleSeed(from: detections)
    }

    static func bestPlausibleSeedForTesting(_ detections: [Detection]) -> Detection? {
        self.bestPlausibleSeed(from: detections)
    }

    private static func loadModel(bundle: Bundle) -> VNCoreMLModel? {
        let candidates = [
            bundle.url(forResource: "NobleOuterCardDetector", withExtension: "mlmodelc"),
            bundle.url(forResource: "NobleOuterCardDetector", withExtension: "mlpackage")
        ].compactMap { $0 }

        for url in candidates {
            let modelURL: URL
            if url.pathExtension == "mlpackage" {
                guard let compiled = try? MLModel.compileModel(at: url) else { continue }
                modelURL = compiled
            } else {
                modelURL = url
            }

            if let model = try? MLModel(contentsOf: modelURL),
               let visionModel = try? VNCoreMLModel(for: model) {
                return visionModel
            }
        }
        return nil
    }

    private static func detection(from observation: VNObservation) -> Detection? {
        guard let object = observation as? VNRecognizedObjectObservation,
              let bestLabel = object.labels.first
        else { return nil }

        // Vision object boxes are normalized with bottom-left origin. Convert to
        // the app's canonical top-left normalized space.
        let box = object.boundingBox
        let topLeftBox = CGRect(
            x: box.minX,
            y: 1 - box.maxY,
            width: box.width,
            height: box.height
        ).intersection(CGRect(x: 0, y: 0, width: 1, height: 1))

        guard topLeftBox.width > 0, topLeftBox.height > 0 else { return nil }
        return Detection(
            boundingBox: topLeftBox,
            confidence: bestLabel.confidence,
            label: bestLabel.identifier
        )
    }

    private static func bestPlausibleSeed(from detections: [Detection]) -> Detection? {
        let plausible = detections
            .filter { $0.isPlausibleROISeed() }
            .sorted { lhs, rhs in
                let lhsScore = lhs.confidence * Float(lhs.area)
                let rhsScore = rhs.confidence * Float(rhs.area)
                return lhsScore > rhsScore
            }

        guard let primary = plausible.first else { return nil }

        let disjointHighConfidence = plausible.dropFirst().contains { candidate in
            candidate.confidence >= Self.minimumConfidence &&
                self.iou(primary.boundingBox, candidate.boundingBox) < self.ambiguousOverlapThreshold
        }

        // Multiple disjoint card-like boxes mean this still is ambiguous:
        // stack, collage, collection grid, or holder labels. Do not silently
        // choose one bbox as crop seed; downstream should review/retake.
        guard !disjointHighConfidence else { return nil }
        return primary
    }

    private static func iou(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let intersection = a.intersection(b)
        guard !intersection.isNull, intersection.width > 0, intersection.height > 0 else { return 0 }
        let intersectionArea = intersection.width * intersection.height
        let unionArea = max(0, a.width * a.height) + max(0, b.width * b.height) - intersectionArea
        return unionArea > 0 ? intersectionArea / unionArea : 0
    }
}

/// CoreML segmentation entry point for the production direction:
/// model output must describe the visible physical outer card boundary, not an
/// axis-aligned crop box. The class is intentionally optional until the
/// YOLO-seg model ships; when unavailable, the rectifier falls back to
/// ML-box-as-ROI + Vision/OpenCV geometric refinement.
final class MLCardSegmenter {
    struct Segmentation: Equatable {
        let boundary: CardQuad
        let polygon: [CGPoint]
        let confidence: Float
        let label: String
        let source: String
    }

    static let shared = MLCardSegmenter()

    private let model: VNCoreMLModel?
    private static let minimumConfidence: Float = 0.25
    /// The object/class score gate should match the segmenter's public
    /// confidence contract. Geometry and polygon gates below still decide
    /// whether a moderate-confidence mask can become crop authority.
    private static let minimumCandidateConfidence: Float = 0.25
    /// Use a slightly lower mask threshold for the physical contour. A too-tight
    /// probability cutoff can shave the visible printed border before
    /// rectification.
    private static let outerBoundaryMaskThreshold: Float = 0.38
    private static let minimumAuthorityMargin: CGFloat = 0.003

    init(bundle: Bundle = .main) {
        self.model = Self.loadModel(bundle: bundle)
    }

    var isAvailable: Bool {
        self.model != nil
    }

    func segmentBest(in cgImage: CGImage) -> Segmentation? {
        guard let model else { return nil }

        let request = VNCoreMLRequest(model: model)
        request.imageCropAndScaleOption = .scaleFill

        let handler = VNImageRequestHandler(cgImage: cgImage, orientation: .up)
        guard (try? handler.perform([request])) != nil else { return nil }

        let imageSize = CGSize(width: cgImage.width, height: cgImage.height)
        let observations = request.results ?? []
        var segmentations = observations
            .compactMap { Self.segmentation(from: $0, imageSize: imageSize) }
            .filter { $0.confidence >= Self.minimumConfidence }
        if let yoloSegmentation = Self.yoloSegmentation(from: observations, imageSize: imageSize),
           yoloSegmentation.confidence >= Self.minimumConfidence {
            segmentations.append(yoloSegmentation)
        }

        return Self.bestSegmentation(segmentations, imageSize: imageSize)
    }

    private static func loadModel(bundle: Bundle) -> VNCoreMLModel? {
        let candidates = [
            bundle.url(forResource: "NobleOuterCardSegmenter", withExtension: "mlmodelc"),
            bundle.url(forResource: "NobleOuterCardSegmenter", withExtension: "mlpackage")
        ].compactMap { $0 }

        for url in candidates {
            let modelURL: URL
            if url.pathExtension == "mlpackage" {
                guard let compiled = try? MLModel.compileModel(at: url) else { continue }
                modelURL = compiled
            } else {
                modelURL = url
            }

            if let model = try? MLModel(contentsOf: modelURL),
               let visionModel = try? VNCoreMLModel(for: model) {
                return visionModel
            }
        }
        return nil
    }

    private static func segmentation(from observation: VNObservation, imageSize: CGSize) -> Segmentation? {
        if let pixelBufferObservation = observation as? VNPixelBufferObservation {
            return self.segmentation(from: pixelBufferObservation.pixelBuffer, imageSize: imageSize)
        }
        if let featureObservation = observation as? VNCoreMLFeatureValueObservation,
           let multiArray = featureObservation.featureValue.multiArrayValue {
            return self.segmentation(fromMaskArray: multiArray, imageSize: imageSize)
        }

        // Object observations are intentionally ignored here: a bbox-only model
        // is not segmentation and must never become crop authority.
        return nil
    }

    private static func segmentation(from pixelBuffer: CVPixelBuffer, imageSize: CGSize) -> Segmentation? {
        guard let (mask, width, height) = self.maskBytes(pixelBuffer) else { return nil }
        let cleanMask = self.cleanedCardMask(mask, width: width, height: height)
        guard let refined = CardBoundaryRefiner.refine(mask: cleanMask, width: width, height: height)
        else { return nil }

        let polygon = self.boundaryPolygon(mask: cleanMask, width: width, height: height)
        return Segmentation(
            boundary: refined.quad,
            polygon: polygon,
            confidence: refined.confidence,
            label: "card_visible_outer_boundary",
            source: "mlSegOuterCard"
        )
    }

    private static func maskBytes(_ buffer: CVPixelBuffer) -> ([UInt8], Int, Int)? {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }

        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        guard width > 0, height > 0, let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }

        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        let format = CVPixelBufferGetPixelFormatType(buffer)
        var output = [UInt8](repeating: 0, count: width * height)
        let byteThreshold = UInt8((self.outerBoundaryMaskThreshold * 255).rounded())

        switch format {
        case kCVPixelFormatType_OneComponent8:
            for y in 0 ..< height {
                let row = base.advanced(by: y * bytesPerRow).assumingMemoryBound(to: UInt8.self)
                for x in 0 ..< width {
                    output[y * width + x] = row[x] >= byteThreshold ? 255 : 0
                }
            }
        case kCVPixelFormatType_OneComponent32Float:
            for y in 0 ..< height {
                let row = base.advanced(by: y * bytesPerRow).assumingMemoryBound(to: Float32.self)
                for x in 0 ..< width {
                    output[y * width + x] = row[x] >= self.outerBoundaryMaskThreshold ? 255 : 0
                }
            }
        default:
            return nil
        }

        return (output, width, height)
    }

    static func segmentationForTesting(maskArray: MLMultiArray, imageSize: CGSize) -> Segmentation? {
        self.segmentation(fromMaskArray: maskArray, imageSize: imageSize)
    }

    static func yoloSegmentationForTesting(arrays: [MLMultiArray], imageSize: CGSize) -> Segmentation? {
        self.yoloSegmentation(from: arrays, imageSize: imageSize)
    }

    static func bestSegmentationForTesting(_ segmentations: [Segmentation], imageSize: CGSize) -> Segmentation? {
        self.bestSegmentation(segmentations, imageSize: imageSize)
    }

    private static func bestSegmentation(_ segmentations: [Segmentation], imageSize: CGSize) -> Segmentation? {
        let maxFill = segmentations
            .map { self.fillArea($0.boundary) }
            .max() ?? 0

        var best: Segmentation?
        var bestScore: Float = 0
        for segmentation in segmentations {
            let fill = self.fillArea(segmentation.boundary)
            let relativeArea = maxFill > 0 ? fill / maxFill : 0
            let clampedArea = max(CGFloat(0), min(CGFloat(1), relativeArea))
            let outerCompleteness = sqrt(Double(clampedArea))
            let score = self.segmentationScore(segmentation, imageSize: imageSize) * Float(outerCompleteness)
            guard score > bestScore else { continue }
            best = segmentation
            bestScore = score
        }
        return best
    }

    private static func segmentationScore(_ segmentation: Segmentation, imageSize: CGSize) -> Float {
        guard imageSize.width > 0, imageSize.height > 0 else { return 0 }
        // A 4-point polygon is just a rotated bbox. It is useful as a manual
        // redraw seed, but it is not instance segmentation and must never be
        // treated as the final visible-card contour.
        guard segmentation.polygon.count >= 8 else { return 0 }

        let box = segmentation.boundary.boundingBox
        let fill = box.width * box.height
        let minInset = min(box.minX, box.minY, 1 - box.maxX, 1 - box.maxY)
        // Post-capture stills are guided to keep the card meaningfully present.
        // Smaller masks are almost always inner artwork/text boxes or a partial
        // object, and must never become crop authority.
        guard fill >= 0.06, fill <= 0.985 else { return 0 }
        // A mask touching or overflowing the image frame is not a verified
        // visible outer card contour. It may seed rescue later, but it cannot be
        // final crop authority because there is no outside/background evidence.
        guard minInset >= self.minimumAuthorityMargin else { return 0 }

        let pixelAspect = (box.width * imageSize.width) / max(1, box.height * imageSize.height)
        let foldedAspect = min(pixelAspect, 1 / max(pixelAspect, 1e-6))
        guard (0.35 ... 0.95).contains(foldedAspect) else { return 0 }

        let imageAspect = imageSize.width / imageSize.height
        let angle = segmentation.boundary.maxCornerAngleDeviation(aspect: imageAspect)
        guard angle <= 50 else { return 0 }

        let aspectScore = max(0, 1 - abs(foldedAspect - 63.0 / 88.0) / 0.35)
        let fillScore = min(1, fill / 0.34) * (fill > 0.92 ? 0.65 : 1)
        let pointScore = min(1, CGFloat(segmentation.polygon.count) / 20)
        let shape = self.polygonShapeMetrics(segmentation.polygon)
        if !segmentation.polygon.isEmpty {
            guard shape.fill >= 0.60,
                  shape.perimeterComplexity <= 1.55,
                  !shape.selfIntersects
            else { return 0 }
        }
        let maskFillScore = segmentation.polygon.isEmpty ? 0.70 : min(1, max(0, shape.fill))
        let angleScore = max(0, 1 - angle / 50)
        let quality = 0.30
            + 0.25 * aspectScore
            + 0.18 * fillScore
            + 0.12 * maskFillScore
            + 0.10 * pointScore
            + 0.05 * angleScore
        return segmentation.confidence * Float(quality)
    }

    private static func fillArea(_ boundary: CardQuad) -> CGFloat {
        let box = boundary.boundingBox
        return max(0, box.width) * max(0, box.height)
    }

    private static func polygonShapeMetrics(
        _ polygon: [CGPoint]
    ) -> (area: CGFloat, fill: CGFloat, perimeterComplexity: CGFloat, selfIntersects: Bool) {
        guard polygon.count >= 3 else { return (0, 0, 0, false) }
        var area: CGFloat = 0
        var perimeter: CGFloat = 0
        var minX = CGFloat.greatestFiniteMagnitude
        var minY = CGFloat.greatestFiniteMagnitude
        var maxX = -CGFloat.greatestFiniteMagnitude
        var maxY = -CGFloat.greatestFiniteMagnitude

        for index in polygon.indices {
            let point = polygon[index]
            let next = polygon[polygon.index(after: index) == polygon.endIndex ? polygon.startIndex : polygon.index(after: index)]
            area += point.x * next.y - point.y * next.x
            perimeter += hypot(next.x - point.x, next.y - point.y)
            minX = min(minX, point.x)
            minY = min(minY, point.y)
            maxX = max(maxX, point.x)
            maxY = max(maxY, point.y)
        }

        let absoluteArea = abs(area) * 0.5
        let boxArea = max(0, maxX - minX) * max(0, maxY - minY)
        let boxPerimeter = 2 * max(0, maxX - minX) + 2 * max(0, maxY - minY)
        return (
            absoluteArea,
            boxArea > 0 ? absoluteArea / boxArea : 0,
            boxPerimeter > 0 ? perimeter / boxPerimeter : 0,
            self.polygonSelfIntersects(polygon)
        )
    }

    private static func polygonSelfIntersects(_ polygon: [CGPoint]) -> Bool {
        guard polygon.count >= 5 else { return false }
        for i in polygon.indices {
            let a = polygon[i]
            let b = polygon[(i + 1) % polygon.count]
            let firstCandidate = i + 2
            guard firstCandidate < polygon.count else { continue }
            for j in firstCandidate ..< polygon.count {
                if (j + 1) % polygon.count == i { continue }
                if i == 0 && j == polygon.count - 1 { continue }
                let c = polygon[j]
                let d = polygon[(j + 1) % polygon.count]
                if self.segmentsIntersect(a, b, c, d) { return true }
            }
        }
        return false
    }

    private static func segmentsIntersect(_ a: CGPoint, _ b: CGPoint, _ c: CGPoint, _ d: CGPoint) -> Bool {
        func orientation(_ p: CGPoint, _ q: CGPoint, _ r: CGPoint) -> CGFloat {
            (q.y - p.y) * (r.x - q.x) - (q.x - p.x) * (r.y - q.y)
        }

        let o1 = orientation(a, b, c)
        let o2 = orientation(a, b, d)
        let o3 = orientation(c, d, a)
        let o4 = orientation(c, d, b)
        return o1 * o2 < 0 && o3 * o4 < 0
    }

    private static func segmentation(fromMaskArray array: MLMultiArray, imageSize _: CGSize) -> Segmentation? {
        guard let mask = self.directMaskBytes(from: array),
              let refined = CardBoundaryRefiner.refine(mask: mask.bytes, width: mask.width, height: mask.height)
        else { return nil }

        return Segmentation(
            boundary: refined.quad,
            polygon: self.boundaryPolygon(mask: mask.bytes, width: mask.width, height: mask.height),
            confidence: refined.confidence,
            label: "card_visible_outer_boundary",
            source: "mlSegOuterCard"
        )
    }

    private struct DirectMask {
        let bytes: [UInt8]
        let width: Int
        let height: Int
    }

    private static func directMaskBytes(from array: MLMultiArray) -> DirectMask? {
        let shape = array.shape.map(\.intValue)
        let spatialDimensions = shape.indices.filter { shape[$0] > 1 }
        // Direct binary/probability masks usually arrive as [H,W],
        // [1,H,W], [1,1,H,W], or [H,W,1]. Prototype tensors such as
        // [1,32,160,160] have three non-singleton dimensions and are handled
        // by the YOLO-seg combiner instead.
        guard spatialDimensions.count == 2 else { return nil }
        let yDim = spatialDimensions[0]
        let xDim = spatialDimensions[1]
        let height = shape[yDim]
        let width = shape[xDim]

        let maskAspect = CGFloat(min(width, height)) / CGFloat(max(width, height))
        guard width > 24, height > 24, maskAspect >= 0.20 else { return nil }
        var raw = [Float]()
        raw.reserveCapacity(width * height)
        for y in 0 ..< height {
            for x in 0 ..< width {
                raw.append(self.value(array, at: self.indices(shape: shape, valuesByDimension: [yDim: y, xDim: x])))
            }
        }
        let mask = self.thresholdedMask(raw, threshold: self.outerBoundaryMaskThreshold)
        return DirectMask(bytes: self.cleanedCardMask(mask, width: width, height: height), width: width, height: height)
    }

    private struct YoloDetectionTensor {
        let array: MLMultiArray
        let attributes: Int
        let candidates: Int
        let attributeMajor: Bool
    }

    private struct YoloPrototypeTensor {
        let array: MLMultiArray
        let channels: Int
        let width: Int
        let height: Int
        let channelFirst: Bool
    }

    private static func yoloSegmentation(from observations: [VNObservation], imageSize: CGSize) -> Segmentation? {
        let arrays = observations.compactMap { observation -> MLMultiArray? in
            guard let feature = observation as? VNCoreMLFeatureValueObservation else { return nil }
            return feature.featureValue.multiArrayValue
        }
        return self.yoloSegmentation(from: arrays, imageSize: imageSize)
    }

    private static func yoloSegmentation(from arrays: [MLMultiArray], imageSize: CGSize) -> Segmentation? {
        for prototype in arrays.compactMap(Self.yoloPrototypeTensor(from:)) {
            for detections in arrays.compactMap({ self.yoloDetectionTensor(from: $0, maskCoefficients: prototype.channels) }) {
                if let segmentation = self.yoloSegmentation(
                    detections: detections,
                    prototype: prototype,
                    imageSize: imageSize
                ) {
                    return segmentation
                }
            }
        }
        return nil
    }

    private static func yoloDetectionTensor(from array: MLMultiArray, maskCoefficients: Int) -> YoloDetectionTensor? {
        let squeezed = self.squeezeSingletonDimensions(array.shape.map(\.intValue))
        guard squeezed.count == 2 else { return nil }

        func candidate(attributes: Int, candidates: Int, attributeMajor: Bool) -> YoloDetectionTensor? {
            let classCount = attributes - 4 - maskCoefficients
            guard attributes >= 6, classCount >= 1, candidates >= 1 else { return nil }
            return YoloDetectionTensor(
                array: array,
                attributes: attributes,
                candidates: candidates,
                attributeMajor: attributeMajor
            )
        }

        if let parsed = candidate(attributes: squeezed[0], candidates: squeezed[1], attributeMajor: true) {
            return parsed
        }
        if let parsed = candidate(attributes: squeezed[1], candidates: squeezed[0], attributeMajor: false) {
            return parsed
        }
        return nil
    }

    private static func yoloPrototypeTensor(from array: MLMultiArray) -> YoloPrototypeTensor? {
        let squeezed = self.squeezeSingletonDimensions(array.shape.map(\.intValue))
        guard squeezed.count == 3 else { return nil }
        if (4 ... 128).contains(squeezed[0]), squeezed[1] >= 24, squeezed[2] >= 24 {
            return YoloPrototypeTensor(
                array: array,
                channels: squeezed[0],
                width: squeezed[2],
                height: squeezed[1],
                channelFirst: true
            )
        }
        if squeezed[0] >= 24, squeezed[1] >= 24, (4 ... 128).contains(squeezed[2]) {
            return YoloPrototypeTensor(
                array: array,
                channels: squeezed[2],
                width: squeezed[1],
                height: squeezed[0],
                channelFirst: false
            )
        }
        return nil
    }

    private static func yoloSegmentation(
        detections: YoloDetectionTensor,
        prototype: YoloPrototypeTensor,
        imageSize: CGSize
    ) -> Segmentation? {
        let classCount = detections.attributes - 4 - prototype.channels
        guard classCount >= 1 else { return nil }

        var scoredCandidates: [(candidate: Int, score: Float)] = []
        for candidate in 0 ..< detections.candidates {
            var score: Float = -Float.infinity
            for classIndex in 0 ..< classCount {
                let raw = self.yoloDetectionValue(detections, attribute: 4 + classIndex, candidate: candidate)
                score = max(score, self.confidence(raw))
            }
            guard score >= Self.minimumCandidateConfidence else { continue }
            scoredCandidates.append((candidate, score))
        }

        let candidates = scoredCandidates.sorted { $0.score > $1.score }.prefix(16)
        var segmentations: [Segmentation] = []
        segmentations.reserveCapacity(candidates.count)

        for (candidate, candidateScore) in candidates {
            var coefficients = [Float](repeating: 0, count: prototype.channels)
            for index in 0 ..< prototype.channels {
                coefficients[index] = self.yoloDetectionValue(
                    detections,
                    attribute: 4 + classCount + index,
                    candidate: candidate
                )
            }

            var probabilities = [Float](repeating: 0, count: prototype.width * prototype.height)
            for y in 0 ..< prototype.height {
                for x in 0 ..< prototype.width {
                    var sum: Float = 0
                    for channel in 0 ..< prototype.channels {
                        sum += coefficients[channel] * self.prototypeValue(prototype, channel: channel, y: y, x: x)
                    }
                    probabilities[y * prototype.width + x] = self.sigmoid(sum)
                }
            }

            let bytes = self.cleanedCardMask(
                self.thresholdedMask(probabilities, threshold: self.outerBoundaryMaskThreshold),
                width: prototype.width,
                height: prototype.height
            )
            guard let refined = CardBoundaryRefiner.refine(mask: bytes, width: prototype.width, height: prototype.height)
            else { continue }

            segmentations.append(
                Segmentation(
                    boundary: refined.quad,
                    polygon: self.boundaryPolygon(mask: bytes, width: prototype.width, height: prototype.height),
                    confidence: min(1, max(candidateScore, refined.confidence)),
                    label: "card_visible_outer_boundary",
                    source: "mlSegOuterCard"
                )
            )
        }

        return self.bestSegmentation(segmentations, imageSize: imageSize)
    }

    private static func yoloDetectionValue(
        _ detections: YoloDetectionTensor,
        attribute: Int,
        candidate: Int
    ) -> Float {
        let squeezedIndex = detections.attributeMajor
            ? [attribute, candidate]
            : [candidate, attribute]
        return self.value(detections.array, atSqueezed: squeezedIndex)
    }

    private static func prototypeValue(
        _ prototype: YoloPrototypeTensor,
        channel: Int,
        y: Int,
        x: Int
    ) -> Float {
        let squeezedIndex = prototype.channelFirst
            ? [channel, y, x]
            : [y, x, channel]
        return self.value(prototype.array, atSqueezed: squeezedIndex)
    }

    private static func thresholdedMask(_ values: [Float], threshold: Float = outerBoundaryMaskThreshold) -> [UInt8] {
        let needsSigmoid = values.contains { $0 < 0 || $0 > 1 }
        return values.map { raw in
            let value = needsSigmoid ? self.sigmoid(raw) : raw
            return value >= threshold ? 255 : 0
        }
    }

    private static func confidence(_ raw: Float) -> Float {
        (raw < 0 || raw > 1) ? self.sigmoid(raw) : raw
    }

    private static func sigmoid(_ value: Float) -> Float {
        1 / (1 + exp(-value))
    }

    private static func value(_ array: MLMultiArray, atSqueezed squeezedIndex: [Int]) -> Float {
        let shape = array.shape.map(\.intValue)
        var fullIndex = [Int]()
        fullIndex.reserveCapacity(shape.count)
        var squeezedCursor = 0
        for dimension in shape {
            if dimension == 1 {
                fullIndex.append(0)
            } else {
                guard squeezedCursor < squeezedIndex.count else { return 0 }
                fullIndex.append(squeezedIndex[squeezedCursor])
                squeezedCursor += 1
            }
        }
        return self.value(array, at: fullIndex)
    }

    private static func value(_ array: MLMultiArray, at index: [Int]) -> Float {
        let numbers = index.map { NSNumber(value: $0) }
        return array[numbers].floatValue
    }

    private static func squeezeSingletonDimensions(_ shape: [Int]) -> [Int] {
        let squeezed = shape.filter { $0 != 1 }
        return squeezed.isEmpty ? [1] : squeezed
    }

    private static func indices(shape: [Int], valuesByDimension: [Int: Int]) -> [Int] {
        shape.indices.map { dimension in
            valuesByDimension[dimension] ?? 0
        }
    }

    private static func cleanedCardMask(_ mask: [UInt8], width: Int, height: Int) -> [UInt8] {
        guard width > 2, height > 2, mask.count >= width * height else { return mask }
        var visited = [Bool](repeating: false, count: width * height)
        var largest: [Int] = []
        var queue: [Int] = []
        queue.reserveCapacity(width + height)

        for index in 0 ..< (width * height) where mask[index] > 0 && !visited[index] {
            queue.removeAll(keepingCapacity: true)
            var component: [Int] = []
            visited[index] = true
            queue.append(index)
            var head = 0
            while head < queue.count {
                let current = queue[head]
                head += 1
                component.append(current)
                let x = current % width
                let y = current / width
                for yy in max(0, y - 1) ... min(height - 1, y + 1) {
                    for xx in max(0, x - 1) ... min(width - 1, x + 1) {
                        let next = yy * width + xx
                        guard next != current, mask[next] > 0, !visited[next] else { continue }
                        visited[next] = true
                        queue.append(next)
                    }
                }
            }
            if component.count > largest.count {
                largest = component
            }
        }

        guard largest.count >= max(24, Int(Double(width * height) * 0.01)) else { return mask }
        var output = [UInt8](repeating: 0, count: width * height)
        for index in largest { output[index] = 255 }
        return output
    }

    static func boundaryPolygonForTesting(mask: [UInt8], width: Int, height: Int) -> [CGPoint] {
        self.boundaryPolygon(mask: mask, width: width, height: height)
    }

    private struct MaskVertex: Hashable {
        let x: Int
        let y: Int
    }

    private struct MaskEdge: Hashable {
        let start: MaskVertex
        let end: MaskVertex
    }

    private static func boundaryPolygon(mask: [UInt8], width: Int, height: Int) -> [CGPoint] {
        guard width > 0, height > 0, mask.count >= width * height else { return [] }
        var edges: [MaskEdge] = []
        edges.reserveCapacity(width + height)

        func foreground(_ x: Int, _ y: Int) -> Bool {
            guard x >= 0, x < width, y >= 0, y < height else { return false }
            return mask[y * width + x] > 0
        }

        for y in 0 ..< height {
            for x in 0 ..< width where mask[y * width + x] > 0 {
                if !foreground(x, y - 1) {
                    edges.append(MaskEdge(start: MaskVertex(x: x, y: y), end: MaskVertex(x: x + 1, y: y)))
                }
                if !foreground(x + 1, y) {
                    edges.append(MaskEdge(start: MaskVertex(x: x + 1, y: y), end: MaskVertex(x: x + 1, y: y + 1)))
                }
                if !foreground(x, y + 1) {
                    edges.append(MaskEdge(start: MaskVertex(x: x + 1, y: y + 1), end: MaskVertex(x: x, y: y + 1)))
                }
                if !foreground(x - 1, y) {
                    edges.append(MaskEdge(start: MaskVertex(x: x, y: y + 1), end: MaskVertex(x: x, y: y)))
                }
            }
        }
        guard !edges.isEmpty else { return [] }

        let loops = self.contourLoops(from: edges)
        guard let largest = loops.max(by: {
            abs(self.pixelPolygonArea($0)) < abs(self.pixelPolygonArea($1))
        }) else { return [] }

        let polygon = self.resampledContour(largest, maxPoints: 192)
        return polygon.map { vertex in
            return CGPoint(
                x: min(1, max(0, CGFloat(vertex.x) / CGFloat(width))),
                y: min(1, max(0, CGFloat(vertex.y) / CGFloat(height)))
            )
        }
    }

    private static func contourLoops(from edges: [MaskEdge]) -> [[MaskVertex]] {
        var outgoing: [MaskVertex: [MaskVertex]] = [:]
        for edge in edges {
            outgoing[edge.start, default: []].append(edge.end)
        }

        var unused = Set(edges)
        var loops: [[MaskVertex]] = []
        while let first = unused.first {
            var loop = [first.start]
            var current = first.start
            var next = first.end
            unused.remove(first)

            while true {
                loop.append(next)
                if next == loop[0] { break }

                guard let candidates = outgoing[next],
                      let chosen = candidates.first(where: { unused.contains(MaskEdge(start: next, end: $0)) })
                else { break }

                current = next
                next = chosen
                unused.remove(MaskEdge(start: current, end: next))
                if loop.count > edges.count + 1 { break }
            }

            if loop.count >= 4, loop.last == loop.first {
                loop.removeLast()
                loops.append(loop)
            }
        }
        return loops
    }

    private static func pixelPolygonArea(_ polygon: [MaskVertex]) -> Double {
        guard polygon.count >= 3 else { return 0 }
        var area = 0.0
        for index in polygon.indices {
            let a = polygon[index]
            let b = polygon[(index + 1) % polygon.count]
            area += Double(a.x * b.y - b.x * a.y)
        }
        return area * 0.5
    }

    private static func resampledContour(_ vertices: [MaskVertex], maxPoints: Int) -> [MaskVertex] {
        guard maxPoints > 0, vertices.count > maxPoints else { return vertices }
        let step = Double(vertices.count) / Double(maxPoints)
        var sampled: [MaskVertex] = []
        sampled.reserveCapacity(maxPoints)
        for index in 0 ..< maxPoints {
            let sourceIndex = min(vertices.count - 1, Int((Double(index) * step).rounded(.down)))
            let vertex = vertices[sourceIndex]
            if sampled.last != vertex {
                sampled.append(vertex)
            }
        }
        return sampled
    }
}
