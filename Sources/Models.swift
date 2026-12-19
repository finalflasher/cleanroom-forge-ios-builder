import Foundation

enum TVPilotTab: String, CaseIterable, Identifiable {
    case shell = "AI Shell"
    case remote = "Remote"
    case apps = "Apps"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .shell: return "sparkles"
        case .remote: return "appletvremote.gen4"
        case .apps: return "square.grid.2x2"
        }
    }
}

struct TVAppItem: Identifiable, Hashable {
    var id: String { packageName }
    let packageName: String
    let isSystem: Bool
    var isDisabled: Bool

    var displayName: String {
        let parts = packageName.split(separator: ".")
        if let last = parts.last {
            return String(last).capitalized
        }
        return packageName
    }

    var isLikelyBloat: Bool {
        let lower = packageName.lowercased()
        let hints = ["promo", "demo", "partner", "netflix", "amazon", "disney", "hotstar", "sony.dtv.multiscreen", "sony.dtv.promos", "sony.dtv.timers", "dreams.basic", "feedback", "telemetry", "recommendations", "adservices"]
        return hints.contains(where: { lower.contains($0) })
    }
}

struct TVHealthSnapshot: Equatable {
    var ramUsedMB: Int = 0
    var ramTotalMB: Int = 0
    var storageFree: String = "—"
    var storageUsedPct: String = "—"
    var animScale: String = "—"
    var updatedAt: Date = Date()
}

enum AIMode: String, CaseIterable, Identifiable, Codable {
    case hybrid = "Hybrid"
    case onlineOnly = "Online"
    case offlineOnly = "Offline"

    var id: String { rawValue }

    var displayLabel: String {
        switch self {
        case .hybrid: return "Online + Offline"
        case .onlineOnly: return "Online Only"
        case .offlineOnly: return "Offline Only"
        }
    }
}

struct OfflineModelSpec: Identifiable, Hashable {
    let id: String
    let name: String
    let subtitle: String
    let filename: String
    let sizeBytes: Int64
    let urlString: String

    var sizeLabel: String {
        ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file)
    }
}

enum OfflineModelCatalog {
    static let all: [OfflineModelSpec] = [
        OfflineModelSpec(
            id: "qwen2.5-0.5b",
            name: "Qwen 2.5 · 0.5B Instruct",
            subtitle: "Ultra-fast · Q4_K_M GGUF",
            filename: "qwen2.5-0.5b-instruct-q4_k_m.gguf",
            sizeBytes: 491_400_032,
            urlString: "https://huggingface.co/Qwen/Qwen2.5-0.5B-Instruct-GGUF/resolve/main/qwen2.5-0.5b-instruct-q4_k_m.gguf"
        ),
        OfflineModelSpec(
            id: "llama3.2-1b",
            name: "Llama 3.2 · 1B Instruct",
            subtitle: "Balanced · Q4_K_M GGUF",
            filename: "Llama-3.2-1B-Instruct-Q4_K_M.gguf",
            sizeBytes: 807_694_464,
            urlString: "https://huggingface.co/bartowski/Llama-3.2-1B-Instruct-GGUF/resolve/main/Llama-3.2-1B-Instruct-Q4_K_M.gguf"
        ),
        OfflineModelSpec(
            id: "qwen2.5-1.5b",
            name: "Qwen 2.5 · 1.5B Instruct",
            subtitle: "High Accuracy · Q4_K_M GGUF",
            filename: "qwen2.5-1.5b-instruct-q4_k_m.gguf",
            sizeBytes: 1_117_320_736,
            urlString: "https://huggingface.co/Qwen/Qwen2.5-1.5B-Instruct-GGUF/resolve/main/qwen2.5-1.5b-instruct-q4_k_m.gguf"
        )
    ]
}

struct TVDevice: Identifiable, Hashable, Codable {
    var id: String { "\(host):\(port)" }
    let host: String
    let port: Int
    var name: String
    var model: String?
    var androidVersion: String?
}

enum EntryKind: String, Codable {
    case userAI
    case userRaw
    case aiCommand
    case aiReply
    case handover
    case output
    case error
    case offlineSuggestion
    case system
}

struct TerminalEntry: Identifiable, Equatable {
    let id = UUID()
    let timestamp = Date()
    let kind: EntryKind
    let title: String
    var body: String
    var badge: String?
    var isRunning: Bool = false
    var pendingCommand: String? = nil
    var originalPrompt: String? = nil
}

struct HandshakeTurn: Codable {
    let prompt: String
    let command: String
    let resultSnippet: String
}

struct QuickTweak: Identifiable {
    let id = UUID()
    let label: String
    let icon: String
    let command: String
}

enum QuickTweakLibrary {
    static let all: [QuickTweak] = [
        QuickTweak(label: "0.5x Speed", icon: "hare", command: "settings put global window_animation_scale 0.5 && settings put global transition_animation_scale 0.5 && settings put global animator_duration_scale 0.5 && echo 'Animations set to 0.5x'"),
        QuickTweak(label: "0x Instant", icon: "bolt", command: "settings put global window_animation_scale 0 && settings put global transition_animation_scale 0 && settings put global animator_duration_scale 0 && echo 'Animations disabled'"),
        QuickTweak(label: "User Apps", icon: "square.grid.2x2", command: "pm list packages -3 | sed 's/package://' | sort"),
        QuickTweak(label: "System Apps", icon: "cpu", command: "pm list packages -s | sed 's/package://' | sort | head -n 60"),
        QuickTweak(label: "TV Info", icon: "tv", command: "echo Model: $(getprop ro.product.model); echo Brand: $(getprop ro.product.brand); echo Android: $(getprop ro.build.version.release); wm size; wm density"),
        QuickTweak(label: "Free RAM", icon: "memorychip", command: "am kill-all && free -h"),
        QuickTweak(label: "Home", icon: "house", command: "input keyevent 3"),
        QuickTweak(label: "Back", icon: "arrow.uturn.backward", command: "input keyevent 4"),
        QuickTweak(label: "Vol +", icon: "speaker.wave.3", command: "input keyevent 24"),
        QuickTweak(label: "Vol -", icon: "speaker.wave.1", command: "input keyevent 25"),
        QuickTweak(label: "Reboot", icon: "arrow.clockwise", command: "reboot")
    ]
}
