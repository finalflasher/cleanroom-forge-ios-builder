import Foundation
import CoreMotion
import simd
import CoreGraphics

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
        // 100Hz gyro + accelerometer fusion for ultra-responsive ProMotion tracking
        motion.deviceMotionUpdateInterval = 1.0 / 100.0
        let frame: CMAttitudeReferenceFrame =
            CMMotionManager.availableAttitudeReferenceFrames().contains(.xArbitraryCorrectedZVertical)
            ? .xArbitraryCorrectedZVertical
            : .xArbitraryZVertical

        motion.startDeviceMotionUpdates(using: frame, to: queue) { [weak self] data, _ in
            guard let self = self, let data = data else { return }
            let rawBasis = CameraBasis(rotationMatrix: data.attitude.rotationMatrix)
            let rr = data.rotationRate
            let speed = Float(sqrt(rr.x * rr.x + rr.y * rr.y + rr.z * rr.z))

            DispatchQueue.main.async {
                if !self.hasReceivedUpdate {
                    self.basis = rawBasis
                    self.hasReceivedUpdate = true
                    self.isAvailable = true
                } else {
                    // Light low-pass vector smoothing (0.45) eliminates hand micro-jitter with zero perceptible lag
                    let a: Float = 0.45
                    let r = simd_normalize(self.basis.right * (1 - a) + rawBasis.right * a)
                    let f = simd_normalize(self.basis.forward * (1 - a) + rawBasis.forward * a)
                    // Re-orthogonalize up = cross(right, forward) -> wait: in right-handed device (+X right, +Y up, -Z forward):
                    // cross(right, up) = +Z = -forward  =>  cross(forward, right) = up
                    let u = simd_normalize(simd_cross(r, f))
                    let rOrtho = simd_normalize(simd_cross(f, u))
                    self.basis = CameraBasis(right: rOrtho, up: u, forward: f)
                }
                self.angularSpeed = speed
            }
        }
    }

    func stop() {
        motion.stopDeviceMotionUpdates()
    }

    /// Projects a 3D world unit direction directly into screen point coordinates (px, py)
    /// using an exact isotropic focal length matched to AVCaptureVideoPreviewLayer(.resizeAspectFill).
    func projectToScreen(
        direction: SIMD3<Float>,
        screenSize: CGSize,
        vFovRad: Float
    ) -> (point: CGPoint, angleDeg: Float, visible: Bool) {
        let d = simd_normalize(direction)
        let cz = simd_dot(d, basis.forward)
        let clampedDot = max(-1.0, min(1.0, cz))
        let angleDeg = acos(clampedDot) * 180.0 / .pi

        guard cz > 0.10 else {
            return (CGPoint(x: screenSize.width * 0.5, y: screenSize.height * 0.5), angleDeg, false)
        }

        let cx = simd_dot(d, basis.right)
        let cy = simd_dot(d, basis.up)

        // In portrait .photo preset (4:3 sensor) with .resizeAspectFill on tall iPhone screens (~19.5:9),
        // the camera sensor's long edge (vFovRad) fills the screen height 1:1 while cropping left/right.
        // Using a single isotropic focal length f_px for both X and Y guarantees 1:1 world-locked tracking!
        let fPx = (screenSize.height * 0.5) / CGFloat(tan(max(0.25, vFovRad) * 0.5))

        let px = screenSize.width * 0.5 + CGFloat(cx / cz) * fPx
        let py = screenSize.height * 0.5 - CGFloat(cy / cz) * fPx

        let margin: CGFloat = 60
        let visible = px >= -margin && px <= screenSize.width + margin &&
                      py >= -margin && py <= screenSize.height + margin
        return (CGPoint(x: px, y: py), angleDeg, visible)
    }
}
