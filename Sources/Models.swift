import Foundation
import CoreMotion
import simd
import UIKit
import SwiftUI

enum ThemePreset: String, CaseIterable, Identifiable, Codable {
    case system = "system"
    case gold = "gold"
    case blue = "blue"
    case emerald = "emerald"
    case crimson = "crimson"
    case violet = "violet"
    case mono = "mono"
    case custom = "custom"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system:  return "System"
        case .gold:    return "Pro Gold"
        case .blue:    return "Glacier"
        case .emerald: return "Emerald"
        case .crimson: return "Crimson"
        case .violet:  return "Violet"
        case .mono:    return "Titanium"
        case .custom:  return "Custom"
        }
    }

    var hexString: String {
        switch self {
        case .system:  return "#0A84FF"
        case .gold:    return "#FFD60A"
        case .blue:    return "#38BDF8"
        case .emerald: return "#34D399"
        case .crimson: return "#FF453A"
        case .violet:  return "#BF5AF2"
        case .mono:    return "#9AA0AA"
        case .custom:  return "#FFD60A"
        }
    }

    var swatchColor: Color {
        switch self {
        case .system:  return Color(red: 0.04, green: 0.52, blue: 1.0)
        case .gold:    return Color(red: 1.0, green: 0.84, blue: 0.04)
        case .blue:    return Color(red: 0.22, green: 0.74, blue: 0.97)
        case .emerald: return Color(red: 0.20, green: 0.83, blue: 0.60)
        case .crimson: return Color(red: 1.0, green: 0.27, blue: 0.23)
        case .violet:  return Color(red: 0.75, green: 0.35, blue: 0.95)
        case .mono:    return Color(red: 0.60, green: 0.63, blue: 0.67)
        case .custom:  return Color(red: 1.0, green: 0.84, blue: 0.04)
        }
    }

    var needsDarkForeground: Bool {
        switch self {
        case .gold, .blue, .emerald, .mono:
            return true
        case .system, .crimson, .violet, .custom:
            return false
        }
    }
}

enum StabilityGraphStyle: String, CaseIterable, Identifiable, Codable {
    case mirrored = "Mirrored"
    case bottomUp = "Bottom ↑"
    case topDown  = "Top ↓"

    var id: String { rawValue }
}

enum DotLockMode: String, CaseIterable, Identifiable, Codable {
    case autoGreen   = "Auto (Green)"
    case manualTimer = "Manual"

    var id: String { rawValue }
}

enum CameraBrainMode: String, CaseIterable, Identifiable, Codable {
    case autonomous = "AUTO"
    case hybrid     = "HYBRID"
    case manual     = "MANUAL"

    var id: String { rawValue }
}

struct AutonomousDecision: Equatable {
    let detailMode: CaptureDetailMode
    let maxShutterSeconds: Double
    let burstFrames: Int
    let greenStabilityLimit: Float
    let isShaky: Bool
    let badgeText: String
    let sceneIcon: String
    let isNightScene: Bool

    static func evaluate(
        brainMode: CameraBrainMode,
        iso: Float,
        shutterSeconds: Double,
        shake: Float,
        resolution: OutputResolution,
        evBias: Float
    ) -> AutonomousDecision {
        if brainMode == .manual {
            let plan = resolution.capturePlan(angularSpeed: shake)
            return AutonomousDecision(
                detailMode: resolution.linkedDetailMode,
                maxShutterSeconds: resolution.maxShutterDurationSeconds,
                burstFrames: plan.burstFrames,
                greenStabilityLimit: resolution.greenStabilityThreshold,
                isShaky: plan.isShaky,
                badgeText: "MANUAL · \(resolution.linkedDetailMode.rawValue)",
                sceneIcon: "slider.horizontal.3",
                isNightScene: iso > 550
            )
        }

        let isDaylight = (iso <= 125 && shutterSeconds <= 1.0 / 120.0)
        let isNight = (iso > 550 || shutterSeconds > 1.0 / 20.0)
        let isFastMove = (shake > 0.13)
        let isSteady = (shake <= 0.065)
        let prefix = (brainMode == .hybrid) ? "HYBRID" : "AUTO"
        let hybridBrightBoost = (brainMode == .hybrid && evBias > 0.35)

        if isDaylight && !hybridBrightBoost {
            return AutonomousDecision(
                detailMode: .mp48,
                maxShutterSeconds: 1.0 / 120.0,
                burstFrames: isSteady ? 2 : 1,
                greenStabilityLimit: 0.125,
                isShaky: shake > 0.22,
                badgeText: "\(prefix) · 48MP",
                sceneIcon: "sun.max.fill",
                isNightScene: false
            )
        } else if isNight {
            if isFastMove {
                return AutonomousDecision(
                    detailMode: .mp12,
                    maxShutterSeconds: 1.0 / 25.0,
                    burstFrames: 2,
                    greenStabilityLimit: 0.095,
                    isShaky: true,
                    badgeText: "\(prefix) · 12MP 2×",
                    sceneIcon: "moon.fill",
                    isNightScene: true
                )
            } else {
                return AutonomousDecision(
                    detailMode: .mp12,
                    maxShutterSeconds: isSteady ? (1.0 / 6.0) : (1.0 / 12.0),
                    burstFrames: 4,
                    greenStabilityLimit: 0.060,
                    isShaky: false,
                    badgeText: "\(prefix) · 12MP 4×",
                    sceneIcon: "moon.stars.fill",
                    isNightScene: true
                )
            }
        } else {
            if isFastMove {
                return AutonomousDecision(
                    detailMode: .mp12,
                    maxShutterSeconds: 1.0 / 60.0,
                    burstFrames: hybridBrightBoost ? 2 : 1,
                    greenStabilityLimit: 0.105,
                    isShaky: true,
                    badgeText: "\(prefix) · 12MP",
                    sceneIcon: "bolt.fill",
                    isNightScene: false
                )
            } else {
                let mp: CaptureDetailMode = hybridBrightBoost ? .mp12 : .mp24
                let burst = (isSteady || hybridBrightBoost) ? 3 : 2
                return AutonomousDecision(
                    detailMode: mp,
                    maxShutterSeconds: 1.0 / 30.0,
                    burstFrames: burst,
                    greenStabilityLimit: 0.080,
                    isShaky: false,
                    badgeText: "\(prefix) · \(mp.rawValue) \(burst)×",
                    sceneIcon: "sun.haze.fill",
                    isNightScene: false
                )
            }
        }
    }
}

enum CaptureDetailMode: String, CaseIterable, Identifiable, Codable {
    case mp12 = "12MP"
    case mp24 = "24MP"
    case mp48 = "48MP"

    var id: String { rawValue }

    var targetWidth: Int32 {
        switch self {
        case .mp12: return 4032
        case .mp24: return 5712
        case .mp48: return 8064
        }
    }

    var decodeMaxDimension: Int {
        switch self {
        case .mp12: return 1400
        case .mp24: return 1750
        case .mp48: return 2100
        }
    }
}

enum ThemeColorHelper {
    static func color(fromHex hex: String) -> Color {
        let cleaned = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        guard cleaned.count == 6, let val = UInt64(cleaned, radix: 16) else {
            return Color(red: 1.0, green: 0.84, blue: 0.04)
        }
        let r = Double((val >> 16) & 0xFF) / 255.0
        let g = Double((val >> 8) & 0xFF) / 255.0
        let b = Double(val & 0xFF) / 255.0
        return Color(red: r, green: g, blue: b)
    }

    static func hex(from color: Color) -> String {
        let ui = UIColor(color)
        var r: CGFloat = 1, g: CGFloat = 0.84, b: CGFloat = 0.04, a: CGFloat = 1
        ui.getRed(&r, green: &g, blue: &b, alpha: &a)
        let ri = Int(max(0, min(255, round(r * 255))))
        let gi = Int(max(0, min(255, round(g * 255))))
        let bi = Int(max(0, min(255, round(b * 255))))
        return String(format: "#%02X%02X%02X", ri, gi, bi)
    }

    static func isBrightHex(_ hex: String) -> Bool {
        let cleaned = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        guard cleaned.count == 6, let val = UInt64(cleaned, radix: 16) else { return true }
        let r = Double((val >> 16) & 0xFF) / 255.0
        let g = Double((val >> 8) & 0xFF) / 255.0
        let b = Double(val & 0xFF) / 255.0
        let lum = 0.2126 * r + 0.7152 * g + 0.0722 * b
        return lum > 0.58
    }

    static func hsb(fromHex hex: String) -> (h: Double, s: Double, b: Double) {
        let ui = UIColor(color(fromHex: hex))
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 1
        ui.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        return (Double(h), Double(s), Double(b))
    }
}

enum StitchingEngine: String, CaseIterable, Identifiable, Codable {
    case visionAIHybrid = "vision_ai_hybrid"
    case opencvAutoStitch = "autostitch"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .visionAIHybrid: return "Vision AI + OpenCV"
        case .opencvAutoStitch: return "OpenCV Pure"
        }
    }

    var shortTag: String {
        switch self {
        case .visionAIHybrid: return "VisionAI"
        case .opencvAutoStitch: return "OpenCV"
        }
    }

    var badge: String {
        switch self {
        case .visionAIHybrid: return "NEURAL + C++"
        case .opencvAutoStitch: return "BUILT-IN · C++"
        }
    }

    var subtitle: String {
        switch self {
        case .visionAIHybrid:
            return "Apple Vision Neural Homography + OpenCV SIFT + Locked Shared Focal + GraphCut"
        case .opencvAutoStitch:
            return "Pure OpenCV 5.1 SIFT + Locked Shared Focal + GraphCut + Multi-Band"
        }
    }

    var iconName: String {
        switch self {
        case .visionAIHybrid: return "sparkles"
        case .opencvAutoStitch: return "pano.fill"
        }
    }
}


enum AppFontStyle: String, CaseIterable, Identifiable {
    case sfPro = "sfPro"
    case sfRounded = "sfRounded"
    case newYork = "newYork"
    case sfMono = "sfMono"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .sfPro: return "SF Pro"
        case .sfRounded: return "SF Rounded"
        case .newYork: return "New York"
        case .sfMono: return "SF Mono"
        }
    }

    var design: Font.Design {
        switch self {
        case .sfPro: return .default
        case .sfRounded: return .rounded
        case .newYork: return .serif
        case .sfMono: return .monospaced
        }
    }
}

final class AppSettings: ObservableObject {
    static let shared = AppSettings()

    @AppStorage("spherehdr_save_raw_sessions") var saveRawSessions: Bool = true {
        willSet { objectWillChange.send() }
    }
    @AppStorage("spherehdr_background_processing") var backgroundProcessing: Bool = true {
        willSet { objectWillChange.send() }
    }
    @AppStorage("spherehdr_dynamic_island") var dynamicIslandEnabled: Bool = true {
        willSet { objectWillChange.send() }
    }
    @AppStorage("spherehdr_silent_shutter") var silentShutter: Bool = true {
        willSet { objectWillChange.send() }
    }
    @AppStorage("spherehdr_adaptive_night_fusion") var adaptiveNightFusion: Bool = true {
        willSet { objectWillChange.send() }
    }
    @AppStorage("spherehdr_capture_quality") var captureQuality: Double = 0.65 {
        willSet { objectWillChange.send() }
    }
    @AppStorage("spherehdr_theme_preset") var themePresetRaw: String = ThemePreset.gold.rawValue {
        willSet { objectWillChange.send() }
    }
    @AppStorage("spherehdr_custom_accent_hex") var customAccentHex: String = "#FFD60A" {
        willSet { objectWillChange.send() }
    }
    @AppStorage("spherehdr_show_stability_graph") var showStabilityGraph: Bool = true {
        willSet { objectWillChange.send() }
    }
    @AppStorage("spherehdr_show_telemetry_pill") var showTelemetryPill: Bool = true {
        willSet { objectWillChange.send() }
    }
    @AppStorage("spherehdr_overlay_scale") var overlayScale: Double = 2.0 {
        willSet { objectWillChange.send() }
    }
    @AppStorage("spherehdr_control_bar_scale") var controlBarScale: Double = 2.0 {
        willSet { objectWillChange.send() }
    }
    @AppStorage("spherehdr_ui_text_scale_v2") var uiTextScale: Double = 1.0 {
        willSet { objectWillChange.send() }
    }
    @AppStorage("spherehdr_ui_scale") var uiScale: Double = 1.0 {
        willSet { objectWillChange.send() }
    }
    @AppStorage("spherehdr_font_style") var fontStyleRaw: String = AppFontStyle.sfPro.rawValue {
        willSet { objectWillChange.send() }
    }
    @AppStorage("spherehdr_graph_style") var stabilityGraphStyleRaw: String = StabilityGraphStyle.mirrored.rawValue {
        willSet { objectWillChange.send() }
    }

    // v11.0 Pro Features
    @AppStorage("spherehdr_enable_hdr") var enableHDR: Bool = true {
        willSet { objectWillChange.send() }
    }
    @AppStorage("spherehdr_tag_gps") var tagGPSLocation: Bool = true {
        willSet { objectWillChange.send() }
    }
    @AppStorage("spherehdr_auto_cap_poles") var autoCapPoles: Bool = true {
        willSet { objectWillChange.send() }
    }
    @AppStorage("spherehdr_show_mini_radar") var showMiniRadar: Bool = true {
        willSet { objectWillChange.send() }
    }
    @AppStorage("spherehdr_show_ghost_preview") var showGhostPreview: Bool = true {
        willSet { objectWillChange.send() }
    }
    @AppStorage("spherehdr_capture_detail_mode") var captureDetailModeRaw: String = CaptureDetailMode.mp24.rawValue {
        willSet { objectWillChange.send() }
    }
    @AppStorage("spherehdr_dot_lock_mode") var dotLockModeRaw: String = DotLockMode.autoGreen.rawValue {
        willSet { objectWillChange.send() }
    }
    @AppStorage("spherehdr_dot_lock_duration") var dotLockDuration: Double = 1.2 {
        willSet { objectWillChange.send() }
    }
    @AppStorage("spherehdr_camera_brain_mode") var cameraBrainModeRaw: String = CameraBrainMode.autonomous.rawValue {
        willSet { objectWillChange.send() }
    }

    @AppStorage("spherehdr_stitch_engine") var engineRaw: String = StitchingEngine.visionAIHybrid.rawValue {
        willSet { objectWillChange.send() }
    }

    var engine: StitchingEngine {
        get { StitchingEngine(rawValue: engineRaw) ?? .visionAIHybrid }
        set { engineRaw = newValue.rawValue }
    }

    var themePreset: ThemePreset {
        get { ThemePreset(rawValue: themePresetRaw) ?? .gold }
        set { themePresetRaw = newValue.rawValue }
    }

    var fontStyle: AppFontStyle {
        get { AppFontStyle(rawValue: fontStyleRaw) ?? .sfPro }
        set { fontStyleRaw = newValue.rawValue }
    }

    var stabilityGraphStyle: StabilityGraphStyle {
        get { StabilityGraphStyle(rawValue: stabilityGraphStyleRaw) ?? .mirrored }
        set { stabilityGraphStyleRaw = newValue.rawValue }
    }

    var captureDetailMode: CaptureDetailMode {
        get { CaptureDetailMode(rawValue: captureDetailModeRaw) ?? .mp24 }
        set { captureDetailModeRaw = newValue.rawValue }
    }

    var dotLockMode: DotLockMode {
        get { DotLockMode(rawValue: dotLockModeRaw) ?? .autoGreen }
        set { dotLockModeRaw = newValue.rawValue }
    }

    var cameraBrainMode: CameraBrainMode {
        get { CameraBrainMode(rawValue: cameraBrainModeRaw) ?? .autonomous }
        set { cameraBrainModeRaw = newValue.rawValue }
    }

    // MARK: - Material You Full-App Dynamic Tonal Palette
    var accentHex: String {
        switch themePreset {
        case .custom: return customAccentHex
        default:      return themePreset.hexString
        }
    }

    var accentColor: Color {
        switch themePreset {
        case .custom: return ThemeColorHelper.color(fromHex: customAccentHex)
        default:      return themePreset.swatchColor
        }
    }

    var accentForeground: Color {
        if themePreset == .custom {
            return ThemeColorHelper.isBrightHex(customAccentHex) ? .black : .white
        }
        return themePreset.needsDarkForeground ? .black : .white
    }

    private var seedHSB: (h: Double, s: Double, b: Double) {
        ThemeColorHelper.hsb(fromHex: accentHex)
    }

    /// Deep Material You tinted canvas background (changes across entire app with chosen color!)
    var surfaceBackground: Color {
        let t = seedHSB
        let sat = t.s < 0.08 ? 0.04 : min(0.42, max(0.24, t.s * 0.45))
        return Color(hue: t.h, saturation: sat, brightness: 0.09)
    }

    /// Elevated Material You tinted card surface
    var cardBackground: Color {
        let t = seedHSB
        let sat = t.s < 0.08 ? 0.05 : min(0.48, max(0.28, t.s * 0.52))
        return Color(hue: t.h, saturation: sat, brightness: 0.16)
    }

    /// Higher-elevation Material You tinted surface (segmented controls, pills, active tiles)
    var elevatedSurface: Color {
        let t = seedHSB
        let sat = t.s < 0.08 ? 0.06 : min(0.54, max(0.32, t.s * 0.58))
        return Color(hue: t.h, saturation: sat, brightness: 0.23)
    }

    /// Translucent Material You tinted glass for live camera HUD panels
    var hudGlassBackground: Color {
        let t = seedHSB
        let sat = t.s < 0.08 ? 0.05 : min(0.50, max(0.30, t.s * 0.54))
        return Color(hue: t.h, saturation: sat, brightness: 0.14).opacity(0.84)
    }

    /// Subtle accent-tinted border for cards & HUD glass panels
    var tonalBorder: Color {
        accentColor.opacity(0.34)
    }

    var dividerColor: Color {
        accentColor.opacity(0.20)
    }

    var primaryText: Color {
        let t = seedHSB
        return Color(hue: t.h, saturation: t.s < 0.08 ? 0.0 : 0.06, brightness: 0.98)
    }

    var secondaryText: Color {
        let t = seedHSB
        return Color(hue: t.h, saturation: t.s < 0.08 ? 0.0 : 0.18, brightness: 0.76)
    }

    /// Ensures iOS Toggle switch tracks always have strong contrast behind the white thumb (fixes washed-out white Titanium switches).
    var toggleTintColor: Color {
        let t = seedHSB
        if themePreset == .mono || (t.s < 0.16 && t.b > 0.72) {
            return Color(red: 0.44, green: 0.47, blue: 0.53)
        }
        return accentColor
    }

    var preferredColorScheme: ColorScheme? { .dark }

    var qualityTierLabel: String {
        if captureQuality < 0.34 { return "Fast" }
        if captureQuality < 0.68 { return "Balanced" }
        return "Max Detail"
    }

    func adaptiveCapturePlan(angularSpeed: Float) -> (burstFrames: Int, holdSeconds: CGFloat, isShaky: Bool, badge: String) {
        let q = max(0.0, min(1.0, captureQuality))
        guard adaptiveNightFusion else {
            let hold = CGFloat(0.28 + q * 0.32)
            return (1, hold, angularSpeed > 0.32, "STANDARD")
        }

        if angularSpeed <= 0.05 {
            let frames = q >= 0.68 ? 4 : (q >= 0.34 ? 3 : 2)
            let hold = CGFloat(0.30 + q * 0.55)
            return (frames, hold, false, "STILL · \(frames)× FUSION")
        } else if angularSpeed <= 0.14 {
            let frames = q >= 0.55 ? 3 : 2
            let hold = CGFloat(0.28 + q * 0.38)
            return (frames, hold, false, "STEADY · \(frames)×")
        } else {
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
    case res8K = "8K"

    var id: String { rawValue }

    var width: Int {
        switch self {
        case .res4K: return 4096
        case .res6K: return 6144
        case .res8K: return 8192
        }
    }

    var height: Int { width / 2 }

    var linkedDetailMode: CaptureDetailMode {
        switch self {
        case .res4K: return .mp12
        case .res6K: return .mp24
        case .res8K: return .mp48
        }
    }

    /// Maximum allowed shutter exposure duration (seconds) matched to each resolution tier:
    /// 4K = fast handheld (1/60s), 6K = balanced (1/30s), 8K = steady low-ISO detail (1/8s)
    var maxShutterDurationSeconds: Double {
        switch self {
        case .res4K: return 1.0 / 60.0
        case .res6K: return 1.0 / 30.0
        case .res8K: return 1.0 / 8.0
        }
    }

    /// Auto-Green stability threshold (rad/s): 4K is forgiving for handheld, 8K waits for rock-steady hold
    var greenStabilityThreshold: Float {
        switch self {
        case .res4K: return 0.115
        case .res6K: return 0.080
        case .res8K: return 0.055
        }
    }

    var profileTitle: String {
        switch self {
        case .res4K: return "Fast"
        case .res6K: return "Balanced"
        case .res8K: return "Max Detail"
        }
    }

    var profileToast: String {
        switch self {
        case .res4K: return "4K · Fast (12MP · Quick Shutter ≤1/60s)"
        case .res6K: return "6K · Balanced (24MP · Normal 1/30–1/50s)"
        case .res8K: return "8K · Max Detail (48MP · Steady Slow Shutter)"
        }
    }

    func capturePlan(angularSpeed: Float) -> (burstFrames: Int, isShaky: Bool) {
        switch self {
        case .res4K:
            // Fast handheld: 1x crisp fast shutter (2x only when completely still)
            return (angularSpeed <= 0.04 ? 2 : 1, angularSpeed > 0.18)
        case .res6K:
            // Balanced everyday pro: 2-3x fusion when steady
            let frames = angularSpeed <= 0.08 ? 3 : (angularSpeed <= 0.15 ? 2 : 1)
            return (frames, angularSpeed > 0.16)
        case .res8K:
            // Tripod / rock-steady max detail: 4x deep fusion for ultra-clean 8K
            let frames = angularSpeed <= 0.06 ? 4 : (angularSpeed <= 0.12 ? 3 : 2)
            return (frames, angularSpeed > 0.12)
        }
    }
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
