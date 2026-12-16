import Foundation
import UIKit
import CoreImage
import UserNotifications
import simd

enum SphereStitcher {
    /// Human-readable reason if the most recent stitch returned nil (shown in UI toast/alert).
    static var lastErrorMessage: String?

    private struct PreparedShot {
        let buffer: HDRBuffer
        var basis: CameraBasis
        let hFovRad: Float
        let vFovRad: Float
        let invTanHalfH: Float
        let invTanHalfV: Float
        var gainR: Float = 1.0
        var gainG: Float = 1.0
        var gainB: Float = 1.0
    }

    private struct PyramidLevel {
        let width: Int
        let height: Int
        var rgb: [Float]
        var weight: [Float]
    }

    /// v7.0 Multi-Engine 360° Linear-EDR Stitcher — 4 Genuinely Distinct Pipelines (ZERO Silent Cross-Engine Fallback!):
    /// 1) `.opencvAutoStitch` — Real OpenCV 5.1 C++ `cv::Stitcher::PANORAMA` on original rectilinear frames
    /// 2) `.superpointAI`     — Offline ONNX Runtime SuperPoint + LightGlue Transformer -> SVD 3D Rotation + 6-Band EDR
    /// 3) `.diskAI`           — Offline ONNX Runtime 3-ch RGB DISK + LightGlue Transformer -> SVD 3D Rotation + 6-Band EDR
    /// 4) `.visionEDR`        — Pure Rigid 3-DoF Spherical Projection (zero wavy flow warp) + C++ Graph-Cut + 6-Band EDR
    static func stitch(
        shots: [CapturedShot],
        outputWidth: Int,
        outputHeight: Int,
        engine: StitchingEngine = AppSettings.shared.engine,
        saveToPhotos: Bool = true,
        progress: @escaping (Double, String) -> Void
    ) async -> StitchedResult? {
        guard !shots.isEmpty else {
            lastErrorMessage = "No frames captured."
            return nil
        }
        lastErrorMessage = nil

        // Pre-flight check for downloadable ONNX models
        if let reqModel = engine.requiredModel, !reqModel.isDownloaded {
            lastErrorMessage = "\(reqModel.displayName) is not downloaded yet. Open Settings to download it."
            return nil
        }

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

            // =========================================================================
            // ENGINE 1: REAL OpenCV 5.1 C++ AutoStitch (cv::Stitcher::PANORAMA)
            // =========================================================================
            if engine == .opencvAutoStitch {
                return await runOpenCVAutoStitch(
                    shots: shots,
                    outputWidth: outputWidth,
                    outputHeight: outputHeight,
                    isEDR: isEDR,
                    saveToPhotos: saveToPhotos,
                    startTime: startTime,
                    progress: progress
                )
            }

            // =========================================================================
            // ENGINES 2, 3, 4: Spherical 3D Pipeline (SuperPoint AI / DISK RGB AI / Vision EDR Pro)
            // =========================================================================
            var prepared: [PreparedShot] = shots.map { s in
                PreparedShot(
                    buffer: s.hdrBuffer,
                    basis: s.basis,
                    hFovRad: s.hFovRad,
                    vFovRad: s.vFovRad,
                    invTanHalfH: 1.0 / tan(max(0.2, s.hFovRad) * 0.5),
                    invTanHalfV: 1.0 / tan(max(0.2, s.vFovRad) * 0.5)
                )
            }

            var diagnosticTag = "Rigid 3-DoF + 6-Band"

            // STAGE 1: Real ONNX Neural Feature Matching -> Pure SO(3) 3D Rotation Refinement
            if (engine == .superpointAI || engine == .diskAI), prepared.count >= 2, let model = engine.requiredModel {
                await MainActor.run { progress(0.04, "1/4 Loading \(model.displayName) ONNX…") }
                let (alignedCount, totalPairs, totalMatches, totalInliers, errMsg) = alignWithONNXModel(
                    &prepared,
                    model: model
                ) { frac, detail in
                    Task { @MainActor in progress(0.05 + frac * 0.25, detail) }
                }
                if let err = errMsg {
                    lastErrorMessage = err
                    return nil
                }
                diagnosticTag = "\(totalMatches) AI matches (\(alignedCount)/\(totalPairs) pairs, \(totalInliers) inliers)"
            } else {
                await MainActor.run { progress(0.15, "1/4 Rigid 3-DoF spherical projection…") }
            }

            // Compute spherical centroid AFTER AI rotation refinement so captured area opens dead-center!
            var centroid = SIMD3<Float>(0, 0, 0)
            for s in prepared { centroid += s.basis.forward }
            let centerYaw: Float
            let centerPitch: Float
            if simd_length(centroid) > 0.05 {
                let c = simd_normalize(centroid)
                centerYaw = atan2(c.x, c.y)
                centerPitch = asin(max(-1.0, min(1.0, c.z)))
            } else {
                centerYaw = prepared[0].basis.yaw
                centerPitch = 0.0
            }

            // STAGE 2: Linear RGB Exposure & White-Balance Gain Compensation
            await MainActor.run { progress(0.32, "2/4 Matching HDR exposure & WB…") }
            if prepared.count >= 2 {
                computeGainCompensation(&prepared, centerYaw: centerYaw)
            }

            // STAGE 3: Native C++ OpenCV Sobel-Edge-Aware 40-Pass Graph-Cut Seam Finder
            await MainActor.run { progress(0.36, "3/4 C++ Edge-Aware Graph-Cut seams…") }

            let outW = outputWidth
            let outH = outputHeight
            let totalPixels = outW * outH

            let seamW = 512, seamH = 256
            let coarseOwners = computeEdgeAwareGraphCutSeams(
                prepared: prepared,
                centerYaw: centerYaw,
                seamW: seamW,
                seamH: seamH
            )

            var ownerMap = [Int16](repeating: -1, count: totalPixels)
            var minX = outW - 1, maxX = 0, minY = outH - 1, maxY = 0
            var coveredCount = 0

            let invOutW = 1.0 / Float(outW)
            let invOutH = 1.0 / Float(outH)

            for y in 0..<outH {
                let sy = min(seamH - 1, Int((Float(y) + 0.5) * invOutH * Float(seamH)))
                let sRow = sy * seamW
                let oRow = y * outW
                for x in 0..<outW {
                    let sx = min(seamW - 1, Int((Float(x) + 0.5) * invOutW * Float(seamW)))
                    let owner = coarseOwners[sRow + sx]
                    if owner >= 0 {
                        ownerMap[oRow + x] = owner
                        coveredCount += 1
                        if x < minX { minX = x }
                        if x > maxX { maxX = x }
                        if y < minY { minY = y }
                        if y > maxY { maxY = y }
                    }
                }
            }

            if coveredCount == 0 {
                minX = 0; maxX = outW - 1; minY = 0; maxY = outH - 1
            }
            let bounds = CaptureBounds(minX: minX, maxX: maxX, minY: minY, maxY: maxY)
            let coverageRatio = Float(coveredCount) / Float(totalPixels)
            let isPartial = coverageRatio < 0.72

            // STAGE 4: 6-Level Wide-Band (~64px) Linear-EDR Laplacian Pyramid Blend
            let numLevels = 6
            var accumLevels: [PyramidLevel] = []
            var lw = outW, lh = outH
            for _ in 0..<numLevels {
                accumLevels.append(PyramidLevel(
                    width: lw,
                    height: lh,
                    rgb: [Float](repeating: 0, count: lw * lh * 3),
                    weight: [Float](repeating: 0, count: lw * lh)
                ))
                lw = max(2, (lw + 1) / 2)
                lh = max(2, (lh + 1) / 2)
            }

            var shotRGB = [Float](repeating: 0, count: totalPixels * 3)
            var shotMask = [Float](repeating: 0, count: totalPixels)
            var shotValid = [Float](repeating: 0, count: totalPixels)

            for shotIdx in 0..<prepared.count {
                let pct = 0.42 + 0.44 * (Double(shotIdx) / Double(max(1, prepared.count)))
                await MainActor.run {
                    progress(pct, "4/4 6-Band EDR blend (\(shotIdx + 1)/\(prepared.count))…")
                }

                let s = prepared[shotIdx]
                let targetOwner = Int16(shotIdx)

                shotRGB.withUnsafeMutableBufferPointer { $0.initialize(repeating: 0) }
                shotMask.withUnsafeMutableBufferPointer { $0.initialize(repeating: 0) }
                shotValid.withUnsafeMutableBufferPointer { $0.initialize(repeating: 0) }

                var hasAnyPixel = false
                s.buffer.rgb.withUnsafeBufferPointer { src in
                    let bw = s.buffer.width
                    let bh = s.buffer.height
                    for y in 0..<outH {
                        let v = (Float(y) + 0.5) * invOutH
                        let rowIdx = y * outW
                        for x in 0..<outW {
                            let u = (Float(x) + 0.5) * invOutW
                            guard let (pr, pg, pb) = sampleShot(
                                s, src: src, bw: bw, bh: bh,
                                u: u, v: v, centerYaw: centerYaw
                            ) else { continue }

                            let pIdx = rowIdx + x
                            shotRGB[pIdx * 3] = pr
                            shotRGB[pIdx * 3 + 1] = pg
                            shotRGB[pIdx * 3 + 2] = pb
                            shotValid[pIdx] = 1.0
                            if ownerMap[pIdx] == targetOwner {
                                shotMask[pIdx] = 1.0
                                hasAnyPixel = true
                            }
                        }
                    }
                }

                guard hasAnyPixel else { continue }

                var curRGB = shotRGB
                var curValid = shotValid
                var curMask = shotMask
                var cw = outW
                var ch = outH

                for level in 0..<numLevels {
                    if level < numLevels - 1 {
                        let (nextRGB, nextValid, nextW, nextH) = downsampleNormalizedRGB(curRGB, valid: curValid, width: cw, height: ch)
                        let nextMask = downsampleScalar(curMask, width: cw, height: ch)
                        let upRGB = upsampleRGB(nextRGB, srcW: nextW, srcH: nextH, dstW: cw, dstH: ch)

                        let count = cw * ch
                        for i in 0..<count {
                            let m = curMask[i] * curValid[i]
                            if m > 0.0005 {
                                let o = i * 3
                                accumLevels[level].rgb[o]     += (curRGB[o]     - upRGB[o])     * m
                                accumLevels[level].rgb[o + 1] += (curRGB[o + 1] - upRGB[o + 1]) * m
                                accumLevels[level].rgb[o + 2] += (curRGB[o + 2] - upRGB[o + 2]) * m
                                accumLevels[level].weight[i]  += m
                            }
                        }

                        curRGB = nextRGB
                        curValid = nextValid
                        curMask = nextMask
                        cw = nextW
                        ch = nextH
                    } else {
                        let count = cw * ch
                        for i in 0..<count {
                            let m = curMask[i] * curValid[i]
                            if m > 0.0005 {
                                let o = i * 3
                                accumLevels[level].rgb[o]     += curRGB[o]     * m
                                accumLevels[level].rgb[o + 1] += curRGB[o + 1] * m
                                accumLevels[level].rgb[o + 2] += curRGB[o + 2] * m
                                accumLevels[level].weight[i]  += m
                            }
                        }
                    }
                }
            }

            await MainActor.run { progress(0.88, "Reconstructing 6-Band EDR sphere…") }
            for level in 0..<numLevels {
                let count = accumLevels[level].width * accumLevels[level].height
                for i in 0..<count {
                    let w = accumLevels[level].weight[i]
                    if w > 0.0005 {
                        let invW = 1.0 / w
                        let o = i * 3
                        accumLevels[level].rgb[o]     *= invW
                        accumLevels[level].rgb[o + 1] *= invW
                        accumLevels[level].rgb[o + 2] *= invW
                    }
                }
            }

            var reconstructed = accumLevels[numLevels - 1].rgb
            var rw = accumLevels[numLevels - 1].width
            var rh = accumLevels[numLevels - 1].height

            for level in stride(from: numLevels - 2, through: 0, by: -1) {
                let targetW = accumLevels[level].width
                let targetH = accumLevels[level].height
                let up = upsampleRGB(reconstructed, srcW: rw, srcH: rh, dstW: targetW, dstH: targetH)
                var combined = [Float](repeating: 0, count: targetW * targetH * 3)
                for i in 0..<(targetW * targetH * 3) {
                    combined[i] = up[i] + accumLevels[level].rgb[i]
                }
                reconstructed = combined
                rw = targetW
                rh = targetH
            }

            for i in 0..<totalPixels {
                let o = i * 3
                if ownerMap[i] < 0 {
                    reconstructed[o] = 0.004
                    reconstructed[o + 1] = 0.006
                    reconstructed[o + 2] = 0.011
                } else {
                    reconstructed[o]     = max(0.0, min(5.0, reconstructed[o]))
                    reconstructed[o + 1] = max(0.0, min(5.0, reconstructed[o + 1]))
                    reconstructed[o + 2] = max(0.0, min(5.0, reconstructed[o + 2]))
                }
            }

            await MainActor.run { progress(0.94, "Encoding Apple EDR Gain Map…") }

            let finalHDR = HDRBuffer(width: outW, height: outH, rgb: reconstructed, isEDR: isEDR)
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
            let diag = "\(engine.title) · \(diagnosticTag) · \(String(format: "%.1fs", elapsed))"
            await MainActor.run { progress(1.0, "Complete (\(String(format: "%.1fs", elapsed)))") }

            return StitchedResult(
                sdrImage: bundle.sdr,
                edrImage: bundle.edr,
                hdrBuffer: finalHDR,
                jpegDataWithGainMapAndGPano: gpanoJPEG,
                savedItem: saved,
                centerPitchRad: centerPitch,
                bounds: bounds,
                isPartialSphere: isPartial,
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

    // MARK: - Engine 1: Real OpenCV 5.1 C++ cv::Stitcher::PANORAMA
    private static func runOpenCVAutoStitch(
        shots: [CapturedShot],
        outputWidth: Int,
        outputHeight: Int,
        isEDR: Bool,
        saveToPhotos: Bool,
        startTime: Date,
        progress: @escaping (Double, String) -> Void
    ) async -> StitchedResult? {
        await MainActor.run { progress(0.08, "1/3 Preparing \(shots.count) rectilinear frames for OpenCV…") }

        var rgbaFrames: [Data] = []
        var widths: [NSNumber] = []
        var heights: [NSNumber] = []
        rgbaFrames.reserveCapacity(shots.count)

        for shot in shots {
            let data = hdrBufferToRGBA8(shot.hdrBuffer)
            rgbaFrames.append(data)
            widths.append(NSNumber(value: shot.hdrBuffer.width))
            heights.append(NSNumber(value: shot.hdrBuffer.height))
        }

        await MainActor.run { progress(0.28, "2/3 OpenCV 5.1 Global Bundle Adjustment + GraphCut…") }

        var panoW: Int32 = 0
        var panoH: Int32 = 0
        var statusCode: Int32 = -1

        guard let panoRGBA = OpenCVStitchBridge.stitchAutoPanorama(
            withRGBAFrames: rgbaFrames,
            widths: widths,
            heights: heights,
            outWidth: &panoW,
            outHeight: &panoH,
            outStatusCode: &statusCode
        ), panoW > 32, panoH > 32 else {
            let reason: String
            switch statusCode {
            case 1: reason = "OpenCV AutoStitch needs more overlap between frames (code 1)."
            case 2: reason = "OpenCV AutoStitch homography failed — try SuperPoint or Vision EDR (code 2)."
            case 3: reason = "OpenCV AutoStitch camera parameters failed (code 3)."
            default: reason = "OpenCV AutoStitch could not stitch these frames (code \(statusCode))."
            }
            lastErrorMessage = reason
            return nil
        }

        await MainActor.run { progress(0.76, "3/3 Mapping \(panoW)×\(panoH) panorama to EDR sphere…") }

        let outW = outputWidth
        let outH = outputHeight
        let totalPixels = outW * outH
        var linearRGB = [Float](repeating: 0, count: totalPixels * 3)

        // Fill uncaptured background with deep obsidian
        for i in 0..<totalPixels {
            let o = i * 3
            linearRGB[o] = 0.004
            linearRGB[o + 1] = 0.006
            linearRGB[o + 2] = 0.011
        }

        // Fit the stitched panorama centered on the equirectangular canvas preserving exact aspect ratio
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

                    // Skip pure black border pixels produced by spherical warper
                    if sr < 0.008 && sg < 0.008 && sb < 0.008 { continue }

                    // Inverse sRGB gamma -> linear Display P3 + smooth specular EDR headroom lift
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

        await MainActor.run { progress(0.92, "Encoding Apple EDR Gain Map…") }
        let finalHDR = HDRBuffer(width: outW, height: outH, rgb: linearRGB, isEDR: isEDR)
        guard let bundle = HDRProcessor.exportHDRBundle(from: finalHDR) else {
            lastErrorMessage = "Failed to encode EDR bundle for OpenCV AutoStitch."
            return nil
        }

        let gpanoJPEG = GPanoMetadataWriter.embedGPanoXMP(
            jpegData: bundle.gainMapJPEG,
            width: outW,
            height: outH,
            headingDegrees: Double(centerYaw * 180.0 / .pi),
            engineName: StitchingEngine.opencvAutoStitch.title
        )

        let saved = GPanoMetadataWriter.saveLocally(
            jpegData: gpanoJPEG,
            width: outW,
            height: outH,
            engineTag: StitchingEngine.opencvAutoStitch.shortTag
        )
        if saveToPhotos {
            _ = await GPanoMetadataWriter.saveToPhotosLibrary(jpegData: gpanoJPEG)
        }

        let elapsed = Date().timeIntervalSince(startTime)
        let diag = "OpenCV AutoStitch · \(pw)×\(ph) · \(String(format: "%.1fs", elapsed))"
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
            engine: .opencvAutoStitch,
            elapsedSeconds: elapsed,
            diagnosticSummary: diag
        )
    }

    // MARK: - Engines 2 & 3: Real ONNX Runtime (SuperPoint+LightGlue / DISK+LightGlue) -> Pure 3D SO(3) Rotation
    private static func alignWithONNXModel(
        _ shots: inout [PreparedShot],
        model: OfflineAIModel,
        onStep: (Double, String) -> Void
    ) -> (alignedPairs: Int, totalPairs: Int, totalMatches: Int, totalInliers: Int, error: String?) {
        guard let matcher = ONNXMatcherBridge(modelPath: model.localURL.path, channels: model.channels) else {
            return (0, shots.count - 1, 0, 0, "Failed to load \(model.displayName) ONNX session. Try re-downloading in Settings.")
        }

        let n = shots.count
        let rgbaFrames: [Data] = shots.map { hdrBufferToRGBA8($0.buffer) }

        var aligned: Set<Int> = [0]
        var alignedPairs = 0
        var totalMatches = 0
        var totalInliers = 0
        let totalPairs = n - 1

        for step in 0..<totalPairs {
            // Maximum-overlap spanning tree: pick the unaligned shot closest in angle to any already-aligned shot
            var bestSrc = -1
            var bestDst = -1
            var bestDot: Float = -2.0

            for i in 0..<n where !aligned.contains(i) {
                for j in aligned {
                    let d = simd_dot(shots[i].basis.forward, shots[j].basis.forward)
                    if d > bestDot {
                        bestDot = d
                        bestSrc = i
                        bestDst = j
                    }
                }
            }

            guard bestSrc >= 0, bestDst >= 0 else { break }

            onStep(Double(step) / Double(max(1, totalPairs)), "1/4 \(model.displayName) (\(step + 1)/\(totalPairs))…")

            let srcShot = shots[bestSrc]
            let dstShot = shots[bestDst]
            let origW = Int32(srcShot.buffer.width)
            let origH = Int32(srcShot.buffer.height)

            if srcShot.buffer.width == dstShot.buffer.width && srcShot.buffer.height == dstShot.buffer.height,
               let matchRes = matcher.matchSrcRGBA(
                rgbaFrames[bestSrc],
                dstRGBA: rgbaFrames[bestDst],
                origW: origW,
                origH: origH,
                netW: 512,
                netH: 384,
                minScore: 0.22
               ) {
                let mCount = Int(matchRes.matchCount)
                totalMatches += mCount

                if mCount >= 12 {
                    let fx = 0.5 * Float(origW) / tan(max(0.2, srcShot.hFovRad) * 0.5)
                    let fy = 0.5 * Float(origH) / tan(max(0.2, srcShot.vFovRad) * 0.5)
                    var inliers: Int32 = 0

                    if let rotData = OpenCVStitchBridge.estimateRotation(
                        fromSrcPoints: matchRes.srcPointsData,
                        dstPoints: matchRes.dstPointsData,
                        pointCount: matchRes.matchCount,
                        width: origW,
                        height: origH,
                        fx: fx,
                        fy: fy,
                        outInlierCount: &inliers
                    ), inliers >= 12, rotData.count == 9 * MemoryLayout<Float>.size {
                        let rFloats: [Float] = rotData.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
                        let R_cv = simd_float3x3(rows: [
                            SIMD3<Float>(rFloats[0], rFloats[1], rFloats[2]),
                            SIMD3<Float>(rFloats[3], rFloats[4], rFloats[5]),
                            SIMD3<Float>(rFloats[6], rFloats[7], rFloats[8])
                        ])

                        // M_dst columns = [dst.right, -dst.up, dst.forward] (OpenCV camera axes -> World)
                        let M_dst = simd_float3x3(columns: (
                            dstShot.basis.right,
                            -dstShot.basis.up,
                            dstShot.basis.forward
                        ))
                        let M_src_new = M_dst * R_cv
                        let newBasis = CameraBasis(
                            right: M_src_new.columns.0,
                            up: -M_src_new.columns.1,
                            forward: M_src_new.columns.2
                        )

                        // Sanity check against CoreMotion gyro prior (< 18° deviation prevents any wild flip)
                        let dotPrior = max(-1.0, min(1.0, simd_dot(newBasis.forward, srcShot.basis.forward)))
                        let angleDeg = acos(dotPrior) * 180.0 / .pi
                        if angleDeg < 18.0 {
                            shots[bestSrc].basis = newBasis
                            alignedPairs += 1
                            totalInliers += Int(inliers)
                        }
                    }
                }
            }

            aligned.insert(bestSrc)
        }

        return (alignedPairs, totalPairs, totalMatches, totalInliers, nil)
    }

    // MARK: - Linear HDRBuffer -> Tone-Mapped sRGB RGBA8 Converter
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
                // Filmic tone-compression so bright HDR windows/bulbs retain crisp texture for AI/OpenCV matching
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

    // MARK: - Clean Rigid Spherical Equirectangular Shot Sampler (Zero Wavy Distortion!)
    @inline(__always)
    private static func sampleShot(
        _ s: PreparedShot,
        src: UnsafeBufferPointer<Float>,
        bw: Int,
        bh: Int,
        u: Float,
        v: Float,
        centerYaw: Float
    ) -> (Float, Float, Float)? {
        let yaw = centerYaw + (u - 0.5) * 2.0 * Float.pi
        let pitch = Float.pi * 0.5 - v * Float.pi
        let cosP = cos(pitch)
        let dx = sin(yaw) * cosP
        let dy = cos(yaw) * cosP
        let dz = sin(pitch)

        let f = s.basis.forward
        let cz = dx * f.x + dy * f.y + dz * f.z
        if cz <= 0.14 { return nil }

        let r = s.basis.right
        let up = s.basis.up
        let invCz = 1.0 / cz
        let nx = (dx * r.x + dy * r.y + dz * r.z) * invCz * s.invTanHalfH
        if nx <= -0.99 || nx >= 0.99 { return nil }
        let ny = -(dx * up.x + dy * up.y + dz * up.z) * invCz * s.invTanHalfV
        if ny <= -0.99 || ny >= 0.99 { return nil }

        let fx = (nx + 1.0) * 0.5 * Float(bw - 1)
        let fy = (ny + 1.0) * 0.5 * Float(bh - 1)
        let x0 = Int(fx), y0 = Int(fy)
        let x1 = min(x0 + 1, bw - 1), y1 = min(y0 + 1, bh - 1)
        let tx = fx - Float(x0), ty = fy - Float(y0)

        let i00 = (y0 * bw + x0) * 3, i10 = (y0 * bw + x1) * 3
        let i01 = (y1 * bw + x0) * 3, i11 = (y1 * bw + x1) * 3
        let w00 = (1 - tx) * (1 - ty), w10 = tx * (1 - ty)
        let w01 = (1 - tx) * ty,       w11 = tx * ty

        let vig: Float = 1.0 + 0.10 * (nx * nx + ny * ny)
        let pr = (src[i00] * w00 + src[i10] * w10 + src[i01] * w01 + src[i11] * w11) * s.gainR * vig
        let pg = (src[i00 + 1] * w00 + src[i10 + 1] * w10 + src[i01 + 1] * w01 + src[i11 + 1] * w11) * s.gainG * vig
        let pb = (src[i00 + 2] * w00 + src[i10 + 2] * w10 + src[i01 + 2] * w01 + src[i11 + 2] * w11) * s.gainB * vig
        return (pr, pg, pb)
    }

    // MARK: - Stage 2: Linear RGB Exposure & WB Gain Compensation
    private static func computeGainCompensation(_ shots: inout [PreparedShot], centerYaw: Float) {
        let cw = 240, ch = 120
        let count = cw * ch
        var refR = [Float](repeating: 0, count: count)
        var refG = [Float](repeating: 0, count: count)
        var refB = [Float](repeating: 0, count: count)
        var refValid = [Bool](repeating: false, count: count)
        let invW = 1.0 / Float(cw), invH = 1.0 / Float(ch)

        for i in 0..<shots.count {
            let s = shots[i]
            let bw = s.buffer.width, bh = s.buffer.height
            var sumRefR: Float = 0, sumRefG: Float = 0, sumRefB: Float = 0
            var sumCurR: Float = 0, sumCurG: Float = 0, sumCurB: Float = 0
            var hits = 0

            if i > 0 {
                s.buffer.rgb.withUnsafeBufferPointer { src in
                    for y in 0..<ch {
                        let v = (Float(y) + 0.5) * invH
                        let row = y * cw
                        for x in 0..<cw {
                            let idx = row + x
                            guard refValid[idx] else { continue }
                            let u = (Float(x) + 0.5) * invW
                            guard let (pr, pg, pb) = sampleShot(s, src: src, bw: bw, bh: bh, u: u, v: v, centerYaw: centerYaw) else { continue }
                            let lum = 0.2126 * pr + 0.7152 * pg + 0.0722 * pb
                            if lum > 0.025 && lum < 0.85 {
                                sumRefR += refR[idx]; sumRefG += refG[idx]; sumRefB += refB[idx]
                                sumCurR += pr;        sumCurG += pg;        sumCurB += pb
                                hits += 1
                            }
                        }
                    }
                }
                if hits > 30 && sumCurR > 0.2 && sumCurG > 0.2 && sumCurB > 0.2 {
                    shots[i].gainR = min(1.30, max(0.75, sumRefR / sumCurR))
                    shots[i].gainG = min(1.30, max(0.75, sumRefG / sumCurG))
                    shots[i].gainB = min(1.30, max(0.75, sumRefB / sumCurB))
                }
            }

            let updated = shots[i]
            updated.buffer.rgb.withUnsafeBufferPointer { src in
                for y in 0..<ch {
                    let v = (Float(y) + 0.5) * invH
                    let row = y * cw
                    for x in 0..<cw {
                        let u = (Float(x) + 0.5) * invW
                        guard let (pr, pg, pb) = sampleShot(updated, src: src, bw: bw, bh: bh, u: u, v: v, centerYaw: centerYaw) else { continue }
                        let idx = row + x
                        if !refValid[idx] {
                            refR[idx] = pr; refG[idx] = pg; refB[idx] = pb
                            refValid[idx] = true
                        }
                    }
                }
            }
        }
    }

    // MARK: - Stage 3: Native C++ OpenCV Sobel-Edge-Aware 40-Pass Graph-Cut Seam Finder
    private static func computeEdgeAwareGraphCutSeams(
        prepared: [PreparedShot],
        centerYaw: Float,
        seamW: Int,
        seamH: Int
    ) -> [Int16] {
        let count = seamW * seamH
        let nShots = prepared.count
        let invW = 1.0 / Float(seamW)
        let invH = 1.0 / Float(seamH)

        var rgbBuf = [Float](repeating: 0, count: nShots * count * 3)
        var wBuf = [Float](repeating: 0, count: nShots * count)

        for idx in 0..<nShots {
            let s = prepared[idx]
            let bw = s.buffer.width, bh = s.buffer.height
            let baseOffset = idx * count
            s.buffer.rgb.withUnsafeBufferPointer { src in
                for y in 0..<seamH {
                    let v = (Float(y) + 0.5) * invH
                    let pitch = Float.pi * 0.5 - v * Float.pi
                    let cosP = cos(pitch), sinP = sin(pitch)
                    let row = y * seamW
                    for x in 0..<seamW {
                        let u = (Float(x) + 0.5) * invW
                        guard let (pr, pg, pb) = sampleShot(s, src: src, bw: bw, bh: bh, u: u, v: v, centerYaw: centerYaw) else { continue }
                        let yaw = centerYaw + (u - 0.5) * 2.0 * Float.pi
                        let dir = SIMD3<Float>(sin(yaw) * cosP, cos(yaw) * cosP, sinP)
                        let cz = max(0.05, simd_dot(dir, s.basis.forward))
                        let p = baseOffset + row + x
                        rgbBuf[p * 3] = pr
                        rgbBuf[p * 3 + 1] = pg
                        rgbBuf[p * 3 + 2] = pb
                        wBuf[p] = cz * cz * cz
                    }
                }
            }
        }

        let rgbData = rgbBuf.withUnsafeBytes { Data($0) }
        let wData = wBuf.withUnsafeBytes { Data($0) }

        if let seamData = OpenCVStitchBridge.optimizeSeams(
            withRGB: rgbData,
            weights: wData,
            nShots: Int32(nShots),
            width: Int32(seamW),
            height: Int32(seamH),
            iterations: 40
        ), seamData.count == count * MemoryLayout<Int16>.size {
            return seamData.withUnsafeBytes { ptr in
                Array(ptr.bindMemory(to: Int16.self))
            }
        }

        var owners = [Int16](repeating: -1, count: count)
        for p in 0..<count {
            var best: Int16 = -1
            var bestW: Float = 0
            for idx in 0..<nShots {
                let w = wBuf[idx * count + p]
                if w > bestW { bestW = w; best = Int16(idx) }
            }
            owners[p] = best
        }
        return owners
    }

    // MARK: - Normalized-Convolution Pyramid Helpers
    private static func downsampleNormalizedRGB(
        _ rgb: [Float], valid: [Float], width: Int, height: Int
    ) -> ([Float], [Float], Int, Int) {
        let nw = max(2, (width + 1) / 2)
        let nh = max(2, (height + 1) / 2)
        var outRGB = [Float](repeating: 0, count: nw * nh * 3)
        var outValid = [Float](repeating: 0, count: nw * nh)
        let k: [Float] = [1, 4, 6, 4, 1]

        var tmpRGB = [Float](repeating: 0, count: nw * height * 3)
        var tmpValid = [Float](repeating: 0, count: nw * height)
        for y in 0..<height {
            let srcRow = y * width
            let dstRow = y * nw
            for nx in 0..<nw {
                let cx = nx * 2
                var sr: Float = 0, sg: Float = 0, sb: Float = 0, sw: Float = 0
                for j in -2...2 {
                    let sx = (cx + j + width) % width
                    let w = k[j + 2] * valid[srcRow + sx]
                    if w > 0 {
                        let o = (srcRow + sx) * 3
                        sr += rgb[o] * w; sg += rgb[o + 1] * w; sb += rgb[o + 2] * w
                        sw += w
                    }
                }
                let dIdx = dstRow + nx
                if sw > 0.0001 {
                    let inv = 1.0 / sw
                    tmpRGB[dIdx * 3] = sr * inv
                    tmpRGB[dIdx * 3 + 1] = sg * inv
                    tmpRGB[dIdx * 3 + 2] = sb * inv
                    tmpValid[dIdx] = 1.0
                }
            }
        }

        for ny in 0..<nh {
            let cy = ny * 2
            let dstRow = ny * nw
            for nx in 0..<nw {
                var sr: Float = 0, sg: Float = 0, sb: Float = 0, sw: Float = 0
                for j in -2...2 {
                    let sy = max(0, min(height - 1, cy + j))
                    let sIdx = sy * nw + nx
                    let w = k[j + 2] * tmpValid[sIdx]
                    if w > 0 {
                        let o = sIdx * 3
                        sr += tmpRGB[o] * w; sg += tmpRGB[o + 1] * w; sb += tmpRGB[o + 2] * w
                        sw += w
                    }
                }
                let dIdx = dstRow + nx
                if sw > 0.0001 {
                    let inv = 1.0 / sw
                    outRGB[dIdx * 3] = sr * inv
                    outRGB[dIdx * 3 + 1] = sg * inv
                    outRGB[dIdx * 3 + 2] = sb * inv
                    outValid[dIdx] = 1.0
                }
            }
        }

        return (outRGB, outValid, nw, nh)
    }

    private static func downsampleScalar(_ buf: [Float], width: Int, height: Int) -> [Float] {
        let nw = max(2, (width + 1) / 2)
        let nh = max(2, (height + 1) / 2)
        var tmp = [Float](repeating: 0, count: nw * height)
        var out = [Float](repeating: 0, count: nw * nh)
        let k: [Float] = [1, 4, 6, 4, 1]

        for y in 0..<height {
            let srcRow = y * width
            let dstRow = y * nw
            for nx in 0..<nw {
                let cx = nx * 2
                var acc: Float = 0
                for j in -2...2 {
                    let sx = (cx + j + width) % width
                    acc += buf[srcRow + sx] * k[j + 2]
                }
                tmp[dstRow + nx] = acc * 0.0625
            }
        }
        for ny in 0..<nh {
            let cy = ny * 2
            let dstRow = ny * nw
            for nx in 0..<nw {
                var acc: Float = 0
                for j in -2...2 {
                    let sy = max(0, min(height - 1, cy + j))
                    acc += tmp[sy * nw + nx] * k[j + 2]
                }
                out[dstRow + nx] = acc * 0.0625
            }
        }
        return out
    }

    private static func upsampleRGB(_ src: [Float], srcW: Int, srcH: Int, dstW: Int, dstH: Int) -> [Float] {
        var out = [Float](repeating: 0, count: dstW * dstH * 3)
        let scaleX = Float(srcW) / Float(dstW)
        let scaleY = Float(srcH) / Float(dstH)

        for y in 0..<dstH {
            let fy = (Float(y) + 0.5) * scaleY - 0.5
            let y0 = max(0, min(srcH - 1, Int(floor(fy))))
            let y1 = min(srcH - 1, y0 + 1)
            let ty = max(0, min(1, fy - Float(y0)))
            let dstRow = y * dstW

            for x in 0..<dstW {
                let fx = (Float(x) + 0.5) * scaleX - 0.5
                let x0i = Int(floor(fx))
                let x0 = ((x0i % srcW) + srcW) % srcW
                let x1 = (x0 + 1) % srcW
                let tx = max(0, min(1, fx - Float(x0i)))

                let i00 = (y0 * srcW + x0) * 3, i10 = (y0 * srcW + x1) * 3
                let i01 = (y1 * srcW + x0) * 3, i11 = (y1 * srcW + x1) * 3
                let w00 = (1 - tx) * (1 - ty), w10 = tx * (1 - ty)
                let w01 = (1 - tx) * ty,       w11 = tx * ty

                let d = (dstRow + x) * 3
                out[d]     = src[i00] * w00 + src[i10] * w10 + src[i01] * w01 + src[i11] * w11
                out[d + 1] = src[i00 + 1] * w00 + src[i10 + 1] * w10 + src[i01 + 1] * w01 + src[i11 + 1] * w11
                out[d + 2] = src[i00 + 2] * w00 + src[i10 + 2] * w10 + src[i01 + 2] * w01 + src[i11 + 2] * w11
            }
        }
        return out
    }
}
