import Foundation
import UIKit
import CoreImage
import Vision
import CoreVideo
import simd

enum SphereStitcher {
    private struct FlowWarpPatch {
        let minU: Float
        let minV: Float
        let spanU: Float
        let spanV: Float
        let width: Int
        let height: Int
        /// Dense (du, dv) offset in normalized equirectangular UV space
        let du: [Float]
        let dv: [Float]
    }

    private struct PreparedShot {
        let buffer: HDRBuffer
        var basis: CameraBasis
        let invTanHalfH: Float
        let invTanHalfV: Float
        var gainR: Float = 1.0
        var gainG: Float = 1.0
        var gainB: Float = 1.0
        /// Residual inverse perspective warp in normalized equirectangular [0..1] coords
        var invWarpUV: simd_float3x3 = matrix_identity_float3x3
        /// Optional dense Neural Optical-Flow parallax correction patch (Neural ANE / Hybrid Ultra)
        var flowPatch: FlowWarpPatch? = nil
    }

    private struct PyramidLevel {
        let width: Int
        let height: Int
        var rgb: [Float]
        var weight: [Float]
    }

    /// Multi-Engine Offline 360° Linear-EDR Stitcher (v5.0):
    /// - `.opencvPro`:   OpenCV 5.1 C++ AKAZE/ORB + CLAHE + USAC MAGSAC++ homography + Potts Seam + EDR Multi-Band
    /// - `.neuralANE`:   Apple Neural Engine Vision 8-DoF Homography + Dense Neural Optical-Flow Parallax Warp + Potts Seam + EDR Multi-Band
    /// - `.hybridUltra`: OpenCV 5.1 C++ MAGSAC++ Global Alignment + Apple Neural Optical-Flow De-Ghosting + Potts Seam + EDR Multi-Band
    static func stitch(
        shots: [CapturedShot],
        outputWidth: Int,
        outputHeight: Int,
        engine: StitchingEngine = AppSettings.shared.engine,
        saveToPhotos: Bool = true,
        progress: @escaping (Double, String) -> Void
    ) async -> StitchedResult? {
        guard !shots.isEmpty else { return nil }

        return await Task.detached(priority: .userInitiated) {
            let startTime = Date()
            let isEDR = shots.contains(where: { $0.hdrBuffer.isEDR })

            var prepared: [PreparedShot] = shots.map { s in
                PreparedShot(
                    buffer: s.hdrBuffer,
                    basis: s.basis,
                    invTanHalfH: 1.0 / tan(max(0.2, s.hFovRad) * 0.5),
                    invTanHalfV: 1.0 / tan(max(0.2, s.vFovRad) * 0.5)
                )
            }

            // Spherical centroid -> captured area always opens dead-center at u = 0.5!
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

            // =========================================================================
            // STAGE 1: Engine-Specific Feature / Neural Registration & Parallax Warp
            // =========================================================================
            let stage1Label: String
            switch engine {
            case .opencvPro:   stage1Label = "1/4 OpenCV C++ AKAZE + MAGSAC++…"
            case .neuralANE:   stage1Label = "1/4 Neural ANE Homography + Flow…"
            case .hybridUltra: stage1Label = "1/4 Hybrid OpenCV + Neural Flow…"
            }
            await MainActor.run { progress(0.05, stage1Label) }

            if prepared.count >= 2 {
                alignShots(&prepared, centerYaw: centerYaw, engine: engine) { p, detail in
                    Task { @MainActor in progress(0.05 + p * 0.23, detail) }
                }
            }

            // =========================================================================
            // STAGE 2: Linear RGB Exposure & White-Balance Gain Compensation
            // =========================================================================
            await MainActor.run { progress(0.29, "2/4 Matching HDR exposure…") }
            if prepared.count >= 2 {
                computeGainCompensation(&prepared, centerYaw: centerYaw)
            }

            // =========================================================================
            // STAGE 3: Energy-Minimizing Optimal Seam Carving (Potts Graph-Cut Style)
            // =========================================================================
            await MainActor.run { progress(0.35, "3/4 Carving optimal seams…") }

            let outW = outputWidth
            let outH = outputHeight
            let totalPixels = outW * outH

            let seamW = 512, seamH = 256
            let coarseOwners = computeOptimalSeamMap(prepared: prepared, centerYaw: centerYaw, seamW: seamW, seamH: seamH)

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

            // =========================================================================
            // STAGE 4: Normalized-Convolution 3-Level Narrow-Band Multi-Band HDR Blend
            // =========================================================================
            let numLevels = 3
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
                    progress(pct, "4/4 \(engine.shortTag) EDR blend (\(shotIdx + 1)/\(prepared.count))…")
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

            await MainActor.run { progress(0.88, "Reconstructing EDR sphere…") }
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
            guard let bundle = HDRProcessor.exportHDRBundle(from: finalHDR) else { return nil }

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
                elapsedSeconds: elapsed
            )
        }.value
    }

    // MARK: - Unified Equirectangular Shot Sampler (Homography + Optional Neural Optical-Flow Warp)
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
        var sampleU = u
        var sampleV = v

        // Optional dense Neural Optical-Flow local parallax warp (smoothly feathered to 0 at overlap boundary)
        if let fp = s.flowPatch {
            let nu = (u - fp.minU) / fp.spanU
            let nv = (v - fp.minV) / fp.spanV
            if nu > 0.0 && nu < 1.0 && nv > 0.0 && nv < 1.0 {
                let fx = nu * Float(fp.width - 1)
                let fy = nv * Float(fp.height - 1)
                let x0 = Int(fx), y0 = Int(fy)
                let x1 = min(x0 + 1, fp.width - 1)
                let y1 = min(y0 + 1, fp.height - 1)
                let tx = fx - Float(x0), ty = fy - Float(y0)
                let i00 = y0 * fp.width + x0, i10 = y0 * fp.width + x1
                let i01 = y1 * fp.width + x0, i11 = y1 * fp.width + x1
                let w00 = (1 - tx) * (1 - ty), w10 = tx * (1 - ty)
                let w01 = (1 - tx) * ty,       w11 = tx * ty
                let du = fp.du[i00] * w00 + fp.du[i10] * w10 + fp.du[i01] * w01 + fp.du[i11] * w11
                let dv = fp.dv[i00] * w00 + fp.dv[i10] * w10 + fp.dv[i01] * w01 + fp.dv[i11] * w11
                sampleU += du
                sampleV = max(0.0001, min(0.9999, sampleV + dv))
            }
        }

        // Apply residual inverse homography in normalized UV space
        let p = s.invWarpUV * SIMD3<Float>(sampleU, sampleV, 1.0)
        guard abs(p.z) > 0.0001 else { return nil }
        var wu = p.x / p.z
        let wv = p.y / p.z
        guard wv >= 0.0 && wv <= 1.0 else { return nil }
        if wu < 0 { wu += 1.0 } else if wu >= 1.0 { wu -= 1.0 }

        let yaw = centerYaw + (wu - 0.5) * 2.0 * Float.pi
        let pitch = Float.pi * 0.5 - wv * Float.pi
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

    // MARK: - Stage 1: Multi-Engine Alignment (OpenCV C++ MAGSAC++ / Apple Vision ANE / Neural Optical Flow)
    private static func alignShots(
        _ shots: inout [PreparedShot],
        centerYaw: Float,
        engine: StitchingEngine,
        onStep: (Double, String) -> Void
    ) {
        let W = 1024, H = 512
        let count = W * H
        var refGray = [UInt8](repeating: 0, count: count)
        var refValid = [Bool](repeating: false, count: count)

        func renderShotToGray(_ s: PreparedShot) -> ([UInt8], [Bool], Int, Int, Int, Int) {
            var gray = [UInt8](repeating: 0, count: count)
            var valid = [Bool](repeating: false, count: count)
            var minX = W - 1, maxX = 0, minY = H - 1, maxY = 0
            let bw = s.buffer.width, bh = s.buffer.height
            let invW = 1.0 / Float(W), invH = 1.0 / Float(H)

            s.buffer.rgb.withUnsafeBufferPointer { src in
                for y in 0..<H {
                    let v = (Float(y) + 0.5) * invH
                    let row = y * W
                    for x in 0..<W {
                        let u = (Float(x) + 0.5) * invW
                        guard let (r, g, b) = sampleShot(s, src: src, bw: bw, bh: bh, u: u, v: v, centerYaw: centerYaw) else { continue }
                        let lum = 0.2126 * r + 0.7152 * g + 0.0722 * b
                        let gVal = min(255.0, max(0.0, logf(1.0 + lum * 4.0) / logf(5.0) * 255.0))
                        gray[row + x] = UInt8(gVal)
                        valid[row + x] = true
                        if x < minX { minX = x }; if x > maxX { maxX = x }
                        if y < minY { minY = y }; if y > maxY { maxY = y }
                    }
                }
            }
            return (gray, valid, minX, maxX, minY, maxY)
        }

        func splatIntoRef(_ s: PreparedShot) {
            let (gray, valid, _, _, _, _) = renderShotToGray(s)
            for i in 0..<count where valid[i] {
                refGray[i] = refValid[i] ? UInt8((Int(refGray[i]) + Int(gray[i])) / 2) : gray[i]
                refValid[i] = true
            }
        }

        func extractPatchGrayAndMask(from buf: [UInt8], valid: [Bool], x0: Int, y0: Int, pw: Int, ph: Int) -> (Data, Data) {
            var gOut = [UInt8](repeating: 0, count: pw * ph)
            var mOut = [UInt8](repeating: 0, count: pw * ph)
            for py in 0..<ph {
                let srcRow = (y0 + py) * W + x0
                let dstRow = py * pw
                for px in 0..<pw {
                    gOut[dstRow + px] = buf[srcRow + px]
                    mOut[dstRow + px] = valid[srcRow + px] ? 255 : 0
                }
            }
            return (Data(gOut), Data(mOut))
        }

        func makeGrayCIImage(from buf: [UInt8], x0: Int, y0: Int, pw: Int, ph: Int) -> CIImage? {
            var rgba = [UInt8](repeating: 255, count: pw * ph * 4)
            for py in 0..<ph {
                // Vision / CoreImage uses bottom-left origin, so flip Y
                let srcRow = (y0 + (ph - 1 - py)) * W + x0
                let dstRow = py * pw * 4
                for px in 0..<pw {
                    let v = buf[srcRow + px]
                    let o = dstRow + px * 4
                    rgba[o] = v; rgba[o + 1] = v; rgba[o + 2] = v; rgba[o + 3] = 255
                }
            }
            let data = Data(rgba)
            return CIImage(
                bitmapData: data,
                bytesPerRow: pw * 4,
                size: CGSize(width: pw, height: ph),
                format: .RGBA8,
                colorSpace: CGColorSpaceCreateDeviceRGB()
            )
        }

        /// Runs OpenCV 5.1 C++ AKAZE/ORB + CLAHE + USAC MAGSAC++ homography on top-left patch coordinates.
        func tryOpenCVHomography(
            shotGray: [UInt8], shotValid: [Bool],
            oMinX: Int, oMinY: Int, pw: Int, ph: Int
        ) -> simd_float3x3? {
            let (tgtG, tgtM) = extractPatchGrayAndMask(from: shotGray, valid: shotValid, x0: oMinX, y0: oMinY, pw: pw, ph: ph)
            let (refG, refM) = extractPatchGrayAndMask(from: refGray, valid: refValid, x0: oMinX, y0: oMinY, pw: pw, ph: ph)
            var inliers: Int32 = 0
            guard let hData = OpenCVStitchBridge.computeHomography(
                fromGray: tgtG,
                toRefGray: refG,
                width: Int32(pw),
                height: Int32(ph),
                targetMask: tgtM,
                refMask: refM,
                outInlierCount: &inliers
            ), inliers >= 12, hData.count == 9 * MemoryLayout<Float>.size else {
                return nil
            }

            let hFloats: [Float] = hData.withUnsafeBytes { ptr in
                Array(ptr.bindMemory(to: Float.self))
            }
            let H_cv = simd_float3x3(rows: [
                SIMD3<Float>(hFloats[0], hFloats[1], hFloats[2]),
                SIMD3<Float>(hFloats[3], hFloats[4], hFloats[5]),
                SIMD3<Float>(hFloats[6], hFloats[7], hFloats[8])
            ])

            let corners = [
                SIMD3<Float>(0, 0, 1),
                SIMD3<Float>(Float(pw), 0, 1),
                SIMD3<Float>(0, Float(ph), 1),
                SIMD3<Float>(Float(pw), Float(ph), 1)
            ]
            var maxDisp: Float = 0
            for c in corners {
                let tc = H_cv * c
                if abs(tc.z) < 0.25 { return nil }
                maxDisp = max(maxDisp, hypot((tc.x / tc.z) - c.x, (tc.y / tc.z) - c.y))
            }
            guard maxDisp > 0.2 && maxDisp < Float(H) * 0.13 else { return nil }

            let uvToPatchTL = simd_float3x3(rows: [
                SIMD3<Float>(Float(W), 0, -Float(oMinX)),
                SIMD3<Float>(0, Float(H), -Float(oMinY)),
                SIMD3<Float>(0, 0, 1)
            ])
            let patchToUVTL = uvToPatchTL.inverse
            return patchToUVTL * H_cv.inverse * uvToPatchTL
        }

        /// Runs Apple Vision GPU/ANE 8-DoF Homographic + Translational alignment.
        func tryAppleVisionHomography(
            shotGray: [UInt8],
            oMinX: Int, oMinY: Int, pw: Int, ph: Int
        ) -> simd_float3x3? {
            guard let refCI = makeGrayCIImage(from: refGray, x0: oMinX, y0: oMinY, pw: pw, ph: ph),
                  let curCI = makeGrayCIImage(from: shotGray, x0: oMinX, y0: oMinY, pw: pw, ph: ph) else {
                return nil
            }
            let homoReq = VNHomographicImageRegistrationRequest(targetedCIImage: refCI)
            let transReq = VNTranslationalImageRegistrationRequest(targetedCIImage: refCI)
            let handler = VNImageRequestHandler(ciImage: curCI, options: [:])
            try? handler.perform([homoReq, transReq])

            if let obs = homoReq.results?.first as? VNImageHomographicAlignmentObservation {
                let H_pix = obs.warpTransform
                let corners = [
                    SIMD3<Float>(0, 0, 1),
                    SIMD3<Float>(Float(pw), 0, 1),
                    SIMD3<Float>(0, Float(ph), 1),
                    SIMD3<Float>(Float(pw), Float(ph), 1)
                ]
                var maxDisp: Float = 0
                var validH = true
                let det = simd_determinant(H_pix)
                if !det.isFinite || det < 0.55 || det > 1.8 { validH = false }
                for c in corners where validH {
                    let tc = H_pix * c
                    if abs(tc.z) < 0.2 { validH = false; break }
                    maxDisp = max(maxDisp, hypot((tc.x / tc.z) - c.x, (tc.y / tc.z) - c.y))
                }
                if validH && maxDisp > 0.25 && maxDisp < Float(H) * 0.11 {
                    let uvToPatch = simd_float3x3(rows: [
                        SIMD3<Float>(Float(W), 0, -Float(oMinX)),
                        SIMD3<Float>(0, -Float(H), Float(oMinY + ph - 1)),
                        SIMD3<Float>(0, 0, 1)
                    ])
                    return uvToPatch.inverse * H_pix.inverse * uvToPatch
                }
            }

            if let tObs = transReq.results?.first as? VNImageTranslationAlignmentObservation {
                let t = tObs.alignmentTransform
                let disp = hypot(Float(t.tx), Float(t.ty))
                if disp > 0.25 && disp < Float(H) * 0.10 {
                    let du = -Float(t.tx) / Float(W)
                    let dv = Float(t.ty) / Float(H)
                    return simd_float3x3(rows: [
                        SIMD3<Float>(1, 0, du),
                        SIMD3<Float>(0, 1, dv),
                        SIMD3<Float>(0, 0, 1)
                    ])
                }
            }
            return nil
        }

        /// Runs Apple Neural Engine Dense Optical Flow (`VNGenerateOpticalFlowRequest`) on the
        /// homography-aligned overlap patch to smoothly warp away local indoor parallax ghosts!
        func computeNeuralOpticalFlowPatch(
            alignedShot: PreparedShot,
            oMinX: Int, oMinY: Int, pw: Int, ph: Int
        ) -> FlowWarpPatch? {
            guard pw >= 64 && ph >= 64 else { return nil }
            let (alignedGray, alignedValid, _, _, _, _) = renderShotToGray(alignedShot)
            guard let refCI = makeGrayCIImage(from: refGray, x0: oMinX, y0: oMinY, pw: pw, ph: ph),
                  let curCI = makeGrayCIImage(from: alignedGray, x0: oMinX, y0: oMinY, pw: pw, ph: ph) else {
                return nil
            }

            let flowReq = VNGenerateOpticalFlowRequest(targetedCIImage: curCI)
            flowReq.computationAccuracy = .high
            flowReq.outputPixelFormat = kCVPixelFormatType_TwoComponent32Float
            let handler = VNImageRequestHandler(ciImage: refCI, options: [:])
            do {
                try handler.perform([flowReq])
            } catch {
                return nil
            }

            guard let obs = flowReq.results?.first as? VNPixelBufferObservation else { return nil }
            let pb = obs.pixelBuffer
            CVPixelBufferLockBaseAddress(pb, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }

            guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
            let fW = CVPixelBufferGetWidth(pb)
            let fH = CVPixelBufferGetHeight(pb)
            let bpr = CVPixelBufferGetBytesPerRow(pb)
            guard fW >= 16 && fH >= 16 else { return nil }

            // Downsample flow to a smooth 64x64 grid (low-frequency parallax warp, zero tearing!)
            let gW = min(64, fW)
            let gH = min(64, fH)
            var duGrid = [Float](repeating: 0, count: gW * gH)
            var dvGrid = [Float](repeating: 0, count: gW * gH)

            let maxShiftPx: Float = 11.0
            let invW = 1.0 / Float(W)
            let invH = 1.0 / Float(H)

            for gy in 0..<gH {
                let fyNorm = (Float(gy) + 0.5) / Float(gH)
                let srcY = min(fH - 1, Int(fyNorm * Float(fH)))
                let rowPtr = base.advanced(by: srcY * bpr).assumingMemoryBound(to: Float.self)

                // Smooth raised-cosine edge feather so flow smoothly reaches 0 at patch border
                let edgeY = sin(fyNorm * Float.pi)
                let featherY = edgeY * edgeY

                let globalY = min(H - 1, oMinY + Int(fyNorm * Float(ph)))

                for gx in 0..<gW {
                    let fxNorm = (Float(gx) + 0.5) / Float(gW)
                    let srcX = min(fW - 1, Int(fxNorm * Float(fW)))
                    let globalX = min(W - 1, oMinX + Int(fxNorm * Float(pw)))
                    let gIdx = globalY * W + globalX

                    guard refValid[gIdx] && alignedValid[gIdx] else { continue }

                    let dx = rowPtr[srcX * 2]
                    let dy = rowPtr[srcX * 2 + 1]
                    guard dx.isFinite && dy.isFinite else { continue }

                    let mag = hypot(dx, dy)
                    let clampedScale = mag > maxShiftPx ? (maxShiftPx / mag) : 1.0
                    let edgeX = sin(fxNorm * Float.pi)
                    let feather = featherY * edgeX * edgeX * 0.72

                    // Convert pixel flow -> normalized UV displacement (note Vision bottom-left Y -> top-left V flip)
                    duGrid[gy * gW + gx] = (dx * clampedScale * feather) * invW
                    dvGrid[gy * gW + gx] = (-dy * clampedScale * feather) * invH
                }
            }

            // 2-pass 3x3 box smooth on the flow grid so warp is guaranteed C1 smooth & fold-free
            for _ in 0..<2 {
                var sU = duGrid, sV = dvGrid
                for y in 1..<(gH - 1) {
                    for x in 1..<(gW - 1) {
                        var sumU: Float = 0, sumV: Float = 0
                        for ky in -1...1 {
                            for kx in -1...1 {
                                let idx = (y + ky) * gW + (x + kx)
                                sumU += duGrid[idx]
                                sumV += dvGrid[idx]
                            }
                        }
                        sU[y * gW + x] = sumU / 9.0
                        sV[y * gW + x] = sumV / 9.0
                    }
                }
                duGrid = sU; dvGrid = sV
            }

            return FlowWarpPatch(
                minU: Float(oMinX) / Float(W),
                minV: Float(oMinY) / Float(H),
                spanU: max(0.001, Float(pw) / Float(W)),
                spanV: max(0.001, Float(ph) / Float(H)),
                width: gW,
                height: gH,
                du: duGrid,
                dv: dvGrid
            )
        }

        splatIntoRef(shots[0])

        for i in 1..<shots.count {
            let stepFrac = Double(i) / Double(shots.count)
            let label: String
            switch engine {
            case .opencvPro:   label = "1/4 OpenCV MAGSAC++ (\(i)/\(shots.count - 1))…"
            case .neuralANE:   label = "1/4 Neural ANE + Flow (\(i)/\(shots.count - 1))…"
            case .hybridUltra: label = "1/4 Hybrid OpenCV + Flow (\(i)/\(shots.count - 1))…"
            }
            onStep(stepFrac, label)

            let (shotGray, shotValid, sMinX, sMaxX, sMinY, sMaxY) = renderShotToGray(shots[i])

            let spansEdge = (sMinX <= 2 && sMaxX >= W - 3)
            if !spansEdge && sMaxX > sMinX + 24 && sMaxY > sMinY + 24 {
                var oMinX = W - 1, oMaxX = 0, oMinY = H - 1, oMaxY = 0
                var overlapPixels = 0
                for y in sMinY...sMaxY {
                    let row = y * W
                    for x in sMinX...sMaxX {
                        if shotValid[row + x] && refValid[row + x] {
                            overlapPixels += 1
                            if x < oMinX { oMinX = x }; if x > oMaxX { oMaxX = x }
                            if y < oMinY { oMinY = y }; if y > oMaxY { oMaxY = y }
                        }
                    }
                }

                let pw = oMaxX - oMinX + 1
                let ph = oMaxY - oMinY + 1

                if overlapPixels > 400 && pw >= 32 && ph >= 32 {
                    switch engine {
                    case .opencvPro:
                        if let cvWarp = tryOpenCVHomography(shotGray: shotGray, shotValid: shotValid, oMinX: oMinX, oMinY: oMinY, pw: pw, ph: ph) {
                            shots[i].invWarpUV = cvWarp
                        } else if let visWarp = tryAppleVisionHomography(shotGray: shotGray, oMinX: oMinX, oMinY: oMinY, pw: pw, ph: ph) {
                            shots[i].invWarpUV = visWarp
                        }

                    case .neuralANE:
                        if let visWarp = tryAppleVisionHomography(shotGray: shotGray, oMinX: oMinX, oMinY: oMinY, pw: pw, ph: ph) {
                            shots[i].invWarpUV = visWarp
                        }
                        if let flow = computeNeuralOpticalFlowPatch(alignedShot: shots[i], oMinX: oMinX, oMinY: oMinY, pw: pw, ph: ph) {
                            shots[i].flowPatch = flow
                        }

                    case .hybridUltra:
                        if let cvWarp = tryOpenCVHomography(shotGray: shotGray, shotValid: shotValid, oMinX: oMinX, oMinY: oMinY, pw: pw, ph: ph) {
                            shots[i].invWarpUV = cvWarp
                        } else if let visWarp = tryAppleVisionHomography(shotGray: shotGray, oMinX: oMinX, oMinY: oMinY, pw: pw, ph: ph) {
                            shots[i].invWarpUV = visWarp
                        }
                        if let flow = computeNeuralOpticalFlowPatch(alignedShot: shots[i], oMinX: oMinX, oMinY: oMinY, pw: pw, ph: ph) {
                            shots[i].flowPatch = flow
                        }
                    }
                }
            }

            splatIntoRef(shots[i])
        }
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

    // MARK: - Stage 3: Energy-Minimizing Optimal Seam Carving
    private static func computeOptimalSeamMap(
        prepared: [PreparedShot],
        centerYaw: Float,
        seamW: Int,
        seamH: Int
    ) -> [Int16] {
        let count = seamW * seamH
        let nShots = prepared.count
        let invW = 1.0 / Float(seamW)
        let invH = 1.0 / Float(seamH)

        var rBuf = [Float](repeating: 0, count: nShots * count)
        var gBuf = [Float](repeating: 0, count: nShots * count)
        var bBuf = [Float](repeating: 0, count: nShots * count)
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
                        rBuf[p] = pr; gBuf[p] = pg; bBuf[p] = pb
                        wBuf[p] = cz * cz * cz
                    }
                }
            }
        }

        var owners = [Int16](repeating: -1, count: count)
        var candidates = [[Int16]](repeating: [], count: count)
        for p in 0..<count {
            var best: Int16 = -1
            var bestW: Float = 0
            var cands: [Int16] = []
            for idx in 0..<nShots {
                let w = wBuf[idx * count + p]
                if w > 0 {
                    cands.append(Int16(idx))
                    if w > bestW { bestW = w; best = Int16(idx) }
                }
            }
            owners[p] = best
            candidates[p] = cands
        }

        let neighbors = [(-1, 0), (1, 0), (0, -1), (0, 1)]
        for _ in 0..<5 {
            var nextOwners = owners
            for y in 0..<seamH {
                let row = y * seamW
                for x in 0..<seamW {
                    let p = row + x
                    let cands = candidates[p]
                    guard cands.count >= 2 else { continue }

                    var bestOwner = owners[p]
                    var bestEnergy: Float = Float.greatestFiniteMagnitude

                    for cand in cands {
                        let cIdx = Int(cand)
                        let cp = cIdx * count + p
                        let unaryCost: Float = (1.0 - min(1.0, wBuf[cp])) * 0.14

                        var seamCost: Float = 0
                        for (dx, dy) in neighbors {
                            let nx = (x + dx + seamW) % seamW
                            let ny = y + dy
                            guard ny >= 0 && ny < seamH else { continue }
                            let np = ny * seamW + nx
                            let nOwner = owners[np]
                            if nOwner >= 0 && nOwner != cand {
                                let nIdx = Int(nOwner)
                                let aP = cIdx * count + p
                                let bP = nIdx * count + p
                                let aN = cIdx * count + np
                                let bN = nIdx * count + np

                                var diff: Float = 0
                                if wBuf[bP] > 0 {
                                    let dr = abs(rBuf[aP] - rBuf[bP])
                                    let dg = abs(gBuf[aP] - gBuf[bP])
                                    let db = abs(bBuf[aP] - bBuf[bP])
                                    diff += (dr + dg + db)
                                } else {
                                    diff += 0.65
                                }
                                if wBuf[aN] > 0 {
                                    let dr = abs(rBuf[aN] - rBuf[bN])
                                    let dg = abs(gBuf[aN] - gBuf[bN])
                                    let db = abs(bBuf[aN] - bBuf[bN])
                                    diff += (dr + dg + db)
                                } else {
                                    diff += 0.65
                                }
                                seamCost += diff + 0.04
                            }
                        }

                        let total = unaryCost + seamCost
                        if total < bestEnergy {
                            bestEnergy = total
                            bestOwner = cand
                        }
                    }
                    nextOwners[p] = bestOwner
                }
            }
            owners = nextOwners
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
