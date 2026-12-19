import Foundation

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
        QuickTweak(label: "0.5x Speed", icon: "hare.fill", command: "settings put global window_animation_scale 0.5 && settings put global transition_animation_scale 0.5 && settings put global animator_duration_scale 0.5 && echo 'Animations set to 0.5x'"),
        QuickTweak(label: "0x Instant", icon: "bolt.fill", command: "settings put global window_animation_scale 0 && settings put global transition_animation_scale 0 && settings put global animator_duration_scale 0 && echo 'Animations disabled (instant)'"),
        QuickTweak(label: "User Apps", icon: "square.grid.2x2", command: "pm list packages -3 | sed 's/package://' | sort"),
        QuickTweak(label: "System Apps", icon: "cpu", command: "pm list packages -s | sed 's/package://' | sort | head -n 60"),
        QuickTweak(label: "TV Info", icon: "tv", command: "echo Model: $(getprop ro.product.model); echo Brand: $(getprop ro.product.brand); echo Android: $(getprop ro.build.version.release); wm size; wm density"),
        QuickTweak(label: "Free RAM", icon: "memorychip", command: "am kill-all && free -h"),
        QuickTweak(label: "Home", icon: "house.fill", command: "input keyevent 3"),
        QuickTweak(label: "Back", icon: "arrow.uturn.backward", command: "input keyevent 4"),
        QuickTweak(label: "Vol +", icon: "speaker.wave.3.fill", command: "input keyevent 24"),
        QuickTweak(label: "Vol -", icon: "speaker.wave.1.fill", command: "input keyevent 25"),
        QuickTweak(label: "Reboot", icon: "arrow.clockwise", command: "reboot")
    ]
}
