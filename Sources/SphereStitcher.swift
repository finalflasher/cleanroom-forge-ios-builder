import Foundation
import UIKit
import CoreImage
import Vision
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
        /// Residual inverse perspective warp in normalized equirectangular [0..1] coords
        /// computed by Apple Vision GPU/ANE Homographic Registration!
        var invWarpUV: simd_float3x3 = matrix_identity_float3x3
    }

    private struct PyramidLevel {
        let width: Int
        let height: Int
        var rgb: [Float]
        var weight: [Float]
    }

    /// 4-Stage Apple Vision GPU/ANE + Energy-Minimizing Optimal Seam + Linear-EDR Multi-Band Stitcher (v4.0):
    /// 1) Apple Vision VNHomographicImageRegistrationRequest (8-DoF GPU/ANE sub-pixel alignment + parallax warp)
    /// 2) Linear RGB Exposure & Vignette Gain Compensation
    /// 3) Energy-Minimizing Optimal Seam Carving (bends seams around doorframes/edges into smooth regions)
    /// 4) Normalized-Convolution 3-Level Narrow-Band Laplacian Pyramid Blending in Linear Float32 EDR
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
            // STAGE 1: Apple Vision GPU/ANE Homographic Registration (8-DoF Parallax Fix)
            // =========================================================================
            await MainActor.run { progress(0.05, "1/4 Vision AI homography alignment…") }
            if prepared.count >= 2 {
                alignWithAppleVision(&prepared, centerYaw: centerYaw) { p in
                    Task { @MainActor in progress(0.05 + p * 0.22, "1/4 Vision AI homography alignment…") }
                }
            }

            // =========================================================================
            // STAGE 2: Linear RGB Exposure & White-Balance Gain Compensation
            // =========================================================================
            await MainActor.run { progress(0.28, "2/4 Matching HDR exposure…") }
            if prepared.count >= 2 {
                computeGainCompensation(&prepared, centerYaw: centerYaw)
            }

            // =========================================================================
            // STAGE 3: Energy-Minimizing Optimal Seam Carving (Graph-Cut Style)
            // =========================================================================
            await MainActor.run { progress(0.34, "3/4 Carving optimal seams…") }

            let outW = outputWidth
            let outH = outputHeight
            let totalPixels = outW * outH

            // Solve optimal minimum-error seams on a fast 512x256 grid, then project to full res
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
                    progress(pct, "4/4 Multi-band EDR blend (\(shotIdx + 1)/\(prepared.count))…")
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

    // MARK: - Unified Equirectangular Shot Sampler (Applies Apple Vision Residual Homography!)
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
        // Apply Vision inverse homography in normalized UV space
        let p = s.invWarpUV * SIMD3<Float>(u, v, 1.0)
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

    // MARK: - Stage 1: Apple Vision GPU/ANE Homographic Registration
    private static func alignWithAppleVision(
        _ shots: inout [PreparedShot],
        centerYaw: Float,
        onStep: (Double) -> Void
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
                        // Log-compressed perceptual grayscale for exposure-robust Vision matching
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

        func makeGrayCIImage(from buf: [UInt8], x0: Int, y0: Int, pw: Int, ph: Int) -> CIImage? {
            var rgba = [UInt8](repeating: 255, count: pw * ph * 4)
            for py in 0..<ph {
                // Vision / CoreImage uses bottom-left origin, so flip Y for clean pixel coordinate match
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

        splatIntoRef(shots[0])

        for i in 1..<shots.count {
            onStep(Double(i) / Double(shots.count))
            let (shotGray, shotValid, sMinX, sMaxX, sMinY, sMaxY) = renderShotToGray(shots[i])

            // Find overlap bounding box (skip if wraps across x=0/W boundary)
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

                if overlapPixels > 400 && pw >= 32 && ph >= 32,
                   let refCI = makeGrayCIImage(from: refGray, x0: oMinX, y0: oMinY, pw: pw, ph: ph),
                   let curCI = makeGrayCIImage(from: shotGray, x0: oMinX, y0: oMinY, pw: pw, ph: ph) {

                    // Try Apple Vision GPU/ANE 8-DoF Homographic Registration first!
                    let homoReq = VNHomographicImageRegistrationRequest(targetedCIImage: refCI)
                    let transReq = VNTranslationalImageRegistrationRequest(targetedCIImage: refCI)
                    let handler = VNImageRequestHandler(ciImage: curCI, options: [:])
                    try? handler.perform([homoReq, transReq])

                    var appliedWarp = false

                    if let obs = homoReq.results?.first as? VNImageHomographicAlignmentObservation {
                        let H_pix = obs.warpTransform // maps cur patch bottom-left pixels -> ref patch bottom-left pixels
                        // Validate homography stability on all 4 corners of the patch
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
                            let dx = (tc.x / tc.z) - c.x
                            let dy = (tc.y / tc.z) - c.y
                            maxDisp = max(maxDisp, hypot(dx, dy))
                        }

                        // Accept clean homography if corner shift is realistic (<= 11% of canvas height, ~20 degrees max)
                        if validH && maxDisp > 0.25 && maxDisp < Float(H) * 0.11 {
                            // Convert bottom-left patch pixel H -> top-left normalized equirectangular UV invWarpUV!
                            // Mapping top-left UV (u, v) -> patch bottom-left pixel (px, py):
                            //   px = u * W - oMinX
                            //   py = (oMinY + ph - 1) - v * H
                            let uvToPatch = simd_float3x3(rows: [
                                SIMD3<Float>(Float(W), 0, -Float(oMinX)),
                                SIMD3<Float>(0, -Float(H), Float(oMinY + ph - 1)),
                                SIMD3<Float>(0, 0, 1)
                            ])
                            let patchToUV = uvToPatch.inverse
                            let invH_pix = H_pix.inverse
                            shots[i].invWarpUV = patchToUV * invH_pix * uvToPatch
                            appliedWarp = true
                        }
                    }

                    // Fallback to Apple Vision Translational alignment if homography had too few corners
                    if !appliedWarp, let tObs = transReq.results?.first as? VNImageTranslationAlignmentObservation {
                        let t = tObs.alignmentTransform
                        let disp = hypot(Float(t.tx), Float(t.ty))
                        if disp > 0.25 && disp < Float(H) * 0.10 {
                            let du = -Float(t.tx) / Float(W)
                            let dv = Float(t.ty) / Float(H) // flip Y back from bottom-left to top-left
                            shots[i].invWarpUV = simd_float3x3(rows: [
                                SIMD3<Float>(1, 0, du),
                                SIMD3<Float>(0, 1, dv),
                                SIMD3<Float>(0, 0, 1)
                            ])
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
                            guard let (cr, cg, cb) = sampleShot(s, src: src, bw: bw, bh: bh, u: u, v: v, centerYaw: centerYaw) else { continue }
                            let lum = 0.2126 * cr + 0.7152 * cg + 0.0722 * cb
                            if lum > 0.03 && lum < 0.85 {
                                sumRefR += refR[idx]; sumRefG += refG[idx]; sumRefB += refB[idx]
                                sumCurR += cr; sumCurG += cg; sumCurB += cb
                                hits += 1
                            }
                        }
                    }
                }
                if hits >= 20 {
                    let gR = max(0.75, min(1.35, sumRefR / max(0.001, sumCurR)))
                    let gG = max(0.75, min(1.35, sumRefG / max(0.001, sumCurG)))
                    let gB = max(0.75, min(1.35, sumRefB / max(0.001, sumCurB)))
                    shots[i].gainR = 0.18 + 0.82 * gR
                    shots[i].gainG = 0.18 + 0.82 * gG
                    shots[i].gainB = 0.18 + 0.82 * gB
                }
            }

            let updated = shots[i]
            updated.buffer.rgb.withUnsafeBufferPointer { src in
                for y in 0..<ch {
                    let v = (Float(y) + 0.5) * invH
                    let row = y * cw
                    for x in 0..<cw {
                        let idx = row + x
                        if refValid[idx] { continue }
                        let u = (Float(x) + 0.5) * invW
                        guard let (cr, cg, cb) = sampleShot(updated, src: src, bw: bw, bh: bh, u: u, v: v, centerYaw: centerYaw) else { continue }
                        refR[idx] = cr; refG[idx] = cg; refB[idx] = cb
                        refValid[idx] = true
                    }
                }
            }
        }
    }

    // MARK: - Stage 3: Energy-Minimizing Optimal Seam Carving (Photometric Potts Relaxation)
    private static func computeOptimalSeamMap(
        prepared: [PreparedShot],
        centerYaw: Float,
        seamW: Int,
        seamH: Int
    ) -> [Int16] {
        let count = seamW * seamH
        let invW = 1.0 / Float(seamW), invH = 1.0 / Float(seamH)

        // Store top-2 candidate shots per pixel along with their perceptual color & center-trust score
        var best1 = [Int16](repeating: -1, count: count)
        var best2 = [Int16](repeating: -1, count: count)
        var score1 = [Float](repeating: -1, count: count)
        var score2 = [Float](repeating: -1, count: count)
        var col1 = [SIMD3<Float>](repeating: .zero, count: count)
        var col2 = [SIMD3<Float>](repeating: .zero, count: count)

        for i in 0..<prepared.count {
            let s = prepared[i]
            let bw = s.buffer.width, bh = s.buffer.height
            let idx16 = Int16(i)

            s.buffer.rgb.withUnsafeBufferPointer { src in
                for y in 0..<seamH {
                    let v = (Float(y) + 0.5) * invH
                    let row = y * seamW
                    for x in 0..<seamW {
                        let u = (Float(x) + 0.5) * invW
                        guard let (r, g, b) = sampleShot(s, src: src, bw: bw, bh: bh, u: u, v: v, centerYaw: centerYaw) else { continue }

                        // Approximate center-trust score from dot(ray, forward)
                        let yaw = centerYaw + (u - 0.5) * 2.0 * Float.pi
                        let pitch = Float.pi * 0.5 - v * Float.pi
                        let cp = cos(pitch)
                        let ray = SIMD3<Float>(sin(yaw) * cp, cos(yaw) * cp, sin(pitch))
                        let score = max(0.01, simd_dot(ray, s.basis.forward))
                        let col = SIMD3<Float>(logf(1 + r), logf(1 + g), logf(1 + b))
                        let p = row + x

                        if score > score1[p] {
                            best2[p] = best1[p]; score2[p] = score1[p]; col2[p] = col1[p]
                            best1[p] = idx16;    score1[p] = score;     col1[p] = col
                        } else if score > score2[p] {
                            best2[p] = idx16;    score2[p] = score;     col2[p] = col
                        }
                    }
                }
            }
        }

        // Start with center-trust Voronoi labels, then run 5 passes of minimum-error seam relaxation!
        // Where a pixel has 2 overlapping shots, pick the label that minimizes seam jump with neighbors.
        var owner = best1
        var nextOwner = owner

        func colorOf(pixel p: Int, label: Int16) -> SIMD3<Float>? {
            if best1[p] == label { return col1[p] }
            if best2[p] == label { return col2[p] }
            return nil
        }

        for _ in 0..<5 {
            for y in 1..<(seamH - 1) {
                let row = y * seamW
                for x in 0..<seamW {
                    let p = row + x
                    let l1 = best1[p], l2 = best2[p]
                    guard l1 >= 0 && l2 >= 0 else { continue }

                    let xm = (x == 0) ? (seamW - 1) : (x - 1)
                    let xp = (x == seamW - 1) ? 0 : (x + 1)
                    let neighbors = [row + xm, row + xp, (y - 1) * seamW + x, (y + 1) * seamW + x]

                    var cost1: Float = (1.0 - score1[p]) * 0.15
                    var cost2: Float = (1.0 - score2[p]) * 0.15

                    for n in neighbors {
                        let nl = owner[n]
                        guard nl >= 0 else { continue }
                        if nl != l1 {
                            let cN = colorOf(pixel: n, label: nl) ?? col1[n]
                            cost1 += 0.08 + simd_length(col1[p] - cN) * 2.5
                        }
                        if nl != l2 {
                            let cN = colorOf(pixel: n, label: nl) ?? col1[n]
                            cost2 += 0.08 + simd_length(col2[p] - cN) * 2.5
                        }
                    }
                    nextOwner[p] = (cost2 < cost1) ? l2 : l1
                }
            }
            owner = nextOwner
        }
        return owner
    }

    // MARK: - Normalized-Convolution Pyramid Helpers

    private static func downsampleNormalizedRGB(_ src: [Float], valid: [Float], width: Int, height: Int) -> ([Float], [Float], Int, Int) {
        let dstW = max(2, (width + 1) / 2)
        let dstH = max(2, (height + 1) / 2)
        var tmpRGB = [Float](repeating: 0, count: dstW * height * 3)
        var tmpW = [Float](repeating: 0, count: dstW * height)
        let k: [Float] = [1, 4, 6, 4, 1]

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
