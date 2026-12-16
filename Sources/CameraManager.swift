import Foundation
import AVFoundation
import AudioToolbox
import UIKit
import SwiftUI

final class CameraManager: NSObject, ObservableObject {
    let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "com.finalflasher.spherehdr.camera")
    private let photoOutput = AVCapturePhotoOutput()
    private var currentDevice: AVCaptureDevice?
    private var currentInput: AVCaptureDeviceInput?
    private var telemetryTimer: Timer?

    @Published var isAuthorized = false
    @Published var isCapturing = false
    @Published var currentLens: LensOption = .ultraWide
    @Published var fpsMode: FPSMode = .auto
    @Published var activeFPS: Int = 60
    @Published var isExposureLocked = false
    @Published var hFovRad: Float = 72.0 * .pi / 180.0
    @Published var vFovRad: Float = 92.0 * .pi / 180.0
    @Published var exposureDurationSeconds: Double = 1.0 / 60.0
    @Published var currentISO: Float = 100
    @Published var statusError: String?

    var isLowShutterSpeed: Bool {
        exposureDurationSeconds > (1.0 / 32.0)
    }

    var shutterLabel: String {
        let dur = max(0.0001, exposureDurationSeconds)
        if dur >= 0.5 {
            return String(format: "%.1fs", dur)
        } else {
            let denom = Int(round(1.0 / dur))
            return "1/\(max(1, denom))s"
        }
    }

    private var activeCompletion: ((HDRBuffer?) -> Void)?
    private var collectedPhotoData: [Data] = []
    private var activeBiases: [Float] = [0.0]
    private var activeHDRMode: HDRMode = .bracket3
    private var activeIsBurstFusion: Bool = false

    func checkPermissionsAndStart() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            DispatchQueue.main.async { self.isAuthorized = true }
            configureSession(lens: currentLens)
            startTelemetry()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async { self?.isAuthorized = granted }
                if granted {
                    self?.configureSession(lens: self?.currentLens ?? .ultraWide)
                    self?.startTelemetry()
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

    func setFPSMode(_ mode: FPSMode) {
        DispatchQueue.main.async { self.fpsMode = mode }
        sessionQueue.async { [weak self] in
            self?.applyFrameRateLocked(mode: mode)
        }
    }

    func setExposureAndWBLock(_ locked: Bool) {
        sessionQueue.async { [weak self] in
            guard let self = self, let device = self.currentDevice else { return }
            do {
                try device.lockForConfiguration()
                if locked {
                    if device.isExposureModeSupported(.locked) { device.exposureMode = .locked }
                    if device.isWhiteBalanceModeSupported(.locked) { device.whiteBalanceMode = .locked }
                } else {
                    if device.isExposureModeSupported(.continuousAutoExposure) { device.exposureMode = .continuousAutoExposure }
                    if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { device.whiteBalanceMode = .continuousAutoWhiteBalance }
                }
                device.unlockForConfiguration()
                DispatchQueue.main.async { self.isExposureLocked = locked }
            } catch { }
        }
    }

    private func startTelemetry() {
        DispatchQueue.main.async {
            self.telemetryTimer?.invalidate()
            self.telemetryTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
                self?.pollExposureTelemetry()
            }
        }
    }

    private func pollExposureTelemetry() {
        sessionQueue.async { [weak self] in
            guard let self = self, let cam = self.currentDevice else { return }
            let dur = CMTimeGetSeconds(cam.exposureDuration)
            let iso = cam.iso
            let validDur = (dur.isFinite && dur > 0) ? dur : (1.0 / 60.0)

            let minDur = CMTimeGetSeconds(cam.activeVideoMinFrameDuration)
            let maxFPSFromMin = (minDur.isFinite && minDur > 0) ? Int(round(1.0 / minDur)) : 60
            let shutterCapFPS = Int(round(1.0 / max(1.0 / 60.0, validDur)))
            let measuredFPS = min(maxFPSFromMin, max(15, shutterCapFPS))

            if self.fpsMode == .auto {
                let desiredFPS = (validDur > (1.0 / 40.0) || iso > 650) ? 30 : 60
                if desiredFPS != maxFPSFromMin {
                    self.applyTargetFPS(cam: cam, targetFPS: desiredFPS, hardLock: false)
                }
            }

            DispatchQueue.main.async {
                self.exposureDurationSeconds = validDur
                self.currentISO = iso
                self.activeFPS = (self.fpsMode == .fps60) ? min(60, measuredFPS) : measuredFPS
            }
        }
    }

    private func applyFrameRateLocked(mode: FPSMode) {
        guard let cam = currentDevice else { return }
        switch mode {
        case .fps60:
            applyTargetFPS(cam: cam, targetFPS: 60, hardLock: true)
        case .fps30:
            applyTargetFPS(cam: cam, targetFPS: 30, hardLock: true)
        case .auto:
            let dur = CMTimeGetSeconds(cam.exposureDuration)
            let target = (dur.isFinite && dur > (1.0 / 40.0)) ? 30 : 60
            applyTargetFPS(cam: cam, targetFPS: target, hardLock: false)
        }
    }

    private func applyTargetFPS(cam: AVCaptureDevice, targetFPS: Int, hardLock: Bool) {
        let supports60 = cam.activeFormat.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= 59.5 }
        let clampedFPS = (targetFPS >= 60 && supports60) ? 60 : 30
        do {
            try cam.lockForConfiguration()
            if hardLock {
                if cam.isLowLightBoostSupported {
                    cam.automaticallyEnablesLowLightBoostWhenAvailable = false
                }
                let exact = CMTime(value: 1, timescale: CMTimeScale(clampedFPS))
                cam.activeVideoMinFrameDuration = exact
                cam.activeVideoMaxFrameDuration = exact
            } else {
                cam.activeVideoMinFrameDuration = CMTime(value: 1, timescale: CMTimeScale(clampedFPS))
                cam.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: 24)
            }
            cam.unlockForConfiguration()
            DispatchQueue.main.async { self.activeFPS = clampedFPS }
        } catch { }
    }

    private func configureSession(lens: LensOption) {
        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            self.session.beginConfiguration()
            self.session.sessionPreset = .inputPriority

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

                try cam.lockForConfiguration()
                if let best60 = cam.formats
                    .filter({ fmt in
                        let dims = CMVideoFormatDescriptionGetDimensions(fmt.formatDescription)
                        let aspect = Float(dims.width) / max(1, Float(dims.height))
                        let is4x3 = abs(aspect - (4.0 / 3.0)) < 0.08
                        let has60 = fmt.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= 59.5 }
                        return is4x3 && has60
                    })
                    .sorted(by: { a, b in
                        let da = CMVideoFormatDescriptionGetDimensions(a.formatDescription)
                        let db = CMVideoFormatDescriptionGetDimensions(b.formatDescription)
                        return (da.width * da.height) > (db.width * db.height)
                    })
                    .first {
                    cam.activeFormat = best60
                }
                if cam.isGeometricDistortionCorrectionSupported {
                    cam.isGeometricDistortionCorrectionEnabled = true
                }
                cam.unlockForConfiguration()

                self.applyFrameRateLocked(mode: self.fpsMode)

                let rawDeg: Float = cam.activeFormat.geometricDistortionCorrectedVideoFieldOfView > 10
                    ? cam.activeFormat.geometricDistortionCorrectedVideoFieldOfView
                    : cam.activeFormat.videoFieldOfView
                let longEdgeDeg = max(45.0, min(122.0, rawDeg))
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
            self.applyFrameRateLocked(mode: self.fpsMode)
            if !self.session.isRunning {
                self.session.startRunning()
            }
        }
    }

    func stop() {
        DispatchQueue.main.async {
            self.telemetryTimer?.invalidate()
            self.telemetryTimer = nil
        }
        sessionQueue.async { [weak self] in
            if self?.session.isRunning == true {
                self?.session.stopRunning()
            }
        }
    }

    /// Adaptive Night-Mode Multi-Frame Burst & HDR Capture:
    /// - When camera is steady & Adaptive Fusion is enabled, captures up to 4 frames (respecting hardware maxBracketedCapturePhotoCount)
    ///   for temporal noise reduction + crisp detail fusion!
    /// - When camera is shaky, immediately falls back to fast single-frame prioritization so shutter doesn't drag or blur.
    func capturePhoto(
        hdrMode: HDRMode,
        burstFrames: Int = 1,
        isShaky: Bool = false,
        completion: @escaping (HDRBuffer?) -> Void
    ) {
        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            guard !self.isCapturing else {
                DispatchQueue.main.async { completion(nil) }
                return
            }

            DispatchQueue.main.async { self.isCapturing = true }
            self.activeCompletion = completion
            self.activeHDRMode = hdrMode
            self.collectedPhotoData = []
            self.activeIsBurstFusion = false

            let maxBracket = Int(self.photoOutput.maxBracketedCapturePhotoCount)
            let codec: AVVideoCodecType = self.photoOutput.availablePhotoCodecTypes.contains(.hevc) ? .hevc : .jpeg

            // Case 1: HDR 3x Radiance Bracket (3 frames, or 4 frames with double 0-EV midtone fusion when rock-solid!)
            if hdrMode == .bracket3 && maxBracket >= 3 && !isShaky, let device = self.currentDevice {
                let minBias = device.minExposureTargetBias
                let maxBias = device.maxExposureTargetBias
                let biases: [Float]
                if burstFrames >= 4 && maxBracket >= 4 {
                    biases = [max(minBias, -2.0), 0.0, 0.0, min(maxBias, 2.0)]
                } else {
                    biases = [max(minBias, -2.0), 0.0, min(maxBias, 2.0)]
                }
                self.activeBiases = biases
                let bracketed = biases.map {
                    AVCaptureAutoExposureBracketedStillImageSettings.autoExposureSettings(exposureTargetBias: $0)
                }
                let settings = AVCapturePhotoBracketSettings(
                    rawPixelFormatType: 0,
                    processedFormat: [AVVideoCodecKey: codec],
                    bracketedSettings: bracketed
                )
                settings.isLensStabilizationEnabled = self.photoOutput.isLensStabilizationDuringBracketedCaptureSupported
                self.photoOutput.capturePhoto(with: settings, delegate: self)
                return
            }

            // Case 2: Adaptive Night-Mode Multi-Frame Burst Fusion (2..4 zero-EV frames when camera is steady!)
            let clampedBurst = min(max(1, burstFrames), maxBracket)
            if clampedBurst >= 2 && !isShaky {
                self.activeIsBurstFusion = true
                let biases = [Float](repeating: 0.0, count: clampedBurst)
                self.activeBiases = biases
                let bracketed = biases.map {
                    AVCaptureAutoExposureBracketedStillImageSettings.autoExposureSettings(exposureTargetBias: $0)
                }
                let settings = AVCapturePhotoBracketSettings(
                    rawPixelFormatType: 0,
                    processedFormat: [AVVideoCodecKey: codec],
                    bracketedSettings: bracketed
                )
                settings.isLensStabilizationEnabled = self.photoOutput.isLensStabilizationDuringBracketedCaptureSupported
                self.photoOutput.capturePhoto(with: settings, delegate: self)
                return
            }

            // Case 3: Fast Single-Frame Capture (used when shaky or Quality = Fast -> zero motion blur!)
            let settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: codec])
            if isShaky {
                settings.photoQualityPrioritization = .speed
            } else {
                settings.photoQualityPrioritization = (hdrMode == .standard) ? .balanced : .quality
            }
            self.activeBiases = [0.0]
            self.photoOutput.capturePhoto(with: settings, delegate: self)
        }
    }
}

extension CameraManager: AVCapturePhotoCaptureDelegate {
    func photoOutput(_ output: AVCapturePhotoOutput, willCapturePhotoFor resolvedSettings: AVCaptureResolvedPhotoSettings) {
        if AppSettings.shared.silentShutter {
            AudioServicesDisposeSystemSoundID(1108)
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        if let data = photo.fileDataRepresentation() {
            collectedPhotoData.append(data)
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        let dataList = collectedPhotoData
        let biases = activeBiases
        let mode = activeHDRMode
        let isBurstFusion = activeIsBurstFusion
        let completion = activeCompletion
        collectedPhotoData = []
        activeCompletion = nil
        activeIsBurstFusion = false

        DispatchQueue.global(qos: .userInitiated).async {
            let finalBuffer: HDRBuffer?
            if dataList.isEmpty {
                finalBuffer = nil
            } else if isBurstFusion && dataList.count >= 2 {
                finalBuffer = HDRProcessor.fuseMultiFrameBurst(
                    dataList: dataList,
                    expandToHDR: (mode != .standard),
                    maxDimension: 1400
                )
            } else if mode == .bracket3 && dataList.count >= 2 {
                let usedBiases = Array(biases.prefix(dataList.count))
                finalBuffer = HDRProcessor.mergeBracketToLinearHDR(dataList: dataList, evBiases: usedBiases, maxDimension: 1400)
            } else if mode == .smartHDR || mode == .bracket3 {
                finalBuffer = HDRProcessor.decodeToLinearHDR(data: dataList[0], expandToHDR: true, maxDimension: 1400)
            } else {
                finalBuffer = HDRProcessor.decodeToLinearHDR(data: dataList[0], expandToHDR: false, maxDimension: 1400)
            }

            DispatchQueue.main.async {
                self.isCapturing = false
                completion?(finalBuffer)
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
