import Foundation

struct GeminiCommandResult {
    let command: String?
    let reply: String?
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
            return "Gemini API Key missing. Settings mein apni key paste karo (iOS Keychain mein encrypted save hogi)."
        case .allModelsFailed(let msg, _):
            return "All online AI models failed: \(msg)"
        }
    }
}

final class GeminiAIService {
    /// Fast, high-reliability 2026 text models (sub-second Flash-Lite first, zero deprecated 2.5-flash/pro 404s)
    static let fallbackModels = [
        "gemini-3.5-flash-lite",
        "gemini-2.5-flash-lite",
        "gemini-3.8-flash",
        "gemini-3.6-flash",
        "gemini-3.5-flash",
        "gemma-4-31b-it",
        "gemma-4-26b-a4b-it",
        "gemini-4-carbon"
    ]

    private let lastWorkingModelKey = "tvpilot.lastWorkingGeminiModel"

    private let systemInstruction = """
    You are TVPilot, an expert Android TV Wireless ADB shell assistant.
    The user speaks in Hindi, Hinglish, or English.
    Return ONLY a valid raw JSON object (no markdown fences, no extra prose) with these keys:
    {"command": "<single-line sh command inside adb shell, OR empty string if user only asked a conversational question>", "reply": "<concise helpful answer in user's language when no command is needed, OR empty string>", "summary": "<short 3-8 word title in user's language>"}
    Rules:
    - If the user asks a general question like "what can we do?", "kya kya kar sakte hain?", or "which apps are safe to disable?", set "command": "" and write a crisp, practical answer in "reply".
    - If the user asks to perform an action or inspect the TV (speed up, debloat, open app, check RAM/packages/settings, volume, reboot, hello/status), put the exact single-line sh command in "command" (WITHOUT `adb shell` prefix) and keep "reply" short or empty.
    - Use safe standard Android TV commands: `pm`, `wm`, `settings`, `am`, `input keyevent`, `dumpsys`, `getprop`, `svc`, `cmd`, `monkey`.
    - For safe reversible debloat, prefer `pm disable-user --user 0 <pkg>`.
    - Chain multiple steps with `&&` in one shell call.
    """

    func fetchAvailableModels(apiKey: String) async throws -> [String] {
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw GeminiError.missingAPIKey }

        guard let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models?pageSize=100") else {
            throw NSError(domain: "GeminiAI", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid models URL"])
        }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 12
        req.setValue(trimmed, forHTTPHeaderField: "x-goog-api-key")

        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let body = String(data: data, encoding: .utf8) ?? "HTTP error"
            DiagnosticsLogger.shared.log("AI", "Model list refresh failed: HTTP \((resp as? HTTPURLResponse)?.statusCode ?? 0)")
            throw NSError(domain: "GeminiAI", code: (resp as? HTTPURLResponse)?.statusCode ?? 0,
                          userInfo: [NSLocalizedDescriptionKey: "Model refresh failed: \(String(body.prefix(140)))"])
        }

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let models = json["models"] as? [[String: Any]] else {
            return Self.fallbackModels
        }

        let excludedSubstrings = [
            "embedding", "imagen", "veo", "lyria", "tts", "transcribe", "live",
            "image", "audio", "robotics", "computer-use", "aqa", "bisect",
            "nano-banana", "omni", "customtools", "argon", "helium"
        ]
        let deprecatedExact = Set(["gemini-2.5-flash", "gemini-2.5-pro", "gemini-2.0-flash", "gemini-2.0-flash-lite"])

        var eligible: [String] = []
        for m in models {
            guard let rawName = m["name"] as? String else { continue }
            let methods = m["supportedGenerationMethods"] as? [String] ?? []
            guard methods.contains("generateContent") else { continue }
            let id = rawName.replacingOccurrences(of: "models/", with: "")
            let lower = id.lowercased()
            if !(lower.hasPrefix("gemini-") || lower.hasPrefix("gemma-")) { continue }
            if deprecatedExact.contains(lower) { continue }
            if excludedSubstrings.contains(where: { lower.contains($0) }) { continue }
            eligible.append(id)
        }

        let ranked = eligible.sorted { Self.modelRank($0) > Self.modelRank($1) }
        let finalChain = Array(ranked.prefix(10))
        DiagnosticsLogger.shared.log("AI", "Refreshed \(eligible.count) text models; top chain: \(finalChain.joined(separator: ", "))")
        return finalChain.isEmpty ? Self.fallbackModels : finalChain
    }

    private static func modelRank(_ id: String) -> Double {
        let lower = id.lowercased()
        var score = 0.0

        // Proven sub-second reliable models at #1 so first prompt never stalls
        if lower == "gemini-3.5-flash-lite" { score += 550 }
        else if lower == "gemini-2.5-flash-lite" { score += 535 }
        else if lower == "gemini-flash-lite-latest" { score += 525 }
        else if lower == "gemini-3.8-flash" { score += 510 }
        else if lower == "gemini-3.6-flash" { score += 500 }
        else if lower == "gemini-3.5-flash" { score += 490 }
        else if lower == "gemini-flash-latest" { score += 475 }
        else if lower == "gemma-4-31b-it" { score += 460 }
        else if lower == "gemma-4-26b-a4b-it" { score += 450 }
        else if lower == "gemini-4-carbon" { score += 420 }
        else if lower == "gemini-4-neon" { score += 410 }
        else if lower.hasPrefix("gemini-3") && lower.contains("flash") { score += 400 }
        else if lower.hasPrefix("gemini-4") { score += 390 }
        else if lower.hasPrefix("gemini-3") { score += 350 }
        else if lower.hasPrefix("gemma-") { score += 300 }
        else { score += 100 }

        if lower.contains("preview") || lower.contains("exp") { score -= 15 }
        return score
    }

    func generateADBCommand(
        prompt: String,
        apiKey: String,
        deviceContext: String,
        handshakeHistory: [HandshakeTurn],
        models: [String],
        onStatus: (@Sendable (String) -> Void)? = nil
    ) async throws -> GeminiCommandResult {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else { throw GeminiError.missingAPIKey }

        var chain = Array((models.isEmpty ? Self.fallbackModels : models).prefix(8))
        if let lastGood = UserDefaults.standard.string(forKey: lastWorkingModelKey),
           !lastGood.isEmpty {
            chain.removeAll { $0 == lastGood }
            chain.insert(lastGood, at: 0)
        }

        var handoverLog: [String] = []
        var lastError = "Unknown error"

        for (index, model) in chain.enumerated() {
            let t0 = Date()
            onStatus?("Trying \(model) (\(index + 1)/\(chain.count))…")
            DiagnosticsLogger.shared.log("AI", "Attempt \(index + 1)/\(chain.count): \(model)")
            do {
                let res = try await callModel(
                    model: model,
                    apiKey: trimmedKey,
                    prompt: prompt,
                    deviceContext: deviceContext,
                    handshakeHistory: handshakeHistory,
                    priorFailures: handoverLog
                )
                let ms = Int(Date().timeIntervalSince(t0) * 1000)
                DiagnosticsLogger.shared.log("AI", "SUCCESS \(model) in \(ms)ms -> cmd=\(res.command ?? "none")")
                UserDefaults.standard.set(model, forKey: lastWorkingModelKey)
                return GeminiCommandResult(
                    command: res.command,
                    reply: res.reply,
                    summary: res.summary,
                    modelUsed: model,
                    handoverLog: handoverLog
                )
            } catch {
                let ms = Int(Date().timeIntervalSince(t0) * 1000)
                let shortErr = String(error.localizedDescription.prefix(110))
                DiagnosticsLogger.shared.log("AI", "FAIL \(model) in \(ms)ms: \(shortErr)")
                lastError = "[\(model)] \(shortErr)"
                if index + 1 < chain.count {
                    handoverLog.append("\(model) failed (\(shortErr)) → \(chain[index + 1])")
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
    ) async throws -> (command: String?, reply: String?, summary: String) {
        guard let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(model):generateContent") else {
            throw NSError(domain: "GeminiAI", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid URL"])
        }

        var handshakeBlock = "DATA HANDSHAKE:\n- Connected TV: \(deviceContext)\n"
        if !handshakeHistory.isEmpty {
            handshakeBlock += "- Recent TV Session History:\n"
            for turn in handshakeHistory.suffix(4) {
                handshakeBlock += "  * User: \(turn.prompt) | Cmd: \(turn.command) | Out: \(turn.resultSnippet)\n"
            }
        }
        if !priorFailures.isEmpty {
            handshakeBlock += "- Auto-Handover Note: Prior model(s) unavailable; taking over seamlessly.\n"
        }
        handshakeBlock += "\nCURRENT USER REQUEST: \(prompt)"

        let isGemma = model.lowercased().hasPrefix("gemma-")
        let body: [String: Any]
        if isGemma {
            body = [
                "contents": [
                    ["role": "user", "parts": [["text": systemInstruction + "\n\n" + handshakeBlock]]]
                ],
                "generationConfig": ["temperature": 0.15]
            ]
        } else {
            body = [
                "system_instruction": ["parts": [["text": systemInstruction]]],
                "contents": [
                    ["role": "user", "parts": [["text": handshakeBlock]]]
                ],
                "generationConfig": [
                    "temperature": 0.15,
                    "responseMimeType": "application/json"
                ]
            ]
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 8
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

        var jsonString = cleaned
        if let start = cleaned.firstIndex(of: "{"), let end = cleaned.lastIndex(of: "}") {
            jsonString = String(cleaned[start...end])
        }

        if let cmdData = jsonString.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: cmdData) as? [String: Any] {
            let rawCmd = (parsed["command"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let rawReply = (parsed["reply"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let cmd = (rawCmd?.isEmpty == false) ? rawCmd : nil
            let reply = (rawReply?.isEmpty == false) ? rawReply : nil
            let summary = (parsed["summary"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "TVPilot AI"
            if cmd != nil || reply != nil {
                return (cmd, reply, summary)
            }
        }
        throw NSError(domain: "GeminiAI", code: 4, userInfo: [NSLocalizedDescriptionKey: "Could not parse JSON response"])
    }

    static func offlineFallbackCommand(for prompt: String) -> (command: String, summary: String) {
        let p = prompt.lowercased()
        if p.contains("fast") || p.contains("speed") || p.contains("anim") || p.contains("tej") || p.contains("tez") {
            return ("settings put global window_animation_scale 0.5 && settings put global transition_animation_scale 0.5 && settings put global animator_duration_scale 0.5 && echo 'Animations set to 0.5x'", "Animations 0.5x (Rule Engine)")
        }
        if p.contains("reboot") || p.contains("restart") {
            return ("reboot", "Rebooting TV (Rule Engine)")
        }
        if p.contains("youtube") {
            return ("monkey -p com.google.android.youtube.tv -c android.intent.category.LEANBACK_LAUNCHER 1 || am start -a android.intent.action.VIEW -d https://www.youtube.com", "Opening YouTube (Rule Engine)")
        }
        if p.contains("vol") && (p.contains("up") || p.contains("badha") || p.contains("+") || p.contains("zyada")) {
            return ("input keyevent 24 && input keyevent 24", "Volume Up (Rule Engine)")
        }
        if p.contains("vol") && (p.contains("down") || p.contains("kam") || p.contains("-")) {
            return ("input keyevent 25 && input keyevent 25", "Volume Down (Rule Engine)")
        }
        if p.contains("mute") {
            return ("input keyevent 164", "Toggle Mute (Rule Engine)")
        }
        if p.contains("home") {
            return ("input keyevent 3", "Go Home (Rule Engine)")
        }
        if p.contains("back") || p.contains("wapas") {
            return ("input keyevent 4", "Press Back (Rule Engine)")
        }
        if p.contains("ram") || p.contains("clean") || p.contains("kill") || p.contains("memory") {
            return ("am kill-all && free -h", "Cleared background apps (Rule Engine)")
        }
        if p.contains("bloat") || p.contains("app") || p.contains("package") || p.contains("list") {
            return ("pm list packages -3 | sed 's/package://' | sort", "Listing installed apps (Rule Engine)")
        }
        if p.contains("res") || p.contains("display") || p.contains("dpi") || p.contains("size") {
            return ("wm size && wm density", "Checking TV resolution & DPI (Rule Engine)")
        }
        return ("echo \"Offline AI Ready on $(getprop ro.product.model) (Android $(getprop ro.build.version.release))\"", "TV Status Check (Rule Engine)")
    }
}
