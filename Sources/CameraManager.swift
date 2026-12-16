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
    @Published var evBias: Float = 0.0
    private var lastAppliedDetailMode: CaptureDetailMode?
    private var lastAppliedMaxShutter: Double = -1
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

    /// Manual EV / Exposure Compensation (-2.0 to +2.0 EV)
    func setEVBias(_ bias: Float) {
        let clampedUI = max(-2.0, min(2.0, bias))
        DispatchQueue.main.async { self.evBias = clampedUI }
        sessionQueue.async { [weak self] in
            guard let self = self, let cam = self.currentDevice else { return }
            let clampedHW = max(cam.minExposureTargetBias, min(cam.maxExposureTargetBias, clampedUI))
            do {
                try cam.lockForConfiguration()
                cam.setExposureTargetBias(clampedHW, completionHandler: nil)
                cam.unlockForConfiguration()
            } catch { }
        }
    }

    /// Updates hardware maxPhotoDimensions for 12MP / 24MP / 48MP capture on iPhone 16 Pro
    func applyCaptureDetailMode(_ mode: CaptureDetailMode) {
        sessionQueue.async { [weak self] in
            guard let self = self, let cam = self.currentDevice else { return }
            self.session.beginConfiguration()
            self.applyMaxPhotoDimensionsLocked(cam: cam, mode: mode)
            self.session.commitConfiguration()
        }
    }

    /// Unified 4K / 6K / 8K profile: automatically configures sensor MP (12/24/48MP), shutter speed cap & photo quality prioritization.
    func applyResolutionProfile(_ res: OutputResolution) {
        sessionQueue.async { [weak self] in
            guard let self = self, let cam = self.currentDevice else { return }
            self.session.beginConfiguration()
            self.applyMaxPhotoDimensionsLocked(cam: cam, mode: res.linkedDetailMode)
            switch res {
            case .res4K:
                self.photoOutput.maxPhotoQualityPrioritization = .speed
            case .res6K:
                self.photoOutput.maxPhotoQualityPrioritization = .balanced
            case .res8K:
                self.photoOutput.maxPhotoQualityPrioritization = .quality
            }
            self.session.commitConfiguration()

            do {
                try cam.lockForConfiguration()
                let targetMax = CMTime(seconds: res.maxShutterDurationSeconds, preferredTimescale: 1000)
                let minDur = cam.activeFormat.minExposureDuration
                let maxDur = cam.activeFormat.maxExposureDuration
                if CMTimeCompare(targetMax, minDur) >= 0 && CMTimeCompare(targetMax, maxDur) <= 0 {
                    cam.activeMaxExposureDuration = targetMax
                } else {
                    cam.activeMaxExposureDuration = .invalid
                }
                cam.unlockForConfiguration()
            } catch { }
        }
    }

    /// Lightweight autonomous hardware tuner: only updates sensor MP / shutter cap when the tier actually changes.
    func applyAutonomousDecision(_ decision: AutonomousDecision) {
        sessionQueue.async { [weak self] in
            guard let self = self, let cam = self.currentDevice else { return }
            let mpChanged = (self.lastAppliedDetailMode != decision.detailMode)
            let shutterChanged = abs(self.lastAppliedMaxShutter - decision.maxShutterSeconds) > 0.002
            guard mpChanged || shutterChanged else { return }

            if mpChanged {
                self.lastAppliedDetailMode = decision.detailMode
                self.session.beginConfiguration()
                self.applyMaxPhotoDimensionsLocked(cam: cam, mode: decision.detailMode)
                self.photoOutput.maxPhotoQualityPrioritization = decision.burstFrames >= 3 ? .quality : (decision.isShaky ? .speed : .balanced)
                self.session.commitConfiguration()
            }
            if shutterChanged {
                self.lastAppliedMaxShutter = decision.maxShutterSeconds
                do {
                    try cam.lockForConfiguration()
                    let targetMax = CMTime(seconds: decision.maxShutterSeconds, preferredTimescale: 1000)
                    let minDur = cam.activeFormat.minExposureDuration
                    let maxDur = cam.activeFormat.maxExposureDuration
                    if CMTimeCompare(targetMax, minDur) >= 0 && CMTimeCompare(targetMax, maxDur) <= 0 {
                        cam.activeMaxExposureDuration = targetMax
                    } else {
                        cam.activeMaxExposureDuration = .invalid
                    }
                    cam.unlockForConfiguration()
                } catch { }
            }
        }
    }

    private func applyMaxPhotoDimensionsLocked(cam: AVCaptureDevice, mode: CaptureDetailMode) {
        let supported = cam.activeFormat.supportedMaxPhotoDimensions
        guard !supported.isEmpty else { return }
        let targetW = mode.targetWidth
        let best = supported.min { a, b in
            abs(Int(a.width) - Int(targetW)) < abs(Int(b.width) - Int(targetW))
        } ?? supported.last!
        self.photoOutput.maxPhotoDimensions = best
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
                let wantHiRes = AppSettings.shared.captureDetailMode == .mp48
                let candidates = cam.formats.filter { fmt in
                    let dims = CMVideoFormatDescriptionGetDimensions(fmt.formatDescription)
                    let aspect = Float(dims.width) / max(1, Float(dims.height))
                    let is4x3 = abs(aspect - (4.0 / 3.0)) < 0.08
                    if wantHiRes {
                        return is4x3
                    }
                    let has60 = fmt.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= 59.5 }
                    return is4x3 && has60
                }
                if let best60 = candidates
                    .sorted(by: { a, b in
                        let da = CMVideoFormatDescriptionGetDimensions(a.formatDescription)
                        let db = CMVideoFormatDescriptionGetDimensions(b.formatDescription)
                        let maxA = a.supportedMaxPhotoDimensions.map { Int($0.width) * Int($0.height) }.max() ?? 0
                        let maxB = b.supportedMaxPhotoDimensions.map { Int($0.width) * Int($0.height) }.max() ?? 0
                        if maxA != maxB { return maxA > maxB }
                        return (da.width * da.height) > (db.width * db.height)
                    })
                    .first {
                    cam.activeFormat = best60
                }
                if cam.isGeometricDistortionCorrectionSupported {
                    cam.isGeometricDistortionCorrectionEnabled = true
                }
                let clampedEV = max(cam.minExposureTargetBias, min(cam.maxExposureTargetBias, self.evBias))
                cam.setExposureTargetBias(clampedEV, completionHandler: nil)
                cam.unlockForConfiguration()

                self.applyMaxPhotoDimensionsLocked(cam: cam, mode: AppSettings.shared.captureDetailMode)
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
            let baseEV = self.evBias

            // Case 1: HDR 3x Radiance Bracket (centered around user's manual EV bias!)
            if hdrMode == .bracket3 && maxBracket >= 3 && !isShaky, let device = self.currentDevice {
                let minBias = device.minExposureTargetBias
                let maxBias = device.maxExposureTargetBias
                let lowB = max(minBias, baseEV - 2.0)
                let midB = max(minBias, min(maxBias, baseEV))
                let highB = min(maxBias, baseEV + 2.0)
                let biases: [Float] = (burstFrames >= 4 && maxBracket >= 4)
                    ? [lowB, midB, midB, highB]
                    : [lowB, midB, highB]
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

            // Case 2: Adaptive Night-Mode Multi-Frame Burst Fusion
            let clampedBurst = min(max(1, burstFrames), maxBracket)
            if clampedBurst >= 2 && !isShaky, let device = self.currentDevice {
                self.activeIsBurstFusion = true
                let midB = max(device.minExposureTargetBias, min(device.maxExposureTargetBias, baseEV))
                let biases = [Float](repeating: midB, count: clampedBurst)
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

            // Case 3: Fast Single-Frame Capture (respects 12MP / 24MP / 48MP maxPhotoDimensions!)
            let settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: codec])
            settings.maxPhotoDimensions = self.photoOutput.maxPhotoDimensions
            if isShaky {
                settings.photoQualityPrioritization = .speed
            } else {
                settings.photoQualityPrioritization = (hdrMode == .standard) ? .balanced : .quality
            }
            self.activeBiases = [baseEV]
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
        let maxDim = CGFloat(AppSettings.shared.captureDetailMode.decodeMaxDimension)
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
                    maxDimension: maxDim
                )
            } else if mode == .bracket3 && dataList.count >= 2 {
                let usedBiases = Array(biases.prefix(dataList.count))
                finalBuffer = HDRProcessor.mergeBracketToLinearHDR(dataList: dataList, evBiases: usedBiases, maxDimension: maxDim)
            } else if mode == .smartHDR || mode == .bracket3 {
                finalBuffer = HDRProcessor.decodeToLinearHDR(data: dataList[0], expandToHDR: true, maxDimension: maxDim)
            } else {
                finalBuffer = HDRProcessor.decodeToLinearHDR(data: dataList[0], expandToHDR: false, maxDimension: maxDim)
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
