@testable import Noble
import UIKit
import XCTest

final class RealScanRegressionTests: XCTestCase {
    func testRealScanAuditAgainstDeviceExports() async throws {
        try await self.runRealScanAudit(forceIncludeBackPipeline: false)
    }

    func testRealScanAuditIncludingBacksAgainstDeviceExports() async throws {
        try await self.runRealScanAudit(forceIncludeBackPipeline: true)
    }

    func testGoldenAssetAuditAgainstBundledFixtures() throws {
        let filterPath = "/tmp/noble_golden_asset_filter.txt"
        let auditEnabled = FileManager.default.fileExists(atPath: "/tmp/noble_enable_golden_asset_audit")
        let requestedFixtures = (try? String(contentsOfFile: filterPath, encoding: .utf8))?
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") } ?? []
        guard auditEnabled || !requestedFixtures.isEmpty else {
            throw XCTSkip("Create /tmp/noble_enable_golden_asset_audit or /tmp/noble_golden_asset_filter.txt to run the slow golden asset audit.")
        }

        let outputRoot = URL(
            fileURLWithPath: ProcessInfo.processInfo.environment["NOBLE_GOLDEN_ASSET_AUDIT_OUTPUT"]
                ?? "/tmp/noble_golden_asset_regression",
            isDirectory: true
        )
        try? FileManager.default.removeItem(at: outputRoot)
        try FileManager.default.createDirectory(at: outputRoot, withIntermediateDirectories: true)

        let allFixtureNames = (1 ... 10).map { String(format: "golden%02d", $0) }
            + ["golden_user_front", "golden_user_back"]
        let fixtureNames = requestedFixtures.isEmpty
            ? allFixtureNames
            : allFixtureNames.filter { requestedFixtures.contains($0) }
        XCTAssertFalse(fixtureNames.isEmpty, "No bundled golden fixtures matched \(requestedFixtures).")
        let strict = ProcessInfo.processInfo.environment["NOBLE_GOLDEN_ASSET_STRICT"] == "1"
            || FileManager.default.fileExists(atPath: "/tmp/noble_golden_asset_strict")
        var summaries: [[String: Any]] = []
        var strictFailures: [String] = []

        for fixtureName in fixtureNames {
            print("Golden asset audit fixture: \(fixtureName)")
            let image = try XCTUnwrap(UIImage(named: fixtureName), "Missing bundled golden fixture \(fixtureName).")
            let capture = CaptureResult(
                frontFrames: [image],
                frontQuadHint: nil,
                backFrames: nil,
                backQuadHint: nil,
                holderType: .toploader
            )
            let asset = CardProcessingPipeline.process(capture)
            let fixtureOutput = outputRoot.appendingPathComponent(fixtureName, isDirectory: true)
            try FileManager.default.createDirectory(at: fixtureOutput, withIntermediateDirectories: true)
            try asset.rectifiedFront.jpegData(compressionQuality: 0.9)?
                .write(to: fixtureOutput.appendingPathComponent("front_rectified_current.jpg"))
            try asset.cutoutFront?.pngData()?
                .write(to: fixtureOutput.appendingPathComponent("front_cutout_current.png"))
            let frontRawCutouts = try Self.rawCutoutDiagnostics(
                image: image,
                output: fixtureOutput,
                side: "front",
                includeFull: false
            )
            let report = try Self.reportDictionary(asset.frontReport)
            summaries.append([
                "id": fixtureName,
                "frontInput": Self.inputDiagnostics(image),
                "front": report,
                "frontRawCutouts": frontRawCutouts
            ])

            if strict, asset.frontReport.retakeReason != nil || !asset.frontReport.cutoutSucceeded {
                strictFailures.append(
                    "\(fixtureName): retake=\(asset.frontReport.retakeReason ?? "nil") cutout=\(asset.frontReport.cutoutSucceeded)"
                )
            }
        }

        let summaryURL = outputRoot.appendingPathComponent("summary.json")
        let summaryData = try JSONSerialization.data(
            withJSONObject: summaries,
            options: [.prettyPrinted, .sortedKeys]
        )
        try summaryData.write(to: summaryURL)
        print("Golden asset audit summary: \(summaryURL.path)")

        XCTAssertEqual(summaries.count, fixtureNames.count)
        if strict, !strictFailures.isEmpty {
            XCTFail("Strict golden asset audit failed: \(strictFailures.joined(separator: "; "))")
        }
    }

    func testRealScanSegmenterProbeAgainstDeviceExports() throws {
        let rootPath = Self.optInPath(
            environmentKey: "NOBLE_REAL_SCAN_SEGMENTER_PROBE_ROOT",
            filePath: "/tmp/noble_real_scan_segmenter_probe_root.txt"
        )
        guard let rootPath, !rootPath.isEmpty else {
            throw XCTSkip("Set NOBLE_REAL_SCAN_SEGMENTER_PROBE_ROOT to probe real scan segmenter coverage.")
        }

        let root = URL(fileURLWithPath: rootPath, isDirectory: true)
        let outputRoot = URL(fileURLWithPath: "/tmp/noble_real_scan_segmenter_probe", isDirectory: true)
        try? FileManager.default.removeItem(at: outputRoot)
        try FileManager.default.createDirectory(at: outputRoot, withIntermediateDirectories: true)

        let scans = try FileManager.default
            .contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey])
            .filter { url in
                (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .filteredForRealScanAudit()

        var summaries: [[String: Any]] = []
        for scan in scans {
            let scanOutput = outputRoot.appendingPathComponent(scan.lastPathComponent, isDirectory: true)
            try FileManager.default.createDirectory(at: scanOutput, withIntermediateDirectories: true)
            var scanSummary: [String: Any] = ["id": scan.lastPathComponent]
            for (key, names) in [
                ("frontOriginal", ["diagnostic_front_original.jpg", "front.jpg"]),
                ("frontRectifiedExport", ["diagnostic_front_rectified.jpg", "front_rectified_current.jpg", "front_rect.jpg"]),
                ("frontTextureExport", ["front_texture_for_raw_cutout.jpg"]),
                ("backOriginal", ["diagnostic_back_original.jpg", "back.jpg"]),
                ("backRectifiedExport", ["diagnostic_back_rectified.jpg", "back_rectified_current.jpg", "back_rect.jpg"]),
                ("backTextureExport", ["back_texture_for_raw_cutout.jpg"])
            ] {
                guard let image = Self.loadImage(in: scan, names: names),
                      let cg = image.normalizedUp()?.cgImage else {
                    continue
                }
                var imageSummary: [String: Any] = ["stage": "loaded"]
                scanSummary[key] = imageSummary
                try Self.writeJSON(scanSummary, to: scanOutput.appendingPathComponent("probe_partial.json"))

                imageSummary["stage"] = "segmentBest"
                scanSummary[key] = imageSummary
                try Self.writeJSON(scanSummary, to: scanOutput.appendingPathComponent("probe_partial.json"))
                imageSummary["segmenter"] = Self.segmenterDictionary(MLCardSegmenter.shared.segmentBest(in: cg)) as Any
                if key.contains("Rectified") || key.contains("Texture") {
                    imageSummary["stage"] = "rectifiedSegmentationOutput"
                    scanSummary[key] = imageSummary
                    try Self.writeJSON(scanSummary, to: scanOutput.appendingPathComponent("probe_partial.json"))
                    imageSummary["rectifiedSegmentationOutput"] = Self.rectificationDictionary(
                        PerspectiveRectifier.rectifiedSegmentationOutput(from: image)
                    ) as Any
                }
                if key == "frontOriginal" || key == "backOriginal" {
                    imageSummary["stage"] = "runtimeRectification"
                    scanSummary[key] = imageSummary
                    try Self.writeJSON(scanSummary, to: scanOutput.appendingPathComponent("probe_partial.json"))
                    let reduction = GlareReducer.compositeRectifiedWithReport(
                        frames: [image],
                        liveQuadHint: nil,
                        manualQuad: nil,
                        videoFieldOfView: nil
                    )
                    imageSummary["runtimeRectification"] = Self.runtimeRectificationDictionary(
                        reduction.rectification
                    ) as Any
                }
                imageSummary["stage"] = "complete"
                scanSummary[key] = imageSummary
                try Self.writeJSON(scanSummary, to: scanOutput.appendingPathComponent("probe_partial.json"))
            }
            summaries.append(scanSummary)
            try Self.writeJSON(summaries, to: outputRoot.appendingPathComponent("summary_partial.json"))
        }

        let summaryURL = outputRoot.appendingPathComponent("summary.json")
        try Self.writeJSON(summaries, to: summaryURL)
        print("Real scan segmenter probe summary: \(summaryURL.path)")
        XCTAssertFalse(summaries.isEmpty)
    }

    func testRealScanRectifiedSegmentationWarpProbeAgainstDeviceExports() throws {
        let rootPath = Self.optInPath(
            environmentKey: "NOBLE_REAL_SCAN_WARP_PROBE_ROOT",
            filePath: "/tmp/noble_real_scan_warp_probe_root.txt"
        )
        guard let rootPath, !rootPath.isEmpty else {
            throw XCTSkip("Set NOBLE_REAL_SCAN_WARP_PROBE_ROOT to probe real scan segmentation warp candidates.")
        }

        let root = URL(fileURLWithPath: rootPath, isDirectory: true)
        let outputRoot = URL(fileURLWithPath: "/tmp/noble_real_scan_warp_probe", isDirectory: true)
        try? FileManager.default.removeItem(at: outputRoot)
        try FileManager.default.createDirectory(at: outputRoot, withIntermediateDirectories: true)

        let scans = try FileManager.default
            .contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey])
            .filter { url in
                (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .filteredForRealScanAudit()

        var summaries: [[String: Any]] = []
        for scan in scans {
            let scanOutput = outputRoot.appendingPathComponent(scan.lastPathComponent, isDirectory: true)
            try FileManager.default.createDirectory(at: scanOutput, withIntermediateDirectories: true)
            var scanSummary: [String: Any] = ["id": scan.lastPathComponent]

            for (side, names) in [
                ("front", ["diagnostic_front_original.jpg", "front.jpg"]),
                ("back", ["diagnostic_back_original.jpg", "back.jpg"])
            ] {
                guard let image = Self.loadImage(in: scan, names: names) else { continue }
                scanSummary["stage"] = "\(side):probeCandidates"
                try Self.writeJSON(scanSummary, to: scanOutput.appendingPathComponent("warp_probe_partial.json"))
                let candidates = PerspectiveRectifier.rectifiedSegmentationProbeCandidates(from: image)
                var candidateSummaries: [[String: Any]] = []
                for (index, candidate) in candidates.enumerated() {
                    let safeLabel = candidate.label
                        .replacingOccurrences(of: ".", with: "_")
                        .replacingOccurrences(of: "/", with: "_")
                    let filename = "\(side)_\(String(format: "%02d", index))_\(safeLabel).jpg"
                    try candidate.image.jpegData(compressionQuality: 0.88)?
                        .write(to: scanOutput.appendingPathComponent(filename))
                    candidateSummaries.append([
                        "index": index,
                        "label": candidate.label,
                        "image": filename,
                        "segmentation": Self.segmenterDictionary(candidate.segmentation) as Any,
                        "rectifiedSegmentationOutput": Self.rectificationDictionary(candidate.rectification) as Any
                    ])
                }
                scanSummary[side] = candidateSummaries
                scanSummary["stage"] = "\(side):complete"
                try Self.writeJSON(scanSummary, to: scanOutput.appendingPathComponent("warp_probe_partial.json"))
            }
            summaries.append(scanSummary)
            try Self.writeJSON(summaries, to: outputRoot.appendingPathComponent("summary_partial.json"))
        }

        let summaryURL = outputRoot.appendingPathComponent("summary.json")
        try Self.writeJSON(summaries, to: summaryURL)
        print("Real scan warp probe summary: \(summaryURL.path)")
        XCTAssertFalse(summaries.isEmpty)
    }

    func testRectifiedRealScanCutoutAuditAgainstDeviceExports() throws {
        let defaultRoot = "/tmp/noble_goal_scan_audit"
        let rootPath = Self.optInPath(
            environmentKey: "NOBLE_RECTIFIED_REAL_SCAN_AUDIT_ROOT",
            filePath: "/tmp/noble_rectified_real_scan_audit_root.txt"
        )
            ?? (FileManager.default.fileExists(atPath: defaultRoot) ? defaultRoot : nil)
        guard let rootPath, !rootPath.isEmpty else {
            throw XCTSkip("Set NOBLE_RECTIFIED_REAL_SCAN_AUDIT_ROOT to run the rectified real scan audit.")
        }

        let root = URL(fileURLWithPath: rootPath, isDirectory: true)
        let outputRoot = URL(
            fileURLWithPath: Self.optInPath(
                environmentKey: "NOBLE_RECTIFIED_REAL_SCAN_AUDIT_OUTPUT",
                filePath: "/tmp/noble_rectified_real_scan_audit_output.txt"
            )
                ?? "/tmp/noble_rectified_real_scan_cutout_audit",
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
            .filteredForRealScanAudit()

        var summaries: [[String: Any]] = []
        for scan in scans {
            let scanOutput = outputRoot.appendingPathComponent(scan.lastPathComponent, isDirectory: true)
            try FileManager.default.createDirectory(at: scanOutput, withIntermediateDirectories: true)
            var scanSummary: [String: Any] = ["id": scan.lastPathComponent]

            for side in ["front", "back"] {
                guard let rectified = Self.loadImage(
                    in: scan,
                    names: ["diagnostic_\(side)_rectified.jpg", "\(side)_rect.jpg"]
                ) else {
                    continue
                }

                try rectified.jpegData(compressionQuality: 0.9)?
                    .write(to: scanOutput.appendingPathComponent("\(side)_rectified_input.jpg"))
                let texture = TextureEnhancer.viewerFaithful(rectified) ?? rectified
                try texture.jpegData(compressionQuality: 0.9)?
                    .write(to: scanOutput.appendingPathComponent("\(side)_texture.jpg"))

                var sideSummary: [String: Any] = [
                    "stage": "texturePrepared",
                    "input": Self.imageSizeDictionary(rectified),
                    "textureWidth": Int(texture.size.width.rounded()),
                    "textureHeight": Int(texture.size.height.rounded())
                ]
                scanSummary[side] = sideSummary
                try Self.writeJSON(sideSummary, to: scanOutput.appendingPathComponent("\(side)_summary_partial.json"))

                sideSummary["stage"] = "rectifiedSegmentationOutput"
                scanSummary[side] = sideSummary
                try Self.writeJSON(sideSummary, to: scanOutput.appendingPathComponent("\(side)_summary_partial.json"))
                guard let segmentationRectification = PerspectiveRectifier.rectifiedSegmentationOutput(from: texture) else {
                    sideSummary["rectifiedSegmentationOutput"] = nil
                    sideSummary["stage"] = "noRectifiedSegmentationOutput"
                    scanSummary[side] = sideSummary
                    try Self.writeJSON(sideSummary, to: scanOutput.appendingPathComponent("\(side)_summary.json"))
                    continue
                }

                try segmentationRectification.image.jpegData(compressionQuality: 0.9)?
                    .write(to: scanOutput.appendingPathComponent("\(side)_segmented_rectified.jpg"))
                sideSummary["rectifiedSegmentationOutput"] = Self.rectificationDictionary(segmentationRectification)
                sideSummary["stage"] = "makeCutout"
                scanSummary[side] = sideSummary
                try Self.writeJSON(sideSummary, to: scanOutput.appendingPathComponent("\(side)_summary_partial.json"))

                let source = segmentationRectification.boundaryFit?.candidate?.source ?? "unknownBoundary"
                let cutout = CardMatteService.makeCutout(
                    from: segmentationRectification.image,
                    holderType: .raw,
                    cornerRadiusFraction: segmentationRectification.cornerRadiusFraction,
                    preciseCorners: segmentationRectification.preciseCorners,
                    segmentationPolygon: segmentationRectification.alphaPolygon,
                    boundaryRefinement: .interactive
                )
                try cutout?.image.pngData()?
                    .write(to: scanOutput.appendingPathComponent("\(side)_segmented_cutout.png"))
                sideSummary["cutout"] = Self.rawCutoutDictionary(
                    cutout,
                    boundarySource: source,
                    rectifiedSize: segmentationRectification.image.size,
                    preciseCorners: segmentationRectification.preciseCorners
                ) as Any
                sideSummary["transparentRGBContamination"] = cutout.map {
                    Self.transparentRGBContaminationDictionary($0.image)
                } as Any
                sideSummary["stage"] = "complete"

                scanSummary[side] = sideSummary

                try Self.writeJSON(sideSummary, to: scanOutput.appendingPathComponent("\(side)_summary.json"))
            }

            summaries.append(scanSummary)
            let partialURL = outputRoot.appendingPathComponent("summary_partial.json")
            try Self.writeJSON(summaries, to: partialURL)
        }

        let summaryURL = outputRoot.appendingPathComponent("summary.json")
        try Self.writeJSON(summaries, to: summaryURL)
        print("Rectified real scan cutout audit summary: \(summaryURL.path)")
        XCTAssertFalse(summaries.isEmpty)
    }

    private static func optInPath(environmentKey: String, filePath: String) -> String? {
        if let value = ProcessInfo.processInfo.environment[environmentKey],
           !value.isEmpty {
            return value
        }
        guard let fileValue = try? String(contentsOfFile: filePath, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !fileValue.isEmpty
        else { return nil }
        return fileValue
    }

    fileprivate static func realScanAuditFilter() -> Set<String> {
        let raw = Self.optInPath(
            environmentKey: "NOBLE_REAL_SCAN_FILTER",
            filePath: "/tmp/noble_real_scan_filter.txt"
        ) ?? ""
        let ids = raw
            .components(separatedBy: CharacterSet(charactersIn: ",\n"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
        return Set(ids)
    }

    private static func writeJSON(_ object: Any, to url: URL) throws {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: url)
    }

    private func runRealScanAudit(forceIncludeBackPipeline: Bool? = nil) async throws {
        let defaultRoot = "/tmp/noble_goal_scan_audit"
        let rootPath = Self.optInPath(
            environmentKey: "NOBLE_REAL_SCAN_AUDIT_ROOT",
            filePath: "/tmp/noble_real_scan_audit_root.txt"
        )
            ?? (FileManager.default.fileExists(atPath: defaultRoot) ? defaultRoot : nil)
        guard let rootPath, !rootPath.isEmpty else {
            throw XCTSkip("Set NOBLE_REAL_SCAN_AUDIT_ROOT to run the real scan audit.")
        }

        let root = URL(fileURLWithPath: rootPath, isDirectory: true)
        let defaultOutput = forceIncludeBackPipeline == true
            ? "/tmp/noble_real_scan_regression_back"
            : "/tmp/noble_real_scan_regression"
        let outputRoot = URL(
            fileURLWithPath: Self.optInPath(
                environmentKey: "NOBLE_REAL_SCAN_AUDIT_OUTPUT",
                filePath: "/tmp/noble_real_scan_audit_output.txt"
            )
                ?? defaultOutput,
            isDirectory: true
        )
        let includeFullCutoutDiagnostics = ProcessInfo.processInfo
            .environment["NOBLE_REAL_SCAN_FULL_CUTOUT_DIAGNOSTICS"] == "1"
        let includeBackPipeline = forceIncludeBackPipeline
            ?? (ProcessInfo.processInfo.environment["NOBLE_REAL_SCAN_INCLUDE_BACK"] == "1")
        let includeBackCutoutDiagnostics = includeBackPipeline
            && (forceIncludeBackPipeline == true
                || ProcessInfo.processInfo.environment["NOBLE_REAL_SCAN_BACK_CUTOUT_DIAGNOSTICS"] == "1")
        let useInstrumentedProcessing = ProcessInfo.processInfo.environment["NOBLE_REAL_SCAN_PROGRESS_AUDIT"] == "1"
            || FileManager.default.fileExists(atPath: "/tmp/noble_real_scan_progress_audit")
        let skipRawCutoutDiagnostics = ProcessInfo.processInfo
            .environment["NOBLE_REAL_SCAN_SKIP_RAW_CUTOUT_DIAGNOSTICS"] == "1"
            || FileManager.default.fileExists(atPath: "/tmp/noble_real_scan_skip_raw_cutout_diagnostics")
        try? FileManager.default.removeItem(at: outputRoot)
        try FileManager.default.createDirectory(at: outputRoot, withIntermediateDirectories: true)

        let scans = try FileManager.default
            .contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey])
            .filter { url in
                (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .filteredForRealScanAudit()

        var summaries: [[String: Any]] = []
        for scan in scans {
            let scanOutput = outputRoot.appendingPathComponent(scan.lastPathComponent, isDirectory: true)
            try FileManager.default.createDirectory(at: scanOutput, withIntermediateDirectories: true)
            var scanSummary: [String: Any] = ["id": scan.lastPathComponent, "stage": "loadingFrames"]
            try Self.writeJSON(scanSummary, to: scanOutput.appendingPathComponent("pipeline_partial.json"))
            guard let front = Self.loadImage(in: scan, names: ["diagnostic_front_original.jpg", "front.jpg"]) else {
                continue
            }
            let back = Self.loadImage(in: scan, names: ["diagnostic_back_original.jpg", "back.jpg"])
            let capture = CaptureResult(
                frontFrames: [front],
                frontQuadHint: nil,
                backFrames: includeBackPipeline ? back.map { [$0] } : nil,
                backQuadHint: nil,
                holderType: .raw
            )
            scanSummary["stage"] = "CardProcessingPipeline.process"
            try Self.writeJSON(scanSummary, to: scanOutput.appendingPathComponent("pipeline_partial.json"))
            let asset: ProcessedCardAsset
            if useInstrumentedProcessing {
                let scanID = scan.lastPathComponent
                let partialURL = scanOutput.appendingPathComponent("pipeline_partial.json")
                asset = await CardProcessingPipeline.processCloudPreferred(
                    capture,
                    cloudService: nil,
                    progress: { update in
                        let progressSummary: [String: Any] = [
                            "id": scanID,
                            "stage": "CardProcessingPipeline.progress",
                            "fraction": update.fraction,
                            "title": update.title,
                            "detail": update.detail
                        ]
                        try? Self.writeJSON(progressSummary, to: partialURL)
                    }
                )
            } else {
                asset = CardProcessingPipeline.process(capture)
            }
            scanSummary["stage"] = "writingArtifacts"
            try Self.writeJSON(scanSummary, to: scanOutput.appendingPathComponent("pipeline_partial.json"))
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
            scanSummary["stage"] = "rawFrontCutoutDiagnostics"
            try Self.writeJSON(scanSummary, to: scanOutput.appendingPathComponent("pipeline_partial.json"))
            let frontRawCutouts = skipRawCutoutDiagnostics
                ? nil
                : try Self.rawCutoutDiagnostics(
                    image: front,
                    output: scanOutput,
                    side: "front",
                    includeFull: includeFullCutoutDiagnostics
                )
            let backRawCutouts = includeBackCutoutDiagnostics && !skipRawCutoutDiagnostics
                ? try back.map {
                    scanSummary["stage"] = "rawBackCutoutDiagnostics"
                    try Self.writeJSON(scanSummary, to: scanOutput.appendingPathComponent("pipeline_partial.json"))
                    return try Self.rawCutoutDiagnostics(
                        image: $0,
                        output: scanOutput,
                        side: "back",
                        includeFull: includeFullCutoutDiagnostics
                    )
                }
                : nil
            scanSummary = [
                "id": scan.lastPathComponent,
                "stage": "complete",
                "frontInput": Self.inputDiagnostics(front),
                "backInput": back.map(Self.inputDiagnostics) as Any,
                "front": frontReport,
                "back": backReport as Any,
                "frontRawCutouts": frontRawCutouts as Any? ?? NSNull(),
                "backRawCutouts": backRawCutouts as Any? ?? NSNull()
            ]
            try Self.writeJSON(scanSummary, to: scanOutput.appendingPathComponent("pipeline_summary.json"))
            summaries.append(scanSummary)
            try Self.writeJSON(summaries, to: outputRoot.appendingPathComponent("summary_partial.json"))
        }

        XCTAssertFalse(summaries.isEmpty, "No real scans were found under \(root.path).")
        let summaryURL = outputRoot.appendingPathComponent("summary.json")
        try Self.writeJSON(summaries, to: summaryURL)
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

    private static func rawCutoutDiagnostics(
        image: UIImage,
        output: URL,
        side: String,
        includeFull: Bool
    ) throws -> [String: Any] {
        let reduction = GlareReducer.compositeRectifiedWithReport(
            frames: [image],
            liveQuadHint: nil,
            manualQuad: nil,
            videoFieldOfView: nil
        )
        let rectification = reduction.rectification
        let texture = TextureEnhancer.viewerFaithful(rectification.image) ?? rectification.image
        try texture.jpegData(compressionQuality: 0.9)?
            .write(to: output.appendingPathComponent("\(side)_texture_for_raw_cutout.jpg"))

        let interactive = CardMatteService.makeCutout(
            from: texture,
            holderType: .raw,
            cornerRadiusFraction: rectification.cornerRadiusFraction,
            preciseCorners: rectification.preciseCorners,
            segmentationPolygon: rectification.alphaPolygon,
            boundaryRefinement: .interactive
        )
        let quadOnly = CardMatteService.makeCutout(
            from: texture,
            holderType: .raw,
            cornerRadiusFraction: rectification.cornerRadiusFraction,
            preciseCorners: rectification.preciseCorners,
            segmentationPolygon: nil,
            boundaryRefinement: .interactive
        )
        let full = includeFull
            ? CardMatteService.makeCutout(
                from: texture,
                holderType: .raw,
                cornerRadiusFraction: rectification.cornerRadiusFraction,
                preciseCorners: rectification.preciseCorners,
                segmentationPolygon: rectification.alphaPolygon,
                boundaryRefinement: .full
            )
            : nil

        try interactive?.image.pngData()?
            .write(to: output.appendingPathComponent("\(side)_raw_cutout_interactive.png"))
        try quadOnly?.image.pngData()?
            .write(to: output.appendingPathComponent("\(side)_raw_cutout_quad_only.png"))
        if includeFull {
            try full?.image.pngData()?
                .write(to: output.appendingPathComponent("\(side)_raw_cutout_full.png"))
        }

        let source = rectification.boundaryFit?.candidate?.source ?? "unknownBoundary"
        var diagnostics: [String: Any] = [
            "source": source,
            "textureWidth": Int(texture.size.width.rounded()),
            "textureHeight": Int(texture.size.height.rounded())
        ]
        diagnostics["interactive"] = Self.rawCutoutDictionary(
            interactive,
            boundarySource: source,
            rectifiedSize: texture.size,
            preciseCorners: rectification.preciseCorners
        ) as Any
        diagnostics["quadOnly"] = Self.rawCutoutDictionary(
            quadOnly,
            boundarySource: source,
            rectifiedSize: texture.size,
            preciseCorners: rectification.preciseCorners
        ) as Any
        diagnostics["full"] = Self.rawCutoutDictionary(
            full,
            boundarySource: source,
            rectifiedSize: texture.size,
            preciseCorners: rectification.preciseCorners
        ) as Any
        return diagnostics
    }

    private static func rawCutoutDictionary(
        _ cutout: CardMatteService.Cutout?,
        boundarySource: String,
        rectifiedSize: CGSize,
        preciseCorners: CardQuad?
    ) -> [String: Any]? {
        guard let cutout else { return nil }
        let keepDiagnostics = CardProcessingPipeline.cutoutKeepDiagnostics(
            cutout,
            boundarySource: boundarySource,
            rectifiedSize: rectifiedSize,
            preciseCorners: preciseCorners
        )
        return [
            "width": Int(cutout.image.size.width.rounded()),
            "height": Int(cutout.image.size.height.rounded()),
            "keep": keepDiagnostics.keep,
            "keepDiagnostics": Self.keepDiagnosticsDictionary(keepDiagnostics),
            "metrics": Self.cutoutMetricsDictionary(cutout.metrics)
        ]
    }

    private static func keepDiagnosticsDictionary(
        _ diagnostics: CardProcessingPipeline.CutoutKeepDiagnostics
    ) -> [String: Any] {
        var output: [String: Any] = [
            "cutoutWidth": diagnostics.cutoutSize.width,
            "cutoutHeight": diagnostics.cutoutSize.height,
            "oversizePx": diagnostics.oversizePx,
            "oversizeTolerancePx": diagnostics.oversizeTolerancePx,
            "oversizeScore": diagnostics.oversizeScore,
            "cleanRecoveredDetectorBoundary": diagnostics.cleanRecoveredDetectorBoundary,
            "keep": diagnostics.keep
        ]
        if let expected = diagnostics.expectedCardSize {
            output["expectedWidth"] = expected.width
            output["expectedHeight"] = expected.height
        }
        return output
    }

    private static func cutoutMetricsDictionary(_ metrics: CardMatteService.CutoutMetrics) -> [String: Any] {
        [
            "alphaBounds": Self.rectDictionary(metrics.alphaBounds),
            "alphaBBoxAspect": metrics.alphaBBoxAspect,
            "opaqueBackgroundPixelCount": metrics.opaqueBackgroundPixelCount,
            "backgroundSliverScore": metrics.backgroundSliverScore,
            "rgbContaminationScore": metrics.rgbContaminationScore,
            "edgeCompletenessScore": metrics.edgeCompletenessScore,
            "transparentBorderErrorPx": metrics.transparentBorderErrorPx,
            "alphaFillRatio": metrics.alphaFillRatio
        ]
    }

    private static func transparentRGBContaminationDictionary(_ image: UIImage) -> [String: Any] {
        guard let cg = image.cgImage else {
            return ["sampled": 0, "contaminated": 0, "score": 0]
        }
        let width = cg.width
        let height = cg.height
        guard width > 1, height > 1 else {
            return ["sampled": 0, "contaminated": 0, "score": 0]
        }

        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        guard let ctx = CGContext(
            data: &rgba,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return ["sampled": 0, "contaminated": 0, "score": 0]
        }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))

        var sampled = 0
        var contaminated = 0
        for y in 0 ..< height {
            for x in 0 ..< width {
                let idx = y * width + x
                let o = idx * 4
                guard rgba[o + 3] < 8 else { continue }

                var nr = 0
                var ng = 0
                var nb = 0
                var ns = 0
                for yy in max(0, y - 4) ... min(height - 1, y + 4) {
                    for xx in max(0, x - 4) ... min(width - 1, x + 4) {
                        let n = (yy * width + xx) * 4
                        guard rgba[n + 3] > 192 else { continue }
                        nr += Int(rgba[n])
                        ng += Int(rgba[n + 1])
                        nb += Int(rgba[n + 2])
                        ns += 1
                    }
                }
                guard ns > 0 else { continue }

                sampled += 1
                let dr = Double(rgba[o]) - Double(nr) / Double(ns)
                let dg = Double(rgba[o + 1]) - Double(ng) / Double(ns)
                let db = Double(rgba[o + 2]) - Double(nb) / Double(ns)
                let distance = sqrt(dr * dr + dg * dg + db * db) / 441.7
                if distance > 0.24 {
                    contaminated += 1
                }
            }
        }

        return [
            "sampled": sampled,
            "contaminated": contaminated,
            "score": sampled > 0 ? Double(contaminated) / Double(sampled) : 0
        ]
    }

    private static func imageSizeDictionary(_ image: UIImage) -> [String: Any] {
        guard let cg = image.normalizedUp()?.cgImage else {
            return [
                "width": Int(image.size.width.rounded()),
                "height": Int(image.size.height.rounded())
            ]
        }
        return [
            "width": cg.width,
            "height": cg.height
        ]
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

    private static func segmenterDictionary(_ segmentation: MLCardSegmenter.Segmentation?) -> [String: Any]? {
        guard let segmentation else { return nil }
        return [
            "confidence": segmentation.confidence,
            "source": segmentation.source,
            "polygonCount": segmentation.polygon.count,
            "box": Self.rectDictionary(segmentation.boundary.boundingBox),
            "quad": Self.quadDictionary(segmentation.boundary)
        ]
    }

    private static func rectificationDictionary(_ rectification: RectificationOutput?) -> [String: Any]? {
        guard let rectification else { return nil }
        return [
            "source": rectification.boundaryFit?.candidate?.source as Any,
            "hasAlphaPolygon": rectification.alphaPolygon != nil,
            "cornerRadiusFraction": rectification.cornerRadiusFraction,
            "preciseCorners": rectification.preciseCorners.map(Self.quadDictionary) as Any,
            "width": Int(rectification.image.size.width.rounded()),
            "height": Int(rectification.image.size.height.rounded())
        ]
    }

    private static func runtimeRectificationDictionary(_ rectification: RectificationOutput) -> [String: Any] {
        [
            "source": rectification.boundaryFit?.candidate?.source as Any,
            "width": Int(rectification.image.size.width.rounded()),
            "height": Int(rectification.image.size.height.rounded()),
            "rectifiedSegmentationOutput": Self.rectificationDictionary(
                PerspectiveRectifier.rectifiedSegmentationOutput(from: rectification.image)
            ) as Any
        ]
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

private extension Array where Element == URL {
    func filteredForRealScanAudit() -> [URL] {
        let requested = RealScanRegressionTests.realScanAuditFilter()
        guard !requested.isEmpty else { return self }
        return self.filter { url in
            let id = url.lastPathComponent
            return requested.contains(id) || requested.contains { id.hasPrefix($0) }
        }
    }
}
