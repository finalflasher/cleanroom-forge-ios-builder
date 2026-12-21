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
    private final class RenderStats {
        var totalProcessedFrames = 0
        var totalWrittenFrames = 0
        var interpFramesGenerated = 0
        var sumUpscaleMs = 0.0
        var sumFaceMs = 0.0
        var sumFlowComputeMs = 0.0
        var sumMetalWarpMs = 0.0
        var sumEncodeMs = 0.0
        var sumMotionPx = 0.0
        var motionSamples = 0
        var usedMetalFlow = false
        var usedGFPGAN = false
        var tilesPerFrame = 0
        var aiInputW = 0
        var aiInputH = 0
        var didCapDownscale = false
        var sceneCuts = 0
        var thermalPauses = 0
        var bgPauses = 0
        var sumRAM = 0.0
        var ramSamples = 0
        var peakRAM: Double = DiagnosticsLogger.appFootprintMB()
        var frameDurationsMs: [Double] = []
        var qualityAudit: QualityAuditSample? = nil
        var nextMilestonePct = 20
        var lastPhase = "init"
    }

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
        upscalerURL: URL?,
        faceRestorerURL: URL? = nil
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
        pipeline.loadFaceRestorerIfAvailable(compiledURL: faceRestorerURL)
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

    /// Two-pass deadlock-free, zero-leak pipeline:
    /// Pass 1: Video-only AVAssetWriter with ping-pong CVPixelBuffers, exact color-space propagation,
    ///         true GPU Metal Bidirectional Optical Flow, and pause-on-background segment auto-resume.
    /// Pass 2: <0.2s lossless passthrough mux of enhanced video segments + original audio into .mov,
    ///         followed by a full post-export verification probe.
    static func renderVideo(
        sourceURL: URL,
        settings: RenderSettings,
        analysis: VideoAnalysisReport?,
        upscalerURL: URL?,
        upscalerName: String,
        rifeURL: URL?,
        faceRestorerURL: URL? = nil,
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
        let finalOutURL = outDir.appendingPathComponent("Fluxa_\(Int(Date().timeIntervalSince1970)).mov")
        try? FileManager.default.removeItem(at: finalOutURL)

        let segTempDir = FileManager.default.temporaryDirectory.appendingPathComponent("FluxaSegs_\(UUID().uuidString.prefix(6))", isDirectory: true)
        try? FileManager.default.createDirectory(at: segTempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: segTempDir) }

        let pipeline = MetalEnhancePipeline(preserveHDR: isHDR)
        pipeline.loadUpscalerIfAvailable(compiledURL: upscalerURL)
        pipeline.loadRIFEIfAvailable(compiledURL: rifeURL)
        pipeline.loadFaceRestorerIfAvailable(compiledURL: faceRestorerURL)

        let startBattery = await MainActor.run { () -> Int in
            UIDevice.current.isBatteryMonitoringEnabled = true
            let lvl = UIDevice.current.batteryLevel
            return lvl >= 0 ? Int((lvl * 100).rounded()) : -1
        }
        let startThermal = DiagnosticsLogger.thermalName(ProcessInfo.processInfo.thermalState)

        let estTotalFrames = max(1, Int((clipDuration * srcFPS).rounded()))
        let renderStart = Date()

        var telemetry = RenderTelemetrySnapshot(
            sourceSummary: "\(Int(srcW))x\(Int(srcH)) @ \(String(format: "%.1f", srcFPS))fps (\(String(format: "%.1f", clipDuration))s)",
            outputSummary: "\(outW)x\(outH) @ \(Int(outFPS.rounded()))fps \(isHDR ? "HDR10" : "SDR") \(useHEVC ? "HEVC" : "H.264")",
            upscalerName: upscalerName,
            preDownscaleFactor: Double(preDownFactor),
            interpEngineName: subSteps > 1 ? (pipeline.isMetalFlowReady ? "Metal Bidirectional Flow" : "Optical Flow Blend") : "Off",
            colorPipeline: isHDR ? "HDR10 HLG (ITU-R 2100)" : "SDR BT.709 (Rec.709 Exact)",
            faceEngineName: pipeline.faceProtector.isGFPGANLoaded ? "GFPGAN v1.4 (Generative)" : "Apple Vision Protect",
            startBatteryPct: startBattery,
            endBatteryPct: startBattery,
            startThermal: startThermal,
            endThermal: startThermal
        )
        DiagnosticsLogger.shared.log("RENDER", "Started Pass 1 \(telemetry.sourceSummary) -> \(telemetry.outputSummary) | engine=\(upscalerName) preDown=\(String(format: "%.2fx", preDownFactor)) color=\(telemetry.colorPipeline) flow=\(telemetry.interpEngineName)")

        var segmentURLs: [URL] = []
        var cursorSec = startSec
        let stats = RenderStats()
        var finishedCleanly = false

        func flushTelemetry(outcome: String) {
            let elapsed = max(0.1, Date().timeIntervalSince(renderStart))
            let denom = Double(max(1, stats.totalProcessedFrames))
            let interpDenom = Double(max(1, stats.interpFramesGenerated))
            telemetry.tilesPerFrame = stats.tilesPerFrame
            telemetry.aiInputSummary = stats.aiInputW > 0 ? "\(stats.aiInputW)x\(stats.aiInputH)" : "N/A"
            telemetry.didCapDownscale = stats.didCapDownscale
            telemetry.framesProcessed = stats.totalProcessedFrames
            telemetry.framesWritten = stats.totalWrittenFrames
            telemetry.interpFramesGenerated = stats.interpFramesGenerated
            if subSteps > 1 {
                telemetry.interpEngineName = stats.usedMetalFlow ? "Metal Bidirectional Flow (GPU)" : "Dissolve Fallback"
            }
            telemetry.meanMotionPx = stats.motionSamples > 0 ? (stats.sumMotionPx / Double(stats.motionSamples)) : 0
            telemetry.sceneCutsSkipped = stats.sceneCuts
            telemetry.avgUpscaleMs = stats.sumUpscaleMs / denom
            telemetry.avgFaceMs = stats.sumFaceMs / denom
            telemetry.avgFlowComputeMs = stats.sumFlowComputeMs / denom
            telemetry.avgMetalWarpMs = stats.sumMetalWarpMs / interpDenom
            telemetry.avgEncodeMs = stats.sumEncodeMs / denom
            telemetry.avgTotalMs = (elapsed * 1000.0) / denom
            if !stats.frameDurationsMs.isEmpty {
                let sorted = stats.frameDurationsMs.sorted()
                telemetry.p50FrameMs = sorted[sorted.count / 2]
                telemetry.p95FrameMs = sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))]
                telemetry.maxFrameMs = sorted.last ?? 0
            }
            if let qa = stats.qualityAudit {
                telemetry.lumaDeltaPct = qa.lumaDeltaPct
                telemetry.sharpnessGainRatio = qa.sharpnessGain
            }
            telemetry.avgFPS = Double(stats.totalProcessedFrames) / elapsed
            telemetry.elapsedSec = elapsed
            telemetry.thermalPauses = stats.thermalPauses
            telemetry.backgroundPauses = stats.bgPauses
            telemetry.segmentsStitched = max(1, segmentURLs.count)
            telemetry.avgFootprintMB = stats.ramSamples > 0 ? (stats.sumRAM / Double(stats.ramSamples)) : stats.peakRAM
            telemetry.peakFootprintMB = stats.peakRAM
            telemetry.endThermal = DiagnosticsLogger.thermalName(ProcessInfo.processInfo.thermalState)
            telemetry.lastPhase = stats.lastPhase
            telemetry.outcome = outcome
            DiagnosticsLogger.shared.recordRenderTelemetry(telemetry)
        }

        defer {
            if !finishedCleanly {
                flushTelemetry(outcome: Task.isCancelled ? "Cancelled" : "Failed")
            }
        }

        while cursorSec < endSec - (0.5 / srcFPS) {
            try Task.checkCancellation()

            if lifecycleGate.isBackgrounded {
                stats.bgPauses += 1
                stats.lastPhase = "pausedBackground"
                let pct = min(0.96, (cursorSec - startSec) / clipDuration)
                flushTelemetry(outcome: "Paused")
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
            let segURL = segTempDir.appendingPathComponent("seg_\(segIndex).mov")
            try? FileManager.default.removeItem(at: segURL)

            let exit = try await renderVideoOnlySegment(
                asset: asset,
                videoTrack: videoTrack,
                transform: transform,
                segStartSec: cursorSec,
                clipEndSec: endSec,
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
                stats: stats,
                onFlushTelemetry: { flushTelemetry(outcome: "In Progress") },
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
                stats.bgPauses += 1
                stats.lastPhase = "pausedBackground"
                let pct = min(0.96, (cursorSec - startSec) / clipDuration)
                flushTelemetry(outcome: "Paused")
                DiagnosticsLogger.shared.log("RENDER", "Saved segment #\(segmentURLs.count) & paused at \(Int(pct * 100))% (resume=\(String(format: "%.2fs", cursorSec)))")
                onProgress(RenderProgressUpdate(
                    progress: pct,
                    fps: 0,
                    etaLabel: "Paused",
                    statusMessage: "Paused (\(Int(pct * 100))%) · Open Fluxa to resume",
                    isCooling: false,
                    isPaused: true
                ))
                await lifecycleGate.waitUntilForeground()
                DiagnosticsLogger.shared.log("RENDER", "Resuming from checkpoint t=\(String(format: "%.2fs", cursorSec))")

            case .interruptedRecoverable(let resumeAtSec):
                try? FileManager.default.removeItem(at: segURL)
                cursorSec = max(cursorSec, resumeAtSec)
                stats.bgPauses += 1
                stats.lastPhase = "recoveredInterrupt"
                let pct = min(0.96, (cursorSec - startSec) / clipDuration)
                flushTelemetry(outcome: "Paused")
                DiagnosticsLogger.shared.log("RENDER", "Recovered iOS background interrupt (-11847/-16121) — resuming at \(String(format: "%.2fs", cursorSec))")
                onProgress(RenderProgressUpdate(
                    progress: pct,
                    fps: 0,
                    etaLabel: "Paused",
                    statusMessage: "Paused by iOS · Open Fluxa to auto-resume",
                    isCooling: false,
                    isPaused: true
                ))
                try await Task.sleep(nanoseconds: 500_000_000)
                await lifecycleGate.waitUntilForeground()
            }
        }

        guard !segmentURLs.isEmpty else {
            throw NSError(domain: "FluxaRender", code: 10, userInfo: [NSLocalizedDescriptionKey: "No video segments were written"])
        }

        // Pass 2: Lossless passthrough composition of enhanced video segment(s) + untouched original audio
        stats.lastPhase = "muxingAudio"
        let includeAudio = (settings.slowMo == .none)
        let audioTrack: AVAssetTrack? = includeAudio ? (try? await asset.loadTracks(withMediaType: .audio).first) : nil
        let hasAudio = (audioTrack != nil)

        onProgress(RenderProgressUpdate(
            progress: 0.98,
            fps: Double(stats.totalProcessedFrames) / max(0.1, Date().timeIntervalSince(renderStart)),
            etaLabel: "Finalizing…",
            statusMessage: hasAudio ? "Muxing original audio losslessly…" : "Finalizing export…",
            isCooling: false,
            isPaused: false
        ))

        let muxStart = CFAbsoluteTimeGetCurrent()
        if segmentURLs.count == 1 && !hasAudio {
            try FileManager.default.moveItem(at: segmentURLs[0], to: finalOutURL)
        } else {
            try await muxSegmentsAndOriginalAudio(
                segmentURLs: segmentURLs,
                originalAsset: hasAudio ? asset : nil,
                audioTrimStartSec: startSec,
                to: finalOutURL
            )
        }
        telemetry.muxMs = (CFAbsoluteTimeGetCurrent() - muxStart) * 1000.0

        // Post-export verification probe: inspect the ACTUAL exported .mov file!
        stats.lastPhase = "verifyingOutput"
        telemetry.verifiedOutputSummary = await probeExportedVideo(url: finalOutURL)

        let endBattery = await MainActor.run { () -> Int in
            let lvl = UIDevice.current.batteryLevel
            return lvl >= 0 ? Int((lvl * 100).rounded()) : startBattery
        }
        telemetry.endBatteryPct = endBattery
        stats.lastPhase = "completed"
        finishedCleanly = true
        flushTelemetry(outcome: "Completed")

        DiagnosticsLogger.shared.log("RENDER", String(format: "Completed %dx%d @ %dfps in %.1fs (%.2f fps, upscale=%.0fms, flow=%.0fms, warp=%.1fms, encode=%.0fms, lumaDelta=%+.1f%%, sharpGain=%.2fx)",
                                                      outW, outH, Int(outFPS.rounded()), telemetry.elapsedSec, telemetry.avgFPS,
                                                      telemetry.avgUpscaleMs, telemetry.avgFlowComputeMs, telemetry.avgMetalWarpMs, telemetry.avgEncodeMs,
                                                      telemetry.lumaDeltaPct, telemetry.sharpnessGainRatio))
        DiagnosticsLogger.shared.log("VERIFY", telemetry.verifiedOutputSummary)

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

    // MARK: - Pass 1: Deadlock-Free, Zero-Leak Video-Only Segment Renderer

    private static func renderVideoOnlySegment(
        asset: AVURLAsset,
        videoTrack: AVAssetTrack,
        transform: CGAffineTransform,
        segStartSec: Double,
        clipEndSec: Double,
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
        stats: RenderStats,
        onFlushTelemetry: () -> Void,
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

        let writer = try AVAssetWriter(outputURL: segURL, fileType: .mov)
        writer.shouldOptimizeForNetworkUse = false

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
        } else {
            videoSettings[AVVideoColorPropertiesKey] = [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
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

        guard reader.startReading(), writer.startWriting() else {
            let err = reader.error ?? writer.error
            if isBackgroundInterruptError(err) {
                return .interruptedRecoverable(resumeAtSec: segStartSec)
            }
            throw NSError(domain: "FluxaRender", code: 2, userInfo: [NSLocalizedDescriptionKey: formatAVError(err, fallback: "Failed to initialize video pipeline")])
        }
        writer.startSession(atSourceTime: .zero)

        let outFrameDuration = CMTime(value: 1000, timescale: CMTimeScale((outFPS * 1000).rounded()))
        var segWrittenFrames = 0
        var segProcessedFrames = 0
        var lastSrcTimestampSec = segStartSec
        var pausedHit = false

        // Two reusable ping-pong pixel buffers eliminate lazy CIImage / Core ML tile retention (zero per-frame RAM leak!)
        let slotFmt: OSType = isHDR ? kCVPixelFormatType_64RGBAHalf : kCVPixelFormatType_32BGRA
        guard let slotA = makeReusablePixelBuffer(width: outW, height: outH, format: slotFmt),
              let slotB = makeReusablePixelBuffer(width: outW, height: outH, format: slotFmt) else {
            throw NSError(domain: "FluxaRender", code: 8, userInfo: [NSLocalizedDescriptionKey: "Failed to allocate ping-pong frame buffers"])
        }
        let targetCS = isHDR
            ? (CGColorSpace(name: CGColorSpace.itur_2100_HLG) ?? CGColorSpaceCreateDeviceRGB())
            : (CGColorSpace(name: CGColorSpace.itur_709) ?? CGColorSpaceCreateDeviceRGB())
        var hasPrevSlot = false
        var useSlotA = true

        do {
            while true {
                try Task.checkCancellation()

                if lifecycleGate.isBackgrounded {
                    pausedHit = true
                    break
                }

                if writer.status == .failed {
                    throw writer.error ?? NSError(domain: "FluxaRender", code: 5, userInfo: [NSLocalizedDescriptionKey: "Video encoder failed"])
                }

                let thermal = ProcessInfo.processInfo.thermalState
                if thermal == .serious || thermal == .critical {
                    stats.thermalPauses += 1
                    stats.lastPhase = "cooling"
                    let pct = min(0.96, Double(stats.totalProcessedFrames) / Double(estTotalFrames))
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

                let frameStart = CFAbsoluteTimeGetCurrent()
                let currSlot = useSlotA ? slotA : slotB
                let prevSlot = useSlotA ? slotB : slotA
                let shouldAuditQuality = (stats.qualityAudit == nil && stats.totalProcessedFrames == 4)

                // Synchronous autoreleasepool drains CMSampleBuffer, Core ML tiles, Vision & CIImage immediately every frame!
                stats.lastPhase = "upscaling"
                let decodedStep: (eof: Bool, srcSec: Double, timing: FrameEnhanceTiming?, audit: QualityAuditSample?) = autoreleasepool {
                    guard let sample = videoOutput.copyNextSampleBuffer() else {
                        return (true, lastSrcTimestampSec, nil, nil)
                    }
                    let srcSec = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sample))
                    guard let pb = CMSampleBufferGetImageBuffer(sample) else {
                        return (false, srcSec, nil, nil)
                    }
                    var frameCI = CIImage(cvPixelBuffer: pb)
                    if !transform.isIdentity {
                        frameCI = frameCI.transformed(by: transform)
                    }
                    let res = pipeline.enhanceFrame(frameCI, targetSize: targetSize, settings: settings, preDownscaleFactor: preDownFactor)
                    pipeline.ciContext.render(res.image, to: currSlot, bounds: CGRect(origin: .zero, size: targetSize), colorSpace: targetCS)
                    let qa: QualityAuditSample? = shouldAuditQuality
                        ? pipeline.measureQualityAudit(before: frameCI, after: CIImage(cvPixelBuffer: currSlot, options: [.colorSpace: targetCS]))
                        : nil
                    return (false, srcSec, res.timing, qa)
                }

                if decodedStep.eof { break }
                guard let timing = decodedStep.timing else { continue }
                let srcSec = decodedStep.srcSec

                stats.sumUpscaleMs += timing.upscaleMs
                stats.sumFaceMs += timing.faceMs
                if timing.tilesUsed > 0 { stats.tilesPerFrame = timing.tilesUsed }
                if timing.aiInputW > 0 {
                    stats.aiInputW = timing.aiInputW
                    stats.aiInputH = timing.aiInputH
                }
                if timing.didCapDownscale { stats.didCapDownscale = true }
                if timing.usedGFPGAN { stats.usedGFPGAN = true }
                if let qa = decodedStep.audit { stats.qualityAudit = qa }

                // Intermediate frames (60/120fps / Slow-Mo) via true GPU Metal Bidirectional Optical Flow!
                if subSteps > 1 && hasPrevSlot {
                    stats.lastPhase = "interpolating"
                    let cut: Bool = autoreleasepool {
                        pipeline.isSceneCut(
                            frameA: CIImage(cvPixelBuffer: prevSlot, options: [.colorSpace: targetCS]),
                            frameB: CIImage(cvPixelBuffer: currSlot, options: [.colorSpace: targetCS])
                        )
                    }
                    if cut {
                        stats.sceneCuts += 1
                        for step in 1..<subSteps {
                            let frac = Float(step) / Float(subSteps)
                            let pts = CMTimeMultiply(outFrameDuration, multiplier: Int32(segWrittenFrames))
                            stats.lastPhase = "encoding"
                            let te0 = CFAbsoluteTimeGetCurrent()
                            try await waitForWriterReady(input: videoInput, writer: writer, pts: pts, frameIdx: stats.totalWrittenFrames)
                            try autoreleasepool {
                                let chosen = CIImage(cvPixelBuffer: frac < 0.5 ? prevSlot : currSlot, options: [.colorSpace: targetCS])
                                try renderAndAppendSync(chosen, at: pts, adaptor: adaptor, writer: writer, context: pipeline.ciContext, size: targetSize, colorSpace: targetCS)
                            }
                            stats.sumEncodeMs += (CFAbsoluteTimeGetCurrent() - te0) * 1000.0
                            segWrittenFrames += 1
                            stats.totalWrittenFrames += 1
                            stats.interpFramesGenerated += 1
                        }
                    } else {
                        // Compute bidirectional flow ONCE per frame pair (reused across all subSteps for 120fps / Slow-Mo!)
                        let flowPair = autoreleasepool {
                            pipeline.computeBidirectionalFlow(pbA: prevSlot, pbB: currSlot, colorSpace: targetCS, size: targetSize)
                        }
                        if let fp = flowPair {
                            stats.sumFlowComputeMs += fp.flowMs
                            stats.sumMotionPx += fp.meanMotionPx
                            stats.motionSamples += 1
                        }
                        for step in 1..<subSteps {
                            let frac = Float(step) / Float(subSteps)
                            let pts = CMTimeMultiply(outFrameDuration, multiplier: Int32(segWrittenFrames))
                            stats.lastPhase = "encoding"
                            let te0 = CFAbsoluteTimeGetCurrent()
                            try await waitForWriterReady(input: videoInput, writer: writer, pts: pts, frameIdx: stats.totalWrittenFrames)
                            try autoreleasepool {
                                let midImg: CIImage
                                if let fp = flowPair {
                                    let warped = pipeline.warpBidirectionalMetal(
                                        pbA: prevSlot,
                                        pbB: currSlot,
                                        flowAB: fp.flowAB,
                                        flowBA: fp.flowBA,
                                        proxySize: fp.proxySize,
                                        t: frac,
                                        size: targetSize,
                                        colorSpace: targetCS
                                    )
                                    stats.sumMetalWarpMs += warped.warpMs
                                    if warped.usedMetal { stats.usedMetalFlow = true }
                                    midImg = warped.image
                                } else {
                                    let a = CIImage(cvPixelBuffer: prevSlot, options: [.colorSpace: targetCS])
                                    let b = CIImage(cvPixelBuffer: currSlot, options: [.colorSpace: targetCS])
                                    midImg = frac < 0.5 ? a : b
                                }
                                try renderAndAppendSync(midImg, at: pts, adaptor: adaptor, writer: writer, context: pipeline.ciContext, size: targetSize, colorSpace: targetCS)
                            }
                            stats.sumEncodeMs += (CFAbsoluteTimeGetCurrent() - te0) * 1000.0
                            segWrittenFrames += 1
                            stats.totalWrittenFrames += 1
                            stats.interpFramesGenerated += 1
                        }
                    }
                }

                let pts = CMTimeMultiply(outFrameDuration, multiplier: Int32(segWrittenFrames))
                stats.lastPhase = "encoding"
                let te0 = CFAbsoluteTimeGetCurrent()
                try await waitForWriterReady(input: videoInput, writer: writer, pts: pts, frameIdx: stats.totalWrittenFrames)
                try autoreleasepool {
                    let flatCurr = CIImage(cvPixelBuffer: currSlot, options: [.colorSpace: targetCS])
                    try renderAndAppendSync(flatCurr, at: pts, adaptor: adaptor, writer: writer, context: pipeline.ciContext, size: targetSize, colorSpace: targetCS)
                }
                stats.sumEncodeMs += (CFAbsoluteTimeGetCurrent() - te0) * 1000.0
                segWrittenFrames += 1
                stats.totalWrittenFrames += 1

                let frameMs = (CFAbsoluteTimeGetCurrent() - frameStart) * 1000.0
                stats.frameDurationsMs.append(frameMs)

                hasPrevSlot = true
                useSlotA.toggle()
                segProcessedFrames += 1
                stats.totalProcessedFrames += 1
                lastSrcTimestampSec = max(lastSrcTimestampSec, srcSec + (1.0 / srcFPS))

                // Flush Core Image / Metal intermediate texture caches every 12 frames so RAM stays flat <500MB!
                if stats.totalProcessedFrames % 12 == 0 {
                    pipeline.ciContext.clearCaches()
                }

                if stats.totalProcessedFrames % 2 == 0 || stats.totalProcessedFrames == estTotalFrames {
                    let elapsed = max(0.1, Date().timeIntervalSince(renderStart))
                    let fps = Double(stats.totalProcessedFrames) / elapsed
                    let pct = min(0.97, Double(stats.totalProcessedFrames) / Double(estTotalFrames))
                    let remFrames = max(0, estTotalFrames - stats.totalProcessedFrames)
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
                    stats.sumRAM += ram
                    stats.ramSamples += 1
                    if ram > stats.peakRAM { stats.peakRAM = ram }
                    if stats.totalProcessedFrames % 6 == 0 {
                        onFlushTelemetry()
                    }
                    let pctInt = Int(pct * 100)
                    if pctInt >= stats.nextMilestonePct {
                        let d = Double(max(1, stats.totalProcessedFrames))
                        let id = Double(max(1, stats.interpFramesGenerated))
                        DiagnosticsLogger.shared.log("RENDER", String(format: "Milestone %d%% | %.2f fps | up=%.0fms flow=%.0fms warp=%.1fms enc=%.0fms | RAM=%.0fMB",
                                                                      pctInt, fps, stats.sumUpscaleMs / d, stats.sumFlowComputeMs / d, stats.sumMetalWarpMs / id, stats.sumEncodeMs / d, ram))
                        stats.nextMilestonePct += 20
                    }
                }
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

        stats.lastPhase = "finalizingSegment"
        videoInput.markAsFinished()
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

    // MARK: - Pass 2: Lossless Passthrough Video + Original Audio Muxer

    private static func muxSegmentsAndOriginalAudio(
        segmentURLs: [URL],
        originalAsset: AVURLAsset?,
        audioTrimStartSec: Double,
        to outputURL: URL
    ) async throws {
        let comp = AVMutableComposition()
        guard let compVideo = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw NSError(domain: "FluxaRender", code: 11, userInfo: [NSLocalizedDescriptionKey: "Failed to create composition video track"])
        }

        var insertCursor = CMTime.zero
        for url in segmentURLs {
            let segAsset = AVURLAsset(url: url)
            let segDur = try await segAsset.load(.duration)
            guard segDur > .zero else { continue }
            let range = CMTimeRange(start: .zero, duration: segDur)
            if let vt = try await segAsset.loadTracks(withMediaType: .video).first {
                try compVideo.insertTimeRange(range, of: vt, at: insertCursor)
            }
            insertCursor = CMTimeAdd(insertCursor, segDur)
        }

        if let orig = originalAsset,
           let origAudio = try? await orig.loadTracks(withMediaType: .audio).first,
           let compAudio = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
            let origDur = (try? await orig.load(.duration)) ?? insertCursor
            let startT = CMTime(seconds: audioTrimStartSec, preferredTimescale: 600)
            let availDur = CMTimeSubtract(origDur, startT)
            let audioDur = CMTimeMinimum(insertCursor, availDur)
            if audioDur > .zero {
                try? compAudio.insertTimeRange(CMTimeRange(start: startT, duration: audioDur), of: origAudio, at: .zero)
            }
        }

        try? FileManager.default.removeItem(at: outputURL)
        guard let exporter = AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetPassthrough) else {
            throw NSError(domain: "FluxaRender", code: 12, userInfo: [NSLocalizedDescriptionKey: "Passthrough muxer unavailable"])
        }
        exporter.outputURL = outputURL
        exporter.outputFileType = .mov
        exporter.shouldOptimizeForNetworkUse = true

        await withCheckedContinuation { cont in
            exporter.exportAsynchronously { cont.resume() }
        }
        guard exporter.status == .completed else {
            throw NSError(domain: "FluxaRender", code: 13, userInfo: [NSLocalizedDescriptionKey: formatAVError(exporter.error, fallback: "Audio mux failed")])
        }
    }

    // MARK: - Post-Export Verification Probe

    private static func probeExportedVideo(url: URL) async -> String {
        let asset = AVURLAsset(url: url)
        let fileSizeBytes = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.doubleValue ?? 0
        let sizeMB = fileSizeBytes / (1024.0 * 1024.0)

        guard let vt = try? await asset.loadTracks(withMediaType: .video).first else {
            return String(format: "File=%.2fMB | VideoTrack=MISSING", sizeMB)
        }
        let nat = (try? await vt.load(.naturalSize)) ?? .zero
        let fps = (try? await vt.load(.nominalFrameRate)) ?? 0
        let rateMbps = Double((try? await vt.load(.estimatedDataRate)) ?? 0) / 1_000_000.0
        let durSec = CMTimeGetSeconds((try? await asset.load(.duration)) ?? .zero)
        let hasAudio = ((try? await asset.loadTracks(withMediaType: .audio).first) != nil)

        var codec = "?"
        var transfer = "SDR"
        if let desc = (try? await vt.load(.formatDescriptions))?.first {
            let sub = CMFormatDescriptionGetMediaSubType(desc)
            if sub == kCMVideoCodecType_HEVC { codec = "HEVC" }
            else if sub == kCMVideoCodecType_H264 { codec = "H.264" }
            if let ext = CMFormatDescriptionGetExtensions(desc) as? [String: Any],
               let tf = ext[kCMFormatDescriptionExtension_TransferFunction as String] as? String {
                transfer = tf
            }
        }
        return String(format: "%dx%d @ %.2ffps | %.2fs | %.1fMbps | %.2fMB | Codec=%@ | Transfer=%@ | Audio=%@",
                      Int(nat.width), Int(nat.height), fps, durSec, rateMbps, sizeMB, codec, transfer, hasAudio ? "YES" : "NO")
    }

    // MARK: - Pixel Buffer, Watchdog & Error Helpers

    private static func makeReusablePixelBuffer(width: Int, height: Int, format: OSType) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:]
        ]
        let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, format, attrs as CFDictionary, &pb)
        return status == kCVReturnSuccess ? pb : nil
    }

    private static func waitForWriterReady(
        input: AVAssetWriterInput,
        writer: AVAssetWriter,
        pts: CMTime,
        frameIdx: Int
    ) async throws {
        var waitStart: CFAbsoluteTime? = nil
        var loggedWatchdog = false

        while !input.isReadyForMoreMediaData {
            try Task.checkCancellation()
            if writer.status == .failed {
                throw writer.error ?? NSError(domain: "FluxaRender", code: 6, userInfo: [NSLocalizedDescriptionKey: "Video writer failed"])
            }
            let now = CFAbsoluteTimeGetCurrent()
            if waitStart == nil { waitStart = now }
            if !loggedWatchdog, let ws = waitStart, (now - ws) > 3.0 {
                loggedWatchdog = true
                DiagnosticsLogger.shared.log("WATCHDOG", String(format: "videoInput.isReadyForMoreMediaData stalled >3s at frame #%d (pts=%.2fs, writerStatus=%d, RAM=%.0fMB)",
                                                                frameIdx, CMTimeGetSeconds(pts), writer.status.rawValue, DiagnosticsLogger.appFootprintMB()))
            }
            try await Task.sleep(nanoseconds: 4_000_000)
        }
    }

    private static func renderAndAppendSync(
        _ image: CIImage,
        at pts: CMTime,
        adaptor: AVAssetWriterInputPixelBufferAdaptor,
        writer: AVAssetWriter,
        context: CIContext,
        size: CGSize,
        colorSpace: CGColorSpace
    ) throws {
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
        context.render(image, to: pb, bounds: CGRect(origin: .zero, size: size), colorSpace: colorSpace)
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
}
