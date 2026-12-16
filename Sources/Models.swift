import Foundation
import CoreMotion
import simd
import UIKit

enum CaptureMode: String, CaseIterable, Identifiable {
    case fullSphere = "360° Sphere"
    case horizontal360 = "360° Horizon"
    case wideAngle = "Wide 3×3"

    var id: String { rawValue }

    var shortLabel: String {
        switch self {
        case .fullSphere: return "360°"
        case .horizontal360: return "Horizon"
        case .wideAngle: return "Wide"
        }
    }
}

enum HDRMode: String, CaseIterable, Identifiable {
    case bracket3 = "HDR Bracket"
    case smartHDR = "Smart HDR"
    case standard = "Standard"

    var id: String { rawValue }

    var badgeText: String {
        switch self {
        case .bracket3: return "HDR 3×"
        case .smartHDR: return "HDR Auto"
        case .standard: return "SDR"
        }
    }

    var subtitle: String {
        switch self {
        case .bracket3: return "-2 / 0 / +2 EV Fusion"
        case .smartHDR: return "Apple Smart HDR"
        case .standard: return "Fast Single Shot"
        }
    }
}

enum LensOption: String, CaseIterable, Identifiable {
    case ultraWide = "0.5×"
    case wide = "1×"

    var id: String { rawValue }
}

enum OutputResolution: String, CaseIterable, Identifiable {
    case res4K = "4K"
    case res6K = "6K"

    var id: String { rawValue }

    var width: Int {
        switch self {
        case .res4K: return 4096
        case .res6K: return 6144
        }
    }

    var height: Int { width / 2 }
}

struct CameraBasis: Codable, Equatable {
    let right: SIMD3<Float>
    let up: SIMD3<Float>
    let forward: SIMD3<Float>

    static let identity = CameraBasis(
        right: SIMD3<Float>(1, 0, 0),
        up: SIMD3<Float>(0, 0, 1),
        forward: SIMD3<Float>(0, 1, 0)
    )

    init(right: SIMD3<Float>, up: SIMD3<Float>, forward: SIMD3<Float>) {
        self.right = simd_normalize(right)
        self.up = simd_normalize(up)
        self.forward = simd_normalize(forward)
    }

    init(rotationMatrix m: CMRotationMatrix) {
        let r = SIMD3<Float>(Float(m.m11), Float(m.m21), Float(m.m31))
        let u = SIMD3<Float>(Float(m.m12), Float(m.m22), Float(m.m32))
        let f = SIMD3<Float>(Float(-m.m13), Float(-m.m23), Float(-m.m33))
        self.init(right: r, up: u, forward: f)
    }

    /// World-space yaw in radians (-pi...pi), where forward=(0,1,0) is 0.
    var yaw: Float {
        atan2(forward.x, forward.y)
    }

    /// World-space pitch in radians (-pi/2...pi/2), +pi/2 is straight up (+Z).
    var pitch: Float {
        asin(max(-1.0, min(1.0, forward.z)))
    }

    /// Roll angle in radians (0 when horizon is level).
    var roll: Float {
        atan2(right.z, up.z)
    }
}

struct SphereTarget: Identifiable, Equatable {
    let id: Int
    let direction: SIMD3<Float>
    let ringIndex: Int
    var isCaptured: Bool = false

    static func generate(mode: CaptureMode, startYaw: Float, ultraWide: Bool) -> [SphereTarget] {
        var targets: [SphereTarget] = []
        var idx = 0

        func dir(yawOffsetDeg: Float, pitchDeg: Float) -> SIMD3<Float> {
            let yaw = startYaw + yawOffsetDeg * .pi / 180.0
            let pitch = pitchDeg * .pi / 180.0
            let cp = cos(pitch)
            return simd_normalize(SIMD3<Float>(
                sin(yaw) * cp,
                cos(yaw) * cp,
                sin(pitch)
            ))
        }

        switch mode {
        case .fullSphere:
            let horizonCount = ultraWide ? 8 : 12
            let upperCount = ultraWide ? 6 : 8
            let lowerCount = ultraWide ? 6 : 8
            let ringPitch: Float = ultraWide ? 46.0 : 40.0

            // Horizon ring (ring 0)
            for i in 0..<horizonCount {
                let deg = Float(i) * (360.0 / Float(horizonCount))
                targets.append(SphereTarget(id: idx, direction: dir(yawOffsetDeg: deg, pitchDeg: 0), ringIndex: 0))
                idx += 1
            }
            // Upper ring (ring 1)
            for i in 0..<upperCount {
                let deg = Float(i) * (360.0 / Float(upperCount)) + (180.0 / Float(upperCount))
                targets.append(SphereTarget(id: idx, direction: dir(yawOffsetDeg: deg, pitchDeg: ringPitch), ringIndex: 1))
                idx += 1
            }
            // Lower ring (ring 2)
            for i in 0..<lowerCount {
                let deg = Float(i) * (360.0 / Float(lowerCount)) + (180.0 / Float(lowerCount))
                targets.append(SphereTarget(id: idx, direction: dir(yawOffsetDeg: deg, pitchDeg: -ringPitch), ringIndex: 2))
                idx += 1
            }
            // Zenith & Nadir (ring 3)
            targets.append(SphereTarget(id: idx, direction: dir(yawOffsetDeg: 0, pitchDeg: 85), ringIndex: 3))
            idx += 1
            targets.append(SphereTarget(id: idx, direction: dir(yawOffsetDeg: 0, pitchDeg: -85), ringIndex: 3))

        case .horizontal360:
            let count = ultraWide ? 8 : 12
            for i in 0..<count {
                let deg = Float(i) * (360.0 / Float(count))
                targets.append(SphereTarget(id: idx, direction: dir(yawOffsetDeg: deg, pitchDeg: 0), ringIndex: 0))
                idx += 1
            }

        case .wideAngle:
            let stepYaw: Float = ultraWide ? 34.0 : 24.0
            let stepPitch: Float = ultraWide ? 34.0 : 24.0
            for p in [-stepPitch, 0, stepPitch] {
                for y in [-stepYaw, 0, stepYaw] {
                    targets.append(SphereTarget(id: idx, direction: dir(yawOffsetDeg: y, pitchDeg: p), ringIndex: 0))
                    idx += 1
                }
            }
        }
        return targets
    }
}

struct CapturedShot: Identifiable {
    let id = UUID()
    let targetID: Int?
    let image: UIImage
    let basis: CameraBasis
    let hFovRad: Float
    let vFovRad: Float
    let isHDR: Bool
    let timestamp: Date
}

struct SavedSphereItem: Identifiable, Equatable {
    let id: String
    let url: URL
    let createdAt: Date
    let width: Int
    let height: Int

    var filename: String { url.lastPathComponent }
}
