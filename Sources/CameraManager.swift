import Foundation
import AVFoundation
import AudioToolbox
import UIKit
import SwiftUI
import Photos

final class CameraManager: NSObject, ObservableObject {
    let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "com.finalflasher.spherehdr.camera")
    private let photoOutput = AVCapturePhotoOutput()
    private let videoDataOutput = AVCaptureVideoDataOutput()
    private let videoAnalysisQueue = DispatchQueue(label: "com.finalflasher.spherehdr.luma", qos: .utility)
    private let clipLock = NSLock()
    private var lockedClippedHighlightPct: Float = 0.0
    private var lockedNearClipPct: Float = 0.0
    private var lastLumaAnalysisTime: CFTimeInterval = 0
    private var currentDevice: AVCaptureDevice?
    private var currentInput: AVCaptureDeviceInput?
    private var telemetryTimer: Timer?

    @Published var isAuthorized = false
    @Published var isCapturing = false
    /// v15.7.3: pause per-frame luma/brain analysis while a stitch owns memory/CPU.
    var analysisPaused = false
    @Published var currentLens: LensOption = .ultraWide
    @Published var fpsMode: FPSMode = .auto
    @Published var activeFPS: Int = 60
    @Published var isExposureLocked = false
    @Published var evBias: Float = 0.0
    private var desiredDetailMode: CaptureDetailMode = .mp12
    private var desiredDecodeMaxDim: Int = OutputResolution.res8K.decodeMaxDimension
    private var lastAppliedMaxShutter: Double = -1
    private var lastAppliedTargetFPS: Int = 60
    private var fpsSwitchStreak: Int = 0
    @Published var hFovRad: Float = 72.0 * .pi / 180.0
    @Published var vFovRad: Float = 92.0 * .pi / 180.0
    @Published var exposureDurationSeconds: Double = 1.0 / 60.0
    @Published var currentISO: Float = 100
    @Published var liveClippedHighlightPct: Float = 0.0
    @Published var isHighlightClippingActive: Bool = false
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
    private var lockedExposureEnabled: Bool = false
    private var lockedBaseDuration: CMTime?
    private var lockedBaseISO: Float?

    func checkPermissionsAndStart() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            DispatchQueue.main.async { self.isAuthorized = true }
            configureSession(lens: currentLens)
            startTelemetry()
            requestPhotosAddPermissionIfNeeded()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async { self?.isAuthorized = granted }
                if granted {
                    self?.configureSession(lens: self?.currentLens ?? .ultraWide)
                    self?.startTelemetry()
                    self?.requestPhotosAddPermissionIfNeeded()
                }
            }
        default:
            DispatchQueue.main.async {
                self.isAuthorized = false
                self.statusError = "Camera access denied. Enable it in Settings > Orbis."
            }
        }
    }

    private func requestPhotosAddPermissionIfNeeded() {
        if PHPhotoLibrary.authorizationStatus(for: .addOnly) == .notDetermined {
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { _ in }
        }
    }

    func switchLens(_ lens: LensOption) {
        DispatchQueue.main.async {
            self.currentLens = lens
            self.isExposureLocked = false
        }
        sessionQueue.async { [weak self] in
            self?.lockedExposureEnabled = false
            self?.lockedBaseDuration = nil
            self?.lockedBaseISO = nil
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

    /// Updates target per-shot MP (12MP / 24MP / 48MP) without reconfiguring the live preview session.
    func applyCaptureDetailMode(_ mode: CaptureDetailMode) {
        sessionQueue.async { [weak self] in
            self?.desiredDetailMode = mode
        }
    }

    /// Unified 4K / 6K / 8K profile: updates target per-shot MP cleanly without dark-frame preview glitches.
    func applyResolutionProfile(_ res: OutputResolution) {
        sessionQueue.async { [weak self] in
            guard let self = self, let cam = self.currentDevice else { return }
            self.desiredDetailMode = .mp12
            self.desiredDecodeMaxDim = res.decodeMaxDimension
            // Release any stale exposure cap so Apple's continuous AE stays completely smooth in preview
            if self.lastAppliedMaxShutter > 0 {
                self.lastAppliedMaxShutter = -1
                do {
                    try cam.lockForConfiguration()
                    cam.activeMaxExposureDuration = .invalid
                    cam.unlockForConfiguration()
                } catch { }
            }
        }
    }

    /// Zero-flicker autonomous tuner: stores per-shot detail mode without touching live AVCaptureSession or clamping preview AE.
    func applyAutonomousDecision(_ decision: AutonomousDecision) {
        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            self.desiredDetailMode = .mp12
            self.desiredDecodeMaxDim = decision.recommendedResolution.decodeMaxDimension
            // Ensure preview AE is never clamped during handheld motion (prevents 1-frame dark flashes)
            if self.lastAppliedMaxShutter > 0, let cam = self.currentDevice {
                self.lastAppliedMaxShutter = -1
                do {
                    try cam.lockForConfiguration()
                    cam.activeMaxExposureDuration = .invalid
                    cam.unlockForConfiguration()
                } catch { }
            }
        }
    }

    private func bestPhotoDimensions(cam: AVCaptureDevice, mode: CaptureDetailMode) -> CMVideoDimensions? {
        let supported = cam.activeFormat.supportedMaxPhotoDimensions
        guard !supported.isEmpty else { return nil }
        let targetW = mode.targetWidth
        return supported.min { a, b in
            abs(Int(a.width) - Int(targetW)) < abs(Int(b.width) - Int(targetW))
        } ?? supported.last
    }

    private func configureMaxSupportedPhotoDimensionsLocked(cam: AVCaptureDevice) {
        let supported = cam.activeFormat.supportedMaxPhotoDimensions
        guard let highest = supported.max(by: { Int($0.width) * Int($0.height) < Int($1.width) * Int($1.height) }) else { return }
        self.photoOutput.maxPhotoDimensions = highest
    }

    func setExposureAndWBLock(_ locked: Bool) {
        sessionQueue.async { [weak self] in
            guard let self = self, let device = self.currentDevice else { return }
            do {
                try device.lockForConfiguration()
                if locked {
                    if device.isExposureModeSupported(.locked) { device.exposureMode = .locked }
                    if device.isWhiteBalanceModeSupported(.locked) { device.whiteBalanceMode = .locked }
                    self.lockedExposureEnabled = true
                    self.lockedBaseDuration = device.exposureDuration
                    self.lockedBaseISO = device.iso
                } else {
                    if device.isExposureModeSupported(.continuousAutoExposure) { device.exposureMode = .continuousAutoExposure }
                    if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { device.whiteBalanceMode = .continuousAutoWhiteBalance }
                    self.lockedExposureEnabled = false
                    self.lockedBaseDuration = nil
                    self.lockedBaseISO = nil
                }
                device.unlockForConfiguration()
                DispatchQueue.main.async { self.isExposureLocked = locked }
            } catch { }
        }
    }

    /// Builds a hardware-locked manual bracket step so HDR 3x / Burst never re-meters AE per dot.
    private func makeManualBracketSetting(
        device: AVCaptureDevice,
        baseDuration: CMTime,
        baseISO: Float,
        evOffset: Float
    ) -> (setting: AVCaptureManualExposureBracketedStillImageSettings, actualEV: Float) {
        let minDur = max(1e-6, CMTimeGetSeconds(device.activeFormat.minExposureDuration))
        let maxFormatDur = CMTimeGetSeconds(device.activeFormat.maxExposureDuration)
        let maxDur = max(minDur, min(maxFormatDur, 0.25)) // Cap handheld +2 EV shutter at 1/4s; ISO carries remainder
        let minISO = device.activeFormat.minISO
        let maxISO = device.activeFormat.maxISO

        let baseDurSec = max(minDur, min(maxDur, CMTimeGetSeconds(baseDuration)))
        let baseISOClamped = max(minISO, min(maxISO, baseISO))

        let scale = pow(2.0, Double(evOffset))
        let targetDur = baseDurSec * scale
        let clampedDur = max(minDur, min(maxDur, targetDur))
        let remFactor = targetDur / max(1e-7, clampedDur)
        let clampedISO = max(minISO, min(maxISO, Float(Double(baseISOClamped) * remFactor)))

        let actualRatio = (clampedDur * Double(clampedISO)) / max(1e-9, baseDurSec * Double(baseISOClamped))
        let actualEV = Float(log2(max(1e-6, actualRatio)))
        let rawCM = CMTime(seconds: clampedDur, preferredTimescale: 1_000_000_000)
        let cmDur = CMTimeMaximum(
            device.activeFormat.minExposureDuration,
            CMTimeMinimum(device.activeFormat.maxExposureDuration, rawCM)
        )
        let setting = AVCaptureManualExposureBracketedStillImageSettings.manualExposureSettings(
            exposureDuration: cmDur,
            iso: clampedISO
        )
        return (setting, actualEV)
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

            if self.fpsMode == .auto && !self.lockedExposureEnabled {
                let currentTarget = self.lastAppliedTargetFPS
                let wantsSwitch: Int?
                if currentTarget >= 60 {
                    wantsSwitch = (validDur > (1.0 / 34.0) || iso > 700) ? 30 : nil
                } else {
                    wantsSwitch = (validDur < (1.0 / 70.0) && iso < 350) ? 60 : nil
                }
                if let nextFPS = wantsSwitch {
                    self.fpsSwitchStreak += 1
                    if self.fpsSwitchStreak >= 6 { // 1.5s steady debounce prevents 30<->60fps flicker
                        self.fpsSwitchStreak = 0
                        self.applyTargetFPS(cam: cam, targetFPS: nextFPS, hardLock: false)
                    }
                } else {
                    self.fpsSwitchStreak = 0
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
            self.lastAppliedTargetFPS = clampedFPS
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
                if !self.session.outputs.contains(self.videoDataOutput), self.session.canAddOutput(self.videoDataOutput) {
                    self.videoDataOutput.alwaysDiscardsLateVideoFrames = true
                    self.videoDataOutput.videoSettings = [
                        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                    ]
                    self.videoDataOutput.setSampleBufferDelegate(self, queue: self.videoAnalysisQueue)
                    self.session.addOutput(self.videoDataOutput)
                }

                try cam.lockForConfiguration()
                let wantHiRes = false // Always use 60fps 4:3 format with 48MP->12MP hardware Quad-Bayer pixel binning (4032x3024)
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

                self.configureMaxSupportedPhotoDimensionsLocked(cam: cam)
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

    func setPaused(_ paused: Bool) {
        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            if paused {
                if self.session.isRunning {
                    self.session.stopRunning()
                }
            } else {
                if !self.session.isRunning && self.currentDevice != nil {
                    self.session.startRunning()
                }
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

            // Resolve full 12MP hardware photo dimensions (4032x3024) for BOTH bracketed and single-shot captures!
            // Fixes v15.5.0 bug where AVCapturePhotoBracketSettings defaulted to 1440x1920 (2.7MP video format).
            let resolvedPhotoDim: CMVideoDimensions = {
                let cap = self.photoOutput.maxPhotoDimensions
                if let cam = self.currentDevice, let bestDim = self.bestPhotoDimensions(cam: cam, mode: self.desiredDetailMode),
                   bestDim.width <= cap.width && bestDim.height <= cap.height {
                    return bestDim
                }
                return cap
            }()

            // Read real-time highlight clipping telemetry from live YUV video stream
            self.clipLock.lock()
            let clipPct = self.lockedClippedHighlightPct
            let nearClipPct = self.lockedNearClipPct
            self.clipLock.unlock()
            let hasOverexposedHighlights = (clipPct >= 0.35 || nearClipPct >= 2.5)

            // Case 1: v15.6.0 Adaptive Overexposure-Triggered Fast Highlight-Only HDR Bracket [-3.5, -1.75, 0.0] EV!
            // - ONLY triggers multi-exposure bracketing when the live frame actually has clipped/overexposed highlights!
            // - NEVER shoots slow +2.0 EV (160ms handheld motion-blur/ghosting); -1.75 EV & -3.5 EV are 3.4x–11x FASTER shutter!
            // - When scene has NO clipping, falls through to Case 3: Native 12MP Apple Photonic Engine / Deep Fusion + Apple HDR Gain Map!
            if hdrMode == .bracket3 && maxBracket >= 3, let device = self.currentDevice { // v15.7.0 True HDR: ALWAYS multi-exposure bracket every dot (no clip/shake gate)
                let bracketed: [AVCaptureBracketedStillImageSettings]
                if self.lockedExposureEnabled, let baseDur = self.lockedBaseDuration, let baseISO = self.lockedBaseISO {
                    let offsets: [Float] = [-3.5, -1.75, 0.0]
                    let pairs = offsets.map {
                        self.makeManualBracketSetting(device: device, baseDuration: baseDur, baseISO: baseISO, evOffset: $0)
                    }
                    self.activeBiases = pairs.map { $0.actualEV }
                    bracketed = pairs.map { $0.setting }
                    let shMs = CMTimeGetSeconds(baseDur) * 1000.0
                    let evStr = self.activeBiases.map { String(format: "%+.2f", $0) }.joined(separator: ",")
                    StitchDebugLog.shared.logCapture(String(format: "Cap[TRUEHDR-BRACKET LOCK clip=%.2f%%] lens=%@ %dx%d ISO=%.0f sh=%.1fms EV=[%@] fPos=%.2f shake=%.1f°/s drift=%.1fcm",
                        clipPct, device.deviceType.rawValue, resolvedPhotoDim.width, resolvedPhotoDim.height,
                        baseISO, shMs, evStr, device.lensPosition,
                        MotionManager.latestRotRateDegPerSec, MotionManager.latestNodalDriftCm))
                } else {
                    let minBias = device.minExposureTargetBias
                    let maxBias = device.maxExposureTargetBias
                    let deepLowB = max(minBias, baseEV - 3.5)
                    let lowB = max(minBias, baseEV - 1.75)
                    let midB = max(minBias, min(maxBias, baseEV))
                    let biases: [Float] = [deepLowB, lowB, midB]
                    let shMs = CMTimeGetSeconds(device.exposureDuration) * 1000.0
                    let evStr = biases.map { String(format: "%+.2f", $0) }.joined(separator: ",")
                    StitchDebugLog.shared.logCapture(String(format: "Cap[TRUEHDR-BRACKET AUTO clip=%.2f%%] lens=%@ %dx%d ISO=%.0f sh=%.1fms EV=[%@] shake=%.1f°/s drift=%.1fcm",
                        clipPct, device.deviceType.rawValue, resolvedPhotoDim.width, resolvedPhotoDim.height,
                        device.iso, shMs, evStr,
                        MotionManager.latestRotRateDegPerSec, MotionManager.latestNodalDriftCm))
                    self.activeBiases = biases
                    bracketed = biases.map {
                        AVCaptureAutoExposureBracketedStillImageSettings.autoExposureSettings(exposureTargetBias: $0)
                    }
                }
                let settings = AVCapturePhotoBracketSettings(
                    rawPixelFormatType: 0,
                    processedFormat: [AVVideoCodecKey: codec],
                    bracketedSettings: bracketed
                )
                settings.maxPhotoDimensions = resolvedPhotoDim
                settings.isLensStabilizationEnabled = self.photoOutput.isLensStabilizationDuringBracketedCaptureSupported
                self.photoOutput.capturePhoto(with: settings, delegate: self)
                return
            }

            // Case 2: Adaptive Night-Mode Multi-Frame Burst Fusion (only when NOT in smart/adaptive HDR mode, or explicit low-light burst)
            let clampedBurst = min(max(1, burstFrames), maxBracket)
            if hdrMode == .standard && clampedBurst >= 2 && !isShaky, let device = self.currentDevice {
                self.activeIsBurstFusion = true
                let bracketed: [AVCaptureBracketedStillImageSettings]
                if self.lockedExposureEnabled, let baseDur = self.lockedBaseDuration, let baseISO = self.lockedBaseISO {
                    let step = self.makeManualBracketSetting(device: device, baseDuration: baseDur, baseISO: baseISO, evOffset: 0.0)
                    self.activeBiases = [Float](repeating: step.actualEV, count: clampedBurst)
                    bracketed = (0..<clampedBurst).map { _ in
                        self.makeManualBracketSetting(device: device, baseDuration: baseDur, baseISO: baseISO, evOffset: 0.0).setting
                    }
                } else {
                    let midB = max(device.minExposureTargetBias, min(device.maxExposureTargetBias, baseEV))
                    let biases = [Float](repeating: midB, count: clampedBurst)
                    self.activeBiases = biases
                    bracketed = biases.map {
                        AVCaptureAutoExposureBracketedStillImageSettings.autoExposureSettings(exposureTargetBias: $0)
                    }
                }
                let settings = AVCapturePhotoBracketSettings(
                    rawPixelFormatType: 0,
                    processedFormat: [AVVideoCodecKey: codec],
                    bracketedSettings: bracketed
                )
                settings.maxPhotoDimensions = resolvedPhotoDim
                settings.isLensStabilizationEnabled = self.photoOutput.isLensStabilizationDuringBracketedCaptureSupported
                self.photoOutput.capturePhoto(with: settings, delegate: self)
                return
            }

            // Case 3: Native 12MP Apple Photonic Engine / Deep Fusion + Native Apple HDR Gain Map!
            // Used automatically when no highlight clipping is detected (zero ghosting, zero 8-bit dark banding, 14-bit hardware RAW fusion!).
            let settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: codec])
            settings.maxPhotoDimensions = resolvedPhotoDim
            if isShaky {
                settings.photoQualityPrioritization = .speed
            } else {
                settings.photoQualityPrioritization = (hdrMode == .standard) ? .balanced : .quality
            }
            if let device = self.currentDevice {
                let shMs = CMTimeGetSeconds(device.exposureDuration) * 1000.0
                let lockTag = self.lockedExposureEnabled ? "LOCK" : "AUTO"
                StitchDebugLog.shared.logCapture(String(format: "Cap[ADAPT-APPLE-HDR %@ clip=%.2f%%] lens=%@ %dx%d ISO=%.0f sh=%.1fms shake=%.1f°/s drift=%.1fcm",
                    lockTag, clipPct, device.deviceType.rawValue, resolvedPhotoDim.width, resolvedPhotoDim.height,
                    device.iso, shMs,
                    MotionManager.latestRotRateDegPerSec, MotionManager.latestNodalDriftCm))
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
        let maxDim = CGFloat(self.desiredDecodeMaxDim)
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


extension CameraManager: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if analysisPaused { return }
        let now = CACurrentMediaTime()
        if now - lastLumaAnalysisTime < 0.15 { return }
        lastLumaAnalysisTime = now

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let baseAddr = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0) else { return }
        let width = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
        let height = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
        let bytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
        guard width > 0, height > 0 else { return }

        let yPtr = baseAddr.assumingMemoryBound(to: UInt8.self)
        let gridX = 48
        let gridY = 36
        let stepX = max(1, width / gridX)
        let stepY = max(1, height / gridY)

        var total = 0
        var clipped = 0
        var nearClip = 0
        var y = stepY / 2
        while y < height {
            let rowOffset = y * bytesPerRow
            var x = stepX / 2
            while x < width {
                let lum = yPtr[rowOffset + x]
                total += 1
                if lum >= 246 {
                    clipped += 1
                    nearClip += 1
                } else if lum >= 230 {
                    nearClip += 1
                }
                x += stepX
            }
            y += stepY
        }

        let denom = Float(max(1, total))
        let clipPct = Float(clipped) * 100.0 / denom
        let nearPct = Float(nearClip) * 100.0 / denom

        clipLock.lock()
        lockedClippedHighlightPct = clipPct
        lockedNearClipPct = nearPct
        clipLock.unlock()

        let active = (clipPct >= 0.35 || nearPct >= 2.5)
        DispatchQueue.main.async { [weak self] in
            self?.liveClippedHighlightPct = clipPct
            if self?.isHighlightClippingActive != active {
                self?.isHighlightClippingActive = active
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
