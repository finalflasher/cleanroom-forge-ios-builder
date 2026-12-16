import Foundation
import CoreMotion
import simd
import Combine

struct ProjectedTarget: Identifiable {
    let id: Int
    let normalizedX: CGFloat
    let normalizedY: CGFloat
    let angleDegrees: Float
    let isCaptured: Bool
    let isVisible: Bool
}

final class MotionManager: ObservableObject {
    private let motion = CMMotionManager()
    private let queue = OperationQueue()

    @Published var basis: CameraBasis = .identity
    @Published var angularSpeed: Float = 0
    @Published var isAvailable: Bool = false

    private var hasReceivedUpdate = false

    init() {
        queue.name = "com.finalflasher.spherehdr.motion"
        queue.maxConcurrentOperationCount = 1
    }

    func start() {
        guard motion.isDeviceMotionAvailable else {
            DispatchQueue.main.async { self.isAvailable = false }
            return
        }
        motion.deviceMotionUpdateInterval = 1.0 / 60.0
        let frame: CMAttitudeReferenceFrame =
            CMMotionManager.availableAttitudeReferenceFrames().contains(.xArbitraryCorrectedZVertical)
            ? .xArbitraryCorrectedZVertical
            : .xArbitraryZVertical

        motion.startDeviceMotionUpdates(using: frame, to: queue) { [weak self] data, _ in
            guard let self = self, let data = data else { return }
            let b = CameraBasis(rotationMatrix: data.attitude.rotationMatrix)
            let rr = data.rotationRate
            let speed = Float(sqrt(rr.x * rr.x + rr.y * rr.y + rr.z * rr.z))

            DispatchQueue.main.async {
                self.basis = b
                self.angularSpeed = speed
                if !self.hasReceivedUpdate {
                    self.hasReceivedUpdate = true
                    self.isAvailable = true
                }
            }
        }
    }

    func stop() {
        motion.stopDeviceMotionUpdates()
    }

    /// Projects a 3D world unit direction into normalized portrait screen coords (0...1, 0...1).
    func project(direction: SIMD3<Float>, hFovRad: Float, vFovRad: Float) -> (x: CGFloat, y: CGFloat, angleDeg: Float, visible: Bool) {
        let d = simd_normalize(direction)
        let cz = simd_dot(d, basis.forward)
        let clampedDot = max(-1.0, min(1.0, cz))
        let angleDeg = acos(clampedDot) * 180.0 / .pi

        guard cz > 0.08 else {
            return (0.5, 0.5, angleDeg, false)
        }

        let cx = simd_dot(d, basis.right)
        let cy = simd_dot(d, basis.up)

        let tanHalfH = tan(max(0.2, hFovRad) * 0.5)
        let tanHalfV = tan(max(0.2, vFovRad) * 0.5)

        let nx = (cx / cz) / tanHalfH
        let ny = -(cy / cz) / tanHalfV

        let u = CGFloat((nx + 1.0) * 0.5)
        let v = CGFloat((ny + 1.0) * 0.5)
        let visible = u >= -0.15 && u <= 1.15 && v >= -0.15 && v <= 1.15
        return (u, v, angleDeg, visible)
    }
}
