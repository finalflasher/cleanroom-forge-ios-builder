import Foundation

struct GeminiCommandResult {
    let command: String
    let summary: String
    let modelUsed: String
    let handoverLog: [String]
}

enum GeminiError: LocalizedError {
    case missingAPIKey
    case allModelsFailed(String, [String])

    var errorDescription: String? {
        switch self {
        case .missingAPIKey:
            return "Gemini API Key missing. Settings (gear icon) mein apni key paste karo (iOS Keychain mein encrypted save hogi)."
        case .allModelsFailed(let msg, _):
            return "All online AI models failed: \(msg)"
        }
    }
}

final class GeminiAIService {
    /// Current active 2026 fallback list (used if live model refresh hasn't run yet)
    static let fallbackModels = [
        "gemini-4-carbon",
        "gemini-4-neon",
        "gemini-3.8-flash",
        "gemini-3.6-flash",
        "gemini-3.5-flash-lite",
        "gemini-3.1-flash-lite",
        "gemma-4-31b-it",
        "gemma-4-26b-a4b-it"
    ]

    private let systemInstruction = """
    You are TVPilot, an expert Android TV Wireless ADB shell assistant.
    The user speaks in Hindi, Hinglish, or English and wants an action executed directly on their Android TV via `adb shell`.
    Return ONLY a valid raw JSON object (no markdown fences, no commentary) with exactly two keys:
    {"command": "<exact single-line sh command to run inside adb shell>", "summary": "<very short 4-10 word explanation in user's language>"}
    Rules:
    - Do NOT include `adb shell` prefix in `command` (it already runs inside `adb shell`).
    - If the user just says hello/hi/test, return a safe diagnostic echo command like `echo "Connected to $(getprop ro.product.model) (Android $(getprop ro.build.version.release))"`.
    - Use safe, standard Android TV commands: `pm`, `wm`, `settings`, `am`, `input keyevent`, `dumpsys`, `getprop`, `svc`, `cmd`, `monkey`.
    - For debloating/disabling apps, prefer `pm uninstall -k --user 0 <pkg>` or `pm disable-user --user 0 <pkg>`.
    - For animation speed tweaks, set all 3 scales: `window_animation_scale`, `transition_animation_scale`, `animator_duration_scale`.
    - Chain multiple steps with `&&` so it executes in one shell call.
    """

    /// Live-fetches all currently available text/generateContent models on the user's API key and ranks them Best -> Next Best
    func fetchAvailableModels(apiKey: String) async throws -> [String] {
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw GeminiError.missingAPIKey }

        guard let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models?pageSize=100") else {
            throw NSError(domain: "GeminiAI", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid models URL"])
        }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 15
        req.setValue(trimmed, forHTTPHeaderField: "x-goog-api-key")

        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let body = String(data: data, encoding: .utf8) ?? "HTTP error"
            throw NSError(domain: "GeminiAI", code: (resp as? HTTPURLResponse)?.statusCode ?? 0,
                          userInfo: [NSLocalizedDescriptionKey: "Model refresh failed: \(String(body.prefix(140)))"])
        }

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let models = json["models"] as? [[String: Any]] else {
            return Self.fallbackModels
        }

        let excludedSubstrings = ["embedding", "imagen", "veo", "lyria", "tts", "transcribe", "live", "image", "audio", "robotics", "computer-use", "aqa", "bisect"]
        var eligible: [String] = []
        for m in models {
            guard let rawName = m["name"] as? String else { continue }
            let methods = m["supportedGenerationMethods"] as? [String] ?? []
            guard methods.contains("generateContent") else { continue }
            let id = rawName.replacingOccurrences(of: "models/", with: "")
            let lower = id.lowercased()
            if !(lower.hasPrefix("gemini-") || lower.hasPrefix("gemma-")) { continue }
            if excludedSubstrings.contains(where: { lower.contains($0) }) { continue }
            eligible.append(id)
        }

        let ranked = eligible.sorted { Self.modelRank($0) > Self.modelRank($1) }
        return ranked.isEmpty ? Self.fallbackModels : ranked
    }

    private static func modelRank(_ id: String) -> Double {
        let lower = id.lowercased()
        var score = 0.0
        if lower.hasPrefix("gemini-4") { score += 400 }
        else if lower.hasPrefix("gemini-3.8") { score += 380 }
        else if lower.hasPrefix("gemini-3.6") { score += 360 }
        else if lower.hasPrefix("gemini-3.5") { score += 350 }
        else if lower.hasPrefix("gemini-3.1") { score += 310 }
        else if lower.hasPrefix("gemini-3") { score += 300 }
        else if lower.hasPrefix("gemini-2.5") { score += 250 }
        else if lower.hasPrefix("gemma-4") { score += 180 }
        else if lower.hasPrefix("gemma-") { score += 120 }
        else { score += 50 }

        if lower.contains("carbon") || lower.contains("pro") { score += 25 }
        else if lower.contains("neon") { score += 20 }
        else if lower.contains("flash-lite") { score += 8 }
        else if lower.contains("flash") { score += 15 }
        else if lower.contains("hydrogen") { score += 12 }

        if lower.contains("preview") || lower.contains("exp") { score -= 3 }
        return score
    }

    /// Best-First Auto-Handover with full Data Handshake (TV state + recent history + prior model failure context)
    func generateADBCommand(
        prompt: String,
        apiKey: String,
        deviceContext: String,
        handshakeHistory: [HandshakeTurn],
        models: [String]
    ) async throws -> GeminiCommandResult {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else { throw GeminiError.missingAPIKey }

        let chain = models.isEmpty ? Self.fallbackModels : models
        var handoverLog: [String] = []
        var lastError = "Unknown error"

        for (index, model) in chain.enumerated() {
            do {
                let res = try await callModel(
                    model: model,
                    apiKey: trimmedKey,
                    prompt: prompt,
                    deviceContext: deviceContext,
                    handshakeHistory: handshakeHistory,
                    priorFailures: handoverLog
                )
                return GeminiCommandResult(
                    command: res.command,
                    summary: res.summary,
                    modelUsed: model,
                    handoverLog: handoverLog
                )
            } catch {
                let shortErr = String(error.localizedDescription.prefix(90))
                lastError = "[\(model)] \(shortErr)"
                if index + 1 < chain.count {
                    handoverLog.append("\(model) failed (\(shortErr)) → handover to \(chain[index + 1])")
                } else {
                    handoverLog.append("\(model) failed (\(shortErr))")
                }
                continue
            }
        }
        throw GeminiError.allModelsFailed(lastError, handoverLog)
    }

    private func callModel(
        model: String,
        apiKey: String,
        prompt: String,
        deviceContext: String,
        handshakeHistory: [HandshakeTurn],
        priorFailures: [String]
    ) async throws -> (command: String, summary: String) {
        guard let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(model):generateContent") else {
            throw NSError(domain: "GeminiAI", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid URL"])
        }

        // Build structured Data Handshake context so next-best model has 100% continuity
        var handshakeBlock = "DATA HANDSHAKE:\n- Connected TV: \(deviceContext)\n"
        if !handshakeHistory.isEmpty {
            handshakeBlock += "- Recent TV Session History:\n"
            for turn in handshakeHistory.suffix(5) {
                handshakeBlock += "  * User: \(turn.prompt) | Cmd: \(turn.command) | Out: \(turn.resultSnippet)\n"
            }
        }
        if !priorFailures.isEmpty {
            handshakeBlock += "- Auto-Handover Note: Prior model(s) unavailable; taking over seamlessly.\n"
        }
        handshakeBlock += "\nCURRENT USER REQUEST: \(prompt)"

        let isGemma = model.lowercased().hasPrefix("gemma-")
        var body: [String: Any]
        if isGemma {
            body = [
                "contents": [
                    ["role": "user", "parts": [["text": systemInstruction + "\n\n" + handshakeBlock]]]
                ],
                "generationConfig": ["temperature": 0.1]
            ]
        } else {
            body = [
                "system_instruction": ["parts": [["text": systemInstruction]]],
                "contents": [
                    ["role": "user", "parts": [["text": handshakeBlock]]]
                ],
                "generationConfig": [
                    "temperature": 0.1,
                    "responseMimeType": "application/json"
                ]
            ]
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 16
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw NSError(domain: "GeminiAI", code: 2, userInfo: [NSLocalizedDescriptionKey: "No HTTP response"])
        }
        guard (200...299).contains(http.statusCode) else {
            let errText = String(data: data, encoding: .utf8) ?? "HTTP \(http.statusCode)"
            throw NSError(domain: "GeminiAI", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode): \(String(errText.prefix(120)))"])
        }

        guard
            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            let candidates = json["candidates"] as? [[String: Any]],
            let content = candidates.first?["content"] as? [String: Any],
            let parts = content["parts"] as? [[String: Any]],
            let rawText = parts.first?["text"] as? String
        else {
            throw NSError(domain: "GeminiAI", code: 3, userInfo: [NSLocalizedDescriptionKey: "Empty model response"])
        }

        let cleaned = rawText
            .replacingOccurrences(of: "```json", with: "")
            .replacingOccurrences(of: "```", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // Extract JSON object even if wrapped in prose
        var jsonString = cleaned
        if let start = cleaned.firstIndex(of: "{"), let end = cleaned.lastIndex(of: "}") {
            jsonString = String(cleaned[start...end])
        }

        if let cmdData = jsonString.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: cmdData) as? [String: Any],
           let command = parsed["command"] as? String, !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let summary = (parsed["summary"] as? String) ?? "Executing ADB command"
            return (command.trimmingCharacters(in: .whitespacesAndNewlines), summary)
        }
        throw NSError(domain: "GeminiAI", code: 4, userInfo: [NSLocalizedDescriptionKey: "Could not parse JSON command"])
    }

    /// Built-in Offline Smart Command Engine (fallback when all online models fail / no internet)
    static func offlineFallbackCommand(for prompt: String) -> (command: String, summary: String) {
        let p = prompt.lowercased()
        if p.contains("fast") || p.contains("speed") || p.contains("anim") || p.contains("tej") || p.contains("tez") {
            return ("settings put global window_animation_scale 0.5 && settings put global transition_animation_scale 0.5 && settings put global animator_duration_scale 0.5 && echo 'Animations set to 0.5x (Offline AI)'", "Animations 0.5x (Offline Engine)")
        }
        if p.contains("reboot") || p.contains("restart") {
            return ("reboot", "Rebooting TV (Offline Engine)")
        }
        if p.contains("youtube") {
            return ("monkey -p com.google.android.youtube.tv -c android.intent.category.LEANBACK_LAUNCHER 1 || am start -a android.intent.action.VIEW -d https://www.youtube.com", "Opening YouTube (Offline Engine)")
        }
        if p.contains("vol") && (p.contains("up") || p.contains("badha") || p.contains("+") || p.contains("zyada")) {
            return ("input keyevent 24 && input keyevent 24", "Volume Up (Offline Engine)")
        }
        if p.contains("vol") && (p.contains("down") || p.contains("kam") || p.contains("-")) {
            return ("input keyevent 25 && input keyevent 25", "Volume Down (Offline Engine)")
        }
        if p.contains("mute") {
            return ("input keyevent 164", "Toggle Mute (Offline Engine)")
        }
        if p.contains("home") {
            return ("input keyevent 3", "Go Home (Offline Engine)")
        }
        if p.contains("back") || p.contains("wapas") {
            return ("input keyevent 4", "Press Back (Offline Engine)")
        }
        if p.contains("ram") || p.contains("clean") || p.contains("kill") || p.contains("memory") {
            return ("am kill-all && free -h", "Cleared background apps (Offline Engine)")
        }
        if p.contains("bloat") || p.contains("app") || p.contains("package") || p.contains("list") {
            return ("pm list packages -3 | sed 's/package://' | sort", "Listing installed apps (Offline Engine)")
        }
        if p.contains("res") || p.contains("display") || p.contains("dpi") || p.contains("size") {
            return ("wm size && wm density", "Checking TV resolution & DPI (Offline Engine)")
        }
        return ("echo \"Offline AI Ready on $(getprop ro.product.model) (Android $(getprop ro.build.version.release))\"", "TV Status Check (Offline Engine)")
    }
}
