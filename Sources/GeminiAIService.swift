import Foundation

struct GeminiAgentResult {
    let reply: String
    let command: String?
    let risk: CommandRisk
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
    /// Active 2026 text models only (deprecated 2.5-flash/pro/flash-lite removed)
    static let fallbackModels = [
        "gemini-3.5-flash-lite",
        "gemini-flash-lite-latest",
        "gemini-3.8-flash",
        "gemini-3.6-flash",
        "gemini-3.5-flash",
        "gemma-4-31b-it",
        "gemma-4-26b-a4b-it",
        "gemini-4-carbon"
    ]

    private let lastWorkingModelKey = "tvpilot.lastWorkingGeminiModel"

    private let systemInstruction = """
    You are TVPilot, a smart, helpful Android TV Wireless ADB assistant on iPhone.
    Speak clearly and concisely in the user's language (English, Hindi, or Hinglish).
    CRITICAL RULES:
    1. If the user greets you, chats, or asks a question (e.g. "hello", "what can you do?", "kya kya deep modifications kar sakte hain?", "don't change anything without asking"), reply ONLY in clean, helpful plain text. Do NOT include any <adb> tag!
    2. ONLY when the user explicitly asks you to execute an action, tweak a setting, or inspect live info on the TV, give a brief 1-line explanation followed by the exact single-line shell command inside <adb>...</adb> (WITHOUT `adb shell` prefix).
    3. Never emit infinite commands (`logcat` must include `-d -t 40`, `top` must include `-n 1 -b`).
    4. For safe reversible debloat, prefer `pm disable-user --user 0 <pkg>`.
    5. Remember user preferences and constraints from earlier turns in the conversation.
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
        let deprecatedExact = Set(["gemini-2.5-flash", "gemini-2.5-pro", "gemini-2.5-flash-lite", "gemini-2.0-flash", "gemini-2.0-flash-lite"])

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

        if lower == "gemini-3.5-flash-lite" { score += 550 }
        else if lower == "gemini-flash-lite-latest" { score += 535 }
        else if lower == "gemini-3.8-flash" { score += 515 }
        else if lower == "gemini-3.6-flash" { score += 505 }
        else if lower == "gemini-3.5-flash" { score += 495 }
        else if lower == "gemini-flash-latest" { score += 480 }
        else if lower == "gemma-4-31b-it" { score += 465 }
        else if lower == "gemma-4-26b-a4b-it" { score += 455 }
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

    func generateResponse(
        prompt: String,
        apiKey: String,
        deviceContext: String,
        history: [ChatTurn],
        models: [String],
        pinnedModel: String? = nil,
        onStatus: (@Sendable (String) -> Void)? = nil
    ) async throws -> GeminiAgentResult {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else { throw GeminiError.missingAPIKey }

        var chain = Array((models.isEmpty ? Self.fallbackModels : models).prefix(8))
        if let pinned = pinnedModel, !pinned.isEmpty {
            chain.removeAll { $0 == pinned }
            chain.insert(pinned, at: 0)
        } else if let lastGood = UserDefaults.standard.string(forKey: lastWorkingModelKey),
                  !lastGood.isEmpty,
                  lastGood != "gemini-2.5-flash-lite",
                  lastGood != "gemini-2.5-flash" {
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
                let rawText = try await callModel(
                    model: model,
                    apiKey: trimmedKey,
                    prompt: prompt,
                    deviceContext: deviceContext,
                    history: history,
                    priorFailures: handoverLog
                )
                let parsed = CommandSanitizer.extract(from: rawText)
                let ms = Int(Date().timeIntervalSince(t0) * 1000)
                DiagnosticsLogger.shared.log("AI", "SUCCESS \(model) in \(ms)ms -> cmd=\(parsed.command ?? "none")")
                UserDefaults.standard.set(model, forKey: lastWorkingModelKey)
                return GeminiAgentResult(
                    reply: parsed.reply,
                    command: parsed.command,
                    risk: parsed.risk,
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
        history: [ChatTurn],
        priorFailures: [String]
    ) async throws -> String {
        guard let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(model):generateContent") else {
            throw NSError(domain: "GeminiAI", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid URL"])
        }

        let isGemma = model.lowercased().hasPrefix("gemma-")
        var contents: [[String: Any]] = []

        let contextNote = "Connected TV: \(deviceContext)" + (priorFailures.isEmpty ? "" : " (Handover synced)")
        if isGemma {
            contents.append(["role": "user", "parts": [["text": systemInstruction + "\n" + contextNote]]])
            contents.append(["role": "model", "parts": [["text": "Understood. Ready to assist with \(deviceContext)."]]])
        }

        for turn in history.suffix(6) {
            let role = (turn.role == "user") ? "user" : "model"
            contents.append(["role": role, "parts": [["text": turn.text]]])
        }
        contents.append(["role": "user", "parts": [["text": prompt]]])

        var body: [String: Any] = [
            "contents": contents,
            "generationConfig": ["temperature": 0.3]
        ]
        if !isGemma {
            body["system_instruction"] = ["parts": [["text": systemInstruction + "\n" + contextNote]]]
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = model.contains("lite") ? 8 : 11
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
        return rawText
    }
}
