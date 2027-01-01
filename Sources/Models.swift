// v12.5.0 build 33
import Foundation
import Darwin
import os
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
    let recommendedResolution: OutputResolution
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
        evBias: Float,
        lens: LensOption = .ultraWide
    ) -> AutonomousDecision {
        if brainMode == .manual {
            let plan = resolution.capturePlan(angularSpeed: shake)
            return AutonomousDecision(
                detailMode: .mp12,
                recommendedResolution: resolution,
                maxShutterSeconds: resolution.maxShutterDurationSeconds,
                burstFrames: plan.burstFrames,
                greenStabilityLimit: resolution.greenStabilityThreshold,
                isShaky: plan.isShaky,
                badgeText: "MANUAL · \(resolution.rawValue)",
                sceneIcon: "slider.horizontal.3",
                isNightScene: iso > 550
            )
        }

        let isBrightDaylight = (iso <= 125 && shutterSeconds <= 1.0 / 120.0)
        let isGoodLight = (iso <= 320 && shutterSeconds <= 1.0 / 50.0)
        let isLongShutter = (iso > 550 || shutterSeconds > 1.0 / 20.0)
        let isFastMove = (shake > 0.13)
        let isSteady = (shake <= 0.065)
        let prefix = (brainMode == .hybrid) ? "HYBRID" : "AUTO"
        let hybridBrightBoost = (brainMode == .hybrid && evBias > 0.35)

        if isBrightDaylight && !hybridBrightBoost {
            // Bright daylight / fast shutter: unlock 12K (0.5x) to 16K (1x) via 48MP->12MP hardware pixel binning
            let targetRes: OutputResolution = (lens == .wide) ? .res16K : .res12K
            return AutonomousDecision(
                detailMode: .mp12,
                recommendedResolution: targetRes,
                maxShutterSeconds: 1.0 / 120.0,
                burstFrames: isSteady ? 2 : 1,
                greenStabilityLimit: 0.125,
                isShaky: shake > 0.22,
                badgeText: "\(prefix) · \(targetRes.rawValue)",
                sceneIcon: "sun.max.fill",
                isNightScene: false
            )
        } else if isGoodLight && !hybridBrightBoost {
            // Enough shutter speed: 10K crisp detail
            let targetRes: OutputResolution = (lens == .wide && isSteady) ? .res12K : .res10K
            let burst = isFastMove ? 1 : 2
            return AutonomousDecision(
                detailMode: .mp12,
                recommendedResolution: targetRes,
                maxShutterSeconds: 1.0 / 50.0,
                burstFrames: burst,
                greenStabilityLimit: 0.095,
                isShaky: isFastMove,
                badgeText: "\(prefix) · \(targetRes.rawValue) \(burst)×",
                sceneIcon: "sun.haze.fill",
                isNightScene: false
            )
        } else if isLongShutter {
            // Long shutter / low light: keep 8K minimum floor with multi-frame noise fusion
            if isFastMove {
                return AutonomousDecision(
                    detailMode: .mp12,
                    recommendedResolution: .res8K,
                    maxShutterSeconds: 1.0 / 25.0,
                    burstFrames: 2,
                    greenStabilityLimit: 0.095,
                    isShaky: true,
                    badgeText: "\(prefix) · 8K 2×",
                    sceneIcon: "moon.fill",
                    isNightScene: true
                )
            } else {
                return AutonomousDecision(
                    detailMode: .mp12,
                    recommendedResolution: .res8K,
                    maxShutterSeconds: isSteady ? (1.0 / 6.0) : (1.0 / 12.0),
                    burstFrames: 4,
                    greenStabilityLimit: 0.060,
                    isShaky: false,
                    badgeText: "\(prefix) · 8K 4×",
                    sceneIcon: "moon.stars.fill",
                    isNightScene: true
                )
            }
        } else {
            // Moderate indoor light: crisp 8K default
            let burst = isFastMove ? 1 : ((isSteady || hybridBrightBoost) ? 3 : 2)
            return AutonomousDecision(
                detailMode: .mp12,
                recommendedResolution: .res8K,
                maxShutterSeconds: 1.0 / 30.0,
                burstFrames: burst,
                greenStabilityLimit: 0.080,
                isShaky: isFastMove,
                badgeText: "\(prefix) · 8K \(burst)×",
                sceneIcon: isFastMove ? "bolt.fill" : "sun.haze.fill",
                isNightScene: false
            )
        }
    }
}

/// Hardware 48MP -> 12MP Quad-Bayer pixel-binned capture (4032x3024 native on iPhone 16 Pro Main & Ultra-Wide).
enum CaptureDetailMode: String, CaseIterable, Identifiable, Codable {
    case mp12 = "12MP"

    var id: String { rawValue }

    var targetWidth: Int32 { 4032 }

    var decodeMaxDimension: Int { 3072 }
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
    case huginLibpano = "hugin_libpano13"
    case aiGyroParallax = "ai_gyro_parallax"
    case visionAIHybrid = "vision_ai_hybrid"
    case opencvAutoStitch = "autostitch"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .aiGyroParallax:   return "AI Gyro-Lock + Parallax"
        case .huginLibpano:     return "Hugin Core (libpano13)"
        case .visionAIHybrid:   return "Vision AI + OpenCV"
        case .opencvAutoStitch: return "OpenCV Pure"
        }
    }

    var shortTag: String {
        switch self {
        case .aiGyroParallax:   return "AI-Gyro"
        case .huginLibpano:     return "Hugin"
        case .visionAIHybrid:   return "VisionAI"
        case .opencvAutoStitch: return "OpenCV"
        }
    }

    var badge: String {
        switch self {
        case .aiGyroParallax:   return "OFFLINE AI"
        case .huginLibpano:     return "LIBPANO13"
        case .visionAIHybrid:   return "APPLE AI"
        case .opencvAutoStitch: return "CLASSIC C++"
        }
    }

    var subtitle: String {
        switch self {
        case .aiGyroParallax:
            return "XFeat CoreML AI + Gyro-Locked SO(3) + Optical-Flow Parallax Warp"
        case .huginLibpano:
            return "Hugin libpano13 MINPACK LM + Radial Lens Undistort + XFeat AI"
        case .visionAIHybrid:
            return "Classic Apple Vision AI + OpenCV BundleAdjuster"
        case .opencvAutoStitch:
            return "Classic OpenCV SIFT feature matching"
        }
    }

    var iconName: String {
        switch self {
        case .aiGyroParallax:   return "cpu"
        case .huginLibpano:     return "globe.americas.fill"
        case .visionAIHybrid:   return "sparkles"
        case .opencvAutoStitch: return "pano.fill"
        }
    }

    var bridgeStitchMode: Int32 {
        switch self {
        case .aiGyroParallax:   return 1
        case .huginLibpano:     return 2
        case .visionAIHybrid:   return 0
        case .opencvAutoStitch: return 0
        }
    }
}


enum SphereTargetDensity: String, CaseIterable, Identifiable, Codable {
    case standard = "standard"
    case dense = "dense"
    case ultra = "ultra"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .standard: return "Standard"
        case .dense:    return "Dense"
        case .ultra:    return "Ultra"
        }
    }

    var shortLabel: String {
        switch self {
        case .standard: return "22"
        case .dense:    return "34"
        case .ultra:    return "46"
        }
    }

    var subtitle: String {
        switch self {
        case .standard: return "22 dots (0.5×) · Faster capture"
        case .dense:    return "34 dots (0.5×) · More overlap for cleaner seams"
        case .ultra:    return "46 dots (0.5×) · Max overlap for tight indoor rooms"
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
    @AppStorage("spherehdr_font_style_v2") var fontStyleRaw: String = AppFontStyle.sfRounded.rawValue {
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
    @AppStorage("spherehdr_show_touch_indicator") var showTouchIndicator: Bool = false {
        willSet { objectWillChange.send() }
    }
    @AppStorage("spherehdr_capture_detail_mode") var captureDetailModeRaw: String = CaptureDetailMode.mp12.rawValue {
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

    @AppStorage("spherehdr_stitch_engine") var engineRaw: String = StitchingEngine.aiGyroParallax.rawValue {
        willSet { objectWillChange.send() }
    }
    @AppStorage("spherehdr_debug_multi_engine_compare") var debugMultiEngineCompare: Bool = false {
        willSet { objectWillChange.send() }
    }
    @AppStorage("spherehdr_target_density") var targetDensityRaw: String = SphereTargetDensity.standard.rawValue {
        willSet { objectWillChange.send() }
    }

    var engine: StitchingEngine {
        get { StitchingEngine(rawValue: engineRaw) ?? .aiGyroParallax }
        set { engineRaw = newValue.rawValue }
    }

    var targetDensity: SphereTargetDensity {
        get { SphereTargetDensity(rawValue: targetDensityRaw) ?? .standard }
        set { targetDensityRaw = newValue.rawValue }
    }

    var themePreset: ThemePreset {
        get { ThemePreset(rawValue: themePresetRaw) ?? .gold }
        set { themePresetRaw = newValue.rawValue }
    }

    var fontStyle: AppFontStyle {
        get { AppFontStyle(rawValue: fontStyleRaw) ?? .sfRounded }
        set { fontStyleRaw = newValue.rawValue }
    }

    var stabilityGraphStyle: StabilityGraphStyle {
        get { StabilityGraphStyle(rawValue: stabilityGraphStyleRaw) ?? .mirrored }
        set { stabilityGraphStyleRaw = newValue.rawValue }
    }

    var captureDetailMode: CaptureDetailMode {
        get { CaptureDetailMode(rawValue: captureDetailModeRaw) ?? .mp12 }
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
        Color.white
    }

    var secondaryText: Color {
        Color.white.opacity(0.80)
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
    case bracket3 = "HDR 4×"
    case smartHDR = "HDR"
    case standard = "OFF"

    var id: String { rawValue }

    var subtitle: String {
        switch self {
        case .bracket3: return "True HDR+ · -4 / -2 / 0 / +2 EV"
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
    case res8K = "8K"
    case res10K = "10K"
    case res12K = "12K"
    case res16K = "16K"

    var id: String { rawValue }

    var width: Int {
        switch self {
        case .res8K: return 8192
        case .res10K: return 10240
        case .res12K: return 12288
        case .res16K: return 16384
        }
    }

    var height: Int { width / 2 }

    var linkedDetailMode: CaptureDetailMode { .mp12 }

    /// Native per-shot decode ceiling matched to true optical detail (from 48MP->12MP hardware binned 4032x3024):
    var decodeMaxDimension: Int {
        switch self {
        case .res8K: return 3072
        case .res10K: return 3600
        case .res12K: return 4032
        case .res16K: return 4032
        }
    }

    var maxShutterDurationSeconds: Double {
        switch self {
        case .res8K: return 1.0 / 25.0
        case .res10K: return 1.0 / 50.0
        case .res12K: return 1.0 / 100.0
        case .res16K: return 1.0 / 120.0
        }
    }

    var greenStabilityThreshold: Float {
        switch self {
        case .res8K: return 0.075
        case .res10K: return 0.070
        case .res12K: return 0.065
        case .res16K: return 0.060
        }
    }

    var profileTitle: String {
        switch self {
        case .res8K: return "8K Default"
        case .res10K: return "10K High Detail"
        case .res12K: return "12K Ultra"
        case .res16K: return "16K Maximum"
        }
    }

    var profileToast: String {
        switch self {
        case .res8K: return "8K · Crisp Default"
        case .res10K: return "10K · High Detail"
        case .res12K: return "12K · Ultra Detail"
        case .res16K: return "16K · Maximum Detail"
        }
    }

    func capturePlan(angularSpeed: Float) -> (burstFrames: Int, isShaky: Bool) {
        switch self {
        case .res8K:
            let frames = angularSpeed <= 0.07 ? 3 : (angularSpeed <= 0.14 ? 2 : 1)
            return (frames, angularSpeed > 0.14)
        case .res10K, .res12K, .res16K:
            let frames = angularSpeed <= 0.06 ? 2 : 1
            return (frames, angularSpeed > 0.13)
        }
    }
}

/// Linear Display P3 Float32 HDR buffer (values > 1.0 represent real EDR luminance headroom).
/// v15.7.1: reference type so the stitcher can explicitly release the ~85MB/frame Float32
/// pixels once RGBA16 copies exist, no matter how many arrays still reference the shot
/// (queue worker, raw-session saver). With a struct, every retained copy kept pixels alive
/// through SIFT/blending and the app hit the per-process memory limit.
final class HDRBuffer {
    let width: Int
    let height: Int
    var rgb: [Float]
    let isEDR: Bool

    init(width: Int, height: Int, rgb: [Float], isEDR: Bool) {
        self.width = width
        self.height = height
        self.rgb = rgb
        self.isEDR = isEDR
    }

    /// Frees the pixel array. Callers must guarantee nothing still needs the pixels
    /// (disk queue + raw session already written, RGBA16 conversion done).
    func releasePixels() {
        rgb.removeAll(keepingCapacity: false)
    }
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
    let hdrBuffer: HDRBuffer?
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

    static func generate(
        mode: CaptureMode,
        startYaw: Float,
        ultraWide: Bool,
        density: SphereTargetDensity = .standard
    ) -> [SphereTarget] {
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
            let horizonCount: Int
            let upperCount: Int
            let lowerCount: Int
            let ringPitch: Float
            switch density {
            case .standard:
                horizonCount = ultraWide ? 8 : 12
                upperCount   = ultraWide ? 6 : 8
                lowerCount   = ultraWide ? 6 : 8
                ringPitch    = ultraWide ? 46.0 : 40.0
            case .dense:
                horizonCount = ultraWide ? 12 : 16
                upperCount   = ultraWide ? 10 : 13
                lowerCount   = ultraWide ? 10 : 13
                ringPitch    = ultraWide ? 43.0 : 38.0
            case .ultra:
                horizonCount = ultraWide ? 16 : 20
                upperCount   = ultraWide ? 14 : 18
                lowerCount   = ultraWide ? 14 : 18
                ringPitch    = ultraWide ? 41.0 : 36.0
            }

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
            let count: Int
            switch density {
            case .standard: count = ultraWide ? 8 : 12
            case .dense:    count = ultraWide ? 12 : 16
            case .ultra:    count = ultraWide ? 16 : 20
            }
            for i in 0..<count {
                let deg = Float(i) * (360.0 / Float(count))
                targets.append(SphereTarget(id: idx, direction: dir(yawOffsetDeg: deg, pitchDeg: 0), ringIndex: 0))
                idx += 1
            }

        case .wideAngle:
            let factor: Float = (density == .ultra) ? 0.72 : (density == .dense ? 0.85 : 1.0)
            let stepYaw: Float = (ultraWide ? 34.0 : 24.0) * factor
            let stepPitch: Float = (ultraWide ? 34.0 : 24.0) * factor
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


// MARK: - In-App Stitch Debug Logger (Full Device, Camera, HDR, OpenCV & EDR Telemetry)
final class StitchDebugLog {
    static let shared = StitchDebugLog()

    private let lock = NSLock()
    private var entries: [String] = []
    private var captureEvents: [String] = []
    private var lastRunLog: String = "No stitch run recorded yet."

    private var logFileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent("last_stitch_log.txt")
    }

    private init() {
        if let saved = try? String(contentsOf: logFileURL, encoding: .utf8), !saved.isEmpty {
            lastRunLog = saved
        }
    }

    private func persistLocked() {
        let text = entries.isEmpty ? lastRunLog : entries.joined(separator: "\n")
        lastRunLog = text
        try? text.write(to: logFileURL, atomically: true, encoding: .utf8)
    }

    static func deviceModelIdentifier() -> String {
        var sys = utsname()
        uname(&sys)
        return withUnsafePointer(to: &sys.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) }
        }
    }

    static func collectDeviceSnapshot() -> [String] {
        let ver = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let bld = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        let model = deviceModelIdentifier()
        let pi = ProcessInfo.processInfo
        let cores = pi.activeProcessorCount
        let physGB = Double(pi.physicalMemory) / (1024.0 * 1024.0 * 1024.0)
        let availMB = Double(os_proc_available_memory()) / (1024.0 * 1024.0)
        let thermal: String
        switch pi.thermalState {
        case .nominal: thermal = "nominal"
        case .fair: thermal = "fair"
        case .serious: thermal = "serious"
        case .critical: thermal = "critical"
        @unknown default: thermal = "unknown"
        }
        let lowPower = pi.isLowPowerModeEnabled ? "ON" : "OFF"
        var freeDiskGB = -1.0
        if let vals = try? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let cap = vals.volumeAvailableCapacityForImportantUsage {
            freeDiskGB = Double(cap) / (1024.0 * 1024.0 * 1024.0)
        }
        var iosVer = "?"
        var battStr = "?"
        var edrStr = "?"
        var brightStr = "?"
        let gatherUI = {
            let dev = UIDevice.current
            iosVer = dev.systemVersion
            let prevMon = dev.isBatteryMonitoringEnabled
            dev.isBatteryMonitoringEnabled = true
            let lvl = dev.batteryLevel
            let st: String
            switch dev.batteryState {
            case .charging: st = "chg"
            case .full: st = "full"
            case .unplugged: st = "bat"
            default: st = "?"
            }
            battStr = lvl >= 0 ? String(format: "%.0f%%(%@)", lvl * 100, st) : "?"
            if !prevMon { dev.isBatteryMonitoringEnabled = false }
            let scr = UIScreen.main
            edrStr = String(format: "cur=%.2fx/pot=%.2fx", scr.currentEDRHeadroom, scr.potentialEDRHeadroom)
            brightStr = String(format: "%.0f%%", scr.brightness * 100)
        }
        if Thread.isMainThread {
            gatherUI()
        } else {
            DispatchQueue.main.sync(execute: gatherUI)
        }
        let s = AppSettings.shared
        return [
            String(format: "Device: %@ | iOS %@ | App v%@ (b%@) | Cores: %d | RAM: %.1fGB (avail %.0fMB) | Disk: %.1fGB",
                   model, iosVer, ver, bld, cores, physGB, availMB, freeDiskGB),
            "Env: thermal=\(thermal) | LPM=\(lowPower) | batt=\(battStr) | bright=\(brightStr) | screenEDR=\(edrStr)",
            "Settings: HDR=\(s.enableHDR) | detail=\(s.captureDetailModeRaw) | night=\(s.adaptiveNightFusion) | brain=\(s.cameraBrainModeRaw) | autoCap=\(s.autoCapPoles) | GPS=\(s.tagGPSLocation) | BG=\(s.backgroundProcessing)"
        ]
    }

    func logCapture(_ message: String) {
        lock.lock()
        let ts = String(format: "%.1fs", Date().timeIntervalSince1970.truncatingRemainder(dividingBy: 10000))
        captureEvents.append("[\(ts)] \(message)")
        if captureEvents.count > 64 {
            captureEvents.removeFirst(captureEvents.count - 64)
        }
        lock.unlock()
    }

    func clearCaptureEvents() {
        lock.lock()
        captureEvents.removeAll(keepingCapacity: true)
        lock.unlock()
    }

    private var runStartWall: TimeInterval = 0
    private var runStartCpu: Double = 0
    private var runStartBattPct: Int = -1

    private static func processCpuSeconds() -> Double {
        var ru = rusage()
        getrusage(RUSAGE_SELF, &ru)
        let u = Double(ru.ru_utime.tv_sec) + Double(ru.ru_utime.tv_usec) * 1e-6
        let s = Double(ru.ru_stime.tv_sec) + Double(ru.ru_stime.tv_usec) * 1e-6
        return u + s
    }

    private static func currentBatteryPercent() -> Int {
        var pct = -1
        let readBatt = {
            let dev = UIDevice.current
            let prev = dev.isBatteryMonitoringEnabled
            dev.isBatteryMonitoringEnabled = true
            let lvl = dev.batteryLevel
            if lvl >= 0 { pct = Int(round(lvl * 100.0)) }
            if !prev { dev.isBatteryMonitoringEnabled = false }
        }
        if Thread.isMainThread { readBatt() } else { DispatchQueue.main.sync(execute: readBatt) }
        return pct
    }

    func beginRun(engine: StitchingEngine, frameCount: Int, width: Int, height: Int, density: SphereTargetDensity, appendMode: Bool = false, runLabel: String? = nil) {
        let deviceLines = appendMode ? [] : Self.collectDeviceSnapshot()
        let startBatt = Self.currentBatteryPercent()
        lock.lock()
        runStartWall = Date().timeIntervalSince1970
        runStartCpu = Self.processCpuSeconds()
        runStartBattPct = startBatt
        let labelPrefix = runLabel.map { "\($0) " } ?? ""
        if !appendMode {
            entries.removeAll(keepingCapacity: true)
            let ts = ISO8601DateFormatter().string(from: Date())
            entries.append("=== Orbis Stitch Log (\(ts)) ===")
            entries.append(contentsOf: deviceLines)
            entries.append("\(labelPrefix)Engine: \(engine.title) | Frames: \(frameCount) | Target: \(width)×\(height) | Dots: \(density.title)")
            if !captureEvents.isEmpty {
                entries.append("--- Capture & Bracket Telemetry (\(captureEvents.count) events) ---")
                entries.append(contentsOf: captureEvents)
                entries.append("--- Stitch Pipeline ---")
                captureEvents.removeAll(keepingCapacity: true)
            }
        } else {
            entries.append("")
            entries.append("=== \(labelPrefix)Engine: \(engine.title) | Frames: \(frameCount) | Target: \(width)×\(height) | Dots: \(density.title) ===")
        }
        persistLocked()
        lock.unlock()
    }

    func log(_ message: String) {
        // v15.7.1: stamp available memory on every pipeline line (persisted immediately),
        // so if the app is killed mid-stitch the last line shows stage + memory headroom.
        let availMB = Double(os_proc_available_memory()) / (1024.0 * 1024.0)
        lock.lock()
        let ts = String(format: "%.1fs", Date().timeIntervalSince1970.truncatingRemainder(dividingBy: 10000))
        entries.append(String(format: "[%@ avail=%.0fMB] %@", ts, availMB, message))
        persistLocked()
        lock.unlock()
    }

    func finishRun(success: Bool, summary: String) {
        let availMB = Double(os_proc_available_memory()) / (1024.0 * 1024.0)
        let thermal = ProcessInfo.processInfo.thermalState
        let thStr = (thermal == .nominal ? "nominal" : thermal == .fair ? "fair" : thermal == .serious ? "serious" : "critical")
        let endBatt = Self.currentBatteryPercent()
        let endCpu = Self.processCpuSeconds()
        let endWall = Date().timeIntervalSince1970
        lock.lock()
        let wallSec = max(0.01, endWall - runStartWall)
        let cpuSec = max(0.0, endCpu - runStartCpu)
        let avgCpuPct = (cpuSec / wallSec) * 100.0
        let battDelta = (runStartBattPct >= 0 && endBatt >= 0) ? "\(runStartBattPct)%->\(endBatt)%" : "?"
        entries.append(String(format: "EndState: availRAM=%.0fMB | thermal=%@ | CPU=%.1fs(avg %.0f%%) | batt=%@",
                              availMB, thStr, cpuSec, avgCpuPct, battDelta))
        entries.append("Result: \(success ? "SUCCESS" : "FAILED") — \(summary)")
        persistLocked()
        lock.unlock()
    }

    var latestLog: String {
        lock.lock()
        defer { lock.unlock() }
        return entries.isEmpty ? lastRunLog : entries.joined(separator: "\n")
    }

    func copyToClipboard() {
        UIPasteboard.general.string = latestLog
    }
}


extension View {
    /// Sleek dark smoked frosted glass (true ultraThinMaterial blur + dark smoke tint)
    func smokedGlassBackground<S: Shape>(_ shape: S, darkness: Double = 0.44) -> some View {
        self.background {
            ZStack {
                shape.fill(.ultraThinMaterial)
                shape.fill(Color.black.opacity(darkness))
            }
        }
    }
}
