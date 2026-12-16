import Foundation
import UIKit
import simd

enum SphereStitcher {
    private struct PreparedShot {
        let buffer: HDRBuffer
        let edgeMap: [Float] // Precomputed Sobel edge-magnitude map for sub-degree structural alignment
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
        var rgb: [Float]    // width * height * 3
        var weight: [Float] // width * height
    }

    /// 4-Stage Pro Seamless Linear-HDR Stitcher (v3.0):
    /// 1) 3-DoF (Yaw, Pitch, Roll) Edge-Gradient + Log-Luminance Alignment (locks walls, doors & horizons)
    /// 2) Per-Channel Linear RGB Exposure & Optical Vignette Gain Compensation
    /// 3) Sharp Center-Trust Voronoi Seam Partitioning
    /// 4) Normalized-Convolution 3-Level Narrow-Band Laplacian Pyramid Blending in Linear Float32 EDR
    ///    (eliminates wide blurry smear & dark border bleed while keeping seams invisible!)
    static func stitch(
        shots: [CapturedShot],
        outputWidth: Int,
        outputHeight: Int,
        progress: @escaping (Double, String) -> Void
    ) async -> StitchedResult? {
        guard !shots.isEmpty else { return nil }

        return await Task.detached(priority: .userInitiated) {
            let isEDR = shots.contains(where: { $0.hdrBuffer.isEDR })

            await MainActor.run { progress(0.03, "1/4 Extracting edge features…") }
            var prepared: [PreparedShot] = shots.map { s in
                PreparedShot(
                    buffer: s.hdrBuffer,
                    edgeMap: computeEdgeMap(s.hdrBuffer),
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
            // STAGE 1: 3-DoF (Yaw, Pitch, Roll) Edge-Guided Photometric Registration
            // =========================================================================
            await MainActor.run { progress(0.06, "1/4 Aligning edges (3-DoF)…") }
            if prepared.count >= 2 {
                refineAlignment3DoF(&prepared, centerYaw: centerYaw) { p in
                    Task { @MainActor in progress(0.06 + p * 0.18, "1/4 Aligning edges (3-DoF)…") }
                }
            }

            // =========================================================================
            // STAGE 2: Linear RGB Exposure & White-Balance Gain Compensation
            // =========================================================================
            await MainActor.run { progress(0.26, "2/4 Matching HDR exposure…") }
            if prepared.count >= 2 {
                computeGainCompensation(&prepared, centerYaw: centerYaw)
            }

            // =========================================================================
            // STAGE 3: Optimal Center-Trust Voronoi Seam Map & Bounding Box
            // =========================================================================
            await MainActor.run { progress(0.32, "3/4 Computing optimal seams…") }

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

                        let distSq = nx * nx + ny * ny
                        let score = max(0.0001, (1.0 - nx * nx) * (1.0 - ny * ny) / (1.0 + distSq * 0.8))
                        if score > bestVal {
                            bestVal = score
                            bestIdx = Int16(i)
                        }
                    }

                    if bestIdx >= 0 {
                        ownerMap[rowIdx + x] = bestIdx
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
            // STAGE 4: Normalized-Convolution 3-Level Narrow-Band Multi-Band Pyramid
            // (Zero dark border bleed + zero wide blurry smear + seamless transitions!)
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
                let pct = 0.36 + 0.50 * (Double(shotIdx) / Double(max(1, prepared.count)))
                await MainActor.run {
                    progress(pct, "4/4 Seamless HDR blend (\(shotIdx + 1)/\(prepared.count))…")
                }

                let s = prepared[shotIdx]
                let bw = s.buffer.width
                let bh = s.buffer.height
                let targetOwner = Int16(shotIdx)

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

                            let vig: Float = 1.0 + 0.10 * (nx * nx + ny * ny)
                            let pr = (src[i00] * w00 + src[i10] * w10 + src[i01] * w01 + src[i11] * w11) * s.gainR * vig
                            let pg = (src[i00 + 1] * w00 + src[i10 + 1] * w10 + src[i01 + 1] * w01 + src[i11 + 1] * w11) * s.gainG * vig
                            let pb = (src[i00 + 2] * w00 + src[i10 + 2] * w10 + src[i01 + 2] * w01 + src[i11 + 2] * w11) * s.gainB * vig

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

                // Normalized-Convolution Pyramid: every downsample divides by blurred validity mask
                // so invalid black regions NEVER bleed into seams!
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
                            // Only contribute where this shot has valid image data!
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

            await MainActor.run { progress(0.88, "Reconstructing HDR sphere…") }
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

    // MARK: - Precompute Sobel Edge Magnitude Map (for exposure-invariant structural alignment)
    private static func computeEdgeMap(_ buf: HDRBuffer) -> [Float] {
        let w = buf.width, h = buf.height
        let count = w * h
        var lum = [Float](repeating: 0, count: count)
        buf.rgb.withUnsafeBufferPointer { src in
            for i in 0..<count {
                let o = i * 3
                lum[i] = logf(1.0 + 0.2126 * src[o] + 0.7152 * src[o + 1] + 0.0722 * src[o + 2])
            }
        }
        var edges = [Float](repeating: 0, count: count)
        for y in 1..<(h - 1) {
            let rm = (y - 1) * w, r0 = y * w, rp = (y + 1) * w
            for x in 1..<(w - 1) {
                let gx = -lum[rm + x - 1] + lum[rm + x + 1]
                         - 2 * lum[r0 + x - 1] + 2 * lum[r0 + x + 1]
                         - lum[rp + x - 1] + lum[rp + x + 1]
                let gy = -lum[rm + x - 1] - 2 * lum[rm + x] - lum[rm + x + 1]
                         + lum[rp + x - 1] + 2 * lum[rp + x] + lum[rp + x + 1]
                edges[r0 + x] = sqrt(gx * gx + gy * gy)
            }
        }
        return edges
    }

    // MARK: - Stage 1: 3-DoF (Yaw, Pitch, Roll) Edge-Gradient + Luminance Registration
    private static func refineAlignment3DoF(
        _ shots: inout [PreparedShot],
        centerYaw: Float,
        onStep: (Double) -> Void
    ) {
        let cw = 480, ch = 240
        let count = cw * ch
        var canvasLum = [Float](repeating: 0, count: count)
        var canvasEdge = [Float](repeating: 0, count: count)
        var canvasValid = [Bool](repeating: false, count: count)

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
                    let pIdx = sy * bw + sx
                    let o = pIdx * 3
                    let lum = logf(1.0 + 0.2126 * src[o] + 0.7152 * src[o + 1] + 0.0722 * src[o + 2])
                    let edg = s.edgeMap[pIdx]
                    if !canvasValid[idx] {
                        canvasLum[idx] = lum
                        canvasEdge[idx] = edg
                        canvasValid[idx] = true
                    } else {
                        canvasLum[idx] = 0.5 * (canvasLum[idx] + lum)
                        canvasEdge[idx] = 0.5 * (canvasEdge[idx] + edg)
                    }
                }
            }
        }

        splatShot(shots[0])

        for i in 1..<shots.count {
            onStep(Double(i) / Double(shots.count))
            let s = shots[i]
            let bw = s.buffer.width, bh = s.buffer.height

            var overlapIndices: [Int] = []
            overlapIndices.reserveCapacity(1800)
            let f0 = s.basis.forward
            for idx in stride(from: 0, to: count, by: 2) {
                if !canvasValid[idx] { continue }
                let cz = rayX[idx] * f0.x + rayY[idx] * f0.y + rayZ[idx] * f0.z
                if cz > 0.30 { overlapIndices.append(idx) }
            }

            if overlapIndices.count >= 50 {
                func evalError(dYaw: Float, dPitch: Float, dRoll: Float) -> Float {
                    let testBasis = s.basis.adjusted(deltaYaw: dYaw, deltaPitch: dPitch, deltaRoll: dRoll)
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
                            let pIdx = sy * bw + sx
                            let o = pIdx * 3
                            let lum = logf(1.0 + 0.2126 * src[o] + 0.7152 * src[o + 1] + 0.0722 * src[o + 2])
                            let edg = s.edgeMap[pIdx]
                            // Weighted structural edge + luminance error (locks doorframes & wall lines!)
                            err += abs(lum - canvasLum[idx]) + 2.2 * abs(edg - canvasEdge[idx])
                            hits += 1
                        }
                    }
                    guard hits >= 30 else { return 999.0 }
                    return err / Float(hits)
                }

                let deg2rad = Float.pi / 180.0
                var bestY: Float = 0, bestP: Float = 0, bestR: Float = 0
                var bestErr = evalError(dYaw: 0, dPitch: 0, dRoll: 0)

                // Coarse Yaw/Pitch search (±4.0° in 0.8° steps)
                for dy in stride(from: Float(-4.0), through: 4.0, by: 0.8) {
                    for dp in stride(from: Float(-4.0), through: 4.0, by: 0.8) {
                        let e = evalError(dYaw: dy * deg2rad, dPitch: dp * deg2rad, dRoll: 0)
                        if e < bestErr {
                            bestErr = e; bestY = dy * deg2rad; bestP = dp * deg2rad
                        }
                    }
                }
                // Roll search (±2.0° in 0.5° steps)
                for dr in stride(from: Float(-2.0), through: 2.0, by: 0.5) {
                    let e = evalError(dYaw: bestY, dPitch: bestP, dRoll: dr * deg2rad)
                    if e < bestErr {
                        bestErr = e; bestR = dr * deg2rad
                    }
                }
                // Fine 3-DoF refinement (±0.6° in 0.2° steps)
                let baseY = bestY, baseP = bestP, baseR = bestR
                for dy in stride(from: Float(-0.6), through: 0.6, by: 0.2) {
                    for dp in stride(from: Float(-0.6), through: 0.6, by: 0.2) {
                        let e = evalError(dYaw: baseY + dy * deg2rad, dPitch: baseP + dp * deg2rad, dRoll: baseR)
                        if e < bestErr {
                            bestErr = e; bestY = baseY + dy * deg2rad; bestP = baseP + dp * deg2rad
                        }
                    }
                }
                shots[i].basis = s.basis.adjusted(deltaYaw: bestY, deltaPitch: bestP, deltaRoll: bestR)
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
                    shots[i].gainR = 0.20 + 0.80 * gR
                    shots[i].gainG = 0.20 + 0.80 * gG
                    shots[i].gainB = 0.20 + 0.80 * gB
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

    // MARK: - Normalized-Convolution Pyramid Helpers (Zero Black Bleed!)

    private static func downsampleNormalizedRGB(_ src: [Float], valid: [Float], width: Int, height: Int) -> ([Float], [Float], Int, Int) {
        let dstW = max(2, (width + 1) / 2)
        let dstH = max(2, (height + 1) / 2)
        var tmpRGB = [Float](repeating: 0, count: dstW * height * 3)
        var tmpW = [Float](repeating: 0, count: dstW * height)
        let k: [Float] = [1, 4, 6, 4, 1]

        // Horizontal pass with 360° wrap + validity weighting
        for y in 0..<height {
            let sRow = y * width
            let dRow = y * dstW
            for dx in 0..<dstW {
                let cx = dx * 2
                let xs = [
                    (cx - 2 + width) % width,
                    (cx - 1 + width) % width,
                    cx % width,
                    (cx + 1) % width,
                    (cx + 2) % width
                ]
                var sr: Float = 0, sg: Float = 0, sb: Float = 0, sw: Float = 0
                for j in 0..<5 {
                    let p = sRow + xs[j]
                    let w = k[j] * valid[p]
                    if w > 0 {
                        let o = p * 3
                        sr += src[o] * w; sg += src[o + 1] * w; sb += src[o + 2] * w
                        sw += w
                    }
                }
                let dp = dRow + dx
                if sw > 0.0001 {
                    let inv = 1.0 / sw
                    let o = dp * 3
                    tmpRGB[o] = sr * inv; tmpRGB[o + 1] = sg * inv; tmpRGB[o + 2] = sb * inv
                    tmpW[dp] = min(1.0, sw * 0.0625)
                }
            }
        }

        // Vertical pass with validity weighting
        var dstRGB = [Float](repeating: 0, count: dstW * dstH * 3)
        var dstValid = [Float](repeating: 0, count: dstW * dstH)
        for dy in 0..<dstH {
            let cy = dy * 2
            let ys = [
                max(0, min(height - 1, cy - 2)) * dstW,
                max(0, min(height - 1, cy - 1)) * dstW,
                max(0, min(height - 1, cy))     * dstW,
                max(0, min(height - 1, cy + 1)) * dstW,
                max(0, min(height - 1, cy + 2)) * dstW
            ]
            let dRow = dy * dstW
            for dx in 0..<dstW {
                var sr: Float = 0, sg: Float = 0, sb: Float = 0, sw: Float = 0
                for j in 0..<5 {
                    let p = ys[j] + dx
                    let w = k[j] * tmpW[p]
                    if w > 0 {
                        let o = p * 3
                        sr += tmpRGB[o] * w; sg += tmpRGB[o + 1] * w; sb += tmpRGB[o + 2] * w
                        sw += w
                    }
                }
                let dp = dRow + dx
                if sw > 0.0001 {
                    let inv = 1.0 / sw
                    let o = dp * 3
                    dstRGB[o] = sr * inv; dstRGB[o + 1] = sg * inv; dstRGB[o + 2] = sb * inv
                    dstValid[dp] = 1.0
                }
            }
        }
        return (dstRGB, dstValid, dstW, dstH)
    }

    private static func downsampleScalar(_ src: [Float], width: Int, height: Int) -> [Float] {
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
