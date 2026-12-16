import Foundation
import UIKit
import simd

enum SphereStitcher {
    private struct PreparedShot {
        let buffer: HDRBuffer
        var basis: CameraBasis
        let invTanHalfH: Float
        let invTanHalfV: Float
        var gainR: Float = 1.0
        var gainG: Float = 1.0
        var gainB: Float = 1.0
    }

    private struct PyramidLevel {
        let width: Int
        let height: Int
        var rgb: [Float]   // width * height * 3
        var weight: [Float] // width * height
    }

    /// 4-Stage Pro Seamless Linear-HDR Stitcher:
    /// 1) Coarse-to-Fine Photometric Alignment Refinement (eliminates gyro drift & parallax)
    /// 2) Per-Channel Linear RGB Exposure & Vignette Gain Compensation
    /// 3) Optimal Center-Trust Voronoi Seam Partitioning
    /// 4) Streaming 5-Level Burt-Adelson Multi-Band Laplacian Pyramid Blending in Linear Float32 EDR
    static func stitch(
        shots: [CapturedShot],
        outputWidth: Int,
        outputHeight: Int,
        progress: @escaping (Double, String) -> Void
    ) async -> StitchedResult? {
        guard !shots.isEmpty else { return nil }

        return await Task.detached(priority: .userInitiated) {
            let isEDR = shots.contains(where: { $0.hdrBuffer.isEDR })

            var prepared: [PreparedShot] = shots.map { s in
                PreparedShot(
                    buffer: s.hdrBuffer,
                    basis: s.basis,
                    invTanHalfH: 1.0 / tan(max(0.2, s.hFovRad) * 0.5),
                    invTanHalfV: 1.0 / tan(max(0.2, s.vFovRad) * 0.5)
                )
            }

            // Compute true 3D spherical centroid so the captured area is ALWAYS centered at u = 0.5!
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
            // STAGE 1: Coarse-to-Fine Photometric Alignment Refinement (±4.0° yaw/pitch)
            // =========================================================================
            await MainActor.run { progress(0.04, "1/4 Aligning frames…") }
            if prepared.count >= 2 {
                refineAlignment(&prepared, centerYaw: centerYaw) { p in
                    Task { @MainActor in progress(0.04 + p * 0.16, "1/4 Aligning frames…") }
                }
            }

            // =========================================================================
            // STAGE 2: Linear RGB Exposure & White-Balance Gain Compensation
            // =========================================================================
            await MainActor.run { progress(0.22, "2/4 Matching HDR exposure…") }
            if prepared.count >= 2 {
                computeGainCompensation(&prepared, centerYaw: centerYaw)
            }

            // =========================================================================
            // STAGE 3: Optimal Voronoi Seam Map & Captured Bounding Box
            // =========================================================================
            await MainActor.run { progress(0.30, "3/4 Computing seamless masks…") }

            let outW = outputWidth
            let outH = outputHeight
            let totalPixels = outW * outH

            var sinYaw = [Float](repeating: 0, count: outW)
            var cosYaw = [Float](repeating: 0, count: outW)
            let twoPi: Float = 2.0 * .pi
            for x in 0..<outW {
                let u = (Float(x) + 0.5) / Float(outW)
                let yaw = centerYaw + (u - 0.5) * twoPi
                sinYaw[x] = sin(yaw)
                cosYaw[x] = cos(yaw)
            }

            var ownerMap = [Int16](repeating: -1, count: totalPixels)
            var bestScore = [Float](repeating: -1, count: totalPixels)
            var minX = outW - 1, maxX = 0, minY = outH - 1, maxY = 0
            var coveredCount = 0

            let invOutH = 1.0 / Float(outH)
            let halfPi: Float = .pi * 0.5

            for y in 0..<outH {
                let v = (Float(y) + 0.5) * invOutH
                let pitch = halfPi - v * .pi
                let cosP = cos(pitch)
                let sinP = sin(pitch)
                let rowIdx = y * outW

                for x in 0..<outW {
                    let dx = sinYaw[x] * cosP
                    let dy = cosYaw[x] * cosP
                    let dz = sinP

                    var bestIdx: Int16 = -1
                    var bestVal: Float = -1

                    for i in 0..<prepared.count {
                        let s = prepared[i]
                        let f = s.basis.forward
                        let cz = dx * f.x + dy * f.y + dz * f.z
                        if cz <= 0.14 { continue }

                        let r = s.basis.right
                        let u = s.basis.up
                        let invCz = 1.0 / cz
                        let nx = (dx * r.x + dy * r.y + dz * r.z) * invCz * s.invTanHalfH
                        if nx <= -0.99 || nx >= 0.99 { continue }
                        let ny = -(dx * u.x + dy * u.y + dz * u.z) * invCz * s.invTanHalfV
                        if ny <= -0.99 || ny >= 0.99 { continue }

                        // Center-trust Voronoi score: strongly prefers pixels near lens center (sharpest, least distortion)
                        let distSq = nx * nx + ny * ny
                        let score = max(0.0001, (1.0 - nx * nx) * (1.0 - ny * ny) / (1.0 + distSq * 0.6))
                        if score > bestVal {
                            bestVal = score
                            bestIdx = Int16(i)
                        }
                    }

                    if bestIdx >= 0 {
                        ownerMap[rowIdx + x] = bestIdx
                        bestScore[rowIdx + x] = bestVal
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
            // STAGE 4: Streaming 5-Level Burt-Adelson Multi-Band Laplacian Pyramid Blend
            // =========================================================================
            let numLevels = 5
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

            // Reusable buffers for streaming one shot at a time (keeps peak RAM low!)
            var shotRGB = [Float](repeating: 0, count: totalPixels * 3)
            var shotMask = [Float](repeating: 0, count: totalPixels)
            var shotValid = [UInt8](repeating: 0, count: totalPixels)

            for shotIdx in 0..<prepared.count {
                let pct = 0.36 + 0.50 * (Double(shotIdx) / Double(max(1, prepared.count)))
                await MainActor.run {
                    progress(pct, "4/4 Multi-band HDR blend (\(shotIdx + 1)/\(prepared.count))…")
                }

                let s = prepared[shotIdx]
                let bw = s.buffer.width
                let bh = s.buffer.height
                let targetOwner = Int16(shotIdx)

                // Zero buffers
                shotRGB.withUnsafeMutableBufferPointer { $0.initialize(repeating: 0) }
                shotMask.withUnsafeMutableBufferPointer { $0.initialize(repeating: 0) }
                shotValid.withUnsafeMutableBufferPointer { $0.initialize(repeating: 0) }

                var hasAnyPixel = false
                s.buffer.rgb.withUnsafeBufferPointer { src in
                    for y in 0..<outH {
                        let v = (Float(y) + 0.5) * invOutH
                        let pitch = halfPi - v * .pi
                        let cosP = cos(pitch)
                        let sinP = sin(pitch)
                        let rowIdx = y * outW

                        for x in 0..<outW {
                            let dx = sinYaw[x] * cosP
                            let dy = cosYaw[x] * cosP
                            let dz = sinP

                            let f = s.basis.forward
                            let cz = dx * f.x + dy * f.y + dz * f.z
                            if cz <= 0.14 { continue }

                            let r = s.basis.right
                            let u = s.basis.up
                            let invCz = 1.0 / cz
                            let nx = (dx * r.x + dy * r.y + dz * r.z) * invCz * s.invTanHalfH
                            if nx <= -0.99 || nx >= 0.99 { continue }
                            let ny = -(dx * u.x + dy * u.y + dz * u.z) * invCz * s.invTanHalfV
                            if ny <= -0.99 || ny >= 0.99 { continue }

                            // Bilinear sample in linear Float32 HDR space
                            let fx = (nx + 1.0) * 0.5 * Float(bw - 1)
                            let fy = (ny + 1.0) * 0.5 * Float(bh - 1)
                            let x0 = Int(fx)
                            let y0 = Int(fy)
                            let x1 = min(x0 + 1, bw - 1)
                            let y1 = min(y0 + 1, bh - 1)
                            let tx = fx - Float(x0)
                            let ty = fy - Float(y0)

                            let i00 = (y0 * bw + x0) * 3
                            let i10 = (y0 * bw + x1) * 3
                            let i01 = (y1 * bw + x0) * 3
                            let i11 = (y1 * bw + x1) * 3

                            let w00 = (1 - tx) * (1 - ty)
                            let w10 = tx * (1 - ty)
                            let w01 = (1 - tx) * ty
                            let w11 = tx * ty

                            // Subtle optical vignette compensation near edges
                            let vig: Float = 1.0 + 0.10 * (nx * nx + ny * ny)
                            let pr = (src[i00] * w00 + src[i10] * w10 + src[i01] * w01 + src[i11] * w11) * s.gainR * vig
                            let pg = (src[i00 + 1] * w00 + src[i10 + 1] * w10 + src[i01 + 1] * w01 + src[i11 + 1] * w11) * s.gainG * vig
                            let pb = (src[i00 + 2] * w00 + src[i10 + 2] * w10 + src[i01 + 2] * w01 + src[i11 + 2] * w11) * s.gainB * vig

                            let pIdx = rowIdx + x
                            shotRGB[pIdx * 3] = pr
                            shotRGB[pIdx * 3 + 1] = pg
                            shotRGB[pIdx * 3 + 2] = pb
                            shotValid[pIdx] = 1
                            if ownerMap[pIdx] == targetOwner {
                                shotMask[pIdx] = 1.0
                                hasAnyPixel = true
                            }
                        }
                    }
                }

                guard hasAnyPixel else { continue }

                // Dilate valid pixels slightly into invalid border so Gaussian blur never pulls black zeros across seams!
                dilateValidBorder(rgb: &shotRGB, valid: shotValid, width: outW, height: outH, iterations: 6)

                // Build 5-level Gaussian pyramid of shotRGB and shotMask, then extract Laplacian bands & accumulate!
                var curRGB = shotRGB
                var curMask = shotMask
                var cw = outW
                var ch = outH

                for level in 0..<numLevels {
                    if level < numLevels - 1 {
                        let (nextRGB, nextW, nextH) = downsampleRGB(curRGB, width: cw, height: ch)
                        let nextMask = downsampleMask(curMask, width: cw, height: ch)
                        let upRGB = upsampleRGB(nextRGB, srcW: nextW, srcH: nextH, dstW: cw, dstH: ch)

                        // Laplacian band = curRGB - upRGB
                        let count = cw * ch
                        for i in 0..<count {
                            let m = curMask[i]
                            if m > 0.0001 {
                                let o = i * 3
                                accumLevels[level].rgb[o]     += (curRGB[o]     - upRGB[o])     * m
                                accumLevels[level].rgb[o + 1] += (curRGB[o + 1] - upRGB[o + 1]) * m
                                accumLevels[level].rgb[o + 2] += (curRGB[o + 2] - upRGB[o + 2]) * m
                                accumLevels[level].weight[i]  += m
                            }
                        }

                        curRGB = nextRGB
                        curMask = nextMask
                        cw = nextW
                        ch = nextH
                    } else {
                        // Base (lowest frequency) Gaussian band
                        let count = cw * ch
                        for i in 0..<count {
                            let m = curMask[i]
                            if m > 0.0001 {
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

            // Normalize each accumulated pyramid level and collapse coarsest -> finest!
            await MainActor.run { progress(0.88, "Reconstructing HDR sphere…") }
            for level in 0..<numLevels {
                let count = accumLevels[level].width * accumLevels[level].height
                for i in 0..<count {
                    let w = accumLevels[level].weight[i]
                    if w > 0.0001 {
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

            // Clean dark backdrop for uncaptured pixels + clamp negative ringing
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
                headingDegrees: Double(centerYaw * 180.0 / .pi)
            )

            let saved = GPanoMetadataWriter.saveLocally(jpegData: gpanoJPEG, width: outW, height: outH)
            _ = await GPanoMetadataWriter.saveToPhotosLibrary(jpegData: gpanoJPEG)

            await MainActor.run { progress(1.0, "Complete") }

            return StitchedResult(
                sdrImage: bundle.sdr,
                edrImage: bundle.edr,
                hdrBuffer: finalHDR,
                jpegDataWithGainMapAndGPano: gpanoJPEG,
                savedItem: saved,
                centerPitchRad: centerPitch,
                bounds: bounds,
                isPartialSphere: isPartial,
                isEDR: isEDR
            )
        }.value
    }

    // MARK: - Stage 1: Coarse-to-Fine Photometric Alignment Refinement
    private static func refineAlignment(
        _ shots: inout [PreparedShot],
        centerYaw: Float,
        onStep: (Double) -> Void
    ) {
        let cw = 360
        let ch = 180
        let count = cw * ch
        var canvasLum = [Float](repeating: 0, count: count)
        var canvasValid = [Bool](repeating: false, count: count)

        // Precompute coarse unit rays
        var rayX = [Float](repeating: 0, count: count)
        var rayY = [Float](repeating: 0, count: count)
        var rayZ = [Float](repeating: 0, count: count)
        for y in 0..<ch {
            let pitch = Float.pi * 0.5 - (Float(y) + 0.5) / Float(ch) * Float.pi
            let cp = cos(pitch), sp = sin(pitch)
            for x in 0..<cw {
                let yaw = centerYaw + ((Float(x) + 0.5) / Float(cw) - 0.5) * 2.0 * Float.pi
                let idx = y * cw + x
                rayX[idx] = sin(yaw) * cp
                rayY[idx] = cos(yaw) * cp
                rayZ[idx] = sp
            }
        }

        func splatShot(_ s: PreparedShot) {
            let bw = s.buffer.width, bh = s.buffer.height
            s.buffer.rgb.withUnsafeBufferPointer { src in
                for idx in 0..<count {
                    let f = s.basis.forward
                    let cz = rayX[idx] * f.x + rayY[idx] * f.y + rayZ[idx] * f.z
                    if cz <= 0.25 { continue }
                    let r = s.basis.right, u = s.basis.up
                    let invCz = 1.0 / cz
                    let nx = (rayX[idx] * r.x + rayY[idx] * r.y + rayZ[idx] * r.z) * invCz * s.invTanHalfH
                    if abs(nx) >= 0.92 { continue }
                    let ny = -(rayX[idx] * u.x + rayY[idx] * u.y + rayZ[idx] * u.z) * invCz * s.invTanHalfV
                    if abs(ny) >= 0.92 { continue }

                    let sx = min(bw - 1, max(0, Int((nx + 1) * 0.5 * Float(bw - 1))))
                    let sy = min(bh - 1, max(0, Int((ny + 1) * 0.5 * Float(bh - 1))))
                    let o = (sy * bw + sx) * 3
                    let lum = logf(1.0 + 0.2126 * src[o] + 0.7152 * src[o + 1] + 0.0722 * src[o + 2])
                    if !canvasValid[idx] {
                        canvasLum[idx] = lum
                        canvasValid[idx] = true
                    } else {
                        canvasLum[idx] = 0.5 * (canvasLum[idx] + lum)
                    }
                }
            }
        }

        splatShot(shots[0])

        for i in 1..<shots.count {
            onStep(Double(i) / Double(shots.count))
            let s = shots[i]
            let bw = s.buffer.width, bh = s.buffer.height

            // Collect candidate indices in coarse grid where canvas is already populated & near this shot
            var overlapIndices: [Int] = []
            overlapIndices.reserveCapacity(1200)
            let f0 = s.basis.forward
            for idx in stride(from: 0, to: count, by: 2) {
                if !canvasValid[idx] { continue }
                let cz = rayX[idx] * f0.x + rayY[idx] * f0.y + rayZ[idx] * f0.z
                if cz > 0.35 {
                    overlapIndices.append(idx)
                }
            }

            if overlapIndices.count >= 40 {
                func evalError(dYaw: Float, dPitch: Float) -> Float {
                    let testBasis = s.basis.adjusted(deltaYaw: dYaw, deltaPitch: dPitch)
                    let f = testBasis.forward, r = testBasis.right, u = testBasis.up
                    var err: Float = 0
                    var hits = 0
                    s.buffer.rgb.withUnsafeBufferPointer { src in
                        for idx in overlapIndices {
                            let cz = rayX[idx] * f.x + rayY[idx] * f.y + rayZ[idx] * f.z
                            if cz <= 0.25 { continue }
                            let invCz = 1.0 / cz
                            let nx = (rayX[idx] * r.x + rayY[idx] * r.y + rayZ[idx] * r.z) * invCz * s.invTanHalfH
                            if abs(nx) >= 0.90 { continue }
                            let ny = -(rayX[idx] * u.x + rayY[idx] * u.y + rayZ[idx] * u.z) * invCz * s.invTanHalfV
                            if abs(ny) >= 0.90 { continue }

                            let sx = min(bw - 1, max(0, Int((nx + 1) * 0.5 * Float(bw - 1))))
                            let sy = min(bh - 1, max(0, Int((ny + 1) * 0.5 * Float(bh - 1))))
                            let o = (sy * bw + sx) * 3
                            let lum = logf(1.0 + 0.2126 * src[o] + 0.7152 * src[o + 1] + 0.0722 * src[o + 2])
                            err += abs(lum - canvasLum[idx])
                            hits += 1
                        }
                    }
                    guard hits >= 25 else { return 999.0 }
                    return err / Float(hits)
                }

                var bestYaw: Float = 0
                var bestPitch: Float = 0
                var bestErr = evalError(dYaw: 0, dPitch: 0)

                // Coarse search (±3.2° in 0.8° steps)
                let deg2rad = Float.pi / 180.0
                for dy in stride(from: Float(-3.2), through: 3.2, by: 0.8) {
                    for dp in stride(from: Float(-3.2), through: 3.2, by: 0.8) {
                        let e = evalError(dYaw: dy * deg2rad, dPitch: dp * deg2rad)
                        if e < bestErr {
                            bestErr = e
                            bestYaw = dy * deg2rad
                            bestPitch = dp * deg2rad
                        }
                    }
                }
                // Fine search (±0.6° around coarse best in 0.2° steps)
                let baseY = bestYaw, baseP = bestPitch
                for dy in stride(from: Float(-0.6), through: 0.6, by: 0.2) {
                    for dp in stride(from: Float(-0.6), through: 0.6, by: 0.2) {
                        let e = evalError(dYaw: baseY + dy * deg2rad, dPitch: baseP + dp * deg2rad)
                        if e < bestErr {
                            bestErr = e
                            bestYaw = baseY + dy * deg2rad
                            bestPitch = baseP + dp * deg2rad
                        }
                    }
                }

                shots[i].basis = s.basis.adjusted(deltaYaw: bestYaw, deltaPitch: bestPitch)
            }
            splatShot(shots[i])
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

        var rayX = [Float](repeating: 0, count: count)
        var rayY = [Float](repeating: 0, count: count)
        var rayZ = [Float](repeating: 0, count: count)
        for y in 0..<ch {
            let pitch = Float.pi * 0.5 - (Float(y) + 0.5) / Float(ch) * Float.pi
            let cp = cos(pitch), sp = sin(pitch)
            for x in 0..<cw {
                let yaw = centerYaw + ((Float(x) + 0.5) / Float(cw) - 0.5) * 2.0 * Float.pi
                let idx = y * cw + x
                rayX[idx] = sin(yaw) * cp
                rayY[idx] = cos(yaw) * cp
                rayZ[idx] = sp
            }
        }

        for i in 0..<shots.count {
            let s = shots[i]
            let bw = s.buffer.width, bh = s.buffer.height
            var sumRefR: Float = 0, sumRefG: Float = 0, sumRefB: Float = 0
            var sumCurR: Float = 0, sumCurG: Float = 0, sumCurB: Float = 0
            var hits = 0

            if i > 0 {
                s.buffer.rgb.withUnsafeBufferPointer { src in
                    for idx in 0..<count {
                        guard refValid[idx] else { continue }
                        let f = s.basis.forward
                        let cz = rayX[idx] * f.x + rayY[idx] * f.y + rayZ[idx] * f.z
                        if cz <= 0.25 { continue }
                        let r = s.basis.right, u = s.basis.up
                        let invCz = 1.0 / cz
                        let nx = (rayX[idx] * r.x + rayY[idx] * r.y + rayZ[idx] * r.z) * invCz * s.invTanHalfH
                        if abs(nx) >= 0.90 { continue }
                        let ny = -(rayX[idx] * u.x + rayY[idx] * u.y + rayZ[idx] * u.z) * invCz * s.invTanHalfV
                        if abs(ny) >= 0.90 { continue }

                        let sx = min(bw - 1, max(0, Int((nx + 1) * 0.5 * Float(bw - 1))))
                        let sy = min(bh - 1, max(0, Int((ny + 1) * 0.5 * Float(bh - 1))))
                        let o = (sy * bw + sx) * 3
                        let cr = src[o], cg = src[o + 1], cb = src[o + 2]
                        let lum = 0.2126 * cr + 0.7152 * cg + 0.0722 * cb
                        // Exclude blown highlights / pitch black from exposure ratio estimate
                        if lum > 0.03 && lum < 0.85 {
                            sumRefR += refR[idx]; sumRefG += refG[idx]; sumRefB += refB[idx]
                            sumCurR += cr; sumCurG += cg; sumCurB += cb
                            hits += 1
                        }
                    }
                }
                if hits >= 20 {
                    let gR = max(0.75, min(1.35, sumRefR / max(0.001, sumCurR)))
                    let gG = max(0.75, min(1.35, sumRefG / max(0.001, sumCurG)))
                    let gB = max(0.75, min(1.35, sumRefB / max(0.001, sumCurB)))
                    // Smooth 75% correction to preserve natural directional sky gradients
                    shots[i].gainR = 0.25 + 0.75 * gR
                    shots[i].gainG = 0.25 + 0.75 * gG
                    shots[i].gainB = 0.25 + 0.75 * gB
                }
            }

            let sgR = shots[i].gainR, sgG = shots[i].gainG, sgB = shots[i].gainB
            s.buffer.rgb.withUnsafeBufferPointer { src in
                for idx in 0..<count {
                    let f = s.basis.forward
                    let cz = rayX[idx] * f.x + rayY[idx] * f.y + rayZ[idx] * f.z
                    if cz <= 0.25 { continue }
                    let r = s.basis.right, u = s.basis.up
                    let invCz = 1.0 / cz
                    let nx = (rayX[idx] * r.x + rayY[idx] * r.y + rayZ[idx] * r.z) * invCz * s.invTanHalfH
                    if abs(nx) >= 0.90 { continue }
                    let ny = -(rayX[idx] * u.x + rayY[idx] * u.y + rayZ[idx] * u.z) * invCz * s.invTanHalfV
                    if abs(ny) >= 0.90 { continue }

                    let sx = min(bw - 1, max(0, Int((nx + 1) * 0.5 * Float(bw - 1))))
                    let sy = min(bh - 1, max(0, Int((ny + 1) * 0.5 * Float(bh - 1))))
                    let o = (sy * bw + sx) * 3
                    if !refValid[idx] {
                        refR[idx] = src[o] * sgR
                        refG[idx] = src[o + 1] * sgG
                        refB[idx] = src[o + 2] * sgB
                        refValid[idx] = true
                    }
                }
            }
        }
    }

    // MARK: - Multi-Band Pyramid Helpers (with 360° Horizontal Wrap-Around!)

    private static func dilateValidBorder(rgb: inout [Float], valid: [UInt8], width: Int, height: Int, iterations: Int) {
        var curValid = valid
        for _ in 0..<iterations {
            var nextValid = curValid
            for y in 0..<height {
                let row = y * width
                for x in 0..<width {
                    let idx = row + x
                    if curValid[idx] != 0 { continue }
                    var sr: Float = 0, sg: Float = 0, sb: Float = 0
                    var cnt: Float = 0
                    let xm = (x == 0) ? (width - 1) : (x - 1)
                    let xp = (x == width - 1) ? 0 : (x + 1)
                    let neighbors = [
                        row + xm,
                        row + xp,
                        max(0, y - 1) * width + x,
                        min(height - 1, y + 1) * width + x
                    ]
                    for n in neighbors {
                        if curValid[n] != 0 {
                            let no = n * 3
                            sr += rgb[no]; sg += rgb[no + 1]; sb += rgb[no + 2]
                            cnt += 1
                        }
                    }
                    if cnt > 0 {
                        let o = idx * 3
                        let inv = 1.0 / cnt
                        rgb[o] = sr * inv; rgb[o + 1] = sg * inv; rgb[o + 2] = sb * inv
                        nextValid[idx] = 1
                    }
                }
            }
            curValid = nextValid
        }
    }

    /// Separable 5-tap Gaussian [1, 4, 6, 4, 1]/16 with 360° horizontal wrap + 2x downsample.
    private static func downsampleRGB(_ src: [Float], width: Int, height: Int) -> ([Float], Int, Int) {
        let dstW = max(2, (width + 1) / 2)
        let dstH = max(2, (height + 1) / 2)
        var tmp = [Float](repeating: 0, count: dstW * height * 3)

        // Horizontal pass (wrap around x for seamless 360°!)
        for y in 0..<height {
            let sRow = y * width
            let dRow = y * dstW
            for dx in 0..<dstW {
                let cx = dx * 2
                let x0 = (cx - 2 + width) % width
                let x1 = (cx - 1 + width) % width
                let x2 = cx % width
                let x3 = (cx + 1) % width
                let x4 = (cx + 2) % width

                let i0 = (sRow + x0) * 3, i1 = (sRow + x1) * 3, i2 = (sRow + x2) * 3
                let i3 = (sRow + x3) * 3, i4 = (sRow + x4) * 3
                let o = (dRow + dx) * 3

                tmp[o]     = (src[i0]     + 4 * src[i1]     + 6 * src[i2]     + 4 * src[i3]     + src[i4])     * 0.0625
                tmp[o + 1] = (src[i0 + 1] + 4 * src[i1 + 1] + 6 * src[i2 + 1] + 4 * src[i3 + 1] + src[i4 + 1]) * 0.0625
                tmp[o + 2] = (src[i0 + 2] + 4 * src[i1 + 2] + 6 * src[i2 + 2] + 4 * src[i3 + 2] + src[i4 + 2]) * 0.0625
            }
        }

        // Vertical pass (clamped at poles)
        var dst = [Float](repeating: 0, count: dstW * dstH * 3)
        for dy in 0..<dstH {
            let cy = dy * 2
            let y0 = max(0, min(height - 1, cy - 2)) * dstW
            let y1 = max(0, min(height - 1, cy - 1)) * dstW
            let y2 = max(0, min(height - 1, cy))     * dstW
            let y3 = max(0, min(height - 1, cy + 1)) * dstW
            let y4 = max(0, min(height - 1, cy + 2)) * dstW
            let dRow = dy * dstW

            for dx in 0..<dstW {
                let i0 = (y0 + dx) * 3, i1 = (y1 + dx) * 3, i2 = (y2 + dx) * 3
                let i3 = (y3 + dx) * 3, i4 = (y4 + dx) * 3
                let o = (dRow + dx) * 3

                dst[o]     = (tmp[i0]     + 4 * tmp[i1]     + 6 * tmp[i2]     + 4 * tmp[i3]     + tmp[i4])     * 0.0625
                dst[o + 1] = (tmp[i0 + 1] + 4 * tmp[i1 + 1] + 6 * tmp[i2 + 1] + 4 * tmp[i3 + 1] + tmp[i4 + 1]) * 0.0625
                dst[o + 2] = (tmp[i0 + 2] + 4 * tmp[i1 + 2] + 6 * tmp[i2 + 2] + 4 * tmp[i3 + 2] + tmp[i4 + 2]) * 0.0625
            }
        }
        return (dst, dstW, dstH)
    }

    private static func downsampleMask(_ src: [Float], width: Int, height: Int) -> [Float] {
        let dstW = max(2, (width + 1) / 2)
        let dstH = max(2, (height + 1) / 2)
        var tmp = [Float](repeating: 0, count: dstW * height)

        for y in 0..<height {
            let sRow = y * width
            let dRow = y * dstW
            for dx in 0..<dstW {
                let cx = dx * 2
                let x0 = (cx - 2 + width) % width
                let x1 = (cx - 1 + width) % width
                let x2 = cx % width
                let x3 = (cx + 1) % width
                let x4 = (cx + 2) % width
                tmp[dRow + dx] = (src[sRow + x0] + 4 * src[sRow + x1] + 6 * src[sRow + x2] + 4 * src[sRow + x3] + src[sRow + x4]) * 0.0625
            }
        }

        var dst = [Float](repeating: 0, count: dstW * dstH)
        for dy in 0..<dstH {
            let cy = dy * 2
            let y0 = max(0, min(height - 1, cy - 2)) * dstW
            let y1 = max(0, min(height - 1, cy - 1)) * dstW
            let y2 = max(0, min(height - 1, cy))     * dstW
            let y3 = max(0, min(height - 1, cy + 1)) * dstW
            let y4 = max(0, min(height - 1, cy + 2)) * dstW
            let dRow = dy * dstW
            for dx in 0..<dstW {
                dst[dRow + dx] = (tmp[y0 + dx] + 4 * tmp[y1 + dx] + 6 * tmp[y2 + dx] + 4 * tmp[y3 + dx] + tmp[y4 + dx]) * 0.0625
            }
        }
        return dst
    }

    private static func upsampleRGB(_ src: [Float], srcW: Int, srcH: Int, dstW: Int, dstH: Int) -> [Float] {
        var dst = [Float](repeating: 0, count: dstW * dstH * 3)
        let scaleX = Float(srcW) / Float(dstW)
        let scaleY = Float(srcH) / Float(dstH)

        for y in 0..<dstH {
            let fy = max(0, min(Float(srcH - 1), (Float(y) + 0.5) * scaleY - 0.5))
            let y0 = Int(fy)
            let y1 = min(srcH - 1, y0 + 1)
            let ty = fy - Float(y0)
            let row0 = y0 * srcW
            let row1 = y1 * srcW
            let dRow = y * dstW

            for x in 0..<dstW {
                var fx = (Float(x) + 0.5) * scaleX - 0.5
                if fx < 0 { fx += Float(srcW) }
                let x0 = Int(fx) % srcW
                let x1 = (x0 + 1) % srcW
                let tx = fx - floor(fx)

                let i00 = (row0 + x0) * 3, i10 = (row0 + x1) * 3
                let i01 = (row1 + x0) * 3, i11 = (row1 + x1) * 3
                let w00 = (1 - tx) * (1 - ty), w10 = tx * (1 - ty)
                let w01 = (1 - tx) * ty,       w11 = tx * ty
                let o = (dRow + x) * 3

                dst[o]     = src[i00] * w00 + src[i10] * w10 + src[i01] * w01 + src[i11] * w11
                dst[o + 1] = src[i00 + 1] * w00 + src[i10 + 1] * w10 + src[i01 + 1] * w01 + src[i11 + 1] * w11
                dst[o + 2] = src[i00 + 2] * w00 + src[i10 + 2] * w10 + src[i01 + 2] * w01 + src[i11 + 2] * w11
            }
        }
        return dst
    }
}
