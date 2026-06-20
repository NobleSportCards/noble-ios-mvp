@testable import Noble
import UIKit
import XCTest

final class RealScanRegressionTests: XCTestCase {
    func testRealScanAuditAgainstDeviceExports() throws {
        let defaultRoot = "/tmp/noble_goal_scan_audit"
        let rootPath = ProcessInfo.processInfo.environment["NOBLE_REAL_SCAN_AUDIT_ROOT"]
            ?? (FileManager.default.fileExists(atPath: defaultRoot) ? defaultRoot : nil)
        guard let rootPath, !rootPath.isEmpty else {
            throw XCTSkip("Set NOBLE_REAL_SCAN_AUDIT_ROOT to run the real scan audit.")
        }

        let root = URL(fileURLWithPath: rootPath, isDirectory: true)
        let outputRoot = URL(
            fileURLWithPath: ProcessInfo.processInfo.environment["NOBLE_REAL_SCAN_AUDIT_OUTPUT"]
                ?? "/tmp/noble_real_scan_regression",
            isDirectory: true
        )
        try? FileManager.default.removeItem(at: outputRoot)
        try FileManager.default.createDirectory(at: outputRoot, withIntermediateDirectories: true)

        let scans = try FileManager.default
            .contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey])
            .filter { url in
                (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        var summaries: [[String: Any]] = []
        for scan in scans {
            guard let front = Self.loadImage(in: scan, names: ["diagnostic_front_original.jpg", "front.jpg"]) else {
                continue
            }
            let back = Self.loadImage(in: scan, names: ["diagnostic_back_original.jpg", "back.jpg"])
            let capture = CaptureResult(
                frontFrames: [front],
                frontQuadHint: nil,
                backFrames: back.map { [$0] },
                backQuadHint: nil,
                holderType: .raw
            )
            let asset = CardProcessingPipeline.process(capture)
            let scanOutput = outputRoot.appendingPathComponent(scan.lastPathComponent, isDirectory: true)
            try FileManager.default.createDirectory(at: scanOutput, withIntermediateDirectories: true)
            try asset.rectifiedFront.jpegData(compressionQuality: 0.9)?
                .write(to: scanOutput.appendingPathComponent("front_rectified_current.jpg"))
            try asset.cutoutFront?.pngData()?
                .write(to: scanOutput.appendingPathComponent("front_cutout_current.png"))
            if let rectifiedBack = asset.rectifiedBack {
                try rectifiedBack.jpegData(compressionQuality: 0.9)?
                    .write(to: scanOutput.appendingPathComponent("back_rectified_current.jpg"))
            }
            try asset.cutoutBack?.pngData()?
                .write(to: scanOutput.appendingPathComponent("back_cutout_current.png"))

            let frontReport = try Self.reportDictionary(asset.frontReport)
            let backReport = try asset.backReport.map(Self.reportDictionary)
            summaries.append([
                "id": scan.lastPathComponent,
                "frontInput": Self.inputDiagnostics(front),
                "backInput": back.map(Self.inputDiagnostics) as Any,
                "front": frontReport,
                "back": backReport as Any
            ])
        }

        XCTAssertFalse(summaries.isEmpty, "No real scans were found under \(root.path).")
        let summaryURL = outputRoot.appendingPathComponent("summary.json")
        let summaryData = try JSONSerialization.data(
            withJSONObject: summaries,
            options: [.prettyPrinted, .sortedKeys]
        )
        try summaryData.write(to: summaryURL)
        print("Real scan audit summary: \(summaryURL.path)")
    }

    private static func loadImage(in directory: URL, names: [String]) -> UIImage? {
        for name in names {
            let url = directory.appendingPathComponent(name)
            if let image = UIImage(contentsOfFile: url.path) {
                return image
            }
        }
        return nil
    }

    private static func reportDictionary(_ report: ProcessingQualityReport) throws -> [String: Any] {
        let data = try JSONEncoder().encode(report)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private static func inputDiagnostics(_ image: UIImage) -> [String: Any] {
        guard let cg = image.normalizedUp()?.cgImage else { return [:] }

        var output: [String: Any] = [
            "width": cg.width,
            "height": cg.height
        ]

        if let detection = MLCardDetector.shared.detectBest(in: cg) {
            output["detector"] = [
                "confidence": detection.confidence,
                "box": Self.rectDictionary(detection.boundingBox)
            ]
        }

        if let segmentation = MLCardSegmenter.shared.segmentBest(in: cg) {
            output["segmenter"] = [
                "confidence": segmentation.confidence,
                "source": segmentation.source,
                "polygonCount": segmentation.polygon.count,
                "box": Self.rectDictionary(segmentation.boundary.boundingBox),
                "quad": Self.quadDictionary(segmentation.boundary)
            ]
        }

        if let autoQuad = PerspectiveRectifier.autoQuad(for: image) {
            output["autoQuad"] = [
                "box": Self.rectDictionary(autoQuad.boundingBox),
                "quad": Self.quadDictionary(autoQuad)
            ]
        }

        return output
    }

    private static func quadDictionary(_ quad: CardQuad) -> [String: Any] {
        [
            "topLeft": Self.pointDictionary(quad.topLeft),
            "topRight": Self.pointDictionary(quad.topRight),
            "bottomRight": Self.pointDictionary(quad.bottomRight),
            "bottomLeft": Self.pointDictionary(quad.bottomLeft),
            "fillFraction": quad.fillFraction
        ]
    }

    private static func rectDictionary(_ rect: CGRect) -> [String: Any] {
        [
            "x": rect.origin.x,
            "y": rect.origin.y,
            "width": rect.size.width,
            "height": rect.size.height
        ]
    }

    private static func pointDictionary(_ point: CGPoint) -> [String: Any] {
        [
            "x": point.x,
            "y": point.y
        ]
    }
}
