import Foundation

enum FluxaTab: String, CaseIterable, Identifiable {
    case enhance = "Enhance"
    case models = "Models"
    case queue = "Queue"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .enhance: return "wand.and.stars"
        case .models: return "cpu"
        case .queue: return "list.bullet.rectangle"
        }
    }
}

enum FluxaModelKind: String, Codable, CaseIterable, Identifiable {
    case upscaler = "Upscaler"
    case interpolator = "Interpolator"

    var id: String { rawValue }
}

enum VideoContentProfile: String, Codable, CaseIterable {
    case liveAction = "Live-Action"
    case anime2D = "Anime / 2D"
    case compressed = "Compressed / Low-Bitrate"
    case alreadySharp = "Already Sharp HD/4K"

    var icon: String {
        switch self {
        case .liveAction: return "video.fill"
        case .anime2D: return "sparkles.rectangle.stack"
        case .compressed: return "waveform.badge.magnifyingglass"
        case .alreadySharp: return "checkmark.seal.fill"
        }
    }
}

enum UpscaleScale: Int, CaseIterable, Identifiable, Codable {
    case none = 1
    case x2 = 2
    case x4 = 4

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .none: return "1x (Keep)"
        case .x2: return "2x HD/4K"
        case .x4: return "4x Ultra"
        }
    }
}

enum TargetFPSChoice: Int, CaseIterable, Identifiable, Codable {
    case original = 0
    case fps60 = 60
    case fps120 = 120

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .original: return "Original"
        case .fps60: return "60 fps"
        case .fps120: return "120 fps"
        }
    }
}

enum SlowMoChoice: Int, CaseIterable, Identifiable, Codable {
    case none = 1
    case x2 = 2
    case x4 = 4

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .none: return "1x"
        case .x2: return "2x Slow"
        case .x4: return "4x Slow"
        }
    }
}

enum ExportCodecChoice: String, CaseIterable, Identifiable, Codable {
    case hevc10Bit = "HEVC 10-bit"
    case h264 = "H.264"

    var id: String { rawValue }
}

struct FluxaModelSpec: Identifiable, Hashable, Codable {
    let id: String
    let name: String
    let subtitle: String
    let kind: FluxaModelKind
    let repoID: String
    let subpath: String            // e.g. "realesr_general_x4v3_256_fp16.mlmodelc" or "RIFE.mlpackage"
    let bundleName: String         // local folder name
    let isCompiledMLModelC: Bool
    let scaleFactor: Int           // 2 or 4 for upscalers, 2 for interpolators
    let sizeBytes: Int64
    let recommendedFor: [VideoContentProfile]
    var versionTag: String
    var downloads: Int = 0
    var isBuiltIn: Bool = true

    var sizeLabel: String {
        ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file)
    }
}

enum FluxaModelCatalog {
    static let builtIn: [FluxaModelSpec] = [
        FluxaModelSpec(
            id: "realesrgan-general-x4v3-fp16",
            name: "Real-ESRGAN General x4v3",
            subtitle: "Pre-compiled FP16 · Ultra-Fast ANE · General & Anime",
            kind: .upscaler,
            repoID: "BitesBytesLab/RealESRGAN-General-x4v3-CoreML",
            subpath: "realesr_general_x4v3_256_fp16.mlmodelc",
            bundleName: "realesr_general_x4v3_256_fp16.mlmodelc",
            isCompiledMLModelC: true,
            scaleFactor: 4,
            sizeBytes: 2_501_906,
            recommendedFor: [.liveAction, .anime2D],
            versionTag: "v4.3-fp16",
            downloads: 450,
            isBuiltIn: true
        ),
        FluxaModelSpec(
            id: "realesrgan-wdn-x4v3-fp16",
            name: "Real-ESRGAN WDN Denoise x4v3",
            subtitle: "Pre-compiled FP16 · WhatsApp / Reels Artifact Rescue",
            kind: .upscaler,
            repoID: "BitesBytesLab/RealESRGAN-General-x4v3-CoreML",
            subpath: "realesr_general_wdn_x4v3_256_fp16.mlmodelc",
            bundleName: "realesr_general_wdn_x4v3_256_fp16.mlmodelc",
            isCompiledMLModelC: true,
            scaleFactor: 4,
            sizeBytes: 2_501_906,
            recommendedFor: [.compressed],
            versionTag: "v4.3-wdn",
            downloads: 320,
            isBuiltIn: true
        ),
        FluxaModelSpec(
            id: "realesrgan-x2plus-opt",
            name: "Real-ESRGAN x2plus Optimized",
            subtitle: "High-Detail 2x Neural Engine · Crisp Live-Action",
            kind: .upscaler,
            repoID: "alastorid/RealESRGAN-x2plus-Optimized-CoreML",
            subpath: "RealESRGANValidated.mlpackage",
            bundleName: "RealESRGANValidated.mlpackage",
            isCompiledMLModelC: false,
            scaleFactor: 2,
            sizeBytes: 34_091_676,
            recommendedFor: [.liveAction],
            versionTag: "v2-opt",
            downloads: 290,
            isBuiltIn: true
        ),
        FluxaModelSpec(
            id: "nomos-webphoto-4x",
            name: "4x Nomos WebPhoto ESRGAN",
            subtitle: "Heavy Compression & Social Video Restoration",
            kind: .upscaler,
            repoID: "local-vision-models/4xnomoswebphoto-esrgan-coreml",
            subpath: "upscale.mlpackage",
            bundleName: "upscale.mlpackage",
            isCompiledMLModelC: false,
            scaleFactor: 4,
            sizeBytes: 34_112_890,
            recommendedFor: [.compressed],
            versionTag: "v1-nomos",
            downloads: 220,
            isBuiltIn: true
        ),
        FluxaModelSpec(
            id: "realesrgan-x4-full",
            name: "Real-ESRGAN x4 Full",
            subtitle: "Maximum 4x Detail Recovery · Live-Action & 2D",
            kind: .upscaler,
            repoID: "mlboydaisuke/Real-ESRGAN-x4-CoreML",
            subpath: "RealESRGAN_x4.mlpackage",
            bundleName: "RealESRGAN_x4.mlpackage",
            isCompiledMLModelC: false,
            scaleFactor: 4,
            sizeBytes: 66_857_606,
            recommendedFor: [.liveAction, .anime2D],
            versionTag: "v4-full",
            downloads: 380,
            isBuiltIn: true
        ),
        FluxaModelSpec(
            id: "rife-neural-coreml",
            name: "RIFE Neural Optical Flow",
            subtitle: "Core ML Frame Interpolation · 60/120fps & Slow-Mo",
            kind: .interpolator,
            repoID: "singletonstudio/RIFE-CoreML",
            subpath: "RIFE.mlpackage",
            bundleName: "RIFE.mlpackage",
            isCompiledMLModelC: false,
            scaleFactor: 2,
            sizeBytes: 4_797_697,
            recommendedFor: [.liveAction, .anime2D, .compressed, .alreadySharp],
            versionTag: "v4-rife",
            downloads: 310,
            isBuiltIn: true
        )
    ]
}

struct VideoAnalysisReport: Equatable {
    let width: Int
    let height: Int
    let durationSec: Double
    let nominalFPS: Double
    let bitrateMbps: Double
    let isHDR10Bit: Bool
    let codecName: String
    let profile: VideoContentProfile
    let reason: String
    let recommendedUpscalerID: String      // "metalfx" or a FluxaModelSpec.id
    let recommendedUpscalerName: String
    let recommendedInterpMode: String      // "apple_optical_flow" or "rife-neural-coreml"
    let recommendedDenoise: Double
    let recommendedScale: UpscaleScale
    let recommendedTargetFPS: TargetFPSChoice

    var resolutionLabel: String { "\(width)×\(height)" }
    var fpsLabel: String { String(format: "%.0f fps", nominalFPS) }
    var bitrateLabel: String { String(format: "%.1f Mbps", bitrateMbps) }
}

struct RenderSettings: Equatable, Codable {
    var scale: UpscaleScale = .x2
    var upscalerModelID: String = "auto"   // "auto", "metalfx", or FluxaModelSpec.id
    var targetFPS: TargetFPSChoice = .fps60
    var interpEngineID: String = "auto"    // "auto", "off", "apple_optical_flow", or "rife-neural-coreml"
    var slowMo: SlowMoChoice = .none
    var faceProtection: Bool = true
    var preserveHDR: Bool = true
    var denoiseStrength: Double = 0.15
    var sharpenStrength: Double = 0.25
    var codec: ExportCodecChoice = .hevc10Bit
    var quality: Double = 0.88
    var trimStartSec: Double = 0
    var trimEndSec: Double = 0             // 0 means full duration
}

enum RenderJobStatus: String, Codable {
    case queued = "Queued"
    case rendering = "Rendering"
    case cooling = "Cooling Down"
    case completed = "Completed"
    case failed = "Failed"
    case cancelled = "Cancelled"
}

struct RenderJob: Identifiable, Equatable {
    let id = UUID()
    let createdAt = Date()
    let sourceURL: URL
    let sourceName: String
    var outputURL: URL? = nil
    var settings: RenderSettings
    var status: RenderJobStatus = .queued
    var progress: Double = 0
    var currentFPS: Double = 0
    var etaLabel: String = ""
    var statusMessage: String = "Waiting…"
    var savedToPhotos: Bool = false
    var errorMessage: String? = nil
}

struct AppUpdateInfo: Equatable {
    let latestVersion: String
    let latestBuild: String
    let notes: String
}
