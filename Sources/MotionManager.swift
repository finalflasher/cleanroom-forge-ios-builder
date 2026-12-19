import Foundation
import CoreMotion
import simd
import CoreGraphics

final class MotionManager: ObservableObject {
    static var latestRotRateDegPerSec: Float = 0
    static var latestNodalDriftCm: Float = 0
    private let motion = CMMotionManager()
    private let queue = OperationQueue()

    @Published var basis: CameraBasis = .identity
    @Published var angularSpeed: Float = 0
    @Published var isAvailable: Bool = false

    // 6-DoF Hardware Nodal-Point Drift Estimator (userAcceleration double-integration + ZUPT)
    @Published var nodalDriftCm: Float = 0
    @Published var isNodalDrifting: Bool = false

    private var hasReceivedUpdate = false
    private var velocityWorld = SIMD3<Float>(0, 0, 0)
    private var positionWorld = SIMD3<Float>(0, 0, 0)
    private var lastMotionTime: TimeInterval = 0
    private var wasDrifting: Bool = false

    init() {
        queue.name = "com.finalflasher.spherehdr.motion"
        queue.maxConcurrentOperationCount = 1
    }

    func resetNodalAnchor() {
        queue.addOperation { [weak self] in
            self?.velocityWorld = SIMD3<Float>(0, 0, 0)
            self?.positionWorld = SIMD3<Float>(0, 0, 0)
            self?.wasDrifting = false
        }
        DispatchQueue.main.async {
            self.nodalDriftCm = 0
            self.isNodalDrifting = false
        }
    }

    func start() {
        guard motion.isDeviceMotionAvailable else {
            DispatchQueue.main.async { self.isAvailable = false }
            return
        }
        motion.deviceMotionUpdateInterval = 1.0 / 100.0
        let avail = CMMotionManager.availableAttitudeReferenceFrames()
        let frame: CMAttitudeReferenceFrame
        if avail.contains(.xTrueNorthZVertical) {
            frame = .xTrueNorthZVertical
        } else if avail.contains(.xMagneticNorthZVertical) {
            frame = .xMagneticNorthZVertical
        } else if avail.contains(.xArbitraryCorrectedZVertical) {
            frame = .xArbitraryCorrectedZVertical
        } else {
            frame = .xArbitraryZVertical
        }

        motion.startDeviceMotionUpdates(using: frame, to: queue) { [weak self] data, _ in
            guard let self = self, let data = data else { return }
            let rawBasis = CameraBasis(rotationMatrix: data.attitude.rotationMatrix)
            let rr = data.rotationRate
            let speed = Float(sqrt(rr.x * rr.x + rr.y * rr.y + rr.z * rr.z))
            MotionManager.latestRotRateDegPerSec = speed * 180.0 / .pi
            MotionManager.latestNodalDriftCm = simd_length(self.positionWorld) * 100.0

            // 6-DoF Nodal-Point Drift Estimation via gravity-subtracted userAcceleration
            let dt: Float
            if self.lastMotionTime > 0 {
                dt = Float(min(0.05, max(0.001, data.timestamp - self.lastMotionTime)))
            } else {
                dt = 0.01
            }
            self.lastMotionTime = data.timestamp

            let ua = data.userAcceleration
            let aMagG = Float(sqrt(ua.x * ua.x + ua.y * ua.y + ua.z * ua.z))
            if aMagG < 0.035 {
                // Zero-Velocity Update (ZUPT): phone is stationary -> damp velocity fast
                self.velocityWorld *= 0.80
                self.positionWorld *= 0.985
            } else {
                // Project device-frame linear acceleration (in m/s^2) into world coordinates
                let ax = Float(ua.x) * 9.81
                let ay = Float(ua.y) * 9.81
                let az = Float(ua.z) * 9.81
                let aWorld = rawBasis.right * ax + rawBasis.up * ay - rawBasis.forward * az
                self.velocityWorld = (self.velocityWorld + aWorld * dt) * 0.94
                self.positionWorld = (self.positionWorld + self.velocityWorld * dt) * 0.992
            }

            let driftCm = min(60.0, simd_length(self.positionWorld) * 100.0)
            let drifting = self.wasDrifting ? (driftCm > 4.5) : (driftCm > 7.5)
            self.wasDrifting = drifting

            DispatchQueue.main.async {
                if !self.hasReceivedUpdate {
                    self.basis = rawBasis
                    self.hasReceivedUpdate = true
                    self.isAvailable = true
                } else {
                    let a: Float = 0.45
                    let r = simd_normalize(self.basis.right * (1 - a) + rawBasis.right * a)
                    let f = simd_normalize(self.basis.forward * (1 - a) + rawBasis.forward * a)
                    let u = simd_normalize(simd_cross(r, f))
                    let rOrtho = simd_normalize(simd_cross(f, u))
                    self.basis = CameraBasis(right: rOrtho, up: u, forward: f)
                }
                self.angularSpeed = speed
                self.nodalDriftCm = driftCm
                self.isNodalDrifting = drifting
            }
        }
    }

    func stop() {
        motion.stopDeviceMotionUpdates()
        lastMotionTime = 0
    }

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
        let fPx = (screenSize.height * 0.5) / CGFloat(tan(max(0.25, vFovRad) * 0.5))

        let px = screenSize.width * 0.5 + CGFloat(cx / cz) * fPx
        let py = screenSize.height * 0.5 - CGFloat(cy / cz) * fPx

        let margin: CGFloat = 60
        let visible = px >= -margin && px <= screenSize.width + margin &&
                      py >= -margin && py <= screenSize.height + margin
        return (CGPoint(x: px, y: py), angleDeg, visible)
    }
}
