import Foundation
import AVFoundation
import UIKit
import SwiftUI

final class CameraManager: NSObject, ObservableObject {
    let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "com.finalflasher.spherehdr.camera")
    private let photoOutput = AVCapturePhotoOutput()
    private var currentDevice: AVCaptureDevice?
    private var currentInput: AVCaptureDeviceInput?

    @Published var isAuthorized = false
    @Published var isCapturing = false
    @Published var currentLens: LensOption = .ultraWide
    @Published var isExposureLocked = false
    @Published var hFovRad: Float = 72.0 * .pi / 180.0
    @Published var vFovRad: Float = 92.0 * .pi / 180.0
    @Published var statusError: String?

    private var activeCompletion: ((UIImage?) -> Void)?
    private var expectedBracketCount: Int = 1
    private var collectedBracketImages: [UIImage] = []
    private var activeHDRMode: HDRMode = .bracket3

    func checkPermissionsAndStart() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            DispatchQueue.main.async { self.isAuthorized = true }
            configureSession(lens: currentLens)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async { self?.isAuthorized = granted }
                if granted {
                    self?.configureSession(lens: self?.currentLens ?? .ultraWide)
                }
            }
        default:
            DispatchQueue.main.async {
                self.isAuthorized = false
                self.statusError = "Camera access denied. Enable it in Settings > SphereHDR."
            }
        }
    }

    func switchLens(_ lens: LensOption) {
        DispatchQueue.main.async {
            self.currentLens = lens
            self.isExposureLocked = false
        }
        configureSession(lens: lens)
    }

    func setExposureAndWBLock(_ locked: Bool) {
        sessionQueue.async { [weak self] in
            guard let self = self, let device = self.currentDevice else { return }
            do {
                try device.lockForConfiguration()
                if locked {
                    if device.isExposureModeSupported(.locked) {
                        device.exposureMode = .locked
                    }
                    if device.isWhiteBalanceModeSupported(.locked) {
                        device.whiteBalanceMode = .locked
                    }
                } else {
                    if device.isExposureModeSupported(.continuousAutoExposure) {
                        device.exposureMode = .continuousAutoExposure
                    }
                    if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                        device.whiteBalanceMode = .continuousAutoWhiteBalance
                    }
                }
                device.unlockForConfiguration()
                DispatchQueue.main.async { self.isExposureLocked = locked }
            } catch {
                // Ignore transient lock error
            }
        }
    }

    private func configureSession(lens: LensOption) {
        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            self.session.beginConfiguration()
            self.session.sessionPreset = .photo

            if let existing = self.currentInput {
                self.session.removeInput(existing)
                self.currentInput = nil
            }

            let deviceType: AVCaptureDevice.DeviceType =
                (lens == .ultraWide) ? .builtInUltraWideCamera : .builtInWideAngleCamera

            let device = AVCaptureDevice.default(deviceType, for: .video, position: .back)
                ?? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)

            guard let cam = device else {
                self.session.commitConfiguration()
                DispatchQueue.main.async { self.statusError = "No rear camera available." }
                return
            }

            do {
                try cam.lockForConfiguration()
                if cam.isGeometricDistortionCorrectionSupported {
                    cam.isGeometricDistortionCorrectionEnabled = true
                }
                cam.unlockForConfiguration()

                let input = try AVCaptureDeviceInput(device: cam)
                if self.session.canAddInput(input) {
                    self.session.addInput(input)
                    self.currentInput = input
                    self.currentDevice = cam
                }
                if !self.session.outputs.contains(self.photoOutput), self.session.canAddOutput(self.photoOutput) {
                    self.session.addOutput(self.photoOutput)
                    self.photoOutput.maxPhotoQualityPrioritization = .quality
                }

                // Read exact sensor FOV (long edge of 4:3 sensor = vertical FOV in portrait)
                let gdcFactor: Float = cam.isGeometricDistortionCorrectionEnabled
                    ? max(0.82, min(1.0, 1.0 - (cam.activeFormat.geometricDistortionCorrectedVideoFieldOfView > 0 ? 0 : 0)))
                    : 1.0
                let rawDeg: Float = cam.activeFormat.geometricDistortionCorrectedVideoFieldOfView > 10
                    ? cam.activeFormat.geometricDistortionCorrectedVideoFieldOfView
                    : cam.activeFormat.videoFieldOfView
                let longEdgeDeg = max(45.0, min(122.0, rawDeg * gdcFactor))
                let vRad = longEdgeDeg * .pi / 180.0
                let hRad = 2.0 * atan(tan(vRad * 0.5) * (3.0 / 4.0))

                DispatchQueue.main.async {
                    self.vFovRad = vRad
                    self.hFovRad = hRad
                    self.statusError = nil
                }
            } catch {
                DispatchQueue.main.async { self.statusError = error.localizedDescription }
            }

            self.session.commitConfiguration()
            if !self.session.isRunning {
                self.session.startRunning()
            }
        }
    }

    func stop() {
        sessionQueue.async { [weak self] in
            if self?.session.isRunning == true {
                self?.session.stopRunning()
            }
        }
    }

    func capturePhoto(hdrMode: HDRMode, completion: @escaping (UIImage?) -> Void) {
        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            guard !self.isCapturing else {
                DispatchQueue.main.async { completion(nil) }
                return
            }

            DispatchQueue.main.async { self.isCapturing = true }
            self.activeCompletion = completion
            self.activeHDRMode = hdrMode
            self.collectedBracketImages = []

            let canBracket = (hdrMode == .bracket3)
                && (self.photoOutput.maxBracketedCapturePhotoCount >= 3)
                && (self.currentDevice != nil)

            if canBracket, let device = self.currentDevice {
                let minBias = device.minExposureTargetBias
                let maxBias = device.maxExposureTargetBias
                let biases: [Float] = [max(minBias, -2.0), 0.0, min(maxBias, 2.0)]
                let bracketed = biases.map {
                    AVCaptureAutoExposureBracketedStillImageSettings.autoExposureSettings(exposureTargetBias: $0)
                }
                let settings = AVCapturePhotoBracketSettings(
                    rawPixelFormatType: 0,
                    processedFormat: [AVVideoCodecKey: AVVideoCodecType.jpeg],
                    bracketedSettings: bracketed
                )
                settings.isLensStabilizationEnabled = self.photoOutput.isLensStabilizationDuringBracketedCaptureSupported
                self.expectedBracketCount = bracketed.count
                self.photoOutput.capturePhoto(with: settings, delegate: self)
            } else {
                let settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.jpeg])
                settings.photoQualityPrioritization = (hdrMode == .standard) ? .balanced : .quality
                self.expectedBracketCount = 1
                self.photoOutput.capturePhoto(with: settings, delegate: self)
            }
        }
    }
}

extension CameraManager: AVCapturePhotoCaptureDelegate {
    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        if let data = photo.fileDataRepresentation(), let img = UIImage(data: data) {
            collectedBracketImages.append(img)
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        let images = collectedBracketImages
        let mode = activeHDRMode
        let completion = activeCompletion
        collectedBracketImages = []
        activeCompletion = nil

        DispatchQueue.global(qos: .userInitiated).async {
            let finalImage: UIImage?
            if images.isEmpty {
                finalImage = nil
            } else if mode == .bracket3 && images.count >= 2 {
                finalImage = HDRProcessor.fuseBracket(images)
            } else if mode == .smartHDR {
                let norm = HDRProcessor.normalizePortrait(images[0], maxDimension: 1500)
                finalImage = HDRProcessor.enhanceSingleHDR(norm, subtle: false)
            } else {
                finalImage = HDRProcessor.normalizePortrait(images[0], maxDimension: 1500)
            }

            DispatchQueue.main.async {
                self.isCapturing = false
                completion?(finalImage)
            }
        }
    }
}

struct CameraPreviewView: UIViewRepresentable {
    let session: AVCaptureSession

    func makeUIView(context: Context) -> PreviewUIView {
        let view = PreviewUIView()
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill
        return view
    }

    func updateUIView(_ uiView: PreviewUIView, context: Context) {
        uiView.previewLayer.session = session
    }

    final class PreviewUIView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }
}
