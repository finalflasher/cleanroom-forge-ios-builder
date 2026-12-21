import Foundation
import AVFoundation
import CoreImage
import UIKit

enum VideoAnalyzer {
    /// Inspects video metadata + multi-scale sharpness (detects Fake-HD blurry pre-upscaled videos)
    /// and classifies content (Anime/2D, Compressed, Already Sharp, Live-Action) to pick optimal AI model & pre-downscale.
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
        let dataRate = Double(try await videoTrack.load(.estimatedDataRate))
        let bitrateMbps = dataRate / 1_000_000.0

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
                // Only true 10-bit HDR transfer functions (HLG / PQ ST.2084) on non-H.264 8-bit codecs
                if codecName != "H.264" && (transfer.contains("HLG") || transfer.contains("2084") || transfer.contains("PQ")) {
                    isHDR10Bit = true
                }
            }
        }

        // Sample up to 3 keyframes at 512px max to measure flat-color ratio, edge strength & multi-scale Fake-HD sharpness
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 512, height: 512)

        var flatRatioSum = 0.0
        var edgeStrengthSum = 0.0
        var sharpRatioSum = 0.0
        var sampledCount = 0

        for frac in [0.15, 0.50, 0.82] {
            let t = CMTime(seconds: durationSec * frac, preferredTimescale: 600)
            if let cgImg = try? await gen.image(at: t).image {
                let stats = computeMultiScaleStats(cgImg)
                flatRatioSum += stats.flatRatio
                edgeStrengthSum += stats.edgeStrength
                sharpRatioSum += stats.sharpnessRatio
                sampledCount += 1
            }
        }

        let avgFlat = sampledCount > 0 ? flatRatioSum / Double(sampledCount) : 0.25
        let avgEdge = sampledCount > 0 ? edgeStrengthSum / Double(sampledCount) : 0.12
        let avgSharpRatio = sampledCount > 0 ? sharpRatioSum / Double(sampledCount) : 0.85

        let pixelsPerSec = Double(width * height) * max(15.0, fps)
        let bpp = pixelsPerSec > 0 ? (dataRate / pixelsPerSec) : 0.12
        let minDim = min(width, height)

        // Multi-scale sharpness check: high-res container (>=720p) with weak high-frequency detail => Fake-HD / Blurry Pre-Upscaled
        let isFakeUpscaledBlur = (minDim >= 720) && (avgSharpRatio < 0.72) && (avgEdge < 0.16)
        let recPreDownscale: PreDownscaleMode = {
            if !isFakeUpscaledBlur { return .off }
            return avgSharpRatio < 0.54 ? .half : .twoThirds
        }()

        let profile: VideoContentProfile
        let reason: String
        let recUpscalerID: String
        let recUpscalerName: String
        let recDenoise: Double
        let recScale: UpscaleScale

        if avgFlat > 0.52 && avgEdge > 0.07 {
            profile = .anime2D
            reason = String(format: "High flat-color zones (%.0f%%) + crisp line edges — Anime / 2D profile.", avgFlat * 100)
            recUpscalerID = "realesrgan-general-x4v3-fp16"
            recUpscalerName = "Real-ESRGAN General x4v3"
            recDenoise = 0.10
            recScale = minDim >= 1440 ? .none : .x2
        } else if isFakeUpscaledBlur {
            profile = .compressed
            reason = String(format: "Soft / Fake-HD detected (%dx%d, sharpness %.0f%%) — Auto Pre-Downscale (%@) collapses blur before AI upscaling.", width, height, avgSharpRatio * 100, recPreDownscale.rawValue)
            if downloadedIDs.contains("realesrgan-wdn-x4v3-fp16") {
                recUpscalerID = "realesrgan-wdn-x4v3-fp16"
                recUpscalerName = "Real-ESRGAN WDN Denoise x4v3"
            } else if downloadedIDs.contains("realesrgan-general-x4v3-fp16") {
                recUpscalerID = "realesrgan-general-x4v3-fp16"
                recUpscalerName = "Real-ESRGAN General x4v3"
            } else if downloadedIDs.contains("nomos-webphoto-4x") {
                recUpscalerID = "nomos-webphoto-4x"
                recUpscalerName = "4x Nomos WebPhoto ESRGAN"
            } else {
                recUpscalerID = "realesrgan-general-x4v3-fp16"
                recUpscalerName = "Real-ESRGAN General x4v3"
            }
            recDenoise = 0.25
            recScale = minDim >= 1800 ? .none : .x2
        } else if bitrateMbps < 2.4 || bpp < 0.065 || minDim <= 540 {
            profile = .compressed
            reason = String(format: "Low bitrate (%.1f Mbps) / compression artifacts — WhatsApp / Reels rescue profile.", bitrateMbps)
            recUpscalerID = downloadedIDs.contains("nomos-webphoto-4x") ? "nomos-webphoto-4x" : "realesrgan-wdn-x4v3-fp16"
            recUpscalerName = downloadedIDs.contains("nomos-webphoto-4x") ? "4x Nomos WebPhoto ESRGAN" : "Real-ESRGAN WDN Denoise x4v3"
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
            reason = String(format: "Natural live-action texture (%dx%d @ %.0ffps) — Neural Upscaling.", width, height, fps)
            if downloadedIDs.contains("realesrgan-general-x4v3-fp16") {
                recUpscalerID = "realesrgan-general-x4v3-fp16"
                recUpscalerName = "Real-ESRGAN General x4v3"
            } else if downloadedIDs.contains("realesrgan-x2plus-opt") {
                recUpscalerID = "realesrgan-x2plus-opt"
                recUpscalerName = "Real-ESRGAN x2plus Optimized"
            } else {
                recUpscalerID = "realesrgan-general-x4v3-fp16"
                recUpscalerName = "Real-ESRGAN General x4v3"
            }
            recDenoise = 0.15
            recScale = minDim >= 1800 ? .none : .x2
        }

        let recInterp = downloadedIDs.contains("rife-neural-coreml") ? "rife-neural-coreml" : "apple_optical_flow"
        let recTargetFPS: TargetFPSChoice = fps < 45 ? .fps60 : .original

        DiagnosticsLogger.shared.log(
            "ANALYZE",
            String(format: "%dx%d @ %.1ffps %.1fMbps bpp=%.3f HDR=%@ flat=%.2f edge=%.2f sharpRatio=%.2f fakeHD=%@ -> %@ (%@, preDown=%@)",
                   width, height, fps, bitrateMbps, bpp, isHDR10Bit ? "true" : "false", avgFlat, avgEdge, avgSharpRatio,
                   isFakeUpscaledBlur ? "YES" : "NO", profile.rawValue, recUpscalerName, recPreDownscale.rawValue)
        )

        return VideoAnalysisReport(
            width: width,
            height: height,
            durationSec: durationSec,
            nominalFPS: max(1, fps),
            bitrateMbps: bitrateMbps,
            bpp: bpp,
            flatRatio: avgFlat,
            edgeStrength: avgEdge,
            effectiveSharpnessRatio: avgSharpRatio,
            isFakeUpscaledBlur: isFakeUpscaledBlur,
            isHDR10Bit: isHDR10Bit,
            codecName: codecName,
            profile: profile,
            reason: reason,
            recommendedUpscalerID: recUpscalerID,
            recommendedUpscalerName: recUpscalerName,
            recommendedInterpMode: recInterp,
            recommendedDenoise: recDenoise,
            recommendedScale: recScale,
            recommendedPreDownscale: recPreDownscale,
            recommendedTargetFPS: recTargetFPS
        )
    }

    private static func computeMultiScaleStats(_ cgImage: CGImage) -> (flatRatio: Double, edgeStrength: Double, sharpnessRatio: Double) {
        let full = measureGrid(cgImage, size: 192)
        let half = measureGrid(cgImage, size: 96)
        // True sharp video has strong high-frequency energy at 192px vs 96px; fake-upscaled blurry video loses almost nothing at half scale
        let ratio = half.meanGrad > 0.002 ? min(1.5, full.meanGrad / half.meanGrad) : 0.85
        return (half.flatRatio, half.edgeStrength, ratio)
    }

    private static func measureGrid(_ cgImage: CGImage, size: Int) -> (flatRatio: Double, edgeStrength: Double, meanGrad: Double) {
        let w = size
        let h = size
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
            return (0.25, 0.12, 0.05)
        }
        ctx.interpolationQuality = .medium
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))

        var flatPixels = 0
        var strongEdgeSum = 0.0
        var gradSum = 0.0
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

                gradSum += diff
                if diff < 0.018 { flatPixels += 1 }
                if diff > 0.08 { strongEdgeSum += diff }
                total += 1
            }
        }
        guard total > 0 else { return (0.25, 0.12, 0.05) }
        return (Double(flatPixels) / Double(total), min(1.0, (strongEdgeSum / Double(total)) * 5.0), gradSum / Double(total))
    }
}
