import Foundation
import UIKit
import CoreImage
import CoreLocation
import ImageIO
import Vision

enum HDRProcessor {
    static let extendedLinearP3 = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!
    static let displayP3 = CGColorSpace(name: CGColorSpace.displayP3)!
    static let hlg2100 = CGColorSpace(name: CGColorSpace.itur_2100_HLG)!

    private static let bgLock = NSLock()
    private static var _isAppBackgrounded: Bool = false

    static var isAppBackgrounded: Bool {
        bgLock.lock()
        defer { bgLock.unlock() }
        return _isAppBackgrounded
    }

    static func setAppBackgrounded(_ bg: Bool) {
        bgLock.lock()
        _isAppBackgrounded = bg
        bgLock.unlock()
    }

    private static let gpuCIContext = CIContext(options: [
        .useSoftwareRenderer: false,
        .workingColorSpace: extendedLinearP3,
        .workingFormat: CIFormat.RGBAh,
        .cacheIntermediates: false
    ])

    private static let cpuCIContext = CIContext(options: [
        .useSoftwareRenderer: true,
        .workingColorSpace: extendedLinearP3,
        .workingFormat: CIFormat.RGBAh,
        .cacheIntermediates: false
    ])

    /// Automatically uses CPU CoreImage renderer when screen is locked/backgrounded (avoids iOS Metal background kill).
    static var ciContext: CIContext {
        isAppBackgrounded ? cpuCIContext : gpuCIContext
    }

    private static let linearToP3LUT: [UInt8] = {
        var table = [UInt8](repeating: 0, count: 4096)
        for i in 0..<4096 {
            let c = Float(i) / 4095.0
            let g: Float = (c <= 0.0031308) ? (12.92 * c) : (1.055 * powf(c, 1.0 / 2.4) - 0.055)
            table[i] = UInt8(max(0, min(255, Int(g * 255.0 + 0.5))))
        }
        return table
    }()

    @inline(__always)
    private static func smoothstep(_ edge0: Float, _ edge1: Float, _ x: Float) -> Float {
        let t = max(0.0, min(1.0, (x - edge0) / max(0.0001, edge1 - edge0)))
        return t * t * (3.0 - 2.0 * t)
    }

    /// Decodes a single captured photo Data into a portrait-oriented Linear Display P3 Float32 HDRBuffer.
    /// When `expandToHDR` is true, Apple's embedded Smart HDR Gain Map is expanded to > 1.0 EDR headroom!
    static func decodeToLinearHDR(data: Data, expandToHDR: Bool, maxDimension: CGFloat = 1400) -> HDRBuffer? {
        let options: [CIImageOption: Any] = [
            .applyOrientationProperty: true,
            .expandToHDR: expandToHDR
        ]
        guard var ci = CIImage(data: data, options: options) else { return nil }

        let extent = ci.extent
        let maxSide = max(extent.width, extent.height)
        if maxSide > maxDimension {
            let scale = maxDimension / maxSide
            ci = ci.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        }

        let normExtent = ci.extent.integral
        let w = Int(normExtent.width)
        let h = Int(normExtent.height)
        guard w > 0, h > 0 else { return nil }

        if normExtent.origin != .zero {
            ci = ci.transformed(by: CGAffineTransform(translationX: -normExtent.origin.x, y: -normExtent.origin.y))
        }

        var rgba = [Float](repeating: 0, count: w * h * 4)
        let rowBytes = w * 4 * MemoryLayout<Float>.size
        rgba.withUnsafeMutableBytes { ptr in
            ciContext.render(
                ci,
                toBitmap: ptr.baseAddress!,
                rowBytes: rowBytes,
                bounds: CGRect(x: 0, y: 0, width: w, height: h),
                format: .RGBAf,
                colorSpace: extendedLinearP3
            )
        }

        var rgb = [Float](repeating: 0, count: w * h * 3)
        var maxVal: Float = 0
        for i in 0..<(w * h) {
            let r = max(0, rgba[i * 4])
            let g = max(0, rgba[i * 4 + 1])
            let b = max(0, rgba[i * 4 + 2])
            rgb[i * 3] = r
            rgb[i * 3 + 1] = g
            rgb[i * 3 + 2] = b
            if r > maxVal { maxVal = r }
            if g > maxVal { maxVal = g }
            if b > maxVal { maxVal = b }
        }

        if expandToHDR && maxVal <= 1.05 {
            liftSpecularHeadroom(&rgb, boost: 1.65)
        }

        return HDRBuffer(width: w, height: h, rgb: rgb, isEDR: expandToHDR)
    }

    /// Night-Mode style outlier-rejected multi-frame burst fusion in Linear Display P3 Float32.
    /// Averages static detail across N aligned burst frames to slash sensor noise while rejecting moving/shaky outliers!
    static func fuseMultiFrameBurst(dataList: [Data], expandToHDR: Bool, maxDimension: CGFloat = 1400) -> HDRBuffer? {
        guard !dataList.isEmpty else { return nil }
        if dataList.count == 1 {
            return decodeToLinearHDR(data: dataList[0], expandToHDR: expandToHDR, maxDimension: maxDimension)
        }

        var decoded: [HDRBuffer] = []
        decoded.reserveCapacity(dataList.count)
        for d in dataList {
            if let b = decodeToLinearHDR(data: d, expandToHDR: expandToHDR, maxDimension: maxDimension) {
                decoded.append(b)
            }
        }
        guard let ref = decoded.first else { return nil }
        if decoded.count == 1 { return ref }

        let w = ref.width
        let h = ref.height
        let count = w * h
        var sumR = [Float](repeating: 0, count: count)
        var sumG = [Float](repeating: 0, count: count)
        var sumB = [Float](repeating: 0, count: count)
        var sumW = [Float](repeating: 0, count: count)

        // Seed with reference frame (weight = 1.0)
        ref.rgb.withUnsafeBufferPointer { rSrc in
            for i in 0..<count {
                let o = i * 3
                sumR[i] = rSrc[o]
                sumG[i] = rSrc[o + 1]
                sumB[i] = rSrc[o + 2]
                sumW[i] = 1.0
            }
        }

        // Accumulate subsequent burst frames with robust Gaussian range weight (prevents ghosting!)
        let invTwoSigmaSq: Float = 1.0 / (2.0 * 0.085 * 0.085)
        for frameIdx in 1..<decoded.count {
            let f = decoded[frameIdx]
            guard f.width == w && f.height == h else { continue }
            ref.rgb.withUnsafeBufferPointer { rSrc in
                f.rgb.withUnsafeBufferPointer { fSrc in
                    for i in 0..<count {
                        let o = i * 3
                        let rr = rSrc[o], rg = rSrc[o + 1], rb = rSrc[o + 2]
                        let fr = fSrc[o], fg = fSrc[o + 1], fb = fSrc[o + 2]
                        let dr = fr - rr
                        let dg = fg - rg
                        let db = fb - rb
                        // Normalize diff by local brightness so highlights aren't over-rejected
                        let scale = max(0.25, 0.2126 * rr + 0.7152 * rg + 0.0722 * rb)
                        let d2 = (dr * dr + dg * dg + db * db) / (3.0 * scale * scale)
                        let wPix = expf(-d2 * invTwoSigmaSq)
                        if wPix > 0.05 {
                            sumR[i] += fr * wPix
                            sumG[i] += fg * wPix
                            sumB[i] += fb * wPix
                            sumW[i] += wPix
                        }
                    }
                }
            }
        }

        var fused = [Float](repeating: 0, count: count * 3)
        for i in 0..<count {
            let invW = 1.0 / max(0.0001, sumW[i])
            fused[i * 3]     = sumR[i] * invW
            fused[i * 3 + 1] = sumG[i] * invW
            fused[i * 3 + 2] = sumB[i] * invW
        }
        return HDRBuffer(width: w, height: h, rgb: fused, isEDR: expandToHDR)
    }

    /// Halo-Free True Radiance HDR Merge of 3 bracketed exposures (-2 EV, 0 EV, +2 EV) in Linear Display P3 Float32!
    /// Fixes indoor bright-bulb dark/orange halo rings via:
    /// 1) Empirical per-channel exposure ratio calibration against the 0 EV base frame on well-exposed midtones
    /// 2) C1 smoothstep + Gaussian channel-max weighting (zero hard luminance step discontinuities)
    static func mergeBracketToLinearHDR(dataList: [Data], evBiases: [Float], maxDimension: CGFloat = 1400) -> HDRBuffer? {
        guard dataList.count == evBiases.count, !dataList.isEmpty else { return nil }
        if dataList.count == 1 {
            return decodeToLinearHDR(data: dataList[0], expandToHDR: true, maxDimension: maxDimension)
        }

        var decoded: [(buf: HDRBuffer, ev: Float)] = []
        for (idx, d) in dataList.enumerated() {
            if let buf = decodeToLinearHDR(data: d, expandToHDR: false, maxDimension: maxDimension) {
                decoded.append((buf, evBiases[idx]))
            }
        }
        guard !decoded.isEmpty else { return nil }
        if decoded.count == 1 {
            var b = decoded[0].buf
            liftSpecularHeadroom(&b.rgb, boost: 1.8)
            return HDRBuffer(width: b.width, height: b.height, rgb: b.rgb, isEDR: true)
        }

        // Identify the 0 EV base frame (closest to ev == 0)
        let baseIdx = decoded.enumerated().min(by: { abs($0.element.ev) < abs($1.element.ev) })?.offset ?? 0
        let baseBuf = decoded[baseIdx].buf
        let w = baseBuf.width
        let h = baseBuf.height
        let count = w * h

        // Fast sub-pixel translational alignment of handheld brackets (-2 EV / +2 EV) to 0 EV base via Vision
        // Eliminates handheld micro-shake ghosting & color-fringed dark TV blotches before HDR fusion!
        func makeLumaCGImage(_ buf: HDRBuffer) -> CGImage? {
            let bw = buf.width, bh = buf.height
            var bytes = [UInt8](repeating: 0, count: bw * bh)
            buf.rgb.withUnsafeBufferPointer { src in
                for i in 0..<(bw * bh) {
                    let o = i * 3
                    let lum = max(0, min(1, 0.2126 * src[o] + 0.7152 * src[o + 1] + 0.0722 * src[o + 2]))
                    bytes[i] = UInt8(min(255, max(0, Int(powf(lum, 1.0 / 2.2) * 255.0))))
                }
            }
            let cs = CGColorSpaceCreateDeviceGray()
            guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
            return CGImage(width: bw, height: bh, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: bw,
                           space: cs, bitmapInfo: CGBitmapInfo(rawValue: 0), provider: provider,
                           decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        }

        let baseCG = makeLumaCGImage(baseBuf)
        var alignedBuffers: [HDRBuffer] = decoded.map { $0.buf }
        if let refCG = baseCG {
            let maxShift = Float(max(w, h)) * 0.04
            for (idx, entry) in decoded.enumerated() where idx != baseIdx && entry.buf.width == w && entry.buf.height == h {
                guard let curCG = makeLumaCGImage(entry.buf) else { continue }
                let req = VNTranslationalImageRegistrationRequest(targetedCGImage: refCG, options: [:])
                let handler = VNImageRequestHandler(cgImage: curCG, options: [:])
                if (try? handler.perform([req])) != nil,
                   let obs = req.results?.first as? VNImageTranslationAlignmentObservation {
                    let tx = Float(obs.alignmentTransform.tx)
                    // Vision origin is bottom-left; flip ty for top-left pixel buffer
                    let ty = -Float(obs.alignmentTransform.ty)
                    let mag = hypotf(tx, ty)
                    if mag > 0.25 && mag < maxShift {
                        var shifted = [Float](repeating: 0, count: count * 3)
                        entry.buf.rgb.withUnsafeBufferPointer { src in
                            for y in 0..<h {
                                let sy = min(Float(h - 1), max(0, Float(y) - ty))
                                let y0 = Int(sy), y1 = min(h - 1, y0 + 1)
                                let fy = sy - Float(y0)
                                let row0 = y0 * w, row1 = y1 * w
                                for x in 0..<w {
                                    let sx = min(Float(w - 1), max(0, Float(x) - tx))
                                    let x0 = Int(sx), x1 = min(w - 1, x0 + 1)
                                    let fx = sx - Float(x0)
                                    let w00 = (1 - fx) * (1 - fy), w10 = fx * (1 - fy)
                                    let w01 = (1 - fx) * fy,       w11 = fx * fy
                                    let o00 = (row0 + x0) * 3, o10 = (row0 + x1) * 3
                                    let o01 = (row1 + x0) * 3, o11 = (row1 + x1) * 3
                                    let dstO = (y * w + x) * 3
                                    shifted[dstO]     = src[o00] * w00 + src[o10] * w10 + src[o01] * w01 + src[o11] * w11
                                    shifted[dstO + 1] = src[o00 + 1] * w00 + src[o10 + 1] * w10 + src[o01 + 1] * w01 + src[o11 + 1] * w11
                                    shifted[dstO + 2] = src[o00 + 2] * w00 + src[o10 + 2] * w10 + src[o01 + 2] * w01 + src[o11 + 2] * w11
                                }
                            }
                        }
                        alignedBuffers[idx] = HDRBuffer(width: w, height: h, rgb: shifted, isEDR: entry.buf.isEDR)
                    }
                }
            }
        }

        // Single scalar luminance exposure calibration (NO independent R/G/B gain skew -> ZERO purple/orange TV blotches!)
        var scalarGains: [Float] = []
        for (idx, entry) in decoded.enumerated() {
            let nominal = powf(2.0, -entry.ev)
            let curBuf = alignedBuffers[idx]
            if idx == baseIdx || curBuf.width != w || curBuf.height != h {
                scalarGains.append(nominal)
                continue
            }

            var sumBaseLum: Double = 0, sumCurLum: Double = 0
            var validSamples = 0

            let strideStep = max(1, count / 16000)
            baseBuf.rgb.withUnsafeBufferPointer { bSrc in
                curBuf.rgb.withUnsafeBufferPointer { cSrc in
                    var i = 0
                    while i < count {
                        let o = i * 3
                        let br = bSrc[o], bg = bSrc[o + 1], bb = bSrc[o + 2]
                        let cr = cSrc[o], cg = cSrc[o + 1], cb = cSrc[o + 2]
                        let bMax = max(br, max(bg, bb)), bMin = min(br, min(bg, bb))
                        let cMax = max(cr, max(cg, cb)), cMin = min(cr, min(cg, cb))

                        if bMin > 0.05 && bMax < 0.78 && cMin > 0.04 && cMax < 0.78 {
                            sumBaseLum += Double(0.2126 * br + 0.7152 * bg + 0.0722 * bb)
                            sumCurLum  += Double(0.2126 * cr + 0.7152 * cg + 0.0722 * cb)
                            validSamples += 1
                        }
                        i += strideStep
                    }
                }
            }

            if validSamples >= 120 && sumCurLum > 1.0 {
                let rawG = Float(sumBaseLum / sumCurLum)
                scalarGains.append(min(nominal * 1.45, max(nominal * 0.55, rawG)))
            } else {
                scalarGains.append(nominal)
            }
        }

        // Precompute 0 EV base pixel peak map so -2 EV highlight recovery is strictly gated on 0 EV clipping
        // (guarantees overlapping weights in [0.68..0.96] -> mathematically ZERO grey holes / dead zones around lamps!)
        var basePeakMap = [Float](repeating: 0, count: count)
        baseBuf.rgb.withUnsafeBufferPointer { bsrc in
            for i in 0..<count {
                let o = i * 3
                basePeakMap[i] = max(bsrc[o], max(bsrc[o + 1], bsrc[o + 2]))
            }
        }

        var sumR = [Float](repeating: 0, count: count)
        var sumG = [Float](repeating: 0, count: count)
        var sumB = [Float](repeating: 0, count: count)
        var sumW = [Float](repeating: 0, count: count)
        var darkActiveCount = 0

        for (idx, entry) in decoded.enumerated() {
            let curBuf = alignedBuffers[idx]
            guard curBuf.width == w && curBuf.height == h else { continue }
            let ev = entry.ev
            let g = scalarGains[idx]

            curBuf.rgb.withUnsafeBufferPointer { src in
                basePeakMap.withUnsafeBufferPointer { bp in
                    for i in 0..<count {
                        let o = i * 3
                        let r = src[o]
                        let gg = src[o + 1]
                        let b = src[o + 2]
                        let peak = max(r, max(gg, b))
                        let basePeak = bp[i]

                        let wHat: Float
                        if ev < -0.5 {
                            // Dark (-2 EV) shot: activates ONLY where 0 EV is bright/clipping (basePeak > 0.68)
                            let gate = smoothstep(0.68, 0.92, basePeak)
                            let darkValid = smoothstep(0.08, 0.24, peak)
                            wHat = gate * darkValid * 1.6
                            if wHat > 0.15 { darkActiveCount += 1 }
                        } else if ev > 0.5 {
                            // Bright (+2 EV) shot: clean shadow lift where 0 EV is dark (basePeak < 0.42)
                            let shadowGate = 1.0 - smoothstep(0.14, 0.42, basePeak)
                            let notClipped = 1.0 - smoothstep(0.55, 0.85, peak)
                            wHat = 0.0005 + 0.90 * shadowGate * notClipped
                        } else {
                            // Base (0 EV) shot: rock-solid anchor everywhere; smoothly hands off to -2 EV only at [0.78..0.97]
                            let highlightRoll = 1.0 - 0.96 * smoothstep(0.78, 0.97, basePeak)
                            wHat = 0.04 + 0.96 * highlightRoll
                        }

                        sumR[i] += (r * g) * wHat
                        sumG[i] += (gg * g) * wHat
                        sumB[i] += (b * g) * wHat
                        sumW[i] += wHat
                    }
                }
            }
        }

        var merged = [Float](repeating: 0, count: count * 3)
        var maxLin: Float = 0
        var aboveOneCount = 0
        for i in 0..<count {
            let invW = 1.0 / max(0.0001, sumW[i])
            let mr = min(6.0, max(0.0, sumR[i] * invW))
            let mg = min(6.0, max(0.0, sumG[i] * invW))
            let mb = min(6.0, max(0.0, sumB[i] * invW))
            merged[i * 3]     = mr
            merged[i * 3 + 1] = mg
            merged[i * 3 + 2] = mb
            let pk = max(mr, max(mg, mb))
            if pk > maxLin { maxLin = pk }
            if pk > 1.02 { aboveOneCount += 1 }
        }

        let gainStr = scalarGains.map { String(format: "%.2f", $0) }.joined(separator: ",")
        let pctHDR = Double(aboveOneCount) * 100.0 / Double(max(1, count))
        let pctDark = Double(darkActiveCount) * 100.0 / Double(max(1, count))
        StitchDebugLog.shared.logCapture(String(format: "HDRMerge: gains=[%@] maxLin=%.2f >1.0=%.2f%% darkRec=%.2f%%",
            gainStr, maxLin, pctHDR, pctDark))

        return HDRBuffer(width: w, height: h, rgb: merged, isEDR: true)
    }

    private static func liftSpecularHeadroom(_ rgb: inout [Float], boost: Float) {
        let count = rgb.count / 3
        for i in 0..<count {
            let o = i * 3
            let lum = 0.2126 * rgb[o] + 0.7152 * rgb[o + 1] + 0.0722 * rgb[o + 2]
            if lum > 0.78 {
                let t = smoothstep(0.78, 1.0, lum)
                let gain = 1.0 + (boost - 1.0) * t
                rgb[o] *= gain
                rgb[o + 1] *= gain
                rgb[o + 2] *= gain
            }
        }
    }

    /// Generates SDR UIImage, 10-bit HLG EDR UIImage, and iOS 18 Apple ISO HDR Gain-Map JPEG Data.
    /// Memory-hardened for 8K–16K on iOS: uses 8-bit Display P3 RGBA8 for SDR base (half RAM),
    /// allocates Float16 RGBAh only when EDR is active, caps on-screen previews at 4K (4096×2048)
    /// while preserving full native 8K–16K resolution in the exported JPEG, and clears CIContext caches.
    static func exportHDRBundle(from buffer: HDRBuffer, location: CLLocation? = nil) -> (sdr: UIImage, edr: UIImage, gainMapJPEG: Data)? {
        let w = buffer.width
        let h = buffer.height
        let count = w * h
        let isEDR = buffer.isEDR

        let sdrRowBytes = w * 4
        let hdrRowBytes = w * 4 * MemoryLayout<Float16>.size
        var sdrData = Data(count: count * 4)
        var hdrData: Data? = isEDR ? Data(count: count * 4 * MemoryLayout<Float16>.size) : nil
        let lut = Self.linearToP3LUT

        // v14.2.0 True Dual-Path Apple/Blackmagic HDR + Multi-Core 8K LUT Pipeline:
        // - HDR layer preserves true physical >1.0..8.0 linear radiance for Apple ISO HDR Gain Map (true high-nit XDR glow!)
        // - SDR base compresses full [0..8.0] range with C1-smooth Reinhard-Filmic shoulder + gentle highlight chroma roll-off
        //   so bright bulbs, windows & sunlit skies retain crisp detail in SDR with zero overexposed flat white!
        buffer.rgb.withUnsafeBufferPointer { src in
            sdrData.withUnsafeMutableBytes { sdrRaw in
                guard let sdrPtr = sdrRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }

                let processRows: (UnsafeMutablePointer<Float16>?) -> Void = { hdrPtr in
                    let srcBase = src.baseAddress!
                    lut.withUnsafeBufferPointer { lutBuf in
                        let lutPtr = lutBuf.baseAddress!
                        @inline(__always)
                        func toP3Byte(_ v: Float) -> UInt8 {
                            let idx = Int(max(0.0, min(1.0, v)) * 4095.0 + 0.5)
                            return lutPtr[idx]
                        }

                        DispatchQueue.concurrentPerform(iterations: h) { y in
                            let rowStart = y * w
                            let rowEnd = rowStart + w
                            for i in rowStart..<rowEnd {
                                let s = i * 3
                                let d = i * 4
                                let r0 = max(0, srcBase[s])
                                let g0 = max(0, srcBase[s + 1])
                                let b0 = max(0, srcBase[s + 2])

                                let lum = 0.2126 * r0 + 0.7152 * g0 + 0.0722 * b0

                                var contrastGain: Float = 1.0
                                if lum > 0.001 && lum < 0.65 {
                                    let shadowAnchor = powf(max(0.0001, lum / 0.18), 1.06) * 0.18
                                    contrastGain = (lum * 0.60 + shadowAnchor * 0.40) / lum
                                }

                                let hr = min(6.0, r0 * contrastGain)
                                let hg = min(6.0, g0 * contrastGain)
                                let hb = min(6.0, b0 * contrastGain)
                                let hLum = 0.2126 * hr + 0.7152 * hg + 0.0722 * hb

                                // True physical high-nit HDR output (>1.0..6.0 linear Extended P3 -> Apple Gain Map & Metal EDR)
                                if let hp = hdrPtr {
                                    hp[d]     = Float16(hr)
                                    hp[d + 1] = Float16(hg)
                                    hp[d + 2] = Float16(hb)
                                    hp[d + 3] = Float16(1.0)
                                }

                                // C1-smooth Reinhard-Filmic SDR highlight compression (knee = 0.60, headroom = 0.38 -> [0..0.96])
                                if hLum > 0.60 {
                                    let excess = hLum - 0.60
                                    let mappedLum = 0.60 + 0.38 * (excess / (excess + 0.38))
                                    let scale = mappedLum / max(0.0001, hLum)
                                    var sr = hr * scale
                                    var sg = hg * scale
                                    var sb = hb * scale
                                    // Gentle filmic highlight desaturation above 1.2 linear prevents neon-yellow bulb clipping
                                    if hLum > 1.2 {
                                        let desat = min(0.32, (hLum - 1.2) / 14.0)
                                        sr = sr * (1.0 - desat) + mappedLum * desat
                                        sg = sg * (1.0 - desat) + mappedLum * desat
                                        sb = sb * (1.0 - desat) + mappedLum * desat
                                    }
                                    sdrPtr[d]     = toP3Byte(sr)
                                    sdrPtr[d + 1] = toP3Byte(sg)
                                    sdrPtr[d + 2] = toP3Byte(sb)
                                } else {
                                    sdrPtr[d]     = toP3Byte(hr)
                                    sdrPtr[d + 1] = toP3Byte(hg)
                                    sdrPtr[d + 2] = toP3Byte(hb)
                                }
                                sdrPtr[d + 3] = 255
                            }
                        }
                    }
                }

                if isEDR {
                    hdrData?.withUnsafeMutableBytes { hdrRaw in
                        let hdrPtr = hdrRaw.baseAddress?.assumingMemoryBound(to: Float16.self)
                        processRows(hdrPtr)
                    }
                } else {
                    processRows(nil)
                }
            }
        }

        let ctx = ciContext
        defer { ctx.clearCaches() }

        var gpsProps: [CFString: Any]? = nil
        if let loc = location {
            let lat = loc.coordinate.latitude
            let lon = loc.coordinate.longitude
            let alt = loc.altitude
            let timeFmt = DateFormatter()
            timeFmt.timeZone = TimeZone(abbreviation: "UTC")
            timeFmt.dateFormat = "HH:mm:ss.SS"
            let dateFmt = DateFormatter()
            dateFmt.timeZone = TimeZone(abbreviation: "UTC")
            dateFmt.dateFormat = "yyyy:MM:dd"
            let gpsDict: [CFString: Any] = [
                kCGImagePropertyGPSLatitude: abs(lat),
                kCGImagePropertyGPSLatitudeRef: lat >= 0 ? "N" : "S",
                kCGImagePropertyGPSLongitude: abs(lon),
                kCGImagePropertyGPSLongitudeRef: lon >= 0 ? "E" : "W",
                kCGImagePropertyGPSAltitude: abs(alt),
                kCGImagePropertyGPSAltitudeRef: alt >= 0 ? 0 : 1,
                kCGImagePropertyGPSTimeStamp: timeFmt.string(from: loc.timestamp),
                kCGImagePropertyGPSDateStamp: dateFmt.string(from: loc.timestamp)
            ]
            gpsProps = [kCGImagePropertyGPSDictionary: gpsDict]
        }

        // Step 1: Encode full-resolution 8K–16K JPEG (+ Apple ISO HDR Gain Map) inside an autoreleasepool
        // BEFORE allocating on-screen preview UIImages so peak RAM stays safely under iOS Jetsam limits.
        let finalJPEG: Data? = autoreleasepool {
            let sdrCI = CIImage(
                bitmapData: sdrData,
                bytesPerRow: sdrRowBytes,
                size: CGSize(width: w, height: h),
                format: .RGBA8,
                colorSpace: displayP3
            )
            let finalSDRCI = gpsProps != nil ? sdrCI.settingProperties(gpsProps!) : sdrCI

            var jpeg: Data? = nil
            if isEDR, let hData = hdrData {
                if #available(iOS 18.0, *) {
                    let hdrCI = CIImage(
                        bitmapData: hData,
                        bytesPerRow: hdrRowBytes,
                        size: CGSize(width: w, height: h),
                        format: .RGBAh,
                        colorSpace: extendedLinearP3
                    )
                    let finalHDRCI = gpsProps != nil ? hdrCI.settingProperties(gpsProps!) : hdrCI
                    jpeg = ctx.jpegRepresentation(
                        of: finalSDRCI,
                        colorSpace: displayP3,
                        options: [
                            kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.94,
                            CIImageRepresentationOption.hdrImage: finalHDRCI
                        ]
                    )
                }
            }
            if jpeg == nil {
                jpeg = ctx.jpegRepresentation(
                    of: finalSDRCI,
                    colorSpace: displayP3,
                    options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.94]
                )
            }
            return jpeg
        }
        guard let encodedJPEG = finalJPEG else { return nil }

        // Step 2: Render crisp 4K (4096×2048) on-screen preview UIImages (4x less RAM than 8K previews)
        // while the saved JPEG above preserves full 8K–16K native detail.
        let previews: (UIImage, UIImage)? = autoreleasepool {
            let maxPreviewW: CGFloat = 4096.0
            let previewScale: CGFloat = (CGFloat(w) > maxPreviewW) ? (maxPreviewW / CGFloat(w)) : 1.0
            let pw = max(1, Int(round(CGFloat(w) * previewScale)))
            let ph = max(1, Int(round(CGFloat(h) * previewScale)))
            let previewRect = CGRect(x: 0, y: 0, width: pw, height: ph)

            let sdrCI = CIImage(
                bitmapData: sdrData,
                bytesPerRow: sdrRowBytes,
                size: CGSize(width: w, height: h),
                format: .RGBA8,
                colorSpace: displayP3
            )
            let previewSDRCI = (previewScale < 1.0)
                ? sdrCI.transformed(by: CGAffineTransform(scaleX: previewScale, y: previewScale))
                : sdrCI

            guard let sdrCG = ctx.createCGImage(previewSDRCI, from: previewRect, format: .RGBA8, colorSpace: displayP3) else {
                return nil
            }
            let sdrUI = UIImage(cgImage: sdrCG)

            let edrUI: UIImage
            if isEDR, let hData = hdrData {
                let hdrCI = CIImage(
                    bitmapData: hData,
                    bytesPerRow: hdrRowBytes,
                    size: CGSize(width: w, height: h),
                    format: .RGBAh,
                    colorSpace: extendedLinearP3
                )
                let previewHDRCI = (previewScale < 1.0)
                    ? hdrCI.transformed(by: CGAffineTransform(scaleX: previewScale, y: previewScale))
                    : hdrCI
                // v14.2.1: True 16-bit float Extended Linear Display P3 CGImage preserves real >1.0..6.0 XDR radiance
                // for BOTH SceneKit Metal RGBA16Float texture upload and Flat HDR UIImageView(.high)!
                let edrCG = ctx.createCGImage(previewHDRCI, from: previewRect, format: .RGBAh, colorSpace: extendedLinearP3) ?? sdrCG
                edrUI = UIImage(cgImage: edrCG)
            } else {
                edrUI = sdrUI
            }
            return (sdrUI, edrUI)
        }

        // Explicitly drop large raw buffers before returning
        hdrData = nil
        sdrData = Data()

        guard let (sdrUI, edrUI) = previews else { return nil }
        return (sdrUI, edrUI, encodedJPEG)
    }

    /// Fast SDR UIImage preview from an HDRBuffer (used for Raw Session thumbnails).
    static func quickPreviewUIImage(from buffer: HDRBuffer, maxDim: Int = 480) -> UIImage? {
        let w = buffer.width
        let h = buffer.height
        let scale = max(1, max(w, h) / max(1, maxDim))
        let pw = max(1, w / scale)
        let ph = max(1, h / scale)

        var rgba = [UInt8](repeating: 255, count: pw * ph * 4)
        buffer.rgb.withUnsafeBufferPointer { src in
            for y in 0..<ph {
                let sy = min(h - 1, y * scale)
                for x in 0..<pw {
                    let sx = min(w - 1, x * scale)
                    let si = (sy * w + sx) * 3
                    let di = (y * pw + x) * 4
                    func toSRGB(_ v: Float) -> UInt8 {
                        let mapped = v / (1.0 + v * 0.45)
                        let gamma = powf(max(0, min(1, mapped)), 1.0 / 2.2)
                        return UInt8(max(0, min(255, Int(gamma * 255.0))))
                    }
                    rgba[di]     = toSRGB(src[si])
                    rgba[di + 1] = toSRGB(src[si + 1])
                    rgba[di + 2] = toSRGB(src[si + 2])
                    rgba[di + 3] = 255
                }
            }
        }

        let cfData = Data(rgba) as CFData
        guard let provider = CGDataProvider(data: cfData),
              let cg = CGImage(
                width: pw,
                height: ph,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: pw * 4,
                space: displayP3,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent
              ) else { return nil }
        return UIImage(cgImage: cg)
    }

    static func crop(_ buffer: HDRBuffer, bounds: CaptureBounds) -> HDRBuffer {
        let cw = bounds.width
        let ch = bounds.height
        var out = [Float](repeating: 0, count: cw * ch * 3)
        for y in 0..<ch {
            let srcRow = ((bounds.minY + y) * buffer.width + bounds.minX) * 3
            let dstRow = (y * cw) * 3
            out.replaceSubrange(dstRow..<(dstRow + cw * 3), with: buffer.rgb[srcRow..<(srcRow + cw * 3)])
        }
        return HDRBuffer(width: cw, height: ch, rgb: out, isEDR: buffer.isEDR)
    }
}
