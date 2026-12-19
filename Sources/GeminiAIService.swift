import Foundation

struct GeminiCommandResult {
    let command: String
    let summary: String
    let modelUsed: String
}

enum GeminiError: LocalizedError {
    case missingAPIKey
    case allModelsFailed(String)

    var errorDescription: String? {
        switch self {
        case .missingAPIKey:
            return "Gemini API Key missing. Tap Settings (gear icon) and paste your Gemini API key."
        case .allModelsFailed(let msg):
            return "All Gemini models failed: \(msg)"
        }
    }
}

final class GeminiAIService {
    static let defaultModels = [
        "gemini-2.5-flash",
        "gemini-2.5-flash-lite",
        "gemini-2.0-flash",
        "gemini-2.5-pro"
    ]

    private let systemInstruction = """
    You are TVPilot, an expert Android TV Wireless ADB shell assistant.
    The user speaks in Hindi, Hinglish, or English and wants an action executed directly on their Android TV via `adb shell`.
    Return ONLY a valid raw JSON object (no markdown fences, no commentary) with exactly two keys:
    {"command": "<exact single-line sh command to run inside adb shell>", "summary": "<very short 4-10 word explanation in user's language>"}
    Rules:
    - Do NOT include `adb shell` prefix in `command` (it already runs inside `adb shell`).
    - Use safe, standard Android TV commands: `pm`, `wm`, `settings`, `am`, `input keyevent`, `dumpsys`, `getprop`, `svc`, `cmd`, `monkey`.
    - For debloating/disabling apps, prefer `pm uninstall -k --user 0 <pkg>` or `pm disable-user --user 0 <pkg>`.
    - For animation speed tweaks, set all 3 scales: `window_animation_scale`, `transition_animation_scale`, `animator_duration_scale`.
    - Chain multiple steps with `&&` so it executes in one shell call.
    """

    func generateADBCommand(
        prompt: String,
        apiKey: String,
        deviceContext: String,
        models: [String] = GeminiAIService.defaultModels
    ) async throws -> GeminiCommandResult {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else { throw GeminiError.missingAPIKey }

        var lastError = "Unknown error"
        for model in models {
            do {
                let res = try await callModel(
                    model: model,
                    apiKey: trimmedKey,
                    prompt: prompt,
                    deviceContext: deviceContext
                )
                return res
            } catch {
                lastError = "[\(model)] \(error.localizedDescription)"
                continue
            }
        }
        throw GeminiError.allModelsFailed(lastError)
    }

    private func callModel(
        model: String,
        apiKey: String,
        prompt: String,
        deviceContext: String
    ) async throws -> GeminiCommandResult {
        guard let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(model):generateContent?key=\(apiKey)") else {
            throw NSError(domain: "GeminiAI", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid URL"])
        }

        let body: [String: Any] = [
            "system_instruction": [
                "parts": [["text": systemInstruction]]
            ],
            "contents": [
                [
                    "role": "user",
                    "parts": [["text": "Connected TV: \(deviceContext)\nUser request: \(prompt)"]]
                ]
            ],
            "generationConfig": [
                "temperature": 0.1,
                "responseMimeType": "application/json"
            ]
        ]

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 18
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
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

        if let cmdData = cleaned.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: cmdData) as? [String: Any],
           let command = parsed["command"] as? String, !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let summary = (parsed["summary"] as? String) ?? "Executing ADB command"
            return GeminiCommandResult(
                command: command.trimmingCharacters(in: .whitespacesAndNewlines),
                summary: summary,
                modelUsed: model
            )
        }
        throw NSError(domain: "GeminiAI", code: 4, userInfo: [NSLocalizedDescriptionKey: "Could not parse command JSON"])
    }
}
