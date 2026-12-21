import Foundation
import AVFoundation
import CoreImage
import UIKit

enum VideoAnalyzer {
    /// Inspects video metadata (resolution, FPS, bitrate, HDR 10-bit) + samples keyframes to classify content
    /// (Anime / 2D vs Compressed/WhatsApp vs Live-Action vs Already Sharp HD/4K) and pick the optimal AI model.
    static func analyze(url: URL, downloadedIDs: Set<String>) async throws -> VideoAnalysisReport {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        guard let videoTrack = tracks.first else {
            throw NSError(domain: "VideoAnalyzer", code: 1, userInfo: [NSLocalizedDescriptionKey: "No video track found in file"])
        }

        let naturalSize = try await videoTrack.load(.naturalSize)
        let transform = try await videoTrack.load(.preferredTransform)
        let transformed = naturalSize.applying(transform)
        let width = max(1, Int(abs(transformed.width).rounded()))
        let height = max(1, Int(abs(transformed.height).rounded()))

        let duration = try await asset.load(.duration)
        let durationSec = max(0.1, CMTimeGetSeconds(duration))
        let fps = Double(try await videoTrack.load(.nominalFrameRate))
        let dataRate = Double(try await videoTrack.load(.estimatedDataRate)) // bits/sec
        let bitrateMbps = dataRate / 1_000_000.0

        // Check HDR / 10-bit & codec
        let formats = try await videoTrack.load(.formatDescriptions)
        var isHDR10Bit = false
        var codecName = "H.264"
        if let desc = formats.first {
            let sub = CMFormatDescriptionGetMediaSubType(desc)
            if sub == kCMVideoCodecType_HEVC { codecName = "HEVC" }
            else if sub == kCMVideoCodecType_AppleProRes422 || sub == kCMVideoCodecType_AppleProRes4444 { codecName = "ProRes" }
            else if sub == kCMVideoCodecType_AV1 { codecName = "AV1" }

            if let ext = CMFormatDescriptionGetExtensions(desc) as? [String: Any] {
                let transfer = ext[kCMFormatDescriptionExtension_TransferFunction as String] as? String ?? ""
                let depth = ext[kCMFormatDescriptionExtension_Depth as String] as? Int ?? 8
                if depth >= 10 || transfer.contains("HLG") || transfer.contains("PQ") || transfer.contains("2020") {
                    isHDR10Bit = true
                }
            }
        }

        // Sample up to 3 keyframes to measure flat-color ratio (Anime/2D) & edge sharpness
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 256, height: 256)

        var flatRatioSum = 0.0
        var edgeStrengthSum = 0.0
        var sampledCount = 0

        let sampleFractions = [0.15, 0.50, 0.82]
        for frac in sampleFractions {
            let t = CMTime(seconds: durationSec * frac, preferredTimescale: 600)
            if let cgImg = try? await gen.image(at: t).image {
                let stats = computeFrameStats(cgImg)
                flatRatioSum += stats.flatRatio
                edgeStrengthSum += stats.edgeStrength
                sampledCount += 1
            }
        }

        let avgFlat = sampledCount > 0 ? flatRatioSum / Double(sampledCount) : 0.25
        let avgEdge = sampledCount > 0 ? edgeStrengthSum / Double(sampledCount) : 0.12

        // Bits per pixel per frame (compression indicator)
        let pixelsPerSec = Double(width * height) * max(15.0, fps)
        let bpp = pixelsPerSec > 0 ? (dataRate / pixelsPerSec) : 0.12

        let profile: VideoContentProfile
        let reason: String
        let recUpscalerID: String
        let recUpscalerName: String
        let recDenoise: Double
        let recScale: UpscaleScale

        let minDim = min(width, height)
        if avgFlat > 0.52 && avgEdge > 0.07 {
            profile = .anime2D
            reason = String(format: "High flat-color zones (%.0f%%) + crisp line edges detected — Anime / 2D Animation.", avgFlat * 100)
            recUpscalerID = "realesrgan-general-x4v3-fp16"
            recUpscalerName = "Real-ESRGAN General x4v3"
            recDenoise = 0.10
            recScale = minDim >= 1440 ? .none : .x2
        } else if bitrateMbps < 2.4 || bpp < 0.065 || minDim <= 540 {
            profile = .compressed
            reason = String(format: "Low bitrate (%.1f Mbps) / compression artifacts detected — WhatsApp / Reels rescue profile.", bitrateMbps)
            recUpscalerID = "realesrgan-wdn-x4v3-fp16"
            recUpscalerName = "Real-ESRGAN WDN Denoise x4v3"
            recDenoise = 0.35
            recScale = minDim <= 540 ? .x4 : .x2
        } else if minDim >= 1080 && bitrateMbps >= 10.0 && avgEdge >= 0.14 {
            profile = .alreadySharp
            reason = String(format: "Already crisp %dx%d (%.1f Mbps) — Instant MetalFX avoids over-sharpening.", width, height, bitrateMbps)
            recUpscalerID = "metalfx"
            recUpscalerName = "MetalFX Instant GPU"
            recDenoise = 0.0
            recScale = minDim >= 2160 ? .none : .x2
        } else {
            profile = .liveAction
            reason = String(format: "Natural live-action texture (%dx%d @ %.0ffps) — Optimized 2x Neural Upscaling.", width, height, fps)
            recUpscalerID = downloadedIDs.contains("realesrgan-x2plus-opt") ? "realesrgan-x2plus-opt" : "realesrgan-general-x4v3-fp16"
            recUpscalerName = downloadedIDs.contains("realesrgan-x2plus-opt") ? "Real-ESRGAN x2plus Optimized" : "Real-ESRGAN General x4v3"
            recDenoise = 0.15
            recScale = minDim >= 1800 ? .none : .x2
        }

        let recInterp = downloadedIDs.contains("rife-neural-coreml") ? "rife-neural-coreml" : "apple_optical_flow"
        let recTargetFPS: TargetFPSChoice = fps < 45 ? .fps60 : .original

        DiagnosticsLogger.shared.log(
            "ANALYZE",
            "\(width)x\(height) @ \(String(format: "%.1f", fps))fps \(String(format: "%.1f", bitrateMbps))Mbps HDR=\(isHDR10Bit) -> \(profile.rawValue) (\(recUpscalerName))"
        )

        return VideoAnalysisReport(
            width: width,
            height: height,
            durationSec: durationSec,
            nominalFPS: max(1, fps),
            bitrateMbps: bitrateMbps,
            isHDR10Bit: isHDR10Bit,
            codecName: codecName,
            profile: profile,
            reason: reason,
            recommendedUpscalerID: recUpscalerID,
            recommendedUpscalerName: recUpscalerName,
            recommendedInterpMode: recInterp,
            recommendedDenoise: recDenoise,
            recommendedScale: recScale,
            recommendedTargetFPS: recTargetFPS
        )
    }

    private static func computeFrameStats(_ cgImage: CGImage) -> (flatRatio: Double, edgeStrength: Double) {
        let w = 96
        let h = 96
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &rgba,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return (0.25, 0.12)
        }
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))

        var flatPixels = 0
        var strongEdgeSum = 0.0
        var total = 0

        for y in 1..<(h - 1) {
            for x in 1..<(w - 1) {
                let idx = (y * w + x) * 4
                let rIdx = (y * w + (x + 1)) * 4
                let dIdx = ((y + 1) * w + x) * 4

                let dr = abs(Int(rgba[idx]) - Int(rgba[rIdx])) + abs(Int(rgba[idx]) - Int(rgba[dIdx]))
                let dg = abs(Int(rgba[idx + 1]) - Int(rgba[rIdx + 1])) + abs(Int(rgba[idx + 1]) - Int(rgba[dIdx + 1]))
                let db = abs(Int(rgba[idx + 2]) - Int(rgba[rIdx + 2])) + abs(Int(rgba[idx + 2]) - Int(rgba[dIdx + 2]))
                let diff = Double(dr + dg + db) / (6.0 * 255.0)

                if diff < 0.018 { flatPixels += 1 }
                if diff > 0.08 { strongEdgeSum += diff }
                total += 1
            }
        }
        guard total > 0 else { return (0.25, 0.12) }
        return (Double(flatPixels) / Double(total), min(1.0, (strongEdgeSum / Double(total)) * 5.0))
    }
}
