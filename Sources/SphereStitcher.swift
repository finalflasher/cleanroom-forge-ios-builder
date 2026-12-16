import Foundation
import UIKit
import simd

enum SphereStitcher {
    private struct PreparedShot {
        let pixels: [UInt8]
        let width: Int
        let height: Int
        let basis: CameraBasis
        let invTanHalfH: Float
        let invTanHalfV: Float
    }

    /// Stitches captured shots into a 2:1 Equirectangular 360° image using inverse spherical projection
    /// with bilinear sampling and radial cosine-squared feathering.
    static func stitch(
        shots: [CapturedShot],
        outputWidth: Int,
        outputHeight: Int,
        progress: @escaping (Double) -> Void
    ) async -> UIImage? {
        guard !shots.isEmpty else { return nil }

        return await Task.detached(priority: .userInitiated) {
            let colorSpace = CGColorSpaceCreateDeviceRGB()
            let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

            var prepared: [PreparedShot] = []
            for shot in shots {
                guard let cg = shot.image.cgImage else { continue }
                let w = cg.width
                let h = cg.height
                var buf = [UInt8](repeating: 0, count: w * h * 4)
                buf.withUnsafeMutableBytes { ptr in
                    if let ctx = CGContext(
                        data: ptr.baseAddress,
                        width: w,
                        height: h,
                        bitsPerComponent: 8,
                        bytesPerRow: w * 4,
                        space: colorSpace,
                        bitmapInfo: bitmapInfo
                    ) {
                        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
                    }
                }
                let invH = 1.0 / tan(max(0.2, shot.hFovRad) * 0.5)
                let invV = 1.0 / tan(max(0.2, shot.vFovRad) * 0.5)
                prepared.append(PreparedShot(
                    pixels: buf,
                    width: w,
                    height: h,
                    basis: shot.basis,
                    invTanHalfH: invH,
                    invTanHalfV: invV
                ))
            }

            guard !prepared.isEmpty else { return nil }

            // Center the equirectangular yaw around the first shot's yaw
            let baseYaw = prepared[0].basis.yaw
            var outBytes = [UInt8](repeating: 0, count: outputWidth * outputHeight * 4)

            // Precompute sin/cos tables for horizontal yaw angles
            var sinYaw = [Float](repeating: 0, count: outputWidth)
            var cosYaw = [Float](repeating: 0, count: outputWidth)
            let twoPi: Float = 2.0 * .pi
            for x in 0..<outputWidth {
                let u = (Float(x) + 0.5) / Float(outputWidth)
                let yaw = baseYaw + (u - 0.5) * twoPi
                sinYaw[x] = sin(yaw)
                cosYaw[x] = cos(yaw)
            }

            let invOutH = 1.0 / Float(outputHeight)
            let halfPi: Float = .pi * 0.5

            for y in 0..<outputHeight {
                let v = (Float(y) + 0.5) * invOutH
                let pitch = halfPi - v * .pi // +pi/2 at top (Zenith), -pi/2 at bottom (Nadir)
                let cosP = cos(pitch)
                let sinP = sin(pitch)

                let rowOffset = y * outputWidth * 4

                for x in 0..<outputWidth {
                    let dx = sinYaw[x] * cosP
                    let dy = cosYaw[x] * cosP
                    let dz = sinP

                    var sumR: Float = 0
                    var sumG: Float = 0
                    var sumB: Float = 0
                    var sumW: Float = 0

                    for s in prepared {
                        let f = s.basis.forward
                        let cz = dx * f.x + dy * f.y + dz * f.z
                        if cz <= 0.12 { continue }

                        let r = s.basis.right
                        let u = s.basis.up
                        let cx = dx * r.x + dy * r.y + dz * r.z
                        let cy = dx * u.x + dy * u.y + dz * u.z

                        let invCz = 1.0 / cz
                        let nx = (cx * invCz) * s.invTanHalfH
                        if nx <= -1.0 || nx >= 1.0 { continue }

                        let ny = -(cy * invCz) * s.invTanHalfV
                        if ny <= -1.0 || ny >= 1.0 { continue }

                        // Smooth radial feathering: strongest at frame center, zero at edges
                        let wx = 1.0 - nx * nx
                        let wy = 1.0 - ny * ny
                        let w = (wx * wy) * (wx * wy) + 0.0005

                        let fx = (nx + 1.0) * 0.5 * Float(s.width - 1)
                        let fy = (ny + 1.0) * 0.5 * Float(s.height - 1)

                        let x0 = Int(fx)
                        let y0 = Int(fy)
                        let x1 = min(x0 + 1, s.width - 1)
                        let y1 = min(y0 + 1, s.height - 1)
                        let tx = fx - Float(x0)
                        let ty = fy - Float(y0)

                        let idx00 = (y0 * s.width + x0) * 4
                        let idx10 = (y0 * s.width + x1) * 4
                        let idx01 = (y1 * s.width + x0) * 4
                        let idx11 = (y1 * s.width + x1) * 4

                        let w00 = (1 - tx) * (1 - ty)
                        let w10 = tx * (1 - ty)
                        let w01 = (1 - tx) * ty
                        let w11 = tx * ty

                        let pr = Float(s.pixels[idx00]) * w00
                               + Float(s.pixels[idx10]) * w10
                               + Float(s.pixels[idx01]) * w01
                               + Float(s.pixels[idx11]) * w11

                        let pg = Float(s.pixels[idx00 + 1]) * w00
                               + Float(s.pixels[idx10 + 1]) * w10
                               + Float(s.pixels[idx01 + 1]) * w01
                               + Float(s.pixels[idx11 + 1]) * w11

                        let pb = Float(s.pixels[idx00 + 2]) * w00
                               + Float(s.pixels[idx10 + 2]) * w10
                               + Float(s.pixels[idx01 + 2]) * w01
                               + Float(s.pixels[idx11 + 2]) * w11

                        sumR += pr * w
                        sumG += pg * w
                        sumB += pb * w
                        sumW += w
                    }

                    let outIdx = rowOffset + x * 4
                    if sumW > 0 {
                        let invW = 1.0 / sumW
                        outBytes[outIdx]     = UInt8(min(255.0, max(0.0, sumR * invW)))
                        outBytes[outIdx + 1] = UInt8(min(255.0, max(0.0, sumG * invW)))
                        outBytes[outIdx + 2] = UInt8(min(255.0, max(0.0, sumB * invW)))
                        outBytes[outIdx + 3] = 255
                    } else {
                        // Subtle dark navy sky/ground fallback for uncaptured areas
                        outBytes[outIdx]     = 14
                        outBytes[outIdx + 1] = 18
                        outBytes[outIdx + 2] = 28
                        outBytes[outIdx + 3] = 255
                    }
                }

                if y % 32 == 0 || y == outputHeight - 1 {
                    let pct = Double(y + 1) / Double(outputHeight)
                    await MainActor.run { progress(pct) }
                }
            }

            let stitched: UIImage? = outBytes.withUnsafeMutableBytes { ptr -> UIImage? in
                guard let ctx = CGContext(
                    data: ptr.baseAddress,
                    width: outputWidth,
                    height: outputHeight,
                    bitsPerComponent: 8,
                    bytesPerRow: outputWidth * 4,
                    space: colorSpace,
                    bitmapInfo: bitmapInfo
                ), let cg = ctx.makeImage() else {
                    return nil
                }
                return UIImage(cgImage: cg)
            }
            return stitched
        }.value
    }
}
