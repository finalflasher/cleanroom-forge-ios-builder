import Foundation
import UIKit
import CoreImage

enum HDRProcessor {
    private static let ciContext = CIContext(options: [
        .useSoftwareRenderer: false,
        .workingColorSpace: CGColorSpace(name: CGColorSpace.displayP3) as Any
    ])

    /// Normalizes a captured UIImage to upright portrait orientation and caps size for fast stitching.
    static func normalizePortrait(_ image: UIImage, maxDimension: CGFloat = 1600) -> UIImage {
        let origSize = image.size
        let maxSide = max(origSize.width, origSize.height)
        let scale = maxSide > maxDimension ? (maxDimension / maxSide) : 1.0
        let targetSize = CGSize(
            width: floor(origSize.width * scale),
            height: floor(origSize.height * scale)
        )

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: targetSize, format: format)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: targetSize))
        }
    }

    /// Fuses 3 bracketed exposures (-2 EV, 0 EV, +2 EV) using Mertens-style Exposure Fusion
    /// (well-exposedness + local saturation weights) plus subtle CoreImage tone refinement.
    static func fuseBracket(_ images: [UIImage]) -> UIImage {
        let normalized = images.map { normalizePortrait($0, maxDimension: 1500) }
        guard normalized.count >= 2 else {
            return enhanceSingleHDR(normalized.first ?? UIImage())
        }

        guard let firstCG = normalized[0].cgImage else { return normalized[0] }
        let width = firstCG.width
        let height = firstCG.height
        let pixelCount = width * height
        let bytesPerRow = width * 4

        var buffers: [[UInt8]] = []
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        for img in normalized {
            guard let cg = img.cgImage else { continue }
            var buf = [UInt8](repeating: 0, count: pixelCount * 4)
            buf.withUnsafeMutableBytes { ptr in
                if let ctx = CGContext(
                    data: ptr.baseAddress,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: bytesPerRow,
                    space: colorSpace,
                    bitmapInfo: bitmapInfo
                ) {
                    ctx.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
                }
            }
            buffers.append(buf)
        }

        guard buffers.count >= 2 else { return normalized[0] }

        var accumR = [Float](repeating: 0, count: pixelCount)
        var accumG = [Float](repeating: 0, count: pixelCount)
        var accumB = [Float](repeating: 0, count: pixelCount)
        var accumW = [Float](repeating: 0, count: pixelCount)

        // Well-exposedness Gaussian sigma = 0.22 around mid-tone 0.5
        let invTwoSigmaSq: Float = 1.0 / (2.0 * 0.22 * 0.22)
        let inv255: Float = 1.0 / 255.0

        for buf in buffers {
            buf.withUnsafeBufferPointer { src in
                for i in 0..<pixelCount {
                    let o = i * 4
                    let r = Float(src[o]) * inv255
                    let g = Float(src[o + 1]) * inv255
                    let b = Float(src[o + 2]) * inv255

                    let dr = r - 0.5
                    let dg = g - 0.5
                    let db = b - 0.5
                    let wellExposed = exp(-(dr * dr + dg * dg + db * db) * invTwoSigmaSq * 0.35)

                    // Saturation weight rewards colorful non-clipped highlights/shadows
                    let mean = (r + g + b) * (1.0 / 3.0)
                    let sat = sqrt(((r - mean) * (r - mean) + (g - mean) * (g - mean) + (b - mean) * (b - mean)) * (1.0 / 3.0))

                    // Avoid clipped pure white / crushed black unless all exposures are clipped
                    let w = max(0.0001, wellExposed * (0.25 + sat))

                    accumR[i] += r * w
                    accumG[i] += g * w
                    accumB[i] += b * w
                    accumW[i] += w
                }
            }
        }

        var outBytes = [UInt8](repeating: 255, count: pixelCount * 4)
        for i in 0..<pixelCount {
            let invW = 1.0 / max(0.0001, accumW[i])
            let r = min(1.0, max(0.0, accumR[i] * invW))
            let g = min(1.0, max(0.0, accumG[i] * invW))
            let b = min(1.0, max(0.0, accumB[i] * invW))

            // Gentle S-curve micro-contrast boost
            let o = i * 4
            outBytes[o]     = UInt8(min(255.0, max(0.0, r * 255.0)))
            outBytes[o + 1] = UInt8(min(255.0, max(0.0, g * 255.0)))
            outBytes[o + 2] = UInt8(min(255.0, max(0.0, b * 255.0)))
            outBytes[o + 3] = 255
        }

        let fused: UIImage? = outBytes.withUnsafeMutableBytes { ptr -> UIImage? in
            guard let ctx = CGContext(
                data: ptr.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: colorSpace,
                bitmapInfo: bitmapInfo
            ), let cg = ctx.makeImage() else {
                return nil
            }
            return UIImage(cgImage: cg)
        }

        guard let fusedImg = fused else { return normalized[0] }
        return enhanceSingleHDR(fusedImg, subtle: true)
    }

    /// Subtle CoreImage highlight/shadow & vibrance polish for Smart HDR / fused frames.
    static func enhanceSingleHDR(_ image: UIImage, subtle: Bool = false) -> UIImage {
        guard let ciInput = CIImage(image: image) else { return image }
        var current = ciInput

        if let hs = CIFilter(name: "CIHighlightShadowAdjust") {
            hs.setValue(current, forKey: kCIInputImageKey)
            hs.setValue(subtle ? 0.85 : 0.72, forKey: "inputHighlightAmount")
            hs.setValue(subtle ? 0.14 : 0.24, forKey: "inputShadowAmount")
            if let out = hs.outputImage { current = out }
        }

        if let vib = CIFilter(name: "CIVibrance") {
            vib.setValue(current, forKey: kCIInputImageKey)
            vib.setValue(subtle ? 0.10 : 0.14, forKey: "inputAmount")
            if let out = vib.outputImage { current = out }
        }

        guard let cg = ciContext.createCGImage(current, from: current.extent) else {
            return image
        }
        return UIImage(cgImage: cg, scale: 1.0, orientation: .up)
    }
}
