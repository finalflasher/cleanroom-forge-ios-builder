import Foundation
import CoreGraphics
import Vision
import simd

/// On-device Apple Vision AI pairwise homography estimator (runs on Apple Neural Engine / GPU).
/// Computes gyro-filtered pairwise 3x3 homographies in OpenCV top-left pixel coordinates
/// to reinforce low-texture walls, ceilings, and indoor door frames alongside SIFT.
enum VisionAIAligner {
    struct PairHomography {
        let srcIndex: Int32
        let dstIndex: Int32
        /// 9 row-major Float entries of H_cv mapping src -> dst at `workWidth x workHeight`
        let hRowMajor: [Float]
    }

    /// Computes Vision AI homographies for gyro-adjacent shot pairs at `workWidth x workHeight`.
    /// Returns packed binary buffer of `(Int32 src, Int32 dst, 9 x Float H)` records (44 bytes each).
    static func computePairwiseHomographies(
        shots: [CapturedShot],
        workWidth: Int,
        workHeight: Int
    ) -> Data {
        let n = shots.count
        guard n >= 2, workWidth >= 64, workHeight >= 64 else { return Data() }

        // Build downscaled grayscale CGImages once for Vision Neural Engine
        let cgImages: [CGImage?] = shots.map { shot in
            makeGrayscaleCGImage(from: shot.hdrBuffer, targetW: workWidth, targetH: workHeight)
        }

        let avgHFov = Double(shots.map { $0.hFovRad }.reduce(0, +)) / Double(n)
        let maxPairAngle = min(2.10, max(1.45, avgHFov * 1.42))

        // Flip matrix between Vision bottom-left pixel coordinates and OpenCV top-left pixel coordinates
        let hMinus1 = Double(workHeight - 1)
        let flip = simd_double3x3(rows: [
            SIMD3<Double>(1,  0, 0),
            SIMD3<Double>(0, -1, hMinus1),
            SIMD3<Double>(0,  0, 1)
        ])

        var packed = Data()
        packed.reserveCapacity(n * 4 * 44)

        for i in 0..<n {
            guard let srcCG = cgImages[i] else { continue }
            for j in (i + 1)..<n {
                guard let dstCG = cgImages[j] else { continue }

                // Only evaluate gyro-overlapping neighbors
                let dotF = max(-1.0, min(1.0, Double(simd_dot(shots[i].basis.forward, shots[j].basis.forward))))
                let ang = acos(dotF)
                if ang > maxPairAngle { continue }

                let request = VNHomographicImageRegistrationRequest(targetedCGImage: dstCG, options: [:])
                let handler = VNImageRequestHandler(cgImage: srcCG, options: [:])
                do {
                    try handler.perform([request])
                    guard let obs = request.results?.first as? VNImageHomographicAlignmentObservation else { continue }
                    let m = obs.warpTransform // column-major simd_float3x3 mapping src -> dst in Vision coords

                    // Convert to Double 3x3 and map Vision bottom-left -> OpenCV top-left: H_cv = F * H_v * F
                    let hv = simd_double3x3(columns: (
                        SIMD3<Double>(Double(m.columns.0.x), Double(m.columns.0.y), Double(m.columns.0.z)),
                        SIMD3<Double>(Double(m.columns.1.x), Double(m.columns.1.y), Double(m.columns.1.z)),
                        SIMD3<Double>(Double(m.columns.2.x), Double(m.columns.2.y), Double(m.columns.2.z))
                    ))
                    let hcv = flip * hv * flip
                    let norm = hcv[2][2]
                    guard norm.isFinite, abs(norm) > 1e-6 else { continue }

                    // Extract row-major 3x3 normalized so H(2,2) == 1
                    var vals: [Float] = [
                        Float(hcv[0][0] / norm), Float(hcv[1][0] / norm), Float(hcv[2][0] / norm),
                        Float(hcv[0][1] / norm), Float(hcv[1][1] / norm), Float(hcv[2][1] / norm),
                        Float(hcv[0][2] / norm), Float(hcv[1][2] / norm), Float(hcv[2][2] / norm)
                    ]
                    guard vals.allSatisfy({ $0.isFinite }) else { continue }

                    var srcIdx = Int32(i)
                    var dstIdx = Int32(j)
                    withUnsafeBytes(of: &srcIdx) { packed.append(contentsOf: $0) }
                    withUnsafeBytes(of: &dstIdx) { packed.append(contentsOf: $0) }
                    vals.withUnsafeBytes { packed.append(contentsOf: $0) }
                } catch {
                    continue
                }
            }
        }
        return packed
    }

    private static func makeGrayscaleCGImage(from buf: HDRBuffer, targetW: Int, targetH: Int) -> CGImage? {
        let srcW = buf.width
        let srcH = buf.height
        guard srcW > 0, srcH > 0 else { return nil }

        var gray = [UInt8](repeating: 0, count: targetW * targetH)
        let invLogDenom: Float = 1.0 / logf(1.0 + 5.0 * 6.0)

        buf.rgb.withUnsafeBufferPointer { src in
            for y in 0..<targetH {
                let sy = min(srcH - 1, (y * srcH) / targetH)
                let srcRow = sy * srcW
                let dstRow = y * targetW
                for x in 0..<targetW {
                    let sx = min(srcW - 1, (x * srcW) / targetW)
                    let o = (srcRow + sx) * 3
                    let r = max(0, min(6.0, src[o]))
                    let g = max(0, min(6.0, src[o + 1]))
                    let b = max(0, min(6.0, src[o + 2]))
                    let lum = 0.2126 * r + 0.7152 * g + 0.0722 * b
                    let encoded = logf(1.0 + 5.0 * lum) * invLogDenom
                    gray[dstRow + x] = UInt8(max(0, min(255, Int(roundf(encoded * 255.0)))))
                }
            }
        }

        let data = Data(gray)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(
            width: targetW,
            height: targetH,
            bitsPerComponent: 8,
            bitsPerPixel: 8,
            bytesPerRow: targetW,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }
}
