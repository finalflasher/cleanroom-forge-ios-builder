import Foundation
import UIKit
import CoreImage

enum HDRProcessor {
    static let extendedLinearP3 = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!
    static let displayP3 = CGColorSpace(name: CGColorSpace.displayP3)!
    static let hlg2100 = CGColorSpace(name: CGColorSpace.itur_2100_HLG)!

    static let ciContext = CIContext(options: [
        .useSoftwareRenderer: false,
        .workingColorSpace: extendedLinearP3,
        .workingFormat: CIFormat.RGBAf
    ])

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

        // Shift origin to (0, 0)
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

        // If Smart HDR expanded values > 1.05, preserve true EDR; if Apple didn't embed a gain map on this shot,
        // apply a gentle specular headroom lift only on bright highlights (> 0.85) so HDR pops naturally.
        if expandToHDR && maxVal <= 1.05 {
            liftSpecularHeadroom(&rgb, boost: 1.65)
        }

        return HDRBuffer(width: w, height: h, rgb: rgb, isEDR: expandToHDR)
    }

    /// True Radiance HDR Merge of 3 bracketed exposures (-2 EV, 0 EV, +2 EV) in Linear Display P3 Float32!
    /// Unlike old Android SDR tone-mapping that squashes highlights into 0..1, this preserves TRUE > 1.0
    /// radiance (up to 4.5x linear EDR headroom) so skies, sun, and lights genuinely pop off iPhone 16 Pro OLED!
    static func mergeBracketToLinearHDR(dataList: [Data], evBiases: [Float], maxDimension: CGFloat = 1400) -> HDRBuffer? {
        guard dataList.count == evBiases.count, !dataList.isEmpty else { return nil }
        if dataList.count == 1 {
            return decodeToLinearHDR(data: dataList[0], expandToHDR: true, maxDimension: maxDimension)
        }

        var decoded: [(HDRBuffer, Float)] = []
        for (idx, d) in dataList.enumerated() {
            if let buf = decodeToLinearHDR(data: d, expandToHDR: false, maxDimension: maxDimension) {
                decoded.append((buf, evBiases[idx]))
            }
        }
        guard !decoded.isEmpty else { return nil }
        if decoded.count == 1 {
            var b = decoded[0].0
            liftSpecularHeadroom(&b.rgb, boost: 1.8)
            return HDRBuffer(width: b.width, height: b.height, rgb: b.rgb, isEDR: true)
        }

        let w = decoded[0].0.width
        let h = decoded[0].0.height
        let count = w * h

        var sumR = [Float](repeating: 0, count: count)
        var sumG = [Float](repeating: 0, count: count)
        var sumB = [Float](repeating: 0, count: count)
        var sumW = [Float](repeating: 0, count: count)

        for (buf, ev) in decoded {
            guard buf.width == w && buf.height == h else { continue }
            // Scale linear irradiance by 2^(-ev):
            //  -2 EV shot has scale 4.0 -> bright highlights at 0.85 become 3.40 linear EDR!
            //   0 EV shot has scale 1.0 -> anchors natural midtones
            //  +2 EV shot has scale 0.25 -> clean noise-free shadows
            let invGain = powf(2.0, -ev)

            buf.rgb.withUnsafeBufferPointer { src in
                for i in 0..<count {
                    let o = i * 3
                    let r = src[o]
                    let g = src[o + 1]
                    let b = src[o + 2]
                    let lum = 0.2126 * r + 0.7152 * g + 0.0722 * b

                    // Hat weighting function (Debevec & Malik): highest trust in well-exposed 0.15..0.85 linear range,
                    // rejects clipped whites (>0.96) from bright shots and noisy blacks (<0.02) from dark shots.
                    let wHat: Float
                    if ev < -0.5 {
                        // Dark (-2 EV) shot: trust strongly in highlights, down-weight darks to avoid noise
                        wHat = lum > 0.04 ? min(1.0, lum * 2.2) : 0.005
                    } else if ev > 0.5 {
                        // Bright (+2 EV) shot: trust strongly in shadows, zero weight if clipped
                        wHat = lum < 0.88 ? max(0.01, (0.92 - lum) * 1.4) : 0.0001
                    } else {
                        // Base (0 EV) shot: strong anchor for midtones, taper off near clip
                        wHat = lum < 0.92 ? (0.35 + 1.0 - abs(lum - 0.45)) : 0.02
                    }

                    sumR[i] += (r * invGain) * wHat
                    sumG[i] += (g * invGain) * wHat
                    sumB[i] += (b * invGain) * wHat
                    sumW[i] += wHat
                }
            }
        }

        var merged = [Float](repeating: 0, count: count * 3)
        for i in 0..<count {
            let invW = 1.0 / max(0.0001, sumW[i])
            // Clamp extreme outliers at 5.0 linear EDR headroom (iPhone 16 Pro OLED peaks ~4.0-5.0x SDR white)
            merged[i * 3]     = min(5.0, max(0.0, sumR[i] * invW))
            merged[i * 3 + 1] = min(5.0, max(0.0, sumG[i] * invW))
            merged[i * 3 + 2] = min(5.0, max(0.0, sumB[i] * invW))
        }

        return HDRBuffer(width: w, height: h, rgb: merged, isEDR: true)
    }

    /// Subtle specular headroom expansion (> 1.0) for single shots without an Apple Gain Map.
    private static func liftSpecularHeadroom(_ rgb: inout [Float], boost: Float) {
        let count = rgb.count / 3
        for i in 0..<count {
            let o = i * 3
            let lum = 0.2126 * rgb[o] + 0.7152 * rgb[o + 1] + 0.0722 * rgb[o + 2]
            if lum > 0.78 {
                let t = min(1.0, (lum - 0.78) / 0.22)
                let gain = 1.0 + (boost - 1.0) * t * t
                rgb[o] *= gain
                rgb[o + 1] *= gain
                rgb[o + 2] *= gain
            }
        }
    }

    /// Generates BOTH:
    /// 1) A crisp Display P3 SDR UIImage (for fallback / thumbnail)
    /// 2) A true 10-bit HLG EDR UIImage (for .allowedDynamicRange(.high) & SceneKit HDR)
    /// 3) A true Apple ISO HDR Gain-Map JPEG Data (lights up > 1.0 EDR natively in Apple Photos!)
    static func exportHDRBundle(from buffer: HDRBuffer) -> (sdr: UIImage, edr: UIImage, gainMapJPEG: Data)? {
        let w = buffer.width
        let h = buffer.height
        let count = w * h

        // Pack into RGBAf for CoreImage
        var hdrRGBA = [Float](repeating: 1.0, count: count * 4)
        var sdrRGBA = [Float](repeating: 1.0, count: count * 4)

        buffer.rgb.withUnsafeBufferPointer { src in
            for i in 0..<count {
                let s = i * 3
                let d = i * 4
                let r = max(0, src[s])
                let g = max(0, src[s + 1])
                let b = max(0, src[s + 2])

                // Full linear EDR image (> 1.0 highlights preserved!)
                hdrRGBA[d]     = r
                hdrRGBA[d + 1] = g
                hdrRGBA[d + 2] = b
                hdrRGBA[d + 3] = 1.0

                // Filmic highlight roll-off for SDR base image (smooth shoulder above 0.85 -> 1.0)
                let lum = 0.2126 * r + 0.7152 * g + 0.0722 * b
                if lum > 0.82 {
                    let mappedLum = 0.82 + 0.18 * (1.0 - exp(-(lum - 0.82) * 1.6))
                    let scale = mappedLum / max(0.0001, lum)
                    sdrRGBA[d]     = min(1.0, r * scale)
                    sdrRGBA[d + 1] = min(1.0, g * scale)
                    sdrRGBA[d + 2] = min(1.0, b * scale)
                } else {
                    sdrRGBA[d]     = min(1.0, r)
                    sdrRGBA[d + 1] = min(1.0, g)
                    sdrRGBA[d + 2] = min(1.0, b)
                }
                sdrRGBA[d + 3] = 1.0
            }
        }

        let rowBytes = w * 4 * MemoryLayout<Float>.size
        let hdrData = hdrRGBA.withUnsafeBytes { Data($0) }
        let sdrData = sdrRGBA.withUnsafeBytes { Data($0) }

        let hdrCI = CIImage(
            bitmapData: hdrData,
            bytesPerRow: rowBytes,
            size: CGSize(width: w, height: h),
            format: .RGBAf,
            colorSpace: extendedLinearP3
        )
        let sdrCI = CIImage(
            bitmapData: sdrData,
            bytesPerRow: rowBytes,
            size: CGSize(width: w, height: h),
            format: .RGBAf,
            colorSpace: extendedLinearP3
        )

        let rect = CGRect(x: 0, y: 0, width: w, height: h)

        guard let sdrCG = ciContext.createCGImage(sdrCI, from: rect, format: .RGBA8, colorSpace: displayP3) else {
            return nil
        }
        let sdrUI = UIImage(cgImage: sdrCG)

        // True 10-bit HLG EDR CGImage for SwiftUI .allowedDynamicRange(.high) & SceneKit
        let edrCG = ciContext.createCGImage(hdrCI, from: rect, format: .RGB10, colorSpace: hlg2100) ?? sdrCG
        let edrUI = UIImage(cgImage: edrCG)

        // True Apple ISO HDR Gain-Map JPEG (iOS 17+ CIImageRepresentationOption.hdrImage)
        var jpegData: Data?
        if buffer.isEDR {
            if #available(iOS 18.0, *) {
                jpegData = ciContext.jpegRepresentation(
                    of: sdrCI,
                    colorSpace: displayP3,
                    options: [
                        kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.92,
                        CIImageRepresentationOption.hdrImage: hdrCI
                    ]
                )
            }
        }
        if jpegData == nil {
            jpegData = ciContext.jpegRepresentation(
                of: sdrCI,
                colorSpace: displayP3,
                options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.92]
            )
        }
        guard let finalJPEG = jpegData else { return nil }
        return (sdrUI, edrUI, finalJPEG)
    }

    /// Crops an HDRBuffer to a sub-rectangle (for auto-cropped flat HDR export of partial spheres).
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
