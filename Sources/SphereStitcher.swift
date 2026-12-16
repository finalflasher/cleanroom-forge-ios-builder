import Foundation
import UIKit
import UserNotifications
import simd

enum SphereStitcher {
    /// Human-readable reason if the most recent stitch returned nil (shown in UI pill/toast).
    static var lastErrorMessage: String?

    /// v9.2 Gyro-Stabilized OpenCV 5.1 AutoStitch Engine:
    /// SIFT + Gyro-Masked Neighbor Matching + 3D Relative-Angle Outlier Rejection +
    /// Gravity-Leveled Horizon + Spherical Warper + GraphCut + Multi-Band Blending +
    /// Apple ISO HDR Gain Map + GPano XMP + Background iOS Task & Live Progress.
    static func stitch(
        shots: [CapturedShot],
        outputWidth: Int,
        outputHeight: Int,
        engine: StitchingEngine = .opencvAutoStitch,
        saveToPhotos: Bool = true,
        progress: @escaping (Double, String) -> Void
    ) async -> StitchedResult? {
        guard !shots.isEmpty else {
            lastErrorMessage = "No frames captured."
            return nil
        }
        lastErrorMessage = nil

        let allowBG = AppSettings.shared.backgroundProcessing
        var bgTaskID: UIBackgroundTaskIdentifier = .invalid
        if allowBG {
            bgTaskID = await MainActor.run {
                var id: UIBackgroundTaskIdentifier = .invalid
                id = UIApplication.shared.beginBackgroundTask(withName: "SphereHDRStitch") {
                    if id != .invalid {
                        UIApplication.shared.endBackgroundTask(id)
                        id = .invalid
                    }
                }
                return id
            }
        }

        defer {
            if bgTaskID != .invalid {
                let idToEnd = bgTaskID
                Task { @MainActor in
                    UIApplication.shared.endBackgroundTask(idToEnd)
                }
            }
        }

        let result: StitchedResult? = await Task.detached(priority: .userInitiated) {
            let startTime = Date()
            let isEDR = shots.contains(where: { $0.hdrBuffer.isEDR })

            await MainActor.run { progress(0.06, "Preparing \(shots.count) rectilinear frames…") }

            var rgbaFrames: [Data] = []
            var widths: [NSNumber] = []
            var heights: [NSNumber] = []
            var hFovs: [NSNumber] = []
            var gyroFloats: [Float] = []
            rgbaFrames.reserveCapacity(shots.count)
            gyroFloats.reserveCapacity(shots.count * 9)

            for shot in shots {
                rgbaFrames.append(hdrBufferToRGBA8(shot.hdrBuffer))
                widths.append(NSNumber(value: shot.hdrBuffer.width))
                heights.append(NSNumber(value: shot.hdrBuffer.height))
                hFovs.append(NSNumber(value: Double(shot.hFovRad)))

                let b = shot.basis
                gyroFloats.append(contentsOf: [
                    b.right.x, b.right.y, b.right.z,
                    b.up.x, b.up.y, b.up.z,
                    b.forward.x, b.forward.y, b.forward.z
                ])
            }

            let gyroData = gyroFloats.withUnsafeBufferPointer { Data(buffer: $0) }

            var panoW: Int32 = 0
            var panoH: Int32 = 0
            var statusCode: Int32 = -1

            guard let panoRGBA = OpenCVStitchBridge.stitchAutoPanorama(
                withRGBAFrames: rgbaFrames,
                widths: widths,
                heights: heights,
                gyroBasisFloats: gyroData,
                hFovRadians: hFovs,
                outWidth: &panoW,
                outHeight: &panoH,
                outStatusCode: &statusCode,
                progressBlock: { pct, stage in
                    let mapped = 0.08 + pct * 0.78
                    Task { @MainActor in
                        progress(mapped, stage)
                    }
                }
            ), panoW > 32, panoH > 32 else {
                let reason: String
                switch statusCode {
                case 1: reason = "Needs more overlap between frames (OpenCV code 1)."
                case 2: reason = "Could not align frames — try capturing with steady overlap (code 2)."
                case 3: reason = "Camera parameter estimation failed (code 3)."
                default: reason = "OpenCV AutoStitch failed (code \(statusCode))."
                }
                lastErrorMessage = reason
                return nil
            }

            await MainActor.run { progress(0.88, "Mapping \(panoW)×\(panoH) sphere to EDR…") }

            let outW = outputWidth
            let outH = outputHeight
            let totalPixels = outW * outH
            var linearRGB = [Float](repeating: 0, count: totalPixels * 3)

            for i in 0..<totalPixels {
                let o = i * 3
                linearRGB[o] = 0.004
                linearRGB[o + 1] = 0.006
                linearRGB[o + 2] = 0.011
            }

            let pw = Int(panoW)
            let ph = Int(panoH)
            let maxDrawW = Int(Float(outW) * 0.94)
            let maxDrawH = Int(Float(outH) * 0.90)
            let scale = min(Float(maxDrawW) / Float(pw), Float(maxDrawH) / Float(ph))
            let dstW = max(16, min(outW, Int(round(Float(pw) * scale))))
            let dstH = max(16, min(outH, Int(round(Float(ph) * scale))))
            let offX = (outW - dstW) / 2
            let offY = (outH - dstH) / 2

            panoRGBA.withUnsafeBytes { rawPtr in
                let bytes = rawPtr.bindMemory(to: UInt8.self)
                for dy in 0..<dstH {
                    let sy = (Float(dy) + 0.5) * Float(ph) / Float(dstH) - 0.5
                    let y0 = max(0, min(ph - 1, Int(floor(sy))))
                    let y1 = min(ph - 1, y0 + 1)
                    let ty = max(0, min(1, sy - Float(y0)))
                    let dstRow = (offY + dy) * outW

                    for dx in 0..<dstW {
                        let sx = (Float(dx) + 0.5) * Float(pw) / Float(dstW) - 0.5
                        let x0 = max(0, min(pw - 1, Int(floor(sx))))
                        let x1 = min(pw - 1, x0 + 1)
                        let tx = max(0, min(1, sx - Float(x0)))

                        let i00 = (y0 * pw + x0) * 4, i10 = (y0 * pw + x1) * 4
                        let i01 = (y1 * pw + x0) * 4, i11 = (y1 * pw + x1) * 4
                        let w00 = (1 - tx) * (1 - ty), w10 = tx * (1 - ty)
                        let w01 = (1 - tx) * ty,       w11 = tx * ty

                        let sr = (Float(bytes[i00]) * w00 + Float(bytes[i10]) * w10 + Float(bytes[i01]) * w01 + Float(bytes[i11]) * w11) / 255.0
                        let sg = (Float(bytes[i00 + 1]) * w00 + Float(bytes[i10 + 1]) * w10 + Float(bytes[i01 + 1]) * w01 + Float(bytes[i11 + 1]) * w11) / 255.0
                        let sb = (Float(bytes[i00 + 2]) * w00 + Float(bytes[i10 + 2]) * w10 + Float(bytes[i01 + 2]) * w01 + Float(bytes[i11 + 2]) * w11) / 255.0

                        if sr < 0.008 && sg < 0.008 && sb < 0.008 { continue }

                        var lr = powf(sr, 2.2)
                        var lg = powf(sg, 2.2)
                        var lb = powf(sb, 2.2)

                        if isEDR {
                            let lum = 0.2126 * lr + 0.7152 * lg + 0.0722 * lb
                            if lum > 0.78 {
                                let t = min(1.0, (lum - 0.78) / 0.22)
                                let boost = 1.0 + 1.15 * t * t
                                lr *= boost; lg *= boost; lb *= boost
                            }
                        }

                        let o = (dstRow + offX + dx) * 3
                        linearRGB[o] = lr
                        linearRGB[o + 1] = lg
                        linearRGB[o + 2] = lb
                    }
                }
            }

            let bounds = CaptureBounds(
                minX: offX,
                maxX: min(outW - 1, offX + dstW - 1),
                minY: offY,
                maxY: min(outH - 1, offY + dstH - 1)
            )

            var centroid = SIMD3<Float>(0, 0, 0)
            for s in shots { centroid += s.basis.forward }
            let centerYaw = simd_length(centroid) > 0.05 ? atan2(centroid.x, centroid.y) : shots[0].basis.yaw
            let centerPitch = simd_length(centroid) > 0.05 ? asin(max(-1.0, min(1.0, simd_normalize(centroid).z))) : 0.0

            await MainActor.run { progress(0.94, "Encoding Apple EDR Gain Map…") }
            let finalHDR = HDRBuffer(width: outW, height: outH, rgb: linearRGB, isEDR: isEDR)
            guard let bundle = HDRProcessor.exportHDRBundle(from: finalHDR) else {
                lastErrorMessage = "Failed to encode Apple EDR Gain Map."
                return nil
            }

            let gpanoJPEG = GPanoMetadataWriter.embedGPanoXMP(
                jpegData: bundle.gainMapJPEG,
                width: outW,
                height: outH,
                headingDegrees: Double(centerYaw * 180.0 / .pi),
                engineName: engine.title
            )

            let saved = GPanoMetadataWriter.saveLocally(
                jpegData: gpanoJPEG,
                width: outW,
                height: outH,
                engineTag: engine.shortTag
            )
            if saveToPhotos {
                _ = await GPanoMetadataWriter.saveToPhotosLibrary(jpegData: gpanoJPEG)
            }

            let elapsed = Date().timeIntervalSince(startTime)
            let diag = "Gyro-Stabilized AutoStitch · \(pw)×\(ph) · \(String(format: "%.1fs", elapsed))"
            await MainActor.run { progress(1.0, "Complete (\(String(format: "%.1fs", elapsed)))") }

            return StitchedResult(
                sdrImage: bundle.sdr,
                edrImage: bundle.edr,
                hdrBuffer: finalHDR,
                jpegDataWithGainMapAndGPano: gpanoJPEG,
                savedItem: saved,
                centerPitchRad: centerPitch,
                bounds: bounds,
                isPartialSphere: true,
                isEDR: isEDR,
                engine: engine,
                elapsedSeconds: elapsed,
                diagnosticSummary: diag
            )
        }.value

        if allowBG, let res = result {
            await MainActor.run {
                if UIApplication.shared.applicationState != .active {
                    let content = UNMutableNotificationContent()
                    content.title = "SphereHDR Ready"
                    content.body = res.diagnosticSummary
                    content.sound = .default
                    let req = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
                    UNUserNotificationCenter.current().add(req)
                }
            }
        }

        return result
    }

    private static func hdrBufferToRGBA8(_ buf: HDRBuffer) -> Data {
        let count = buf.width * buf.height
        var rgba = [UInt8](repeating: 255, count: count * 4)
        buf.rgb.withUnsafeBufferPointer { src in
            for i in 0..<count {
                let s = i * 3
                let d = i * 4
                let r = max(0, src[s])
                let g = max(0, src[s + 1])
                let b = max(0, src[s + 2])
                let tr = r / (1.0 + 0.35 * r)
                let tg = g / (1.0 + 0.35 * g)
                let tb = b / (1.0 + 0.35 * b)
                rgba[d]     = UInt8(min(255.0, powf(min(1.0, tr), 1.0 / 2.2) * 255.0))
                rgba[d + 1] = UInt8(min(255.0, powf(min(1.0, tg), 1.0 / 2.2) * 255.0))
                rgba[d + 2] = UInt8(min(255.0, powf(min(1.0, tb), 1.0 / 2.2) * 255.0))
                rgba[d + 3] = 255
            }
        }
        return Data(rgba)
    }
}
