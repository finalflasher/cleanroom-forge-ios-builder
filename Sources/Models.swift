import Foundation
import CoreMotion
import simd
import UIKit
import SwiftUI

enum StitchingEngine: String, CaseIterable, Identifiable, Codable {
    case opencvAutoStitch = "autostitch"

    var id: String { rawValue }

    var title: String { "OpenCV AutoStitch" }
    var shortTag: String { "AutoStitch" }
    var badge: String { "BUILT-IN · C++" }
    var subtitle: String {
        "Full OpenCV 5.1 cv::Stitcher on raw photos: Global 3D Bundle Adjustment, Wave Correction, Max-Flow GraphCut & Multi-Band"
    }
    var iconName: String { "pano.fill" }
}

final class AppSettings: ObservableObject {
    static let shared = AppSettings()

    @AppStorage("spherehdr_save_raw_sessions") var saveRawSessions: Bool = true {
        willSet { objectWillChange.send() }
    }
    @AppStorage("spherehdr_background_processing") var backgroundProcessing: Bool = true {
        willSet { objectWillChange.send() }
    }
    @AppStorage("spherehdr_silent_shutter") var silentShutter: Bool = true {
        willSet { objectWillChange.send() }
    }
    /// Adaptive Night-Mode Multi-Frame Fusion: automatically blends multiple frames when steady, shoots fast when shaky.
    @AppStorage("spherehdr_adaptive_night_fusion") var adaptiveNightFusion: Bool = true {
        willSet { objectWillChange.send() }
    }
    /// 0.0 = Fast Capture, 0.5 = Balanced, 1.0 = Max Quality / Ultra-Still Multi-Frame Fusion
    @AppStorage("spherehdr_capture_quality") var captureQuality: Double = 0.65 {
        willSet { objectWillChange.send() }
    }

    var engine: StitchingEngine { .opencvAutoStitch }

    var qualityTierLabel: String {
        if captureQuality < 0.34 { return "Fast" }
        if captureQuality < 0.68 { return "Balanced" }
        return "Max Detail"
    }

    /// Computes how many frames to blend and how long to wait for stillness given current live gyro speed.
    func adaptiveCapturePlan(angularSpeed: Float) -> (burstFrames: Int, holdSeconds: CGFloat, isShaky: Bool, badge: String) {
        let q = max(0.0, min(1.0, captureQuality))
        guard adaptiveNightFusion else {
            let hold = CGFloat(0.28 + q * 0.32)
            return (1, hold, angularSpeed > 0.32, "STANDARD")
        }

        // Dynamic stability tiers:
        // Rock-solid (<= 0.05 rad/s): Night-Mode multi-frame fusion (2..4 frames based on quality slider)
        // Steady (0.05..0.14 rad/s): Quick multi-frame fusion (2..3 frames)
        // Shaky (> 0.14 rad/s): Fast single capture (no slow shutter wait, prevents motion blur!)
        if angularSpeed <= 0.05 {
            let frames = q >= 0.68 ? 4 : (q >= 0.34 ? 3 : 2)
            let hold = CGFloat(0.30 + q * 0.55)
            return (frames, hold, false, "STILL · \(frames)× FUSION")
        } else if angularSpeed <= 0.14 {
            let frames = q >= 0.55 ? 3 : 2
            let hold = CGFloat(0.28 + q * 0.38)
            return (frames, hold, false, "STEADY · \(frames)×")
        } else {
            // Shaky hand: do NOT wait long or drag shutter — shoot fast!
            let hold = CGFloat(0.22 + q * 0.12)
            return (1, hold, true, "SHAKY · FAST 1×")
        }
    }
}

enum CaptureMode: String, CaseIterable, Identifiable, Codable {
    case fullSphere = "SPHERE"
    case horizontal360 = "HORIZON"
    case wideAngle = "WIDE"

    var id: String { rawValue }
}

enum HDRMode: String, CaseIterable, Identifiable, Codable {
    case bracket3 = "HDR 3×"
    case smartHDR = "HDR"
    case standard = "OFF"

    var id: String { rawValue }

    var subtitle: String {
        switch self {
        case .bracket3: return "True EDR · -2 / 0 / +2 EV Radiance"
        case .smartHDR: return "True EDR · Apple Gain Map"
        case .standard: return "Standard SDR"
        }
    }
}

enum FPSMode: String, CaseIterable, Identifiable {
    case auto = "AUTO"
    case fps60 = "60"
    case fps30 = "30"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .auto: return "AUTO FPS"
        case .fps60: return "60 FPS"
        case .fps30: return "30 FPS"
        }
    }
}

enum LensOption: String, CaseIterable, Identifiable {
    case ultraWide = "0.5×"
    case wide = "1×"

    var id: String { rawValue }
}

enum OutputResolution: String, CaseIterable, Identifiable, Codable {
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

/// Linear Display P3 Float32 HDR buffer (values > 1.0 represent real EDR luminance headroom).
struct HDRBuffer {
    let width: Int
    let height: Int
    var rgb: [Float]
    let isEDR: Bool
}

struct CaptureBounds {
    let minX: Int
    let maxX: Int
    let minY: Int
    let maxY: Int

    var width: Int { max(1, maxX - minX + 1) }
    var height: Int { max(1, maxY - minY + 1) }
}

struct StitchedResult: Identifiable {
    let id = UUID()
    let sdrImage: UIImage
    let edrImage: UIImage
    let hdrBuffer: HDRBuffer
    let jpegDataWithGainMapAndGPano: Data
    let savedItem: SavedSphereItem?
    let centerPitchRad: Float
    let bounds: CaptureBounds
    let isPartialSphere: Bool
    let isEDR: Bool
    let engine: StitchingEngine
    let elapsedSeconds: Double
    let diagnosticSummary: String
}

struct GalleryViewerPayload: Identifiable {
    let id = UUID()
    let image: UIImage
    let url: URL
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
        let r = SIMD3<Float>(Float(m.m11), Float(m.m12), Float(m.m13))
        let u = SIMD3<Float>(Float(m.m21), Float(m.m22), Float(m.m23))
        let f = SIMD3<Float>(Float(-m.m31), Float(-m.m32), Float(-m.m33))
        self.init(right: r, up: u, forward: f)
    }

    var yaw: Float { atan2(forward.x, forward.y) }
    var pitch: Float { asin(max(-1.0, min(1.0, forward.z))) }
    var roll: Float { atan2(right.z, up.z) }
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
            return simd_normalize(SIMD3<Float>(sin(yaw) * cp, cos(yaw) * cp, sin(pitch)))
        }

        switch mode {
        case .fullSphere:
            let horizonCount = ultraWide ? 8 : 12
            let upperCount = ultraWide ? 6 : 8
            let lowerCount = ultraWide ? 6 : 8
            let ringPitch: Float = ultraWide ? 46.0 : 40.0

            for i in 0..<horizonCount {
                let deg = Float(i) * (360.0 / Float(horizonCount))
                targets.append(SphereTarget(id: idx, direction: dir(yawOffsetDeg: deg, pitchDeg: 0), ringIndex: 0))
                idx += 1
            }
            for i in 0..<upperCount {
                let deg = Float(i) * (360.0 / Float(upperCount)) + (180.0 / Float(upperCount))
                targets.append(SphereTarget(id: idx, direction: dir(yawOffsetDeg: deg, pitchDeg: ringPitch), ringIndex: 1))
                idx += 1
            }
            for i in 0..<lowerCount {
                let deg = Float(i) * (360.0 / Float(lowerCount)) + (180.0 / Float(lowerCount))
                targets.append(SphereTarget(id: idx, direction: dir(yawOffsetDeg: deg, pitchDeg: -ringPitch), ringIndex: 2))
                idx += 1
            }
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
    let hdrBuffer: HDRBuffer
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
    let engineTag: String?

    var filename: String { url.lastPathComponent }
}

struct RawFrameMeta: Codable, Identifiable {
    let index: Int
    let targetID: Int?
    let width: Int
    let height: Int
    let isEDR: Bool
    let basis: CameraBasis
    let hFovRad: Float
    let vFovRad: Float
    let timestamp: Date
    let filename: String

    var id: Int { index }
}

struct RawCaptureSession: Codable, Identifiable, Equatable {
    let id: String
    let createdAt: Date
    let captureMode: String
    let hdrMode: String
    let defaultResolution: String
    let frames: [RawFrameMeta]
    let totalBytes: Int64

    static func == (lhs: RawCaptureSession, rhs: RawCaptureSession) -> Bool {
        lhs.id == rhs.id
    }

    var formattedSize: String {
        let mb = Double(totalBytes) / (1024.0 * 1024.0)
        return String(format: "%.1f MB", mb)
    }
}
