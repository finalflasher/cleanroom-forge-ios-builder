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
    case faceRestorer = "Face AI"
    case interpolator = "Interpolator"

    var id: String { rawValue }
}

enum ModelQualityTier: String, Codable, CaseIterable {
    case ultra = "Ultra Quality"
    case high = "High Quality"
    case balanced = "Balanced"
    case fast = "Fast & Light"
}

enum FluxaModelCategory: String, Codable, CaseIterable, Identifiable {
    case bestOverall = "Best Overall"
    case faceRestoration = "Generative Face AI"
    case restoration = "Reels & Rescue"
    case animeAndFast = "Anime & Fast"
    case interpolation = "60/120fps Motion"

    var id: String { rawValue }

    var sectionTitle: String {
        switch self {
        case .bestOverall: return "Generative Detail · True 4K Upscaling"
        case .faceRestoration: return "Generative Face Restoration (GFPGAN)"
        case .restoration: return "WhatsApp, Reels & Blurry Rescue"
        case .animeAndFast: return "Anime / 2D & Fast Everyday"
        case .interpolation: return "60 / 120fps & Slow-Mo AI"
        }
    }

    var guideSubtitle: String {
        switch self {
        case .bestOverall: return "23-block RRDB GAN models that synthesize real hair, fabric & texture detail"
        case .faceRestoration: return "StyleGAN2 AI that reconstructs crisp eyes, eyelashes & skin pores on blurry faces"
        case .restoration: return "Use for compressed, grainy, or downloaded social videos"
        case .animeAndFast: return "Use for cartoons, anime, or quick battery-friendly upscaling"
        case .interpolation: return "Use to turn 24/30fps into smooth 60/120fps or 2x–4x Slow-Mo"
        }
    }

    var icon: String {
        switch self {
        case .bestOverall: return "crown.fill"
        case .faceRestoration: return "face.smiling.inverse"
        case .restoration: return "sparkles"
        case .animeAndFast: return "bolt.fill"
        case .interpolation: return "waveform.path.ecg"
        }
    }

    var sortOrder: Int {
        switch self {
        case .bestOverall: return 0
        case .faceRestoration: return 1
        case .restoration: return 2
        case .animeAndFast: return 3
        case .interpolation: return 4
        }
    }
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

enum PreDownscaleMode: String, CaseIterable, Identifiable, Codable {
    case auto = "Auto"
    case off = "Off"
    case twoThirds = "0.65x"
    case half = "0.5x"

    var id: String { rawValue }

    var factor: CGFloat {
        switch self {
        case .auto, .off: return 1.0
        case .twoThirds: return 0.65
        case .half: return 0.50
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
    let category: FluxaModelCategory
    let qualityScore: Int
    let qualityTier: ModelQualityTier
    let bestForHint: String
    let repoID: String
    let subpath: String
    let bundleName: String
    let isCompiledMLModelC: Bool
    let scaleFactor: Int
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
            id: "realesrgan-x4plus-rrdb-fp16",
            name: "Real-ESRGAN x4plus RRDB GAN",
            subtitle: "16.7M-Param 23-Block GAN · Pre-Compiled FP16 ANE · True Detail",
            kind: .upscaler,
            category: .bestOverall,
            qualityScore: 99,
            qualityTier: .ultra,
            bestForHint: "Top Pick: Full 23-block generative GAN that creates real texture (not a sharpen filter)",
            repoID: "BitesBytesLab/RealESRGAN-x4plus-CoreML",
            subpath: "realesrgan_x4plus_128_fp16.mlmodelc",
            bundleName: "realesrgan_x4plus_128_fp16.mlmodelc",
            isCompiledMLModelC: true,
            scaleFactor: 4,
            sizeBytes: 34_112_890,
            recommendedFor: [.liveAction, .compressed],
            versionTag: "v4plus-ane",
            downloads: 520,
            isBuiltIn: true
        ),
        FluxaModelSpec(
            id: "gfpgan-v14-face",
            name: "GFPGAN v1.4 Face Restorer",
            subtitle: "StyleGAN2 Generative Face AI · Reconstructs Eyes, Hair & Skin",
            kind: .faceRestorer,
            category: .faceRestoration,
            qualityScore: 98,
            qualityTier: .ultra,
            bestForHint: "Runs automatically with Face AI ON to recreate razor-sharp detail on blurry faces",
            repoID: "mlboydaisuke/GFPGAN-CoreML",
            subpath: "GFPGAN.mlpackage",
            bundleName: "GFPGAN.mlpackage",
            isCompiledMLModelC: false,
            scaleFactor: 1,
            sizeBytes: 337_400_000,
            recommendedFor: [.liveAction, .compressed],
            versionTag: "v1.4-coreml",
            downloads: 310,
            isBuiltIn: true
        ),
        FluxaModelSpec(
            id: "realesrgan-x4-full",
            name: "Real-ESRGAN x4 Full",
            subtitle: "Maximum 4x Neural Detail · Deep RRDB Architecture",
            kind: .upscaler,
            category: .bestOverall,
            qualityScore: 97,
            qualityTier: .ultra,
            bestForHint: "Highest detail recovery for camera videos, movies & 4K upscaling",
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
            subtitle: "Core ML AI Frame Interpolation · 60/120fps & Slow-Mo",
            kind: .interpolator,
            category: .interpolation,
            qualityScore: 95,
            qualityTier: .ultra,
            bestForHint: "Best AI motion smoothing for 60/120fps & 2x–4x silky slow-motion",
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
        ),
        FluxaModelSpec(
            id: "realesrgan-x2plus-opt",
            name: "Real-ESRGAN x2plus Optimized",
            subtitle: "High-Detail 2x Neural Engine · Natural Texture",
            kind: .upscaler,
            category: .bestOverall,
            qualityScore: 93,
            qualityTier: .ultra,
            bestForHint: "Best natural 1080p → 4K upscaler without plastic over-sharpening",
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
            category: .restoration,
            qualityScore: 91,
            qualityTier: .high,
            bestForHint: "Best for heavily compressed Instagram Reels, YouTube & old phone clips",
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
            id: "realesrgan-general-x4v3-fp16",
            name: "Real-ESRGAN General x4v3",
            subtitle: "Pre-compiled FP16 · Ultra-Fast ANE · Anime & General",
            kind: .upscaler,
            category: .animeAndFast,
            qualityScore: 84,
            qualityTier: .fast,
            bestForHint: "Super fast 2.4 MB all-rounder — great for Anime/2D & quick renders",
            repoID: "BitesBytesLab/RealESRGAN-General-x4v3-CoreML",
            subpath: "realesr_general_x4v3_256_fp16.mlmodelc",
            bundleName: "realesr_general_x4v3_256_fp16.mlmodelc",
            isCompiledMLModelC: true,
            scaleFactor: 4,
            sizeBytes: 2_501_906,
            recommendedFor: [.anime2D, .liveAction],
            versionTag: "v4.3-fp16",
            downloads: 450,
            isBuiltIn: true
        ),
        FluxaModelSpec(
            id: "realesrgan-wdn-x4v3-fp16",
            name: "Real-ESRGAN WDN Denoise x4v3",
            subtitle: "Pre-compiled FP16 · Fast WhatsApp / Low-Light Cleanup",
            kind: .upscaler,
            category: .restoration,
            qualityScore: 82,
            qualityTier: .fast,
            bestForHint: "Fast lightweight denoiser for grainy WhatsApp & dark indoor videos",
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
        )
    ]
}

struct VideoAnalysisReport: Equatable {
    let width: Int
    let height: Int
    let durationSec: Double
    let nominalFPS: Double
    let bitrateMbps: Double
    let bpp: Double
    let flatRatio: Double
    let edgeStrength: Double
    let effectiveSharpnessRatio: Double
    let isFakeUpscaledBlur: Bool
    let isHDR10Bit: Bool
    let codecName: String
    let profile: VideoContentProfile
    let reason: String
    let recommendedUpscalerID: String
    let recommendedUpscalerName: String
    let recommendedInterpMode: String
    let recommendedDenoise: Double
    let recommendedScale: UpscaleScale
    let recommendedPreDownscale: PreDownscaleMode
    let recommendedTargetFPS: TargetFPSChoice

    var resolutionLabel: String { "\(width)×\(height)" }
    var fpsLabel: String { String(format: "%.0f fps", nominalFPS) }
    var bitrateLabel: String { String(format: "%.1f Mbps", bitrateMbps) }
}

struct RenderSettings: Equatable, Codable {
    var scale: UpscaleScale = .x2
    var upscalerModelID: String = "auto"
    var preDownscale: PreDownscaleMode = .auto
    var targetFPS: TargetFPSChoice = .fps60
    var interpEngineID: String = "auto"
    var slowMo: SlowMoChoice = .none
    var faceProtection: Bool = true
    var preserveHDR: Bool = true
    var denoiseStrength: Double = 0.15
    var sharpenStrength: Double = 0.08
    var codec: ExportCodecChoice = .hevc10Bit
    var quality: Double = 0.88
    var trimStartSec: Double = 0
    var trimEndSec: Double = 0
}

enum RenderJobStatus: String, Codable {
    case queued = "Queued"
    case rendering = "Rendering"
    case paused = "Paused"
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
