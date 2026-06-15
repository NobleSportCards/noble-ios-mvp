import AVFoundation
import Foundation
import Observation
import UIKit

/// Camera for the free-photo flow: live preview + a high-quality still burst.
/// No live frame analysis (precision happens in post-processing).
@Observable
final class CameraController: NSObject {
    nonisolated let session = AVCaptureSession()
    nonisolated let photoOutput = AVCapturePhotoOutput()

    var permissionStatus: AVAuthorizationStatus = .notDetermined
    var isConfigured: Bool = false

    @ObservationIgnored private var captureDevice: AVCaptureDevice?
    private var photoContinuation: CheckedContinuation<UIImage, Error>?

    /// Spacing between burst frames. Wider (vs. the old 120 ms) so the natural
    /// hand micro-movement over the ~0.5s burst shifts the viewing angle enough
    /// to MOVE a holographic glare band between frames — the GlareReducer
    /// min-composite then removes it (it can only remove specular that moves).
    /// AF/AE/AWB stay locked, so the frames are still radiometrically mergeable.
    @ObservationIgnored private let burstIntervalMillis = 240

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
        let alreadyConfigured = self.isConfigured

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

                    // Continuous AF/AE keeps the close-up card sharp while
                    // framing; the burst locks them just before firing.
                    if (try? device.lockForConfiguration()) != nil {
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

                session.commitConfiguration()
            }

            if !session.isRunning {
                session.startRunning()
            }
        }.value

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
