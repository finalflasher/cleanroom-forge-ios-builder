import Foundation
import llama

struct LocalLLMResult {
    let command: String
    let summary: String
    let rawOutput: String
    let tokensGenerated: Int
    let tokensPerSecond: Double
    let loadTimeSec: Double
}

actor LocalLLMEngine {
    static let shared = LocalLLMEngine()

    private var backendInitialized = false
    private var loadedModelPath: String?
    private var model: OpaquePointer?
    private var ctx: OpaquePointer?

    private init() {}

    func unload() {
        if let c = ctx {
            llama_free(c)
            ctx = nil
        }
        if let m = model {
            llama_model_free(m)
            model = nil
        }
        if let p = loadedModelPath {
            DiagnosticsLogger.shared.log("LLM", "Unloaded local model: \((p as NSString).lastPathComponent)")
        }
        loadedModelPath = nil
    }

    func generateADBCommand(
        modelURL: URL,
        userPrompt: String,
        deviceContext: String,
        onStatus: (@Sendable (String) -> Void)? = nil
    ) async throws -> LocalLLMResult {
        guard FileManager.default.fileExists(atPath: modelURL.path) else {
            throw NSError(domain: "LocalLLM", code: 1, userInfo: [NSLocalizedDescriptionKey: "GGUF model file not found on disk"])
        }

        if !backendInitialized {
            llama_backend_init()
            backendInitialized = true
        }

        var loadTime = 0.0
        if loadedModelPath != modelURL.path || model == nil || ctx == nil {
            unload()
            onStatus?("Loading \(modelURL.lastPathComponent) on Metal GPU…")
            DiagnosticsLogger.shared.log("LLM", "Loading \(modelURL.lastPathComponent) (Metal GPU offload)")
            let t0 = Date()

            var mParams = llama_model_default_params()
            mParams.n_gpu_layers = 99
            guard let loadedModel = llama_model_load_from_file(modelURL.path, mParams) else {
                DiagnosticsLogger.shared.log("LLM", "Failed to load GGUF model: \(modelURL.lastPathComponent)")
                throw NSError(domain: "LocalLLM", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to load GGUF weights into Metal memory"])
            }

            var cParams = llama_context_default_params()
            cParams.n_ctx = 2048
            cParams.n_batch = 512
            cParams.n_threads = 4
            cParams.n_threads_batch = 4

            guard let loadedCtx = llama_init_from_model(loadedModel, cParams) else {
                llama_model_free(loadedModel)
                throw NSError(domain: "LocalLLM", code: 3, userInfo: [NSLocalizedDescriptionKey: "Failed to create llama context"])
            }

            self.model = loadedModel
            self.ctx = loadedCtx
            self.loadedModelPath = modelURL.path
            loadTime = Date().timeIntervalSince(t0)
            DiagnosticsLogger.shared.log("LLM", String(format: "Loaded %@ in %.2fs", modelURL.lastPathComponent, loadTime))
        }

        guard let model = self.model, let ctx = self.ctx, let vocab = llama_model_get_vocab(model) else {
            throw NSError(domain: "LocalLLM", code: 4, userInfo: [NSLocalizedDescriptionKey: "Model context unavailable"])
        }

        // Clear KV cache for fresh single-turn command generation
        if let mem = llama_get_memory(ctx) {
            llama_memory_clear(mem, true)
        }

        onStatus?("Generating ADB command locally…")
        let formattedPrompt = buildFormattedPrompt(
            filename: modelURL.lastPathComponent.lowercased(),
            userPrompt: userPrompt,
            deviceContext: deviceContext
        )

        // Tokenize
        let utf8Bytes = Array(formattedPrompt.utf8)
        let maxPromptTokens = Int32(utf8Bytes.count + 64)
        var promptTokens = [llama_token](repeating: 0, count: Int(maxPromptTokens))
        let nTokens = formattedPrompt.withCString { cStr -> Int32 in
            llama_tokenize(vocab, cStr, Int32(utf8Bytes.count), &promptTokens, maxPromptTokens, true, true)
        }
        guard nTokens > 0 else {
            throw NSError(domain: "LocalLLM", code: 5, userInfo: [NSLocalizedDescriptionKey: "Prompt tokenization failed"])
        }
        promptTokens.removeSubrange(Int(nTokens)..<promptTokens.count)

        // Prefill prompt batch
        let genStart = Date()
        let batch = promptTokens.withUnsafeMutableBufferPointer { buf -> llama_batch in
            llama_batch_get_one(buf.baseAddress, Int32(buf.count))
        }
        guard llama_decode(ctx, batch) == 0 else {
            throw NSError(domain: "LocalLLM", code: 6, userInfo: [NSLocalizedDescriptionKey: "Prompt decode failed"])
        }

        // Sampler chain (low temp + greedy/deterministic for crisp JSON)
        let smpl = llama_sampler_chain_init(llama_sampler_chain_default_params())
        defer { llama_sampler_free(smpl) }
        llama_sampler_chain_add(smpl, llama_sampler_init_temp(0.1))
        llama_sampler_chain_add(smpl, llama_sampler_init_greedy())

        var generatedText = "{"
        var generatedCount = 0
        let maxGenTokens = 160
        var pieceBuf = [CChar](repeating: 0, count: 256)

        for _ in 0..<maxGenTokens {
            let nextToken = llama_sampler_sample(smpl, ctx, -1)
            if llama_vocab_is_eog(vocab, nextToken) {
                break
            }

            let nChars = llama_token_to_piece(vocab, nextToken, &pieceBuf, Int32(pieceBuf.count - 1), 0, false)
            if nChars > 0 {
                let bytes = pieceBuf.prefix(Int(nChars)).map { UInt8(bitPattern: $0) }
                if let piece = String(bytes: bytes, encoding: .utf8) {
                    generatedText += piece
                }
            }
            generatedCount += 1

            // Stop early as soon as we have a complete JSON object
            if generatedText.contains("{") && generatedText.contains("}") {
                if let start = generatedText.firstIndex(of: "{"),
                   let end = generatedText.lastIndex(of: "}"),
                   start < end {
                    let candidate = String(generatedText[start...end])
                    if let d = candidate.data(using: .utf8),
                       let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                       obj["command"] is String {
                        break
                    }
                }
            }

            var singleToken = nextToken
            let nextBatch = withUnsafeMutablePointer(to: &singleToken) { ptr -> llama_batch in
                llama_batch_get_one(ptr, 1)
            }
            if llama_decode(ctx, nextBatch) != 0 {
                break
            }
        }

        let elapsed = max(0.05, Date().timeIntervalSince(genStart))
        let tps = Double(generatedCount) / elapsed
        DiagnosticsLogger.shared.log("LLM", String(format: "Generated %d tokens in %.2fs (%.1f tok/s)", generatedCount, elapsed, tps))

        // Parse JSON output
        let cleaned = generatedText
            .replacingOccurrences(of: "```json", with: "")
            .replacingOccurrences(of: "```", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        var jsonString = cleaned
        if let start = cleaned.firstIndex(of: "{"), let end = cleaned.lastIndex(of: "}"), start < end {
            jsonString = String(cleaned[start...end])
        }

        if let cmdData = jsonString.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: cmdData) as? [String: Any],
           let rawCmd = parsed["command"] as? String {
            let cmd = rawCmd.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "^adb shell\\s+", with: "", options: .regularExpression)
            if !cmd.isEmpty {
                let summary = (parsed["summary"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "Local AI ADB Command"
                return LocalLLMResult(
                    command: cmd,
                    summary: summary,
                    rawOutput: generatedText,
                    tokensGenerated: generatedCount,
                    tokensPerSecond: tps,
                    loadTimeSec: loadTime
                )
            }
        }

        throw NSError(domain: "LocalLLM", code: 7, userInfo: [NSLocalizedDescriptionKey: "Local model did not emit valid JSON command"])
    }

    private func buildFormattedPrompt(filename: String, userPrompt: String, deviceContext: String) -> String {
        let sys = """
        You are TVPilot, an Android TV Wireless ADB shell assistant. Connected TV: \(deviceContext).
        Convert the user's English/Hindi/Hinglish request into a single-line Android `adb shell` command (WITHOUT the `adb shell` prefix).
        Reply with ONLY a raw JSON object: {"command": "<sh command>", "summary": "<short 3-8 word summary>"}.
        Examples:
        User: hello -> {"command": "echo \\"Hello from $(getprop ro.product.model) (Android $(getprop ro.build.version.release))\\"", "summary": "TV status greeting"}
        User: tv fast kar do -> {"command": "settings put global window_animation_scale 0.5 && settings put global transition_animation_scale 0.5 && settings put global animator_duration_scale 0.5 && echo 'Animations set to 0.5x'", "summary": "Set TV animations to 0.5x"}
        User: open youtube -> {"command": "monkey -p com.google.android.youtube.tv -c android.intent.category.LEANBACK_LAUNCHER 1", "summary": "Opening YouTube on TV"}
        User: volume badhao -> {"command": "input keyevent 24 && input keyevent 24", "summary": "Increasing TV volume"}
        """

        if filename.contains("llama") {
            return "<|begin_of_text|><|start_header_id|>system<|end_header_id|>\n\n\(sys)<|eot_id|><|start_header_id|>user<|end_header_id|>\n\n\(userPrompt)<|eot_id|><|start_header_id|>assistant<|end_header_id|>\n\n{"
        } else {
            // Qwen2.5 ChatML format
            return "<|im_start|>system\n\(sys)<|im_end|>\n<|im_start|>user\n\(userPrompt)<|im_end|>\n<|im_start|>assistant\n{"
        }
    }
}
