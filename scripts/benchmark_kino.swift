import Foundation
import CoreGraphics
import CoreImage
import ImageIO
import UniformTypeIdentifiers

func measureMs(_ label: String, iterations: Int = 10, _ block: () -> Void) -> Double {
    // Warmup
    block()
    let start = DispatchTime.now().uptimeNanoseconds
    for _ in 0..<iterations {
        block()
    }
    let elapsedNs = DispatchTime.now().uptimeNanoseconds - start
    return Double(elapsedNs) / 1_000_000.0 / Double(iterations)
}

func makeSyntheticPoster(width: Int, height: Int) -> (CGImage, Data) {
    let cs = CGColorSpaceCreateDeviceRGB()
    let ctx = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
    )!
    // Gradient sky + subject band
    let colors = [
        CGColor(red: 0.08, green: 0.42, blue: 0.56, alpha: 1.0),
        CGColor(red: 0.78, green: 0.46, blue: 0.24, alpha: 1.0),
        CGColor(red: 0.05, green: 0.05, blue: 0.08, alpha: 1.0)
    ] as CFArray
    let grad = CGGradient(colorsSpace: cs, colors: colors, locations: [0.0, 0.55, 1.0])!
    ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: CGFloat(height)), end: CGPoint(x: 0, y: 0), options: [])
    let cg = ctx.makeImage()!

    let data = NSMutableData()
    let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
    CGImageDestinationFinalize(dest)
    return (cg, data as Data)
}

print("=== Cinemon (kino-ios) Automated macOS Performance Benchmarks ===")
let (fullPoster, jpegData) = makeSyntheticPoster(width: 1200, height: 1800)
let fullBitmapBytes = fullPoster.bytesPerRow * fullPoster.height
print(String(format: "Synthetic Hero Poster: 1200x1800 JPEG = %.1f KB | Full Uncompressed Bitmap = %.2f MB",
             Double(jpegData.count) / 1024.0,
             Double(fullBitmapBytes) / (1024.0 * 1024.0)))

// 1. ImageIO Card Downsampling (360px) vs Full Decode (1200x1800)
var thumbBytes = 0
let thumbMs = measureMs("ImageIO 360px downsample", iterations: 15) {
    let src = CGImageSourceCreateWithData(jpegData as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)!
    let opts: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceShouldCacheImmediately: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: 360
    ]
    let img = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)!
    thumbBytes = img.bytesPerRow * img.height
}
let ramReduction = Double(fullBitmapBytes) / Double(max(thumbBytes, 1))
print(String(format: "Card Downsample (360px): %.2f ms | Bitmap = %.2f MB (%.1fx less RAM vs full decode)",
             thumbMs, Double(thumbBytes) / (1024.0 * 1024.0), ramReduction))

// 2. CoreImage Seamless Top-Bleed Bake (~220px wide) vs Old Full-Res Live Blur Texture (484x360 @3x = 1452x1080)
let ciCtx = CIContext(options: [.cacheIntermediates: false])
var bleedBytes = 0
let bleedMs = measureMs("CoreImage Top-Bleed Bake", iterations: 12) {
    let targetW: CGFloat = 393
    let renderW: CGFloat = 216
    let k = renderW / targetW
    let slicePx = Int(ceil(74.0 * k))
    let cs = CGColorSpaceCreateDeviceRGB()
    let ctx = CGContext(
        data: nil, width: Int(renderW), height: slicePx,
        bitsPerComponent: 8, bytesPerRow: 0, space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
    )!
    let scale = max(targetW / 1200.0, 502.0 / 1800.0)
    let drawW = 1200.0 * scale * k
    let drawH = 1800.0 * scale * k
    let drawX = (renderW - drawW) * 0.5
    ctx.draw(fullPoster, in: CGRect(x: drawX, y: CGFloat(slicePx) - drawH, width: drawW, height: drawH))
    let sliceCG = ctx.makeImage()!
    let blurred = CIImage(cgImage: sliceCG).clampedToExtent().applyingGaussianBlur(sigma: Double(15.0 * k))
    let crop = CGRect(x: 0, y: CGFloat(slicePx) - 46.0 * k, width: renderW, height: 360.0 * k).integral
    let outCG = ciCtx.createCGImage(blurred, from: crop)!
    bleedBytes = outCG.bytesPerRow * outCG.height
}
let oldBleedBytes = 1452 * 1080 * 4
print(String(format: "Top-Bleed Bake (clampedToExtent): %.2f ms | Cached Texture = %.1f KB (vs %.2f MB live @3x blur pass, %.1fx smaller)",
             bleedMs, Double(bleedBytes) / 1024.0, Double(oldBleedBytes) / (1024.0 * 1024.0),
             Double(oldBleedBytes) / Double(max(bleedBytes, 1))))

// 3. Ambient 128px Background Blur Bake
var ambientBytes = 0
let ambientMs = measureMs("CoreImage Ambient 128px Bake", iterations: 12) {
    let cs = CGColorSpaceCreateDeviceRGB()
    let ctx = CGContext(
        data: nil, width: 85, height: 128,
        bitsPerComponent: 8, bytesPerRow: 0, space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
    )!
    ctx.draw(fullPoster, in: CGRect(x: 0, y: 0, width: 85, height: 128))
    let small = CIImage(cgImage: ctx.makeImage()!)
    let blurred = small.clampedToExtent().applyingGaussianBlur(sigma: 14.0)
    let outCG = ciCtx.createCGImage(blurred, from: small.extent)!
    ambientBytes = outCG.bytesPerRow * outCG.height
}
print(String(format: "Ambient Backdrop Bake (128px): %.2f ms | Cached Texture = %.1f KB (replaces live radius-65/75 GPU blur)",
             ambientMs, Double(ambientBytes) / 1024.0))

// 4. Metadata Batch Merge: Old O(B*N) firstIndex vs New O(N) Dictionary Lookup (600 titles, 30 batches of 20)
let n = 600
let keys = (0..<n).map { "media_key_\($0)" }
let batchKeys = (0..<60).map { "media_key_\($0 * 9)" }

let oldMergeMs = measureMs("Old O(B*N) firstIndex merge", iterations: 20) {
    var arr = keys
    for k in batchKeys {
        if let idx = arr.firstIndex(where: { $0 == k }) {
            arr[idx] = k
        }
    }
}
let newMergeMs = measureMs("New O(N) Dict merge", iterations: 20) {
    var arr = keys
    var indexMap = [String: Int]()
    indexMap.reserveCapacity(arr.count)
    for (i, item) in arr.enumerated() { indexMap[item] = i }
    for k in batchKeys {
        if let idx = indexMap[k] {
            arr[idx] = k
        }
    }
}
print(String(format: "Metadata Merge (600 titles, 60 updates): Old O(B*N) = %.3f ms -> New O(N) Dict = %.3f ms (%.2fx faster)",
             oldMergeMs, newMergeMs, oldMergeMs / max(newMergeMs, 0.0001)))
