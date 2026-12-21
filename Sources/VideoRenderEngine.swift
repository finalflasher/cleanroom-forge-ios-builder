import Foundation
import AVFoundation
import CoreImage
import VideoToolbox
import UIKit

struct RenderProgressUpdate: Sendable {
    let progress: Double
    let fps: Double
    let etaLabel: String
    let statusMessage: String
    let isCooling: Bool
    let isPaused: Bool
}

/// Thread-safe foreground/background pause gate so locking the phone or switching apps
/// never crashes AVAssetWriter with AVFoundationErrorDomain -11847 / OSStatus -16121.
final class RenderLifecycleGate: @unchecked Sendable {
    private let lock = NSLock()
    private var backgrounded: Bool = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    var isBackgrounded: Bool {
        lock.lock()
        let v = backgrounded
        lock.unlock()
        return v
    }

    func setBackgrounded(_ flag: Bool) {
        lock.lock()
        backgrounded = flag
        let toResume: [CheckedContinuation<Void, Never>] = flag ? [] : waiters
        if !flag { waiters.removeAll() }
        lock.unlock()
        for c in toResume { c.resume() }
    }

    func waitUntilForeground() async {
        if !isBackgrounded { return }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            lock.lock()
            if !backgrounded {
                lock.unlock()
                cont.resume()
            } else {
                waiters.append(cont)
                lock.unlock()
            }
        }
    }
}

enum VideoRenderEngine {
    private enum SegmentExitReason {
        case finishedAll
        case pausedForBackground(resumeAtSec: Double, segmentURL: URL?, framesInSegment: Int)
        case interruptedRecoverable(resumeAtSec: Double)
    }

    /// Generates an instant 1-frame Before/After pair so the user can drag the split slider before rendering.
    static func generatePreviewPair(
        url: URL,
        atSeconds: Double,
        settings: RenderSettings,
        analysis: VideoAnalysisReport?,
        upscalerURL: URL?
    ) async throws -> (before: UIImage, after: UIImage) {
        let asset = AVURLAsset(url: url)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.requestedTimeToleranceBefore = .zero
        gen.requestedTimeToleranceAfter = .zero

        let t = CMTime(seconds: max(0, atSeconds), preferredTimescale: 600)
        let cgImg = try await gen.image(at: t).image
        let beforeUI = UIImage(cgImage: cgImg)

        let srcCI = CIImage(cgImage: cgImg)
        let mult = CGFloat(settings.scale.rawValue)
        let maxEdge: CGFloat = 3840
        let rawW = srcCI.extent.width * mult
        let rawH = srcCI.extent.height * mult
        let clamp = min(1.0, maxEdge / max(rawW, rawH))
        let targetSize = CGSize(
            width: max(64, ((rawW * clamp) / 2).rounded() * 2),
            height: max(64, ((rawH * clamp) / 2).rounded() * 2)
        )

        let preDown = resolvedPreDownscaleFactor(settings: settings, analysis: analysis)
        let pipeline = MetalEnhancePipeline(preserveHDR: false)
        pipeline.loadUpscalerIfAvailable(compiledURL: upscalerURL)
        let res = pipeline.enhanceFrame(srcCI, targetSize: targetSize, settings: settings, preDownscaleFactor: preDown)
        guard let outCG = pipeline.ciContext.createCGImage(res.image, from: CGRect(origin: .zero, size: targetSize)) else {
            return (beforeUI, beforeUI)
        }
        return (beforeUI, UIImage(cgImage: outCG))
    }

    static func resolvedPreDownscaleFactor(settings: RenderSettings, analysis: VideoAnalysisReport?) -> CGFloat {
        switch settings.preDownscale {
        case .off: return 1.0
        case .twoThirds: return 0.65
        case .half: return 0.50
        case .auto:
            guard let a = analysis, a.isFakeUpscaledBlur else { return 1.0 }
            return a.recommendedPreDownscale.factor
        }
    }

    /// Streams video frames through AVAssetReader -> Core ML / Metal -> Optical Flow -> AVAssetWriter
    /// with true audio/video interleaving, automatic pause-on-background + lossless segment resume (zero -11847 crashes),
    /// native 10-bit 420YpCbCr10 HDR buffers, Thermal Guard & full per-stage telemetry.
    static func renderVideo(
        sourceURL: URL,
        settings: RenderSettings,
        analysis: VideoAnalysisReport?,
        upscalerURL: URL?,
        upscalerName: String,
        rifeURL: URL?,
        lifecycleGate: RenderLifecycleGate,
        onProgress: @escaping @Sendable (RenderProgressUpdate) -> Void
    ) async throws -> URL {
        let asset = AVURLAsset(url: sourceURL)
        guard let videoTrack = try await asset.loadTracks(withMediaType: .video).first else {
            throw NSError(domain: "FluxaRender", code: 1, userInfo: [NSLocalizedDescriptionKey: "No video track found"])
        }

        let naturalSize = try await videoTrack.load(.naturalSize)
        let transform = try await videoTrack.load(.preferredTransform)
        let oriented = naturalSize.applying(transform)
        let srcW = abs(oriented.width)
        let srcH = abs(oriented.height)
        let srcFPS = max(1.0, Double(try await videoTrack.load(.nominalFrameRate)))
        let totalAssetDur = CMTimeGetSeconds(try await asset.load(.duration))

        let startSec = max(0, settings.trimStartSec)
        let endSec = (settings.trimEndSec > startSec && settings.trimEndSec <= totalAssetDur) ? settings.trimEndSec : totalAssetDur
        let clipDuration = max(0.2, endSec - startSec)

        let mult = CGFloat(settings.scale.rawValue)
        let rawW = srcW * mult
        let rawH = srcH * mult
        let clamp = min(1.0, 3840.0 / max(1, max(rawW, rawH)))
        let outW = max(64, Int(((rawW * clamp) / 2).rounded() * 2))
        let outH = max(64, Int(((rawH * clamp) / 2).rounded() * 2))
        let targetSize = CGSize(width: outW, height: outH)

        let desiredFPS: Double = {
            switch settings.targetFPS {
            case .original: return srcFPS
            case .fps60: return max(srcFPS, 60.0)
            case .fps120: return max(srcFPS, 120.0)
            }
        }()
        let interpEnabled = settings.interpEngineID != "off" && (desiredFPS > srcFPS * 1.15 || settings.slowMo != .none)
        let subSteps = interpEnabled ? max(1, min(4, Int((desiredFPS / srcFPS).rounded()) * settings.slowMo.rawValue)) : 1
        let outFPS = interpEnabled ? min(120.0, srcFPS * Double(subSteps) / Double(settings.slowMo.rawValue)) : srcFPS

        let useHEVC = (settings.codec == .hevc10Bit)
        let isHDR = (analysis?.isHDR10Bit ?? false) && settings.preserveHDR && useHEVC
        let preDownFactor = resolvedPreDownscaleFactor(settings: settings, analysis: analysis)

        let outDir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Renders", isDirectory: true)
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        let finalOutURL = outDir.appendingPathComponent("Fluxa_\(Int(Date().timeIntervalSince1970)).mp4")
        try? FileManager.default.removeItem(at: finalOutURL)

        let segTempDir = FileManager.default.temporaryDirectory.appendingPathComponent("FluxaSegs_\(UUID().uuidString.prefix(6))", isDirectory: true)
        try? FileManager.default.createDirectory(at: segTempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: segTempDir) }

        let pipeline = MetalEnhancePipeline(preserveHDR: isHDR)
        pipeline.loadUpscalerIfAvailable(compiledURL: upscalerURL)
        pipeline.loadRIFEIfAvailable(compiledURL: rifeURL)

        let startBattery = await MainActor.run { () -> Int in
            UIDevice.current.isBatteryMonitoringEnabled = true
            let lvl = UIDevice.current.batteryLevel
            return lvl >= 0 ? Int((lvl * 100).rounded()) : -1
        }

        let estTotalFrames = max(1, Int((clipDuration * srcFPS).rounded()))
        let renderStart = Date()

        var telemetry = RenderTelemetrySnapshot(
            sourceSummary: "\(Int(srcW))x\(Int(srcH)) @ \(String(format: "%.1f", srcFPS))fps (\(String(format: "%.1f", clipDuration))s)",
            outputSummary: "\(outW)x\(outH) @ \(Int(outFPS.rounded()))fps \(isHDR ? "HDR10" : "SDR") \(useHEVC ? "HEVC" : "H.264")",
            upscalerName: upscalerName,
            preDownscaleFactor: Double(preDownFactor),
            startBatteryPct: startBattery
        )
        DiagnosticsLogger.shared.log("RENDER", "Started \(telemetry.sourceSummary) -> \(telemetry.outputSummary) | engine=\(upscalerName) preDown=\(String(format: "%.2fx", preDownFactor))")

        var segmentURLs: [URL] = []
        var cursorSec = startSec
        var totalProcessedFrames = 0
        var totalWrittenFrames = 0
        var sumUpscaleMs = 0.0
        var sumFaceMs = 0.0
        var sumInterpMs = 0.0
        var sumEncodeMs = 0.0
        var tilesPerFrame = 0
        var sceneCuts = 0
        var thermalPauses = 0
        var bgPauses = 0
        var peakRAM = DiagnosticsLogger.appFootprintMB()
        var nextMilestonePct = 20

        var finishedCleanly = false
        defer {
            if !finishedCleanly {
                let elapsed = max(0.1, Date().timeIntervalSince(renderStart))
                let denom = Double(max(1, totalProcessedFrames))
                telemetry.tilesPerFrame = tilesPerFrame
                telemetry.framesProcessed = totalProcessedFrames
                telemetry.framesWritten = totalWrittenFrames
                telemetry.sceneCutsSkipped = sceneCuts
                telemetry.avgUpscaleMs = sumUpscaleMs / denom
                telemetry.avgFaceMs = sumFaceMs / denom
                telemetry.avgInterpMs = sumInterpMs / denom
                telemetry.avgEncodeMs = sumEncodeMs / denom
                telemetry.avgTotalMs = (elapsed * 1000.0) / denom
                telemetry.avgFPS = Double(totalProcessedFrames) / elapsed
                telemetry.elapsedSec = elapsed
                telemetry.thermalPauses = thermalPauses
                telemetry.backgroundPauses = bgPauses
                telemetry.segmentsStitched = max(1, segmentURLs.count)
                telemetry.peakFootprintMB = peakRAM
                telemetry.outcome = Task.isCancelled ? "Cancelled" : "Failed"
                DiagnosticsLogger.shared.recordRenderTelemetry(telemetry)
            }
        }

        let audioTrack = (settings.slowMo == .none) ? (try? await asset.loadTracks(withMediaType: .audio).first) : nil

        while cursorSec < endSec - (0.5 / srcFPS) {
            try Task.checkCancellation()

            if lifecycleGate.isBackgrounded {
                bgPauses += 1
                let pct = min(0.98, (cursorSec - startSec) / clipDuration)
                DiagnosticsLogger.shared.log("RENDER", "Paused for background at \(Int(pct * 100))% (t=\(String(format: "%.2fs", cursorSec)))")
                onProgress(RenderProgressUpdate(
                    progress: pct,
                    fps: 0,
                    etaLabel: "Paused",
                    statusMessage: "Paused in background · Open Fluxa to resume",
                    isCooling: false,
                    isPaused: true
                ))
                await lifecycleGate.waitUntilForeground()
                DiagnosticsLogger.shared.log("RENDER", "Resumed in foreground at t=\(String(format: "%.2fs", cursorSec))")
            }

            let segIndex = segmentURLs.count
            let segURL = segTempDir.appendingPathComponent("seg_\(segIndex).mp4")
            try? FileManager.default.removeItem(at: segURL)

            let exit = try await renderSegment(
                asset: asset,
                videoTrack: videoTrack,
                audioTrack: audioTrack,
                transform: transform,
                segStartSec: cursorSec,
                clipStartSec: startSec,
                clipEndSec: endSec,
                clipDuration: clipDuration,
                srcFPS: srcFPS,
                outFPS: outFPS,
                subSteps: subSteps,
                targetSize: targetSize,
                outW: outW,
                outH: outH,
                useHEVC: useHEVC,
                isHDR: isHDR,
                preDownFactor: preDownFactor,
                settings: settings,
                pipeline: pipeline,
                segURL: segURL,
                lifecycleGate: lifecycleGate,
                estTotalFrames: estTotalFrames,
                renderStart: renderStart,
                totalProcessedFrames: &totalProcessedFrames,
                totalWrittenFrames: &totalWrittenFrames,
                sumUpscaleMs: &sumUpscaleMs,
                sumFaceMs: &sumFaceMs,
                sumInterpMs: &sumInterpMs,
                sumEncodeMs: &sumEncodeMs,
                tilesPerFrame: &tilesPerFrame,
                sceneCuts: &sceneCuts,
                thermalPauses: &thermalPauses,
                peakRAM: &peakRAM,
                nextMilestonePct: &nextMilestonePct,
                onProgress: onProgress
            )

            switch exit {
            case .finishedAll:
                if FileManager.default.fileExists(atPath: segURL.path) {
                    segmentURLs.append(segURL)
                }
                cursorSec = endSec

            case .pausedForBackground(let resumeAtSec, let savedSeg, _):
                if let s = savedSeg {
                    segmentURLs.append(s)
                }
                cursorSec = max(cursorSec, resumeAtSec)
                bgPauses += 1
                let pct = min(0.98, (cursorSec - startSec) / clipDuration)
                DiagnosticsLogger.shared.log("RENDER", "Saved segment #\(segmentURLs.count) & paused for background at \(Int(pct * 100))% (resume=\(String(format: "%.2fs", cursorSec)))")
                onProgress(RenderProgressUpdate(
                    progress: pct,
                    fps: 0,
                    etaLabel: "Paused",
                    statusMessage: "Paused (\(Int(pct * 100))%) · Open Fluxa to resume",
                    isCooling: false,
                    isPaused: true
                ))
                await lifecycleGate.waitUntilForeground()
                DiagnosticsLogger.shared.log("RENDER", "Resuming from segment checkpoint t=\(String(format: "%.2fs", cursorSec))")

            case .interruptedRecoverable(let resumeAtSec):
                try? FileManager.default.removeItem(at: segURL)
                cursorSec = max(cursorSec, resumeAtSec)
                bgPauses += 1
                let pct = min(0.98, (cursorSec - startSec) / clipDuration)
                DiagnosticsLogger.shared.log("RENDER", "Recovered iOS background interrupt (-11847/-16121) — waiting for foreground to resume at \(String(format: "%.2fs", cursorSec))")
                onProgress(RenderProgressUpdate(
                    progress: pct,
                    fps: 0,
                    etaLabel: "Paused",
                    statusMessage: "Paused by iOS · Open Fluxa to auto-resume",
                    isCooling: false,
                    isPaused: true
                ))
                // Wait briefly then wait for foreground
                try await Task.sleep(nanoseconds: 500_000_000)
                await lifecycleGate.waitUntilForeground()
                DiagnosticsLogger.shared.log("RENDER", "Auto-resumed after iOS interrupt at t=\(String(format: "%.2fs", cursorSec))")
            }
        }

        guard !segmentURLs.isEmpty else {
            throw NSError(domain: "FluxaRender", code: 10, userInfo: [NSLocalizedDescriptionKey: "No video segments were written"])
        }

        if segmentURLs.count == 1 {
            try FileManager.default.moveItem(at: segmentURLs[0], to: finalOutURL)
        } else {
            onProgress(RenderProgressUpdate(
                progress: 0.99,
                fps: Double(totalProcessedFrames) / max(0.1, Date().timeIntervalSince(renderStart)),
                etaLabel: "Finalizing…",
                statusMessage: "Stitching \(segmentURLs.count) segments losslessly…",
                isCooling: false,
                isPaused: false
            ))
            try await stitchSegmentsLosslessly(segmentURLs, to: finalOutURL)
        }

        let elapsed = max(0.1, Date().timeIntervalSince(renderStart))
        let denom = Double(max(1, totalProcessedFrames))
        let endBattery = await MainActor.run { () -> Int in
            let lvl = UIDevice.current.batteryLevel
            return lvl >= 0 ? Int((lvl * 100).rounded()) : -1
        }

        telemetry.tilesPerFrame = tilesPerFrame
        telemetry.framesProcessed = totalProcessedFrames
        telemetry.framesWritten = totalWrittenFrames
        telemetry.sceneCutsSkipped = sceneCuts
        telemetry.avgUpscaleMs = sumUpscaleMs / denom
        telemetry.avgFaceMs = sumFaceMs / denom
        telemetry.avgInterpMs = sumInterpMs / denom
        telemetry.avgEncodeMs = sumEncodeMs / denom
        telemetry.avgTotalMs = (elapsed * 1000.0) / denom
        telemetry.avgFPS = Double(totalProcessedFrames) / elapsed
        telemetry.elapsedSec = elapsed
        telemetry.thermalPauses = thermalPauses
        telemetry.backgroundPauses = bgPauses
        telemetry.segmentsStitched = segmentURLs.count
        telemetry.endBatteryPct = endBattery
        telemetry.peakFootprintMB = peakRAM
        finishedCleanly = true
        telemetry.outcome = "Completed"
        DiagnosticsLogger.shared.recordRenderTelemetry(telemetry)
        DiagnosticsLogger.shared.log("RENDER", String(format: "Completed %dx%d @ %dfps in %.1fs (%.2f fps, upscale=%.0fms, interp=%.0fms, encode=%.0fms, bgPauses=%d, segs=%d)",
                                                      outW, outH, Int(outFPS.rounded()), elapsed, telemetry.avgFPS, telemetry.avgUpscaleMs, telemetry.avgInterpMs, telemetry.avgEncodeMs, bgPauses, segmentURLs.count))

        onProgress(RenderProgressUpdate(
            progress: 1.0,
            fps: telemetry.avgFPS,
            etaLabel: "Done",
            statusMessage: "Exported \(outW)×\(outH) · \(Int(outFPS.rounded()))fps",
            isCooling: false,
            isPaused: false
        ))
        return finalOutURL
    }

    // MARK: - Single Resumable Segment Renderer

    private static func renderSegment(
        asset: AVURLAsset,
        videoTrack: AVAssetTrack,
        audioTrack: AVAssetTrack?,
        transform: CGAffineTransform,
        segStartSec: Double,
        clipStartSec: Double,
        clipEndSec: Double,
        clipDuration: Double,
        srcFPS: Double,
        outFPS: Double,
        subSteps: Int,
        targetSize: CGSize,
        outW: Int,
        outH: Int,
        useHEVC: Bool,
        isHDR: Bool,
        preDownFactor: CGFloat,
        settings: RenderSettings,
        pipeline: MetalEnhancePipeline,
        segURL: URL,
        lifecycleGate: RenderLifecycleGate,
        estTotalFrames: Int,
        renderStart: Date,
        totalProcessedFrames: inout Int,
        totalWrittenFrames: inout Int,
        sumUpscaleMs: inout Double,
        sumFaceMs: inout Double,
        sumInterpMs: inout Double,
        sumEncodeMs: inout Double,
        tilesPerFrame: inout Int,
        sceneCuts: inout Int,
        thermalPauses: inout Int,
        peakRAM: inout Double,
        nextMilestonePct: inout Int,
        onProgress: @escaping @Sendable (RenderProgressUpdate) -> Void
    ) async throws -> SegmentExitReason {
        let segDur = max(0.05, clipEndSec - segStartSec)
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = CMTimeRange(
            start: CMTime(seconds: segStartSec, preferredTimescale: 600),
            duration: CMTime(seconds: segDur, preferredTimescale: 600)
        )

        let pixelFmt: OSType = isHDR ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_32BGRA
        let videoOutput = AVAssetReaderTrackOutput(
            track: videoTrack,
            outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: pixelFmt]
        )
        videoOutput.alwaysCopiesSampleData = false
        reader.add(videoOutput)

        var audioOutput: AVAssetReaderTrackOutput?
        if let aTrack = audioTrack {
            let pcmSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 48000,
                AVNumberOfChannelsKey: 2,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsNonInterleaved: false
            ]
            let ao = AVAssetReaderTrackOutput(track: aTrack, outputSettings: pcmSettings)
            ao.alwaysCopiesSampleData = false
            if reader.canAdd(ao) {
                reader.add(ao)
                audioOutput = ao
            }
        }

        let writer = try AVAssetWriter(outputURL: segURL, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true

        let bitrate = Int(Double(outW * outH) * outFPS * (useHEVC ? 0.14 : 0.22) * settings.quality)
        var compression: [String: Any] = [
            AVVideoAverageBitRateKey: max(4_000_000, min(65_000_000, bitrate)),
            AVVideoExpectedSourceFrameRateKey: outFPS
        ]
        if useHEVC && isHDR {
            compression[AVVideoProfileLevelKey] = kVTProfileLevel_HEVC_Main10_AutoLevel as String
        }

        var videoSettings: [String: Any] = [
            AVVideoCodecKey: useHEVC ? AVVideoCodecType.hevc : AVVideoCodecType.h264,
            AVVideoWidthKey: outW,
            AVVideoHeightKey: outH,
            AVVideoCompressionPropertiesKey: compression
        ]
        if isHDR {
            videoSettings[AVVideoColorPropertiesKey] = [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_2100_HLG,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020
            ]
        }

        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoInput.expectsMediaDataInRealTime = false
        let adaptorAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: pixelFmt,
            kCVPixelBufferWidthKey as String: outW,
            kCVPixelBufferHeightKey as String: outH,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: videoInput, sourcePixelBufferAttributes: adaptorAttrs)
        writer.add(videoInput)

        var audioInput: AVAssetWriterInput?
        if audioOutput != nil {
            let aacSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48000,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 256_000
            ]
            let ai = AVAssetWriterInput(mediaType: .audio, outputSettings: aacSettings)
            ai.expectsMediaDataInRealTime = false
            if writer.canAdd(ai) {
                writer.add(ai)
                audioInput = ai
            }
        }

        guard reader.startReading(), writer.startWriting() else {
            let err = reader.error ?? writer.error
            if isBackgroundInterruptError(err) {
                return .interruptedRecoverable(resumeAtSec: segStartSec)
            }
            throw NSError(domain: "FluxaRender", code: 2, userInfo: [NSLocalizedDescriptionKey: formatAVError(err, fallback: "Failed to initialize video pipeline")])
        }
        writer.startSession(atSourceTime: .zero)

        let outFrameDuration = CMTime(value: 1000, timescale: CMTimeScale((outFPS * 1000).rounded()))
        let segStartCMTime = CMTime(seconds: segStartSec, preferredTimescale: 600)

        var segWrittenFrames = 0
        var segProcessedFrames = 0
        var lastSrcTimestampSec = segStartSec
        var prevEnhanced: CIImage?
        var pendingAudioSample: CMSampleBuffer? = nil
        var audioEOF = (audioOutput == nil || audioInput == nil)

        func drainAudio(upTo targetPTS: CMTime) async throws {
            guard !audioEOF, let ao = audioOutput, let ai = audioInput else { return }
            while !audioEOF {
                let sample: CMSampleBuffer
                if let p = pendingAudioSample {
                    sample = p
                    pendingAudioSample = nil
                } else if let next = ao.copyNextSampleBuffer() {
                    sample = next
                } else {
                    audioEOF = true
                    break
                }
                let shiftedPTS = CMTimeSubtract(CMSampleBufferGetPresentationTimeStamp(sample), segStartCMTime)
                if shiftedPTS < .zero { continue }
                if shiftedPTS > targetPTS {
                    pendingAudioSample = sample
                    break
                }
                while !ai.isReadyForMoreMediaData {
                    try Task.checkCancellation()
                    if writer.status == .failed {
                        throw writer.error ?? NSError(domain: "FluxaRender", code: 4, userInfo: [NSLocalizedDescriptionKey: "Audio writer failed"])
                    }
                    try await Task.sleep(nanoseconds: 3_000_000)
                }
                if let shifted = shiftAudioSample(sample, newPTS: shiftedPTS) {
                    if !ai.append(shifted) && writer.status == .failed {
                        throw writer.error ?? NSError(domain: "FluxaRender", code: 4, userInfo: [NSLocalizedDescriptionKey: "Audio append failed"])
                    }
                }
            }
        }

        var pausedHit = false

        do {
            while let sample = videoOutput.copyNextSampleBuffer() {
                try Task.checkCancellation()

                // Cleanly pause BEFORE GPU/VideoToolbox gets revoked when user swipes Home or locks phone
                if lifecycleGate.isBackgrounded {
                    pausedHit = true
                    break
                }

                if writer.status == .failed {
                    throw writer.error ?? NSError(domain: "FluxaRender", code: 5, userInfo: [NSLocalizedDescriptionKey: "Video encoder failed"])
                }

                let thermal = ProcessInfo.processInfo.thermalState
                if thermal == .serious || thermal == .critical {
                    thermalPauses += 1
                    let pct = min(0.98, Double(totalProcessedFrames) / Double(estTotalFrames))
                    onProgress(RenderProgressUpdate(
                        progress: pct,
                        fps: 0,
                        etaLabel: "Cooling…",
                        statusMessage: "Thermal Guard active — cooling iPhone",
                        isCooling: true,
                        isPaused: false
                    ))
                    try await Task.sleep(nanoseconds: thermal == .critical ? 2_000_000_000 : 750_000_000)
                }

                let srcPTS = CMSampleBufferGetPresentationTimeStamp(sample)
                let srcSec = CMTimeGetSeconds(srcPTS)

                let enhancedResult: (image: CIImage, timing: FrameEnhanceTiming)? = autoreleasepool {
                    guard let pb = CMSampleBufferGetImageBuffer(sample) else { return nil }
                    var frameCI = CIImage(cvPixelBuffer: pb)
                    if !transform.isIdentity {
                        frameCI = frameCI.transformed(by: transform)
                    }
                    return pipeline.enhanceFrame(frameCI, targetSize: targetSize, settings: settings, preDownscaleFactor: preDownFactor)
                }
                guard let enhancedResult else { continue }
                let currentEnhanced = enhancedResult.image
                sumUpscaleMs += enhancedResult.timing.upscaleMs
                sumFaceMs += enhancedResult.timing.faceMs
                if enhancedResult.timing.tilesUsed > 0 { tilesPerFrame = enhancedResult.timing.tilesUsed }

                // Intermediate frames (60/120fps / Slow-Mo)
                if subSteps > 1, let prev = prevEnhanced {
                    let ti0 = CFAbsoluteTimeGetCurrent()
                    let cut = pipeline.isSceneCut(frameA: prev, frameB: currentEnhanced)
                    if cut { sceneCuts += 1 }
                    for step in 1..<subSteps {
                        let frac = Float(step) / Float(subSteps)
                        let midFrame: CIImage = autoreleasepool {
                            cut ? (frac < 0.5 ? prev : currentEnhanced) : pipeline.interpolateFrame(frameA: prev, frameB: currentEnhanced, t: frac, size: targetSize)
                        }
                        let pts = CMTimeMultiply(outFrameDuration, multiplier: Int32(segWrittenFrames))
                        let te0 = CFAbsoluteTimeGetCurrent()
                        try await appendCIFrame(midFrame, at: pts, adaptor: adaptor, input: videoInput, writer: writer, context: pipeline.ciContext, size: targetSize, isHDR: isHDR)
                        sumEncodeMs += (CFAbsoluteTimeGetCurrent() - te0) * 1000.0
                        segWrittenFrames += 1
                        totalWrittenFrames += 1
                    }
                    sumInterpMs += (CFAbsoluteTimeGetCurrent() - ti0) * 1000.0
                }

                let pts = CMTimeMultiply(outFrameDuration, multiplier: Int32(segWrittenFrames))
                let te0 = CFAbsoluteTimeGetCurrent()
                try await appendCIFrame(currentEnhanced, at: pts, adaptor: adaptor, input: videoInput, writer: writer, context: pipeline.ciContext, size: targetSize, isHDR: isHDR)
                sumEncodeMs += (CFAbsoluteTimeGetCurrent() - te0) * 1000.0
                segWrittenFrames += 1
                totalWrittenFrames += 1

                try await drainAudio(upTo: pts)

                prevEnhanced = currentEnhanced
                segProcessedFrames += 1
                totalProcessedFrames += 1
                lastSrcTimestampSec = max(lastSrcTimestampSec, srcSec + (1.0 / srcFPS))

                if totalProcessedFrames % 2 == 0 || totalProcessedFrames == estTotalFrames {
                    let elapsed = max(0.1, Date().timeIntervalSince(renderStart))
                    let fps = Double(totalProcessedFrames) / elapsed
                    let pct = min(0.98, Double(totalProcessedFrames) / Double(estTotalFrames))
                    let remFrames = max(0, estTotalFrames - totalProcessedFrames)
                    let remSec = fps > 0.05 ? Double(remFrames) / fps : 0
                    let etaStr = remSec < 60 ? String(format: "%.0fs left", remSec) : String(format: "%.0fm %.0fs left", remSec / 60, remSec.truncatingRemainder(dividingBy: 60))
                    onProgress(RenderProgressUpdate(
                        progress: pct,
                        fps: fps,
                        etaLabel: etaStr,
                        statusMessage: "\(outW)×\(outH) · \(Int(outFPS.rounded()))fps",
                        isCooling: false,
                        isPaused: false
                    ))

                    let ram = DiagnosticsLogger.appFootprintMB()
                    if ram > peakRAM { peakRAM = ram }
                    let pctInt = Int(pct * 100)
                    if pctInt >= nextMilestonePct {
                        let d = Double(max(1, totalProcessedFrames))
                        DiagnosticsLogger.shared.log("RENDER", String(format: "Milestone %d%% | %.2f fps | upscale=%.0fms interp=%.0fms encode=%.0fms | RAM=%.0fMB",
                                                                      pctInt, fps, sumUpscaleMs / d, sumInterpMs / d, sumEncodeMs / d, ram))
                        nextMilestonePct += 20
                    }
                }
            }

            if !pausedHit {
                try await drainAudio(upTo: CMTime.positiveInfinity)
            }
        } catch {
            reader.cancelReading()
            writer.cancelWriting()
            if isBackgroundInterruptError(error) || lifecycleGate.isBackgrounded {
                return .interruptedRecoverable(resumeAtSec: segStartSec)
            }
            throw NSError(domain: "FluxaRender", code: 9, userInfo: [NSLocalizedDescriptionKey: formatAVError(error, fallback: "Render failed")])
        }

        if segWrittenFrames == 0 {
            reader.cancelReading()
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: segURL)
            return pausedHit ? .pausedForBackground(resumeAtSec: segStartSec, segmentURL: nil, framesInSegment: 0) : .finishedAll
        }

        videoInput.markAsFinished()
        audioInput?.markAsFinished()
        await withCheckedContinuation { cont in
            writer.finishWriting { cont.resume() }
        }

        guard writer.status == .completed else {
            let err = writer.error ?? reader.error
            if isBackgroundInterruptError(err) || lifecycleGate.isBackgrounded {
                return .interruptedRecoverable(resumeAtSec: segStartSec)
            }
            throw NSError(domain: "FluxaRender", code: 3, userInfo: [NSLocalizedDescriptionKey: formatAVError(err, fallback: "Export failed")])
        }

        if pausedHit {
            return .pausedForBackground(resumeAtSec: lastSrcTimestampSec, segmentURL: segURL, framesInSegment: segProcessedFrames)
        }
        return .finishedAll
    }

    // MARK: - Lossless Multi-Segment Stitcher

    private static func stitchSegmentsLosslessly(_ urls: [URL], to outputURL: URL) async throws {
        let comp = AVMutableComposition()
        guard let compVideo = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw NSError(domain: "FluxaRender", code: 11, userInfo: [NSLocalizedDescriptionKey: "Failed to create composition video track"])
        }
        let compAudio = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        var insertCursor = CMTime.zero

        for url in urls {
            let segAsset = AVURLAsset(url: url)
            let segDur = try await segAsset.load(.duration)
            guard segDur > .zero else { continue }
            let range = CMTimeRange(start: .zero, duration: segDur)
            if let vt = try await segAsset.loadTracks(withMediaType: .video).first {
                try compVideo.insertTimeRange(range, of: vt, at: insertCursor)
            }
            if let at = try? await segAsset.loadTracks(withMediaType: .audio).first {
                try? compAudio?.insertTimeRange(range, of: at, at: insertCursor)
            }
            insertCursor = CMTimeAdd(insertCursor, segDur)
        }

        try? FileManager.default.removeItem(at: outputURL)
        guard let exporter = AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetPassthrough) else {
            throw NSError(domain: "FluxaRender", code: 12, userInfo: [NSLocalizedDescriptionKey: "Passthrough segment stitcher unavailable"])
        }
        exporter.outputURL = outputURL
        exporter.outputFileType = .mp4
        exporter.shouldOptimizeForNetworkUse = true

        await withCheckedContinuation { cont in
            exporter.exportAsynchronously { cont.resume() }
        }
        guard exporter.status == .completed else {
            throw NSError(domain: "FluxaRender", code: 13, userInfo: [NSLocalizedDescriptionKey: formatAVError(exporter.error, fallback: "Segment stitch failed")])
        }
    }

    // MARK: - Pixel Buffer & Error Helpers

    private static func appendCIFrame(
        _ image: CIImage,
        at pts: CMTime,
        adaptor: AVAssetWriterInputPixelBufferAdaptor,
        input: AVAssetWriterInput,
        writer: AVAssetWriter,
        context: CIContext,
        size: CGSize,
        isHDR: Bool
    ) async throws {
        while !input.isReadyForMoreMediaData {
            try Task.checkCancellation()
            if writer.status == .failed {
                throw writer.error ?? NSError(domain: "FluxaRender", code: 6, userInfo: [NSLocalizedDescriptionKey: "Video writer failed"])
            }
            try await Task.sleep(nanoseconds: 4_000_000)
        }
        guard let pool = adaptor.pixelBufferPool else {
            if writer.status == .failed {
                throw writer.error ?? NSError(domain: "FluxaRender", code: 7, userInfo: [NSLocalizedDescriptionKey: "Pixel buffer pool unavailable"])
            }
            return
        }
        var pbOut: CVPixelBuffer?
        let status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pbOut)
        guard status == kCVReturnSuccess, let pb = pbOut else {
            throw NSError(domain: "FluxaRender", code: 8, userInfo: [NSLocalizedDescriptionKey: "Pixel buffer allocation failed (code \(status))"])
        }

        autoreleasepool {
            let cs = isHDR
                ? (CGColorSpace(name: CGColorSpace.itur_2100_HLG) ?? CGColorSpaceCreateDeviceRGB())
                : CGColorSpaceCreateDeviceRGB()
            context.render(image, to: pb, bounds: CGRect(origin: .zero, size: size), colorSpace: cs)
        }

        if !adaptor.append(pb, withPresentationTime: pts) {
            throw writer.error ?? NSError(domain: "FluxaRender", code: 9, userInfo: [NSLocalizedDescriptionKey: "Failed to append video frame at \(String(format: "%.2fs", CMTimeGetSeconds(pts)))"])
        }
    }

    private static func isBackgroundInterruptError(_ error: Error?) -> Bool {
        guard let ns = error as NSError? else { return false }
        if ns.domain == AVFoundationErrorDomain && (ns.code == -11847 || ns.code == -11819) {
            return true
        }
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError,
           underlying.code == -16121 || underlying.code == -12903 || underlying.code == -11847 {
            return true
        }
        let desc = ns.localizedDescription.lowercased()
        return desc.contains("interrupted") || desc.contains("-16121") || desc.contains("-11847")
    }

    private static func formatAVError(_ error: Error?, fallback: String) -> String {
        guard let ns = error as NSError? else { return fallback }
        let reason = ns.localizedFailureReason ?? (ns.userInfo[NSUnderlyingErrorKey] as? NSError)?.localizedDescription
        if let reason, !reason.isEmpty {
            return "\(ns.localizedDescription) (\(ns.domain) \(ns.code): \(reason))"
        }
        return "\(ns.localizedDescription) (\(ns.domain) \(ns.code))"
    }

    private static func shiftAudioSample(_ sample: CMSampleBuffer, newPTS: CMTime) -> CMSampleBuffer? {
        var timing = CMSampleTimingInfo(
            duration: CMSampleBufferGetDuration(sample),
            presentationTimeStamp: newPTS,
            decodeTimeStamp: .invalid
        )
        var copy: CMSampleBuffer?
        CMSampleBufferCreateCopyWithNewTiming(
            allocator: kCFAllocatorDefault,
            sampleBuffer: sample,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleBufferOut: &copy
        )
        return copy
    }
}
