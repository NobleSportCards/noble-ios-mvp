import AVFoundation
import Foundation
import Observation
import UIKit

/// Camera for the free-photo flow: live preview + a high-quality still burst.
/// No live frame analysis (precision happens in post-processing).
///
/// `@MainActor`: the `@Observable` state (`permissionStatus`, `isConfigured`,
/// `videoFieldOfView`) is read on the main actor by SwiftUI and the capture
/// view-model, so its mutations must be main-isolated too — otherwise an off-main
/// write (a nonisolated `async` method resumes on the cooperative pool after
/// `await`) is a data race that can drop the observation and leave the permission
/// UI stale on device. The blocking AVCaptureSession work stays off-main inside
/// `Task.detached`.
@MainActor
@Observable
final class CameraController: NSObject {
    nonisolated let session = AVCaptureSession()
    nonisolated let photoOutput = AVCapturePhotoOutput()
    nonisolated let videoOutput = AVCaptureVideoDataOutput()

    var permissionStatus: AVAuthorizationStatus = .notDetermined
    var isConfigured: Bool = false

    @ObservationIgnored private var captureDevice: AVCaptureDevice?
    private var photoContinuation: CheckedContinuation<UIImage, Error>?
    @ObservationIgnored private let analysisQueue = DispatchQueue(label: "noble.camera.analysis", qos: .userInitiated)
    @ObservationIgnored private lazy var frameAnalyzer = FrameAnalyzer { [weak self] analysis in
        Task { @MainActor in
            self?.onAnalysis?(analysis)
        }
    }

    @ObservationIgnored var onAnalysis: ((LiveCaptureAnalysis) -> Void)?

    /// The active format's horizontal field of view (degrees), captured at
    /// configuration time. Feeds metric aspect recovery in rectification; nil
    /// when unavailable (e.g. Simulator) ⇒ the rectifier keeps its canonical snap.
    @ObservationIgnored private(set) var videoFieldOfView: Float?

    /// Spacing between burst frames. Wider (vs. the old 120 ms) so the natural
    /// hand micro-movement over the ~0.5s burst shifts the viewing angle enough
    /// to MOVE a holographic glare band between frames — the GlareReducer
    /// min-composite then removes it (it can only remove specular that moves).
    /// AF/AE/AWB stay locked, so the frames are still radiometrically mergeable.
    @ObservationIgnored private let burstIntervalMillis = 240
    @ObservationIgnored private let captureZoomFactor: CGFloat = 1.25

    override init() {
        super.init()
        self.permissionStatus = AVCaptureDevice.authorizationStatus(for: .video)
    }

    // MARK: — Permission + lifecycle

    func requestPermissionAndStart() async {
        if self.permissionStatus == .notDetermined {
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            self.permissionStatus = granted ? .authorized : .denied
        }
        guard self.permissionStatus == .authorized else { return }
        await self.configureAndStart()
    }

    private func configureAndStart() async {
        let session = self.session
        let photoOutput = self.photoOutput
        let videoOutput = self.videoOutput
        let analysisQueue = self.analysisQueue
        let alreadyConfigured = self.isConfigured
        let captureZoomFactor = self.captureZoomFactor
        let shouldAnalyzeFrames = self.onAnalysis != nil
        let frameAnalyzer = shouldAnalyzeFrames ? self.frameAnalyzer : nil

        let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
        self.captureDevice = device

        await Task.detached {
            if !alreadyConfigured {
                session.beginConfiguration()
                session.sessionPreset = .photo

                if let device,
                   let input = try? AVCaptureDeviceInput(device: device),
                   session.canAddInput(input)
                {
                    session.addInput(input)

                    // Use the wide lens with a modest optical/digital crop. This
                    // asks the user to hold the phone a bit higher, which reduces
                    // perspective distortion and avoids the ultra-close macro look.
                    if (try? device.lockForConfiguration()) != nil {
                        let zoom = min(
                            max(captureZoomFactor, device.minAvailableVideoZoomFactor),
                            device.maxAvailableVideoZoomFactor
                        )
                        device.videoZoomFactor = zoom
                        if device.isFocusModeSupported(.continuousAutoFocus) {
                            device.focusMode = .continuousAutoFocus
                        }
                        if device.isExposureModeSupported(.continuousAutoExposure) {
                            device.exposureMode = .continuousAutoExposure
                        }
                        device.unlockForConfiguration()
                    }
                }

                if session.canAddOutput(photoOutput) {
                    session.addOutput(photoOutput)
                    photoOutput.maxPhotoQualityPrioritization = .quality
                    // Full-sensor resolution for the highest-quality still.
                    if let device,
                       let maxDims = device.activeFormat.supportedMaxPhotoDimensions.max(by: {
                           Int($0.width) * Int($0.height) < Int($1.width) * Int($1.height)
                       })
                    {
                        photoOutput.maxPhotoDimensions = maxDims
                    }
                }

                if let frameAnalyzer, session.canAddOutput(videoOutput) {
                    videoOutput.alwaysDiscardsLateVideoFrames = true
                    videoOutput.videoSettings = [
                        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
                    ]
                    videoOutput.setSampleBufferDelegate(frameAnalyzer, queue: analysisQueue)
                    session.addOutput(videoOutput)
                    if let connection = videoOutput.connection(with: .video),
                       connection.isVideoRotationAngleSupported(90)
                    {
                        connection.videoRotationAngle = 90
                    }
                }

                session.commitConfiguration()
            }

            if !session.isRunning {
                session.startRunning()
            }
        }.value

        // Read the lens FOV AFTER the session is configured, so it reflects the
        // committed .photo active format (and thus the delivered still), not the
        // pre-config default. Feeds metric aspect recovery; robust to a sizeable
        // estimate error, and gated to well-conditioned poses downstream.
        if let fov = device?.activeFormat.videoFieldOfView, fov > 0 {
            self.videoFieldOfView = fov
        }

        self.isConfigured = true
    }

    func stop() {
        let session = self.session
        Task.detached {
            if session.isRunning {
                session.stopRunning()
            }
        }
    }

    // MARK: — Photo capture

    func capturePhoto(
        prioritization: AVCapturePhotoOutput.QualityPrioritization = .quality
    ) async throws -> UIImage {
        guard self.permissionStatus == .authorized else {
            throw CameraError.permissionDenied
        }
        guard self.photoContinuation == nil else {
            throw CameraError.captureInProgress
        }

        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UIImage, Error>) in
            self.photoContinuation = continuation

            let settings = AVCapturePhotoSettings()
            settings.photoQualityPrioritization = prioritization
            let dims = self.photoOutput.maxPhotoDimensions
            if dims.width > 0, dims.height > 0 {
                settings.maxPhotoDimensions = dims
            }
            if let connection = photoOutput.connection(with: .video),
               connection.isVideoRotationAngleSupported(90)
            {
                connection.videoRotationAngle = 90
            }

            self.photoOutput.capturePhoto(with: settings, delegate: self)
        }
    }

    /// Anti-glare + mergeable burst: `count` full-quality stills ~120ms apart.
    /// Focus/exposure/white-balance are LOCKED across the burst so the frames
    /// are radiometrically + geometrically consistent — the post-processing
    /// merges them for denoise/detail and min-composites for glare. Continuous
    /// AF/AE/AWB is restored afterwards for the live preview.
    func captureBurst(count: Int) async throws -> [UIImage] {
        self.lockForBurst()
        defer { self.unlockAfterBurst() }

        var frames: [UIImage] = []
        for index in 0 ..< max(1, count) {
            let frame = try await capturePhoto(prioritization: .quality)
            frames.append(frame)
            if index < count - 1 {
                try? await Task.sleep(for: .milliseconds(self.burstIntervalMillis))
            }
        }
        return frames
    }

    private func lockForBurst() {
        guard let device = self.captureDevice, (try? device.lockForConfiguration()) != nil else { return }
        if device.isFocusModeSupported(.locked) { device.focusMode = .locked }
        if device.isExposureModeSupported(.locked) { device.exposureMode = .locked }
        if device.isWhiteBalanceModeSupported(.locked) { device.whiteBalanceMode = .locked }
        device.unlockForConfiguration()
    }

    private func unlockAfterBurst() {
        guard let device = self.captureDevice, (try? device.lockForConfiguration()) != nil else { return }
        if device.isFocusModeSupported(.continuousAutoFocus) { device.focusMode = .continuousAutoFocus }
        if device.isExposureModeSupported(.continuousAutoExposure) { device.exposureMode = .continuousAutoExposure }
        if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
            device.whiteBalanceMode = .continuousAutoWhiteBalance
        }
        device.unlockForConfiguration()
    }
}

// MARK: — AVCapturePhotoCaptureDelegate

extension CameraController: AVCapturePhotoCaptureDelegate {
    nonisolated func photoOutput(
        _ output: AVCapturePhotoOutput,
        didFinishProcessingPhoto photo: AVCapturePhoto,
        error: Error?
    ) {
        let result: Result<UIImage, Error> = if let error {
            .failure(error)
        } else if let data = photo.fileDataRepresentation(),
                  let image = UIImage(data: data)
        {
            .success(image)
        } else {
            .failure(CameraError.invalidPhotoData)
        }

        Task { @MainActor in
            switch result {
            case .success(let image):
                self.photoContinuation?.resume(returning: image)
            case .failure(let error):
                self.photoContinuation?.resume(throwing: error)
            }
            self.photoContinuation = nil
        }
    }
}

// MARK: — Errors

enum CameraError: LocalizedError {
    case permissionDenied
    case captureInProgress
    case invalidPhotoData

    var errorDescription: String? {
        switch self {
        case .permissionDenied: "Camera access denied. Enable it in Settings → Noble."
        case .captureInProgress: "A capture is already in progress."
        case .invalidPhotoData: "Captured photo could not be decoded."
        }
    }
}
