import Foundation
import SwiftUI

enum ComedyMood: String, CaseIterable, Identifiable, Codable {
    case funny
    case shock
    case roast
    case fail
    case flirt
    case awkward
    case drama
    case victory

    var id: String { rawValue }

    var title: String {
        switch self {
        case .funny: return "Funny"
        case .shock: return "Shock"
        case .roast: return "Roast"
        case .fail: return "Popat / Fail"
        case .flirt: return "Flirt"
        case .awkward: return "Awkward"
        case .drama: return "Drama"
        case .victory: return "Swag / Win"
        }
    }

    var hindiTag: String {
        switch self {
        case .funny: return "Mazaak / Punch"
        case .shock: return "Hey Maa Mataji!"
        case .roast: return "Savage Burn"
        case .fail: return "Popat Ho Gaya"
        case .flirt: return "Babita Entry"
        case .awkward: return "Sannata"
        case .drama: return "Daily Soap"
        case .victory: return "Thug Life"
        }
    }

    var icon: String {
        switch self {
        case .funny: return "face.smiling.inverse"
        case .shock: return "bolt.fill"
        case .roast: return "flame.fill"
        case .fail: return "cloud.rain.fill"
        case .flirt: return "sparkles"
        case .awkward: return "moon.stars.fill"
        case .drama: return "theatermasks.fill"
        case .victory: return "crown.fill"
        }
    }

    var accentColor: Color {
        switch self {
        case .funny: return Color(red: 1.0, green: 0.76, blue: 0.18)
        case .shock: return Color(red: 1.0, green: 0.34, blue: 0.34)
        case .roast: return Color(red: 1.0, green: 0.48, blue: 0.16)
        case .fail: return Color(red: 0.45, green: 0.62, blue: 0.98)
        case .flirt: return Color(red: 0.98, green: 0.42, blue: 0.74)
        case .awkward: return Color(red: 0.42, green: 0.85, blue: 0.65)
        case .drama: return Color(red: 0.72, green: 0.45, blue: 1.0)
        case .victory: return Color(red: 0.25, green: 0.82, blue: 0.98)
        }
    }
}

enum BuiltInSFXType: String, CaseIterable, Codable, Identifiable {
    case boingSpring
    case slideWhistle
    case tablaComicRiff
    case shockBoom
    case rimshot
    case cricketChirps
    case sadTrombone
    case romanticShimmer
    case recordScratch
    case cartoonPopZip
    case swagFanfare
    case laughBurst

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .boingSpring: return "Comic Boing Spring"
        case .slideWhistle: return "Sitcom Slide Whistle"
        case .tablaComicRiff: return "Dholak / Tabla Comic Riff"
        case .shockBoom: return "Dramatic Shock Sting"
        case .rimshot: return "Ba-Dum-Tss Rimshot"
        case .cricketChirps: return "Awkward Crickets"
        case .sadTrombone: return "Popat Sad Trombone"
        case .romanticShimmer: return "Romantic Harp Shimmer"
        case .recordScratch: return "Hold-Up Record Scratch"
        case .cartoonPopZip: return "Cartoon Pop-Zip"
        case .swagFanfare: return "Swag / Win Fanfare"
        case .laughBurst: return "Sitcom Laugh Burst"
        }
    }

    var defaultMood: ComedyMood {
        switch self {
        case .boingSpring, .tablaComicRiff, .rimshot, .cartoonPopZip, .laughBurst:
            return .funny
        case .shockBoom:
            return .shock
        case .recordScratch:
            return .roast
        case .sadTrombone:
            return .fail
        case .romanticShimmer:
            return .flirt
        case .cricketChirps:
            return .awkward
        case .slideWhistle:
            return .drama
        case .swagFanfare:
            return .victory
        }
    }
}

struct SFXClip: Identifiable, Codable, Hashable {
    var id: String
    var name: String
    var mood: ComedyMood
    var builtInType: BuiltInSFXType?
    var customFileName: String?
    var isEnabled: Bool = true

    var isCustom: Bool { customFileName != nil }
}

enum SpeechEngineMode: String, CaseIterable, Identifiable, Codable {
    case whisperOfflineAI
    case appleSpeechInstant

    var id: String { rawValue }

    var label: String {
        switch self {
        case .whisperOfflineAI: return "Whisper AI (Offline · Far-Field)"
        case .appleSpeechInstant: return "Apple Speech (Instant)"
        }
    }
}

enum SpeechLocaleOption: String, CaseIterable, Identifiable, Codable {
    case hindiIndia = "hi-IN"
    case englishIndia = "en-IN"
    case englishUS = "en-US"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .hindiIndia: return "Hindi + Hinglish (hi-IN)"
        case .englishIndia: return "English India (en-IN)"
        case .englishUS: return "English US (en-US)"
        }
    }

    var whisperLangCode: String? {
        switch self {
        case .hindiIndia: return "hi"
        case .englishIndia, .englishUS: return "en"
        }
    }
}

enum SensitivityMode: String, CaseIterable, Identifiable, Codable {
    case chill
    case balanced
    case hyper

    var id: String { rawValue }

    var label: String {
        switch self {
        case .chill: return "Chill"
        case .balanced: return "Balanced"
        case .hyper: return "Hyper"
        }
    }

    var minScoreThreshold: Double {
        switch self {
        case .chill: return 2.1
        case .balanced: return 1.15
        case .hyper: return 0.65
        }
    }

    var acousticPeakThreshold: Float {
        switch self {
        case .chill: return 0.62
        case .balanced: return 0.45
        case .hyper: return 0.32
        }
    }
}

struct TriggerEvent: Identifiable {
    let id = UUID()
    let timestamp: Date
    let mood: ComedyMood
    let clipName: String
    let matchedCue: String
    let isManual: Bool
}

struct PunchlineSettings: Codable {
    var engineMode: SpeechEngineMode = .whisperOfflineAI
    var whisperModel: WhisperModelVariant = .base
    var farFieldBoostEnabled: Bool = true
    var realClipsOnlyMode: Bool = false
    var locale: SpeechLocaleOption = .hindiIndia
    var preferOnDevice: Bool = true
    var sensitivity: SensitivityMode = .balanced
    var cooldownSeconds: Double = 3.5
    var pauseBeatSeconds: Double = 0.45
    var autoCricketsEnabled: Bool = true
    var awkwardSilenceSeconds: Double = 3.4
    var sfxVolume: Double = 0.95
    var useBluetoothSpeaker: Bool = true
    var customKeywords: [String: [String]] = [:]
}
