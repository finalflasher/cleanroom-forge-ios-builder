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
}

enum VideoRenderEngine {
    /// Generates an instant 1-frame Before/After pair so the user can drag the split slider before rendering.
    static func generatePreviewPair(
        url: URL,
        atSeconds: Double,
        settings: RenderSettings,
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

        let pipeline = MetalEnhancePipeline(preserveHDR: false)
        pipeline.loadUpscalerIfAvailable(compiledURL: upscalerURL)
        let enhancedCI = pipeline.enhanceFrame(srcCI, targetSize: targetSize, settings: settings)
        guard let outCG = pipeline.ciContext.createCGImage(enhancedCI, from: CGRect(origin: .zero, size: targetSize)) else {
            return (beforeUI, beforeUI)
        }
        return (beforeUI, UIImage(cgImage: outCG))
    }

    /// Streams video frames through AVAssetReader -> Core ML / Metal -> Optical Flow -> AVAssetWriter
    /// with true audio/video interleaving, native 10-bit 420YpCbCr10 HDR buffers, per-frame autoreleasepool & Thermal Guard.
    static func renderVideo(
        sourceURL: URL,
        settings: RenderSettings,
        analysis: VideoAnalysisReport?,
        upscalerURL: URL?,
        rifeURL: URL?,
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

        // Compute target resolution (clamped to 4K UHD 3840 max edge, even dimensions)
        let mult = CGFloat(settings.scale.rawValue)
        let rawW = srcW * mult
        let rawH = srcH * mult
        let clamp = min(1.0, 3840.0 / max(1, max(rawW, rawH)))
        let outW = max(64, Int(((rawW * clamp) / 2).rounded() * 2))
        let outH = max(64, Int(((rawH * clamp) / 2).rounded() * 2))
        let targetSize = CGSize(width: outW, height: outH)

        // Determine target FPS & interpolation multiplier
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

        let outDir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Renders", isDirectory: true)
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        let outURL = outDir.appendingPathComponent("Fluxa_\(Int(Date().timeIntervalSince1970)).mp4")
        try? FileManager.default.removeItem(at: outURL)

        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = CMTimeRange(
            start: CMTime(seconds: startSec, preferredTimescale: 600),
            duration: CMTime(seconds: clipDuration, preferredTimescale: 600)
        )

        let useHEVC = (settings.codec == .hevc10Bit)
        let isHDR = (analysis?.isHDR10Bit ?? false) && settings.preserveHDR && useHEVC
        // Hardware-native 10-bit 420YpCbCr10 (~12 MB/4K frame) avoids 66 MB/frame RGBAHalf memory pressure & VideoToolbox stalls
        let pixelFmt: OSType = isHDR ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_32BGRA

        let videoOutput = AVAssetReaderTrackOutput(
            track: videoTrack,
            outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: pixelFmt]
        )
        videoOutput.alwaysCopiesSampleData = false
        reader.add(videoOutput)

        // Decode audio to linear PCM so any iPhone MOV codec (Spatial Audio APAC, LPCM, AAC) muxes cleanly to MP4 AAC
        let audioTrack = (settings.slowMo == .none) ? (try? await asset.loadTracks(withMediaType: .audio).first) : nil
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

        let writer = try AVAssetWriter(outputURL: outURL, fileType: .mp4)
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
            let errMsg = formatAVError(reader.error ?? writer.error, fallback: "Failed to initialize video pipeline")
            throw NSError(domain: "FluxaRender", code: 2, userInfo: [NSLocalizedDescriptionKey: errMsg])
        }
        writer.startSession(atSourceTime: .zero)

        let pipeline = MetalEnhancePipeline(preserveHDR: isHDR)
        pipeline.loadUpscalerIfAvailable(compiledURL: upscalerURL)
        pipeline.loadRIFEIfAvailable(compiledURL: rifeURL)

        let estTotalFrames = max(1, Int((clipDuration * srcFPS).rounded()))
        let renderStart = Date()
        var processedSrcFrames = 0
        var writtenOutFrames = 0
        var prevEnhanced: CIImage?
        let outFrameDuration = CMTime(value: 1000, timescale: CMTimeScale((outFPS * 1000).rounded()))
        let startCMTime = CMTime(seconds: startSec, preferredTimescale: 600)

        // Interleaved audio buffer state so audio & video stay in sync (prevents AVAssetWriter buffer overflow)
        var pendingAudioSample: CMSampleBuffer? = nil
        var audioEOF = (audioOutput == nil || audioInput == nil)

        func drainAudioInterleaved(upTo targetPTS: CMTime) async throws {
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

                let shiftedPTS = CMTimeSubtract(CMSampleBufferGetPresentationTimeStamp(sample), startCMTime)
                if shiftedPTS < .zero { continue }
                if shiftedPTS > targetPTS {
                    pendingAudioSample = sample
                    break
                }

                while !ai.isReadyForMoreMediaData {
                    try Task.checkCancellation()
                    if writer.status == .failed {
                        throw NSError(domain: "FluxaRender", code: 4, userInfo: [NSLocalizedDescriptionKey: formatAVError(writer.error, fallback: "Audio writer failed")])
                    }
                    try await Task.sleep(nanoseconds: 3_000_000)
                }
                if let shifted = shiftAudioSample(sample, newPTS: shiftedPTS) {
                    if !ai.append(shifted) && writer.status == .failed {
                        throw NSError(domain: "FluxaRender", code: 4, userInfo: [NSLocalizedDescriptionKey: formatAVError(writer.error, fallback: "Audio append failed")])
                    }
                }
            }
        }

        while let sample = videoOutput.copyNextSampleBuffer() {
            try Task.checkCancellation()
            if writer.status == .failed {
                throw NSError(domain: "FluxaRender", code: 5, userInfo: [NSLocalizedDescriptionKey: formatAVError(writer.error, fallback: "Video encoder failed")])
            }

            // Thermal Guard: brief cooldown pause if iPhone reaches serious/critical thermal state
            let thermal = ProcessInfo.processInfo.thermalState
            if thermal == .serious || thermal == .critical {
                let pct = min(0.99, Double(processedSrcFrames) / Double(estTotalFrames))
                onProgress(RenderProgressUpdate(
                    progress: pct,
                    fps: 0,
                    etaLabel: "Cooling…",
                    statusMessage: "Thermal Guard active — cooling iPhone",
                    isCooling: true
                ))
                try await Task.sleep(nanoseconds: thermal == .critical ? 2_000_000_000 : 750_000_000)
            }

            let currentEnhanced: CIImage? = autoreleasepool {
                guard let pb = CMSampleBufferGetImageBuffer(sample) else { return nil }
                var frameCI = CIImage(cvPixelBuffer: pb)
                if !transform.isIdentity {
                    frameCI = frameCI.transformed(by: transform)
                }
                return pipeline.enhanceFrame(frameCI, targetSize: targetSize, settings: settings)
            }
            guard let currentEnhanced else { continue }

            // If interpolation is enabled and we have a previous frame, generate intermediate frames
            if subSteps > 1, let prev = prevEnhanced {
                let cut = pipeline.isSceneCut(frameA: prev, frameB: currentEnhanced)
                for step in 1..<subSteps {
                    let frac = Float(step) / Float(subSteps)
                    let midFrame: CIImage = autoreleasepool {
                        cut ? (frac < 0.5 ? prev : currentEnhanced) : pipeline.interpolateFrame(frameA: prev, frameB: currentEnhanced, t: frac, size: targetSize)
                    }
                    let pts = CMTimeMultiply(outFrameDuration, multiplier: Int32(writtenOutFrames))
                    try await appendCIFrame(midFrame, at: pts, adaptor: adaptor, input: videoInput, writer: writer, context: pipeline.ciContext, size: targetSize, isHDR: isHDR)
                    writtenOutFrames += 1
                }
            }

            let pts = CMTimeMultiply(outFrameDuration, multiplier: Int32(writtenOutFrames))
            try await appendCIFrame(currentEnhanced, at: pts, adaptor: adaptor, input: videoInput, writer: writer, context: pipeline.ciContext, size: targetSize, isHDR: isHDR)
            writtenOutFrames += 1

            // Interleave audio up to current video PTS so AVAssetWriter never stalls
            try await drainAudioInterleaved(upTo: pts)

            prevEnhanced = currentEnhanced
            processedSrcFrames += 1

            if processedSrcFrames % 2 == 0 || processedSrcFrames == estTotalFrames {
                let elapsed = max(0.1, Date().timeIntervalSince(renderStart))
                let fps = Double(processedSrcFrames) / elapsed
                let pct = min(0.98, Double(processedSrcFrames) / Double(estTotalFrames))
                let remFrames = max(0, estTotalFrames - processedSrcFrames)
                let remSec = fps > 0.05 ? Double(remFrames) / fps : 0
                let etaStr = remSec < 60 ? String(format: "%.0fs left", remSec) : String(format: "%.0fm %.0fs left", remSec / 60, remSec.truncatingRemainder(dividingBy: 60))
                onProgress(RenderProgressUpdate(
                    progress: pct,
                    fps: fps,
                    etaLabel: etaStr,
                    statusMessage: "\(outW)×\(outH) · \(Int(outFPS.rounded()))fps",
                    isCooling: false
                ))
            }
        }

        // Drain any remaining audio samples after the final video frame
        try await drainAudioInterleaved(upTo: CMTime.positiveInfinity)

        videoInput.markAsFinished()
        audioInput?.markAsFinished()

        await withCheckedContinuation { cont in
            writer.finishWriting { cont.resume() }
        }
        guard writer.status == .completed else {
            let errMsg = formatAVError(writer.error ?? reader.error, fallback: "Export failed")
            throw NSError(domain: "FluxaRender", code: 3, userInfo: [NSLocalizedDescriptionKey: errMsg])
        }

        onProgress(RenderProgressUpdate(
            progress: 1.0,
            fps: Double(processedSrcFrames) / max(0.1, Date().timeIntervalSince(renderStart)),
            etaLabel: "Done",
            statusMessage: "Exported \(outW)×\(outH) · \(Int(outFPS.rounded()))fps",
            isCooling: false
        ))
        return outURL
    }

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
                throw NSError(domain: "FluxaRender", code: 6, userInfo: [NSLocalizedDescriptionKey: formatAVError(writer.error, fallback: "Video writer failed")])
            }
            try await Task.sleep(nanoseconds: 4_000_000)
        }
        guard let pool = adaptor.pixelBufferPool else {
            if writer.status == .failed {
                throw NSError(domain: "FluxaRender", code: 7, userInfo: [NSLocalizedDescriptionKey: formatAVError(writer.error, fallback: "Pixel buffer pool unavailable")])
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
            let errMsg = formatAVError(writer.error, fallback: "Failed to append video frame at \(String(format: "%.2fs", CMTimeGetSeconds(pts)))")
            throw NSError(domain: "FluxaRender", code: 9, userInfo: [NSLocalizedDescriptionKey: errMsg])
        }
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
