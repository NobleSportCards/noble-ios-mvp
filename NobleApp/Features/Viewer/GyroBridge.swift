import CoreMotion
import Foundation
import WebKit

/// Streams device attitude into the viewer (`window.nobleGyro(pitch, roll)`)
/// so the card answers physical tilt. Baseline-relative: the attitude at
/// start is "neutral", deltas are clamped to ±0.35 rad and lightly smoothed.
final class GyroBridge {
    private let motion = CMMotionManager()
    private weak var webView: WKWebView?
    private var baselinePitch: Double?
    private var baselineRoll: Double?
    private var smoothedPitch: Double = 0
    private var smoothedRoll: Double = 0

    private let clamp = 0.35
    private let smoothing = 0.25

    func start(webView: WKWebView) {
        guard self.motion.isDeviceMotionAvailable else { return }
        self.webView = webView
        self.baselinePitch = nil
        self.baselineRoll = nil

        self.motion.deviceMotionUpdateInterval = 1.0 / 30.0
        self.motion.startDeviceMotionUpdates(to: .main) { [weak self] data, _ in
            guard let self, let attitude = data?.attitude else { return }

            if self.baselinePitch == nil {
                self.baselinePitch = attitude.pitch
                self.baselineRoll = attitude.roll
                return
            }

            let dPitch = max(-self.clamp, min(self.clamp, attitude.pitch - (self.baselinePitch ?? 0)))
            let dRoll = max(-self.clamp, min(self.clamp, attitude.roll - (self.baselineRoll ?? 0)))

            self.smoothedPitch += (dPitch - self.smoothedPitch) * self.smoothing
            self.smoothedRoll += (dRoll - self.smoothedRoll) * self.smoothing

            let js = String(
                format: "window.nobleGyro && window.nobleGyro(%.4f, %.4f);",
                smoothedPitch, smoothedRoll
            )
            self.webView?.evaluateJavaScript(js, completionHandler: nil)
        }
    }

    func stop() {
        self.motion.stopDeviceMotionUpdates()
        self.webView = nil
    }

    deinit {
        motion.stopDeviceMotionUpdates()
    }
}
