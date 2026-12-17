import Foundation
import UIKit
import CoreImage
import CoreLocation
import ImageIO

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

        // Calibrate exact per-channel linear gain of each bracket relative to 0 EV base
        // so that iOS tone-curve/exposure rounding differences never create a halo ring around bright bulbs!
        var gains: [(r: Float, g: Float, b: Float)] = []
        for (idx, entry) in decoded.enumerated() {
            let nominal = powf(2.0, -entry.ev)
            if idx == baseIdx || entry.buf.width != w || entry.buf.height != h {
                gains.append((nominal, nominal, nominal))
                continue
            }

            var sumBaseR: Double = 0, sumCurR: Double = 0
            var sumBaseG: Double = 0, sumCurG: Double = 0
            var sumBaseB: Double = 0, sumCurB: Double = 0
            var validSamples = 0

            let strideStep = max(1, count / 16000)
            baseBuf.rgb.withUnsafeBufferPointer { bSrc in
                entry.buf.rgb.withUnsafeBufferPointer { cSrc in
                    var i = 0
                    while i < count {
                        let o = i * 3
                        let br = bSrc[o], bg = bSrc[o + 1], bb = bSrc[o + 2]
                        let cr = cSrc[o], cg = cSrc[o + 1], cb = cSrc[o + 2]
                        let bMax = max(br, max(bg, bb))
                        let bMin = min(br, min(bg, bb))
                        let cMax = max(cr, max(cg, cb))
                        let cMin = min(cr, min(cg, cb))

                        // Only sample clean, non-clipped, non-noisy mutual midtones
                        if bMin > 0.05 && bMax < 0.78 && cMin > 0.04 && cMax < 0.78 {
                            sumBaseR += Double(br); sumCurR += Double(cr)
                            sumBaseG += Double(bg); sumCurG += Double(cg)
                            sumBaseB += Double(bb); sumCurB += Double(cb)
                            validSamples += 1
                        }
                        i += strideStep
                    }
                }
            }

            if validSamples >= 120 && sumCurR > 1.0 && sumCurG > 1.0 && sumCurB > 1.0 {
                let rawR = Float(sumBaseR / sumCurR)
                let rawG = Float(sumBaseG / sumCurG)
                let rawB = Float(sumBaseB / sumCurB)
                // Clamp within +-45% of nominal EV gain to prevent outliers
                let lo = nominal * 0.55
                let hi = nominal * 1.45
                gains.append((
                    min(hi, max(lo, rawR)),
                    min(hi, max(lo, rawG)),
                    min(hi, max(lo, rawB))
                ))
            } else {
                gains.append((nominal, nominal, nominal))
            }
        }

        var sumR = [Float](repeating: 0, count: count)
        var sumG = [Float](repeating: 0, count: count)
        var sumB = [Float](repeating: 0, count: count)
        var sumW = [Float](repeating: 0, count: count)

        for (idx, entry) in decoded.enumerated() {
            guard entry.buf.width == w && entry.buf.height == h else { continue }
            let ev = entry.ev
            let g = gains[idx]

            entry.buf.rgb.withUnsafeBufferPointer { src in
                for i in 0..<count {
                    let o = i * 3
                    let r = src[o]
                    let gg = src[o + 1]
                    let b = src[o + 2]
                    let lum = 0.2126 * r + 0.7152 * gg + 0.0722 * b
                    let peak = max(r, max(gg, b))

                    // C1-smooth channel-max weighting: ZERO hard cutoff edges -> ZERO bulb halo rings!
                    let wHat: Float
                    if ev < -0.5 {
                        // Dark (-2 EV) shot: smooth ramp-up from 0.015 in darks to 1.0 in bright highlights
                        let rise = smoothstep(0.03, 0.28, peak)
                        wHat = 0.015 + 0.985 * rise
                    } else if ev > 0.5 {
                        // Bright (+2 EV) shot: strong in shadows, smoothly fades to 0 before any channel clips
                        let fade = 1.0 - smoothstep(0.48, 0.84, peak)
                        wHat = 0.0005 + 0.92 * fade
                    } else {
                        // Base (0 EV) shot: Gaussian midtone anchor that smoothly fades to 0 before peak >= 0.92
                        let midDiff = (lum - 0.40) / 0.42
                        let gauss = 0.20 + 0.85 * expf(-midDiff * midDiff)
                        let highlightRoll = 1.0 - smoothstep(0.68, 0.93, peak)
                        wHat = 0.001 + gauss * highlightRoll
                    }

                    sumR[i] += (r * g.r) * wHat
                    sumG[i] += (gg * g.g) * wHat
                    sumB[i] += (b * g.b) * wHat
                    sumW[i] += wHat
                }
            }
        }

        var merged = [Float](repeating: 0, count: count * 3)
        for i in 0..<count {
            let invW = 1.0 / max(0.0001, sumW[i])
            merged[i * 3]     = min(5.0, max(0.0, sumR[i] * invW))
            merged[i * 3 + 1] = min(5.0, max(0.0, sumG[i] * invW))
            merged[i * 3 + 2] = min(5.0, max(0.0, sumB[i] * invW))
        }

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

        @inline(__always)
        func linearToP3Byte(_ v: Float) -> UInt8 {
            let c = max(0.0, min(1.0, v))
            let g: Float = (c <= 0.0031308) ? (12.92 * c) : (1.055 * powf(c, 1.0 / 2.4) - 0.055)
            return UInt8(max(0, min(255, Int(g * 255.0 + 0.5))))
        }

        let sdrRowBytes = w * 4
        let hdrRowBytes = w * 4 * MemoryLayout<Float16>.size
        var sdrData = Data(count: count * 4)
        var hdrData: Data? = isEDR ? Data(count: count * 4 * MemoryLayout<Float16>.size) : nil

        // Project Indigo / GCam HDR+ Natural Filmic Tone Mapping + True >1.0..6.0 Specular EDR Pop!
        buffer.rgb.withUnsafeBufferPointer { src in
            sdrData.withUnsafeMutableBytes { sdrRaw in
                guard let sdrPtr = sdrRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }

                let processPixels: (UnsafeMutablePointer<Float16>?) -> Void = { hdrPtr in
                    for i in 0..<count {
                        let s = i * 3
                        let d = i * 4
                        let r0 = max(0, src[s])
                        let g0 = max(0, src[s + 1])
                        let b0 = max(0, src[s + 2])

                        let lum = 0.2126 * r0 + 0.7152 * g0 + 0.0722 * b0

                        var contrastGain: Float = 1.0
                        if lum > 0.001 && lum < 0.75 {
                            let shadowAnchor = powf(max(0.0001, lum / 0.18), 1.07) * 0.18
                            contrastGain = (lum * 0.55 + shadowAnchor * 0.45) / lum
                        }

                        var hr = r0 * contrastGain
                        var hg = g0 * contrastGain
                        var hb = b0 * contrastGain
                        let hLum = 0.2126 * hr + 0.7152 * hg + 0.0722 * hb
                        if isEDR && hLum > 0.78 {
                            let t = min(1.0, (hLum - 0.78) / 1.4)
                            let edrLift = 1.0 + 0.85 * t * t
                            hr = min(6.0, hr * edrLift)
                            hg = min(6.0, hg * edrLift)
                            hb = min(6.0, hb * edrLift)
                        }
                        if let hp = hdrPtr {
                            hp[d]     = Float16(hr)
                            hp[d + 1] = Float16(hg)
                            hp[d + 2] = Float16(hb)
                            hp[d + 3] = Float16(1.0)
                        }

                        if hLum > 0.62 {
                            let mappedLum = 0.62 + 0.36 * (1.0 - exp(-(hLum - 0.62) * 1.15))
                            let scale = mappedLum / max(0.0001, hLum)
                            sdrPtr[d]     = linearToP3Byte(hr * scale)
                            sdrPtr[d + 1] = linearToP3Byte(hg * scale)
                            sdrPtr[d + 2] = linearToP3Byte(hb * scale)
                        } else {
                            sdrPtr[d]     = linearToP3Byte(hr)
                            sdrPtr[d + 1] = linearToP3Byte(hg)
                            sdrPtr[d + 2] = linearToP3Byte(hb)
                        }
                        sdrPtr[d + 3] = 255
                    }
                }

                if isEDR {
                    hdrData?.withUnsafeMutableBytes { hdrRaw in
                        let hdrPtr = hdrRaw.baseAddress?.assumingMemoryBound(to: Float16.self)
                        processPixels(hdrPtr)
                    }
                } else {
                    processPixels(nil)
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
                let edrCG = ctx.createCGImage(previewHDRCI, from: previewRect, format: .RGB10, colorSpace: hlg2100) ?? sdrCG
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
