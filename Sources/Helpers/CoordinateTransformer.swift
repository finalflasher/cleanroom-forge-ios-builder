import Foundation
import CoreGraphics

struct CoordinateTransformer {
    /// Converts spherical coordinates to 2D projection space
    static func project(yaw: Double, pitch: Double, width: CGFloat, height: CGFloat) -> CGPoint {
        let x = (yaw + .pi) / (2 * .pi) * width
        let y = (pitch + .pi / 2) / .pi * height
        return CGPoint(x: x, y: y)
    }
    
    /// Normalizes input angles to radians
    static func normalize(angle: Double) -> Double {
        var a = angle.truncatingRemainder(dividingBy: 2 * .pi)
        if a > .pi { a -= 2 * .pi }
        if a < -.pi { a += 2 * .pi }
        return a
    }
    
    /// Validates frame bounds for stitching
    static func isInside(point: CGPoint, rect: CGRect) -> Bool {
        return rect.contains(point)
    }
    
    /// Calculates variance for image quality verification
    static func calculateBlurScore(pixelBuffer: [Float]) -> Float {
        let avg = pixelBuffer.reduce(0, +) / Float(pixelBuffer.count)
        let sumSq = pixelBuffer.map { pow($0 - avg, 2) }.reduce(0, +)
        return sumSq / Float(pixelBuffer.count)
    }
}