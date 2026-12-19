import Foundation

enum TVPilotTab: String, CaseIterable, Identifiable {
    case shell = "AI"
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

enum CommandRisk: String, Codable {
    case safe
    case modify
    case dangerous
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
            id: "qwen2.5-3b",
            name: "Qwen 2.5 · 3B Instruct",
            subtitle: "Recommended · Smart Hinglish & ADB · Q4_K_M",
            filename: "qwen2.5-3b-instruct-q4_k_m.gguf",
            sizeBytes: 2_104_932_768,
            urlString: "https://huggingface.co/Qwen/Qwen2.5-3B-Instruct-GGUF/resolve/main/qwen2.5-3b-instruct-q4_k_m.gguf"
        ),
        OfflineModelSpec(
            id: "gemma3-4b",
            name: "Gemma 3 · 4B Instruct",
            subtitle: "Best Reasoning · Deep Context · Q4_K_M",
            filename: "google_gemma-3-4b-it-Q4_K_M.gguf",
            sizeBytes: 2_489_758_112,
            urlString: "https://huggingface.co/bartowski/google_gemma-3-4b-it-GGUF/resolve/main/google_gemma-3-4b-it-Q4_K_M.gguf"
        ),
        OfflineModelSpec(
            id: "llama3.2-3b",
            name: "Llama 3.2 · 3B Instruct",
            subtitle: "Meta Flagship Mobile · Q4_K_M",
            filename: "Llama-3.2-3B-Instruct-Q4_K_M.gguf",
            sizeBytes: 2_019_377_696,
            urlString: "https://huggingface.co/bartowski/Llama-3.2-3B-Instruct-GGUF/resolve/main/Llama-3.2-3B-Instruct-Q4_K_M.gguf"
        ),
        OfflineModelSpec(
            id: "qwen2.5-1.5b",
            name: "Qwen 2.5 · 1.5B Instruct",
            subtitle: "Compact & Fast · Q4_K_M",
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
    case assistant
    case handover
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
    var command: String? = nil
    var commandOutput: String? = nil
    var isRunningCommand: Bool = false
    var awaitingConfirmation: Bool = false
    var commandRisk: CommandRisk = .safe
    var originalPrompt: String? = nil
}

struct ChatTurn: Codable {
    let role: String // "user" or "assistant"
    let text: String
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
        QuickTweak(label: "TV Info", icon: "tv", command: "echo Model: $(getprop ro.product.model); echo Android: $(getprop ro.build.version.release); wm size; wm density"),
        QuickTweak(label: "Free RAM", icon: "memorychip", command: "am kill-all && free -h"),
        QuickTweak(label: "Home", icon: "house", command: "input keyevent 3"),
        QuickTweak(label: "Back", icon: "arrow.uturn.backward", command: "input keyevent 4")
    ]
}

enum CommandSanitizer {
    /// Parses `<adb>...</adb>` out of natural assistant prose, sanitizes infinite streaming commands, and classifies risk.
    static func extract(from rawText: String) -> (reply: String, command: String?, risk: CommandRisk) {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        var reply = trimmed
        var extractedCmd: String? = nil

        if let openRange = trimmed.range(of: "<adb>", options: .caseInsensitive),
           let closeRange = trimmed.range(of: "</adb>", options: .caseInsensitive, range: openRange.upperBound..<trimmed.endIndex) {
            let rawCmd = String(trimmed[openRange.upperBound..<closeRange.lowerBound])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !rawCmd.isEmpty {
                extractedCmd = sanitize(rawCmd)
            }
            var mutable = trimmed
            mutable.removeSubrange(openRange.lowerBound..<closeRange.upperBound)
            reply = mutable.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // Also gracefully handle if a model still emitted JSON {"reply":..., "command":...}
        if extractedCmd == nil, trimmed.hasPrefix("{"), let data = trimmed.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let r = obj["reply"] as? String, !r.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                reply = r.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if let c = obj["command"] as? String, !c.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                extractedCmd = sanitize(c)
            }
        }

        let risk = extractedCmd.map(classifyRisk) ?? .safe
        if reply.isEmpty, let cmd = extractedCmd {
            reply = "Ready to run ADB command: `\(cmd)`"
        }
        return (reply, extractedCmd, risk)
    }

    static func sanitize(_ raw: String) -> String {
        var cmd = raw
            .replacingOccurrences(of: "```sh", with: "")
            .replacingOccurrences(of: "```bash", with: "")
            .replacingOccurrences(of: "```", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // Strip accidental `adb shell ` prefix
        if cmd.lowercased().hasPrefix("adb shell ") {
            cmd = String(cmd.dropFirst("adb shell ".count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // Prevent infinite streaming commands that hang ADB sockets
        let lower = cmd.lowercased()
        if lower.hasPrefix("logcat") && !lower.contains("-d") {
            cmd = cmd.replacingOccurrences(of: "logcat", with: "logcat -d -t 40", options: [.anchored, .caseInsensitive])
        } else if lower == "top" || (lower.hasPrefix("top ") && !lower.contains("-n")) {
            cmd = "top -n 1 -b | head -n 25"
        } else if lower.hasPrefix("ping ") && !lower.contains("-c") {
            cmd = cmd.replacingOccurrences(of: "ping ", with: "ping -c 3 ", options: [.anchored, .caseInsensitive])
        }

        return cmd
    }

    static func classifyRisk(_ cmd: String) -> CommandRisk {
        let lower = cmd.lowercased()
        let dangerous = ["reboot", "pm uninstall", "rm -", "wipe", "recovery", "factory", "format", "dd if=", "svc power shutdown"]
        if dangerous.contains(where: { lower.contains($0) }) { return .dangerous }
        let modify = ["settings put", "wm size", "wm density", "pm disable", "pm enable", "pm clear", "am force-stop", "am kill", "input "]
        if modify.contains(where: { lower.contains($0) }) { return .modify }
        return .safe
    }
}
