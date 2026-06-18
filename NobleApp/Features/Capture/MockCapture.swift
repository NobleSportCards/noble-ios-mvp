import UIKit

/// Validation/test path: `--mock-capture` launch arg feeds bundled mock
/// card photos through the REAL processing pipeline (rectification, glare
/// composite, segmentation fallback, SwiftData persistence, viewer) — so
/// the full S2–S4 flow can be exercised on the Simulator, where the camera
/// doesn't exist. Camera capture itself (S1) still requires a device.
extension CaptureResult {
    @MainActor
    static func mockFromBundle() -> CaptureResult? {
        guard let front = UIImage(named: "card_lebron_exquisite_2003") else {
            assertionFailure("Mock asset missing — check Assets.xcassets")
            return nil
        }
        let back = UIImage(named: "card_lebron_exquisite_2003_back")

        // Three identical frames: the glare composite path runs for real
        // (min of identical frames = identity), exercising the same code
        // a device burst hits.
        return CaptureResult(
            frontFrames: [front, front, front],
            frontQuadHint: nil,
            backFrames: back.map { [$0, $0, $0] },
            backQuadHint: nil,
            holderType: .gradedSlab
        )
    }

    /// Device validation: the GOLDEN SET — real captures (angles, sideways,
    /// holo glare, toploader + raw, fronts + coloured backs) embedded as
    /// fixtures, so the real Vision+CoreImage pipeline can be checked on device
    /// via `--mock-hard-1`…`--mock-hard-12` without re-shooting. These are the
    /// same images the offline calibration harness (calibration/) runs on.
    /// Each is a single captured face → front-only; toploader (the default).
    @MainActor
    static func mockHard(index: Int) -> CaptureResult? {
        let n = max(1, min(12, index))
        let assetName = switch n {
        case 11: "golden_user_front"
        case 12: "golden_user_back"
        default: String(format: "golden%02d", n)
        }
        guard let front = UIImage(named: assetName) else {
            assertionFailure("Golden fixture missing — check Assets.xcassets")
            return nil
        }
        return CaptureResult(
            frontFrames: [front, front, front],
            frontQuadHint: nil,
            backFrames: nil,
            backQuadHint: nil,
            holderType: .toploader
        )
    }
}
