import Foundation
import UIKit
import UserNotifications
import CoreLocation
import ImageIO
import CoreImage
import simd

enum SphereStitcher {
    /// Human-readable reason if the most recent stitch returned nil (shown in UI pill/toast).
    static var lastErrorMessage: String?
    private static let cancelLock = NSLock()
    private static var _cancelRequested: Bool = false

    static var isCancelled: Bool {
        cancelLock.lock()
        defer { cancelLock.unlock() }
        return _cancelRequested
    }

    static func requestCancel() {
        cancelLock.lock()
        _cancelRequested = true
        cancelLock.unlock()
        OpenCVStitchBridge.requestCancel()
        StitchDebugLog.shared.log("Cancel requested by user")
    }

    static func resetCancel() {
        cancelLock.lock()
        _cancelRequested = false
        cancelLock.unlock()
        OpenCVStitchBridge.resetCancel()
    }

    /// v11.0 Pro AutoStitch Engine:
    /// SIFT(2200) + Two-Pass Confidence + Gyro-Masked Neighbor Matching + GraphCut Ghost Removal +
    /// Multi-Band Blending + On-Device Sky/Ceiling Auto-Cap + Apple ISO HDR Gain Map +
    /// True North Compass GPano XMP + Lossless EXIF GPS Tagging.
    static func stitch(
        shots: [CapturedShot],
        outputWidth: Int,
        outputHeight: Int,
        engine: StitchingEngine = .visionAIHybrid,
        saveToPhotos: Bool = true,
        location: CLLocation? = nil,
        appendToLog: Bool = false,
        logRunLabel: String? = nil,
        releaseShotPixels: Bool = true,
        progress: @escaping (Double, String) -> Void
    ) async -> StitchedResult? {
        guard !shots.isEmpty else {
            lastErrorMessage = "No frames captured."
            return nil
        }
        lastErrorMessage = nil

        let allowBG = AppSettings.shared.backgroundProcessing
        let enableAutoCap = AppSettings.shared.autoCapPoles
        let allowGPS = AppSettings.shared.tagGPSLocation
        let effectiveLocation = allowGPS ? location : nil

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
            await performStitch(
                shots: shots,
                outputWidth: outputWidth,
                outputHeight: outputHeight,
                engine: engine,
                saveToPhotos: saveToPhotos,
                enableAutoCap: enableAutoCap,
                effectiveLocation: effectiveLocation,
                appendToLog: appendToLog,
                logRunLabel: logRunLabel,
                releaseShotPixels: releaseShotPixels,
                progress: progress
            )
        }.value

        if allowBG, let res = result {
            await MainActor.run {
                if UIApplication.shared.applicationState != .active {
                    let content = UNMutableNotificationContent()
                    content.title = "Orbis Ready"
                    content.body = res.diagnosticSummary
                    content.sound = .default
                    let req = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
                    UNUserNotificationCenter.current().add(req)
                }
            }
        }

        return result
    }

    /// Synthesizes buttery-smooth, stripe-free sky/ceiling (top) & ground/floor (bottom) gradients
    /// with circular horizontal smoothing and 6px interior feathering (zero dark crack lines or vertical streaks!).
    private static func performStitch(
        shots: [CapturedShot],
        outputWidth: Int,
        outputHeight: Int,
        engine: StitchingEngine,
        saveToPhotos: Bool,
        enableAutoCap: Bool,
        effectiveLocation: CLLocation?,
        appendToLog: Bool,
        logRunLabel: String?,
        releaseShotPixels: Bool,
        progress: @escaping (Double, String) -> Void
    ) async -> StitchedResult? {
            resetCancel()
            let startTime = Date()
            let isEDR = shots.contains(where: { $0.hdrBuffer.isEDR })
            StitchDebugLog.shared.beginRun(
                engine: engine,
                frameCount: shots.count,
                width: outputWidth,
                height: outputHeight,
                density: AppSettings.shared.targetDensity,
                appendMode: appendToLog,
                runLabel: logRunLabel
            )

            await MainActor.run { progress(0.06, "Preparing \(shots.count) frames…") }

            var rgbaFrames: [Data] = []
            var widths: [NSNumber] = []
            var heights: [NSNumber] = []
            var hFovs: [NSNumber] = []
            var gyroFloats: [Float] = []
            rgbaFrames.reserveCapacity(shots.count)
            gyroFloats.reserveCapacity(shots.count * 9)

            var shotSummaryParts: [String] = []
            for (idx, shot) in shots.enumerated() {
                widths.append(NSNumber(value: shot.hdrBuffer.width))
                heights.append(NSNumber(value: shot.hdrBuffer.height))
                hFovs.append(NSNumber(value: Double(shot.hFovRad)))

                let b = shot.basis
                gyroFloats.append(contentsOf: [
                    b.right.x, b.right.y, b.right.z,
                    b.up.x, b.up.y, b.up.z,
                    b.forward.x, b.forward.y, b.forward.z
                ])
                let yawD = b.yaw * 180.0 / .pi
                let pitchD = b.pitch * 180.0 / .pi
                let rollD = b.roll * 180.0 / .pi
                let fovD = shot.hFovRad * 180.0 / .pi
                shotSummaryParts.append(String(format: "#%d(%dx%d y=%.0f° p=%.0f° r=%.0f° fov=%.0f°)",
                    idx, shot.hdrBuffer.width, shot.hdrBuffer.height, yawD, pitchD, rollD, fovD))
            }
            StitchDebugLog.shared.log("Shots: " + shotSummaryParts.joined(separator: " | "))

            let gyroData = gyroFloats.withUnsafeBufferPointer { Data(buffer: $0) }

            var visionData: Data? = nil
            let visionW: Int32 = 480
            let visionH: Int32 = 640
            if engine == .aiGyroParallax || engine == .huginLibpano {
                let stageMsg = (engine == .huginLibpano)
                    ? "XFeat AI + Hugin control points…"
                    : "XFeat CoreML neural alignment…"
                await MainActor.run { progress(0.10, stageMsg) }
                let computed = XFeatCoreMLAligner.computePairwiseHomographies(shots: shots)
                if !computed.isEmpty { visionData = computed }
            } else if engine == .visionAIHybrid {
                await MainActor.run { progress(0.10, "Vision AI neural alignment…") }
                let computed = VisionAIAligner.computePairwiseHomographies(
                    shots: shots,
                    workWidth: Int(visionW),
                    workHeight: Int(visionH)
                )
                if !computed.isEmpty { visionData = computed }
            }
            StitchDebugLog.shared.log("Alignment pairs bytes: \(visionData?.count ?? 0)")

            // v15.7.1: convert to RGBA16 only AFTER XFeat/Vision (which need Float pixels),
            // then release each frame's ~85MB Float32 buffer immediately. Previously Float
            // buffers + RGBA16 Data + OpenCV 8/16-bit Mats were all alive through SIFT
            // (~1.4GB for 7 frames before SIFT temporaries) and the app was killed at 20%.
            for shot in shots {
                rgbaFrames.append(hdrBufferToRGBA16(shot.hdrBuffer))
                if releaseShotPixels {
                    shot.hdrBuffer.releasePixels()
                }
            }
            StitchDebugLog.shared.log("Frames converted to RGBA16\(releaseShotPixels ? ", Float pixels released" : "")")

            var panoW: Int32 = 0
            var panoH: Int32 = 0
            var warpedScale: Float = 0
            var roiX: Int32 = 0
            var roiY: Int32 = 0
            var statusCode: Int32 = -1

            // v15.7.2: hand RGBA16 frames over in a mutable array the bridge empties
            // entry-by-entry, and drop our Swift references before the long OpenCV run.
            let rgbaHandoff = NSMutableArray(array: rgbaFrames)
            rgbaFrames.removeAll(keepingCapacity: false)
            var panoRGBAOpt: Data? = OpenCVStitchBridge.stitchAutoPanorama(
                withRGBAFrames: rgbaHandoff,
                widths: widths,
                heights: heights,
                gyroBasisFloats: gyroData,
                hFovRadians: hFovs,
                visionHomographiesData: visionData,
                visionWorkWidth: visionW,
                visionWorkHeight: visionH,
                depthMaps: nil,
                depthWidth: 0,
                depthHeight: 0,
                targetOutputWidth: Int32(outputWidth),
                stitchMode: engine.bridgeStitchMode,
                outWidth: &panoW,
                outHeight: &panoH,
                outWarpedScale: &warpedScale,
                outRoiX: &roiX,
                outRoiY: &roiY,
                outStatusCode: &statusCode,
                progressBlock: { pct, stage in
                    if pct < 0 {
                        StitchDebugLog.shared.log("OpenCV[DIAG]: \(stage)")
                        return
                    }
                    StitchDebugLog.shared.log("OpenCV \(Int(pct * 100))%: \(stage)")
                    let mapped = 0.08 + pct * 0.76
                    Task { @MainActor in
                        progress(mapped, stage)
                    }
                }
            )
            guard panoRGBAOpt != nil, panoW > 32, panoH > 32 else {
                let reason: String
                if statusCode == -99 || isCancelled {
                    lastErrorMessage = "Cancelled"
                    StitchDebugLog.shared.finishRun(success: false, summary: "Cancelled by user")
                    return nil
                }
                switch statusCode {
                case 1: reason = "Needs more overlap between frames (OpenCV code 1)."
                case 2: reason = "Could not align frames — try capturing with steady overlap (code 2)."
                case 3: reason = "Camera parameter estimation failed (code 3)."
                default: reason = "OpenCV AutoStitch failed (code \(statusCode))."
                }
                lastErrorMessage = reason
                StitchDebugLog.shared.finishRun(success: false, summary: reason)
                return nil
            }
            StitchDebugLog.shared.log("OpenCV pano: \(panoW)×\(panoH), scale=\(String(format: "%.1f", warpedScale)), status=\(statusCode)")

            rgbaFrames.removeAll(keepingCapacity: false)
            await MainActor.run { progress(0.86, "Mapping \(panoW)×\(panoH) sphere to EDR…") }

            let outW = outputWidth
            let outH = outputHeight
            let totalPixels = outW * outH
            var linearRGB = [Float](repeating: 0, count: totalPixels * 3)
            var validMask = [UInt8](repeating: 0, count: totalPixels)

            let pw = Int(panoW)
            let ph = Int(panoH)
            let logDenom: Float = logf(1.0 + 5.0 * 6.0)
            var minValidX = outW - 1
            var maxValidX = 0
            var minValidY = outH - 1
            var maxValidY = 0

            if warpedScale > 10.0 {
                // Exact 360° x 180° Spherical Angular Equirectangular Projection with true ±180° modulo wraparound!
                // Eliminates the 4% grey vertical seam pillar and preserves 100% accurate horizontal & vertical proportions.
                let fullW = 2.0 * Float.pi * warpedScale
                let fullH = Float.pi * warpedScale
                let fRoiX = Float(roiX)
                let fRoiY = Float(roiY)

                let is16BitPano = panoRGBAOpt!.count >= pw * ph * 8
                panoRGBAOpt!.withUnsafeBytes { (rawPtr: UnsafeRawBufferPointer) -> Void in
                    let bytes8 = rawPtr.bindMemory(to: UInt8.self)
                    let words16 = rawPtr.bindMemory(to: UInt16.self)
                    let invMax: Float = is16BitPano ? (1.0 / 65535.0) : (1.0 / 255.0)
                    @inline(__always)
                    func ch(_ idx: Int) -> Float {
                        return is16BitPano ? Float(words16[idx]) : Float(bytes8[idx])
                    }
                    @inline(__always)
                    func sampleBilinear(_ sx: Float, _ sy: Float) -> (Float, Float, Float, Float) {
                        let x0 = max(0, min(pw - 1, Int(floor(sx))))
                        let x1 = min(pw - 1, x0 + 1)
                        let tx = max(0, min(1, sx - Float(x0)))
                        let y0 = max(0, min(ph - 1, Int(floor(sy))))
                        let y1 = min(ph - 1, y0 + 1)
                        let ty = max(0, min(1, sy - Float(y0)))

                        let i00 = (y0 * pw + x0) * 4, i10 = (y0 * pw + x1) * 4
                        let i01 = (y1 * pw + x0) * 4, i11 = (y1 * pw + x1) * 4
                        let w00 = (1 - tx) * (1 - ty), w10 = tx * (1 - ty)
                        let w01 = (1 - tx) * ty,       w11 = tx * ty

                        let a = (ch(i00 + 3) * w00 + ch(i10 + 3) * w10 + ch(i01 + 3) * w01 + ch(i11 + 3) * w11) * invMax
                        let r = (ch(i00) * w00 + ch(i10) * w10 + ch(i01) * w01 + ch(i11) * w11) * invMax
                        let g = (ch(i00 + 1) * w00 + ch(i10 + 1) * w10 + ch(i01 + 1) * w01 + ch(i11 + 1) * w11) * invMax
                        let b = (ch(i00 + 2) * w00 + ch(i10 + 2) * w10 + ch(i01 + 2) * w01 + ch(i11 + 2) * w11) * invMax
                        return (r, g, b, a)
                    }

                    for oy in 0..<outH {
                        let v = ((Float(oy) + 0.5) / Float(outH)) * fullH
                        let sy = v - fRoiY
                        if sy < 0 || sy > Float(ph - 1) { continue }
                        let dstRow = oy * outW

                        for ox in 0..<outW {
                            let u = ((Float(ox) + 0.5) / Float(outW) - 0.5) * fullW
                            let baseSx = u - fRoiX

                            var sumR: Float = 0, sumG: Float = 0, sumB: Float = 0, sumW: Float = 0
                            let candidates = (baseSx, baseSx + fullW, baseSx - fullW)

                            for cand in [candidates.0, candidates.1, candidates.2] {
                                if cand >= 0 && cand <= Float(pw - 1) {
                                    let (r, g, b, a) = sampleBilinear(cand, sy)
                                    if a >= 0.5 {
                                        let edgeDist = min(cand, Float(pw - 1) - cand)
                                        let w = max(0.02, min(1.0, edgeDist / 96.0))
                                        sumR += r * w; sumG += g * w; sumB += b * w; sumW += w
                                    }
                                }
                            }
                            if sumW <= 0 { continue }

                            let sr = sumR / sumW
                            let sg = sumG / sumW
                            let sb = sumB / sumW

                            var lr = decodeHDRUnit(sr)
                            var lg = decodeHDRUnit(sg)
                            var lb = decodeHDRUnit(sb)
                            if !isEDR {
                                lr = min(1.0, lr); lg = min(1.0, lg); lb = min(1.0, lb)
                            }

                            let px = dstRow + ox
                            let o = px * 3
                            linearRGB[o] = lr
                            linearRGB[o + 1] = lg
                            linearRGB[o + 2] = lb
                            validMask[px] = 1

                            if ox < minValidX { minValidX = ox }
                            if ox > maxValidX { maxValidX = ox }
                            if oy < minValidY { minValidY = oy }
                            if oy > maxValidY { maxValidY = oy }
                        }
                    }
                }
            } else {
                // Fallback centered fit (when cv::Stitcher fallback runs without spherical scale)
                let scale = min(Float(outW) / Float(pw), Float(outH) / Float(ph))
                let dstW = max(16, min(outW, Int(round(Float(pw) * scale))))
                let dstH = max(16, min(outH, Int(round(Float(ph) * scale))))
                let offX = (outW - dstW) / 2
                let offY = (outH - dstH) / 2
                minValidX = offX; maxValidX = min(outW - 1, offX + dstW - 1)
                minValidY = offY; maxValidY = min(outH - 1, offY + dstH - 1)

                panoRGBAOpt!.withUnsafeBytes { (rawPtr: UnsafeRawBufferPointer) -> Void in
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

                            let aTop: Float = Float(bytes[i00 + 3]) * w00 + Float(bytes[i10 + 3]) * w10
                            let aBot: Float = Float(bytes[i01 + 3]) * w01 + Float(bytes[i11 + 3]) * w11
                            let sa: Float = (aTop + aBot) / 255.0
                            if sa < 0.5 { continue }

                            let rTop: Float = Float(bytes[i00]) * w00 + Float(bytes[i10]) * w10
                            let rBot: Float = Float(bytes[i01]) * w01 + Float(bytes[i11]) * w11
                            let sr: Float = (rTop + rBot) / 255.0

                            let gTop: Float = Float(bytes[i00 + 1]) * w00 + Float(bytes[i10 + 1]) * w10
                            let gBot: Float = Float(bytes[i01 + 1]) * w01 + Float(bytes[i11 + 1]) * w11
                            let sg: Float = (gTop + gBot) / 255.0

                            let bTop: Float = Float(bytes[i00 + 2]) * w00 + Float(bytes[i10 + 2]) * w10
                            let bBot: Float = Float(bytes[i01 + 2]) * w01 + Float(bytes[i11 + 2]) * w11
                            let sb: Float = (bTop + bBot) / 255.0

                            var lr = decodeHDRUnit(sr)
                            var lg = decodeHDRUnit(sg)
                            var lb = decodeHDRUnit(sb)
                            if !isEDR {
                                lr = min(1.0, lr); lg = min(1.0, lg); lb = min(1.0, lb)
                            }

                            let px = dstRow + offX + dx
                            let o = px * 3
                            linearRGB[o] = lr
                            linearRGB[o + 1] = lg
                            linearRGB[o + 2] = lb
                            validMask[px] = 1
                        }
                    }
                }
            }

            // Free stitched OpenCV RGBA buffer immediately (~128–250 MB) BEFORE pole-capping & EDR export!
            panoRGBAOpt = nil

            // Seamless 360° Horizontal Wraparound Guard (eliminates any 1-2px vertical seam line at -180°/+180°!)
            if (maxValidX - minValidX) > (outW * 9) / 10 && outW > 128 {
                let maxBridge = 14
                for y in 0..<outH {
                    let row = y * outW
                    // 1) Bridge any tiny horizontal gap across the x=0 <-> x=outW-1 wraparound boundary
                    if validMask[row] == 0 || validMask[row + outW - 1] == 0 {
                        var leftValid = -1
                        var rightValid = -1
                        for k in 0..<maxBridge {
                            if validMask[row + k] == 1 { rightValid = k; break }
                        }
                        for k in 0..<maxBridge {
                            if validMask[row + outW - 1 - k] == 1 { leftValid = k; break }
                        }
                        if leftValid >= 0 && rightValid >= 0 && (leftValid + rightValid) > 0 && (leftValid + rightValid) <= maxBridge {
                            let lIdx = (row + outW - 1 - leftValid) * 3
                            let rIdx = (row + rightValid) * 3
                            let lR = linearRGB[lIdx], lG = linearRGB[lIdx + 1], lB = linearRGB[lIdx + 2]
                            let rR = linearRGB[rIdx], rG = linearRGB[rIdx + 1], rB = linearRGB[rIdx + 2]
                            let totalSpan = Float(leftValid + rightValid + 1)
                            for s in 1..<(leftValid + rightValid + 1) {
                                let t = Float(s) / totalSpan
                                let xPos = (outW - 1 - leftValid + s) % outW
                                let px = row + xPos
                                let o = px * 3
                                linearRGB[o]     = lR * (1 - t) + rR * t
                                linearRGB[o + 1] = lG * (1 - t) + rG * t
                                linearRGB[o + 2] = lB * (1 - t) + rB * t
                                validMask[px] = 1
                            }
                        }
                    }

                    // 2) Smooth +-36px cosine seam equalizer across x=0 <-> x=outW-1 so zero vertical step remains
                    if validMask[row] == 1 && validMask[row + outW - 1] == 1 {
                        let r0 = row * 3
                        let l0 = (row + outW - 1) * 3
                        let dR = linearRGB[l0]     - linearRGB[r0]
                        let dG = linearRGB[l0 + 1] - linearRGB[r0 + 1]
                        let dB = linearRGB[l0 + 2] - linearRGB[r0 + 2]
                        let feather = 36
                        for k in 0..<feather {
                            let w = 0.5 * (1.0 + cosf(Float(k) / Float(feather) * .pi)) * 0.5
                            let rightPx = row + k
                            if validMask[rightPx] == 1 {
                                let o = rightPx * 3
                                linearRGB[o]     = max(0, linearRGB[o]     + dR * w)
                                linearRGB[o + 1] = max(0, linearRGB[o + 1] + dG * w)
                                linearRGB[o + 2] = max(0, linearRGB[o + 2] + dB * w)
                            }
                            let leftPx = row + outW - 1 - k
                            if validMask[leftPx] == 1 {
                                let o = leftPx * 3
                                linearRGB[o]     = max(0, linearRGB[o]     - dR * w)
                                linearRGB[o + 1] = max(0, linearRGB[o + 1] - dG * w)
                                linearRGB[o + 2] = max(0, linearRGB[o + 2] - dB * w)
                            }
                        }
                    }
                }
            }

            // On-Device Sky / Ceiling & Floor Polar Auto-Cap:
            // Smoothly synthesizes natural radial polar gradients from the valid horizon/edge pixels
            // so zenith & nadir never show harsh black holes in 360° or Tiny Planet mode!
            if enableAutoCap {
                await MainActor.run { progress(0.90, "Auto-capping sky & ground poles…") }
                autoCapUnfilledPoles(rgb: &linearRGB, mask: validMask, width: outW, height: outH)
            } else {
                for i in 0..<totalPixels where validMask[i] == 0 {
                    let o = i * 3
                    linearRGB[o] = 0.004
                    linearRGB[o + 1] = 0.006
                    linearRGB[o + 2] = 0.011
                }
            }

            // Free validMask (~33–134 MB) BEFORE EDR Gain-Map export!
            validMask.removeAll(keepingCapacity: false)

            let bounds = CaptureBounds(
                minX: minValidX <= maxValidX ? minValidX : 0,
                maxX: minValidX <= maxValidX ? maxValidX : outW - 1,
                minY: minValidY <= maxValidY ? minValidY : 0,
                maxY: minValidY <= maxValidY ? maxValidY : outH - 1
            )

            var centroid = SIMD3<Float>(0, 0, 0)
            var avgRoll: Float = 0
            for s in shots {
                centroid += s.basis.forward
                avgRoll += s.basis.roll
            }
            avgRoll /= Float(max(1, shots.count))
            let centerYaw = simd_length(centroid) > 0.05 ? atan2(centroid.x, centroid.y) : shots[0].basis.yaw
            let centerPitch = simd_length(centroid) > 0.05 ? asin(max(-1.0, min(1.0, simd_normalize(centroid).z))) : 0.0

            if isCancelled {
                StitchDebugLog.shared.finishRun(success: false, summary: "Cancelled before EDR export")
                return nil
            }
            // Exact full-scan maxLin + >1.0/>2.0 coverage + sampled p50/p99
            do {
                let sampleStride = max(1, totalPixels / 65536)
                var lums: [Float] = []
                lums.reserveCapacity(totalPixels / sampleStride + 1)
                var maxLin: Float = 0
                var above1 = 0
                var above2 = 0
                linearRGB.withUnsafeBufferPointer { ptr in
                    for i in 0..<totalPixels {
                        let o = i * 3
                        let r = ptr[o], g = ptr[o + 1], b = ptr[o + 2]
                        let pk = max(r, max(g, b))
                        if pk > maxLin { maxLin = pk }
                        if pk > 1.02 { above1 += 1 }
                        if pk > 2.0 { above2 += 1 }
                        if i % sampleStride == 0 {
                            lums.append(0.2126 * r + 0.7152 * g + 0.0722 * b)
                        }
                    }
                }
                lums.sort()
                let p50 = lums.isEmpty ? 0 : lums[lums.count / 2]
                let p99 = lums.isEmpty ? 0 : lums[min(lums.count - 1, (lums.count * 99) / 100)]
                let pct1 = Double(above1) * 100.0 / Double(max(1, totalPixels))
                let pct2 = Double(above2) * 100.0 / Double(max(1, totalPixels))
                StitchDebugLog.shared.log(String(format: "StitchedHDR: isEDR=%@ p50=%.3f p99=%.3f maxLin=%.2f >1.0=%.2f%% >2.0=%.2f%% bounds=(%d..%d,%d..%d)",
                    isEDR ? "true" : "false", p50, p99, maxLin, pct1, pct2,
                    bounds.minX, bounds.maxX, bounds.minY, bounds.maxY))
            }

            StitchDebugLog.shared.log("Encoding Apple EDR Gain Map & GPS (\(outW)×\(outH))")
            await MainActor.run { progress(0.94, "Encoding Apple EDR Gain Map & GPS…") }
            var finalHDR: HDRBuffer? = HDRBuffer(width: outW, height: outH, rgb: linearRGB, isEDR: isEDR)
            linearRGB.removeAll(keepingCapacity: false)
            guard let hdrRef = finalHDR,
                  let bundle = HDRProcessor.exportHDRBundle(from: hdrRef, location: effectiveLocation) else {
                finalHDR = nil
                lastErrorMessage = "Failed to encode Apple EDR Gain Map."
                StitchDebugLog.shared.finishRun(success: false, summary: "EDR Gain Map encoding failed")
                return nil
            }
            func inspectGainMap(_ data: Data) -> String {
                var isoGM = false
                var appleGM = false
                if let src = CGImageSourceCreateWithData(data as CFData, nil) {
                    if #available(iOS 18.0, *) {
                        isoGM = CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, 0, kCGImageAuxiliaryDataTypeISOGainMap) != nil
                    }
                    appleGM = CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, 0, kCGImageAuxiliaryDataTypeHDRGainMap) != nil
                }
                var hr: Float = 1.0
                if #available(iOS 18.0, *), let ci = CIImage(data: data, options: [.expandToHDR: true]) {
                    hr = ci.contentHeadroom
                }
                return String(format: "isoGM=%@ appleGM=%@ hr=%.2fx %@", isoGM ? "Y" : "N", appleGM ? "Y" : "N", hr, GPanoMetadataWriter.gainMapContainerStatus(data))
            }
            let preGM = inspectGainMap(bundle.gainMapJPEG)
            let kb = Double(bundle.gainMapJPEG.count) / 1024.0
            let edrBpc = bundle.edr.cgImage?.bitsPerComponent ?? 0
            let edrCS = (bundle.edr.cgImage?.colorSpace?.name as String?) ?? "?"
            StitchDebugLog.shared.log(String(format: "ExportHDR[preGPano]: jpeg=%.0fKB %@ edrPreview=%dx%d(bpc=%d,%@)",
                kb, preGM,
                bundle.edr.cgImage?.width ?? 0, bundle.edr.cgImage?.height ?? 0, edrBpc, edrCS))
            // Drop massive 402MB–1.6GB linear float buffer immediately after export unless needed for partial-sphere flat crop
            if enableAutoCap || outW > 8192 {
                finalHDR = nil
            }

            let gpanoJPEG = GPanoMetadataWriter.embedGPanoXMP(
                jpegData: bundle.gainMapJPEG,
                width: outW,
                height: outH,
                headingDegrees: Double(centerYaw * 180.0 / .pi),
                pitchDegrees: Double(centerPitch * 180.0 / .pi),
                rollDegrees: Double(avgRoll * 180.0 / .pi),
                engineName: engine.title,
                location: effectiveLocation
            )

            StitchDebugLog.shared.log("ExportHDR[postGPano]: " + inspectGainMap(gpanoJPEG))

            let saved = GPanoMetadataWriter.saveLocally(
                jpegData: gpanoJPEG,
                width: outW,
                height: outH,
                engineTag: engine.shortTag
            )
            if saveToPhotos {
                _ = await GPanoMetadataWriter.saveToPhotosLibrary(jpegData: gpanoJPEG, location: effectiveLocation)
            }

            let elapsed = Date().timeIntervalSince(startTime)
            let gpsTag = effectiveLocation != nil ? " · GPS" : ""
            let diag = "AutoStitch · \(outW)×\(outH)\(gpsTag) · \(String(format: "%.1fs", elapsed))"
            await MainActor.run { progress(1.0, "Complete (\(String(format: "%.1fs", elapsed)))") }

            StitchDebugLog.shared.finishRun(success: true, summary: "\(outW)×\(outH) in \(String(format: "%.1f", Date().timeIntervalSince(startTime)))s")
            return StitchedResult(
                sdrImage: bundle.sdr,
                edrImage: bundle.edr,
                hdrBuffer: finalHDR,
                jpegDataWithGainMapAndGPano: gpanoJPEG,
                savedItem: saved,
                centerPitchRad: centerPitch,
                bounds: bounds,
                isPartialSphere: !enableAutoCap,
                isEDR: isEDR,
                engine: engine,
                elapsedSeconds: elapsed,
                diagnosticSummary: diag
            )
    }

    private static func autoCapUnfilledPoles(rgb: inout [Float], mask: [UInt8], width: Int, height: Int) {
        var topY = [Int](repeating: -1, count: width)
        var botY = [Int](repeating: -1, count: width)
        var topR = [Float](repeating: 0, count: width)
        var topG = [Float](repeating: 0, count: width)
        var topB = [Float](repeating: 0, count: width)
        var botR = [Float](repeating: 0, count: width)
        var botG = [Float](repeating: 0, count: width)
        var botB = [Float](repeating: 0, count: width)

        var sumTopR: Float = 0, sumTopG: Float = 0, sumTopB: Float = 0, topCount: Float = 0
        var sumBotR: Float = 0, sumBotG: Float = 0, sumBotB: Float = 0, botCount: Float = 0

        for x in 0..<width {
            for y in 0..<height {
                if mask[y * width + x] == 1 {
                    // Sample 6px inside valid region to skip any dark 1px border anti-aliasing
                    var useY = y
                    for step in stride(from: 6, through: 1, by: -1) {
                        let cand = min(height - 1, y + step)
                        if mask[cand * width + x] == 1 { useY = cand; break }
                    }
                    let o = (useY * width + x) * 3
                    topY[x] = y
                    topR[x] = rgb[o]; topG[x] = rgb[o + 1]; topB[x] = rgb[o + 2]
                    sumTopR += rgb[o]; sumTopG += rgb[o + 1]; sumTopB += rgb[o + 2]; topCount += 1
                    break
                }
            }
            for y in stride(from: height - 1, through: 0, by: -1) {
                if mask[y * width + x] == 1 {
                    var useY = y
                    for step in stride(from: 6, through: 1, by: -1) {
                        let cand = max(0, y - step)
                        if mask[cand * width + x] == 1 { useY = cand; break }
                    }
                    let o = (useY * width + x) * 3
                    botY[x] = y
                    botR[x] = rgb[o]; botG[x] = rgb[o + 1]; botB[x] = rgb[o + 2]
                    sumBotR += rgb[o]; sumBotG += rgb[o + 1]; sumBotB += rgb[o + 2]; botCount += 1
                    break
                }
            }
        }

        let avgTopR = topCount > 0 ? sumTopR / topCount : 0.08
        let avgTopG = topCount > 0 ? sumTopG / topCount : 0.10
        let avgTopB = topCount > 0 ? sumTopB / topCount : 0.14

        let avgBotR = botCount > 0 ? sumBotR / botCount : 0.05
        let avgBotG = botCount > 0 ? sumBotG / botCount : 0.05
        let avgBotB = botCount > 0 ? sumBotB / botCount : 0.06

        // v15.4.0: Compute clean zenith color from non-clipped interquartile (25%..75%) top-edge sky/ceiling samples
        // (excludes blazing >0.92 sun glare so the sun NEVER poisons the zenith cap into a glowing white halo!)
        var topSamples: [(luma: Float, r: Float, g: Float, b: Float)] = []
        topSamples.reserveCapacity(width)
        for x in 0..<width where topY[x] >= 0 {
            let luma = 0.2126 * topR[x] + 0.7152 * topG[x] + 0.0722 * topB[x]
            if luma <= 0.92 {
                topSamples.append((luma, topR[x], topG[x], topB[x]))
            }
        }
        if topSamples.count < 8 {
            topSamples.removeAll(keepingCapacity: true)
            for x in 0..<width where topY[x] >= 0 {
                let luma = 0.2126 * topR[x] + 0.7152 * topG[x] + 0.0722 * topB[x]
                topSamples.append((luma, min(0.85, topR[x]), min(0.85, topG[x]), min(0.85, topB[x])))
            }
        }
        var cleanTopR = min(0.85, avgTopR), cleanTopG = min(0.85, avgTopG), cleanTopB = min(0.85, avgTopB)
        if topSamples.count >= 8 {
            topSamples.sort { $0.luma < $1.luma }
            let startIdx = topSamples.count / 4
            let endIdx = max(startIdx + 1, (topSamples.count * 3) / 4)
            var sr: Float = 0, sg: Float = 0, sb: Float = 0
            for i in startIdx..<endIdx {
                sr += topSamples[i].r; sg += topSamples[i].g; sb += topSamples[i].b
            }
            let cnt = Float(endIdx - startIdx)
            cleanTopR = sr / cnt; cleanTopG = sg / cnt; cleanTopB = sb / cnt
        }

        for x in 0..<width {
            if topY[x] < 0 {
                topR[x] = cleanTopR; topG[x] = cleanTopG; topB[x] = cleanTopB
            } else {
                // Clamp extreme >1.0 sun spikes at the cap seam so the cap never streaks white across buildings
                let colLuma = 0.2126 * topR[x] + 0.7152 * topG[x] + 0.0722 * topB[x]
                if colLuma > 0.95 {
                    let s = 0.95 / colLuma
                    topR[x] *= s; topG[x] *= s; topB[x] *= s
                }
            }
            if botY[x] < 0 { botR[x] = avgBotR; botG[x] = avgBotG; botB[x] = avgBotB }
        }

        // Circular 2-pass wide horizontal box blur (radius 48px) eliminates ALL vertical stripe artifacts!
        func blurCircular(_ arr: [Float], radius: Int) -> [Float] {
            let n = arr.count
            guard n > 4 else { return arr }
            let r = min(radius, n / 4)
            var cur = arr
            var tmp = [Float](repeating: 0, count: n)
            let invW = 1.0 / Float(2 * r + 1)
            for _ in 0..<2 {
                var acc: Float = 0
                for k in -r...r {
                    acc += cur[(k + n) % n]
                }
                for i in 0..<n {
                    tmp[i] = acc * invW
                    let outIdx = (i - r + n) % n
                    let inIdx = (i + r + 1) % n
                    acc += cur[inIdx] - cur[outIdx]
                }
                cur = tmp
            }
            return cur
        }

        let blurRadius = max(48, width / 12)
        topR = blurCircular(topR, radius: blurRadius)
        topG = blurCircular(topG, radius: blurRadius)
        topB = blurCircular(topB, radius: blurRadius)
        botR = blurCircular(botR, radius: blurRadius)
        botG = blurCircular(botG, radius: blurRadius)
        botB = blurCircular(botB, radius: blurRadius)

        // v14.2.6: Preserve true HDR >1.0 linear luminance on zenith cap (eliminates dark grey bullseye on bright ceiling lights!)
        let zenithR = cleanTopR
        let zenithG = cleanTopG
        let zenithB = cleanTopB

        let nadirR = avgBotR * 0.82
        let nadirG = avgBotG * 0.82
        let nadirB = avgBotB * 0.82

        let midY = height / 2
        let featherPx = 8
        for y in 0..<height {
            let row = y * width
            for x in 0..<width {
                let idx = row + x
                let o = idx * 3
                if mask[idx] == 1 {
                    // Softly feather 6px inside top/bottom boundary to erase any jagged dark seam crack
                    if topY[x] >= 0 && y >= topY[x] && y < topY[x] + featherPx {
                        let t = Float(y - topY[x]) / Float(featherPx)
                        let s = t * t * (3 - 2 * t)
                        rgb[o]     = topR[x] * (1 - s) + rgb[o] * s
                        rgb[o + 1] = topG[x] * (1 - s) + rgb[o + 1] * s
                        rgb[o + 2] = topB[x] * (1 - s) + rgb[o + 2] * s
                    } else if botY[x] >= 0 && y <= botY[x] && y > botY[x] - featherPx {
                        let t = Float(botY[x] - y) / Float(featherPx)
                        let s = t * t * (3 - 2 * t)
                        rgb[o]     = botR[x] * (1 - s) + rgb[o] * s
                        rgb[o + 1] = botG[x] * (1 - s) + rgb[o + 1] * s
                        rgb[o + 2] = botB[x] * (1 - s) + rgb[o + 2] * s
                    }
                    continue
                }
                let edgeTopY = topY[x] >= 0 ? topY[x] : midY
                let spanTop = Float(max(1, edgeTopY))
                let distTop = max(0, min(1, Float(edgeTopY - y) / spanTop))
                let sTop = distTop * distTop * (3 - 2 * distTop)
                let skyR = topR[x] * (1 - sTop) + zenithR * sTop
                let skyG = topG[x] * (1 - sTop) + zenithG * sTop
                let skyB = topB[x] * (1 - sTop) + zenithB * sTop

                let edgeBotY = botY[x] >= 0 ? botY[x] : midY
                let spanBot = Float(max(1, (height - 1) - edgeBotY))
                let distBot = max(0, min(1, Float(y - edgeBotY) / spanBot))
                let fastBot = powf(distBot, 0.65)
                let sBot = fastBot * fastBot * (3 - 2 * fastBot)
                let gndR = botR[x] * (1 - sBot) + nadirR * sBot
                let gndG = botG[x] * (1 - sBot) + nadirG * sBot
                let gndB = botB[x] * (1 - sBot) + nadirB * sBot

                // Smooth ±12% horizon feather so partial-sphere outer margins never show a hard sky/ground split
                let horizonBand = Float(max(16, height / 8))
                let ht = max(0, min(1, (Float(y - midY) + horizonBand) / (2.0 * horizonBand)))
                let hs = ht * ht * (3 - 2 * ht)
                rgb[o]     = skyR * (1 - hs) + gndR * hs
                rgb[o + 1] = skyG * (1 - hs) + gndG * hs
                rgb[o + 2] = skyB * (1 - hs) + gndB * hs
            }
        }
    }

    /// v15.4.0 True 16-Bit Piecewise sRGB-Shadow + Log-EDR reversible transfer curve (+4.0 stops = 16.0 linear headroom):
    /// Allocates 47,185 levels (15.5-bit) to [0..1] SDR + 18,350 levels (14.2-bit) to [1..16] EDR — ZERO sun banding!
    private static let log16: Float = logf(16.0)

    private static let decodeHDRLUT: [Float] = {
        var table = [Float](repeating: 0, count: 4097)
        let l16 = logf(16.0)
        for i in 0...4096 {
            let u = Float(i) / 4096.0
            if u <= 0.72 {
                let s = u / 0.72
                table[i] = (s <= 0.04045) ? (s / 12.92) : powf((s + 0.055) / 1.055, 2.4)
            } else {
                let t = (u - 0.72) / 0.28
                table[i] = expf(t * l16)
            }
        }
        return table
    }()

    @inline(__always)
    private static func encodeHDRUnit(_ linear: Float) -> Float {
        let x = max(0.0, min(16.0, linear))
        if x <= 1.0 {
            let srgb: Float = (x <= 0.0031308) ? (12.92 * x) : (1.055 * powf(x, 1.0 / 2.4) - 0.055)
            return 0.72 * srgb
        } else {
            return 0.72 + 0.28 * (logf(x) / log16)
        }
    }

    @inline(__always)
    private static func decodeHDRUnit(_ v: Float) -> Float {
        let f = max(0.0, min(1.0, v)) * 4096.0
        let i0 = Int(f)
        if i0 >= 4096 { return decodeHDRLUT[4096] }
        let frac = f - Float(i0)
        return decodeHDRLUT[i0] + (decodeHDRLUT[i0 + 1] - decodeHDRLUT[i0]) * frac
    }

    private static func hdrBufferToRGBA16(_ buf: HDRBuffer) -> Data {
        let w = buf.width
        let h = buf.height
        var rgba = Data(count: w * h * 8)
        buf.rgb.withUnsafeBufferPointer { src in
            rgba.withUnsafeMutableBytes { dstRaw in
                guard let srcBase = src.baseAddress,
                      let dstPtr = dstRaw.baseAddress?.assumingMemoryBound(to: UInt16.self) else { return }
                DispatchQueue.concurrentPerform(iterations: h) { y in
                    let rowStart = y * w
                    let rowEnd = rowStart + w
                    for i in rowStart..<rowEnd {
                        let s = i * 3
                        let d = i * 4
                        let er = encodeHDRUnit(srcBase[s])
                        let eg = encodeHDRUnit(srcBase[s + 1])
                        let eb = encodeHDRUnit(srcBase[s + 2])
                        dstPtr[d]     = UInt16(max(0.0, min(65535.0, er * 65535.0 + 0.5)))
                        dstPtr[d + 1] = UInt16(max(0.0, min(65535.0, eg * 65535.0 + 0.5)))
                        dstPtr[d + 2] = UInt16(max(0.0, min(65535.0, eb * 65535.0 + 0.5)))
                        dstPtr[d + 3] = 65535
                    }
                }
            }
        }
        return rgba
    }
}
