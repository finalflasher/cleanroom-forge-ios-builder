import Foundation
import llama

struct LocalLLMResult {
    let reply: String
    let command: String?
    let risk: CommandRisk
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

    func loadedModelFilename() -> String? {
        loadedModelPath.map { ($0 as NSString).lastPathComponent }
    }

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

    func generateResponse(
        modelURL: URL,
        userPrompt: String,
        deviceContext: String,
        history: [ChatTurn],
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
            cParams.n_ctx = 4096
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

        if let mem = llama_get_memory(ctx) {
            llama_memory_clear(mem, true)
        }

        onStatus?("Thinking locally on Metal GPU…")
        let formattedPrompt = buildFormattedPrompt(
            filename: modelURL.lastPathComponent.lowercased(),
            userPrompt: userPrompt,
            deviceContext: deviceContext,
            history: history
        )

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

        let genStart = Date()
        let batch = promptTokens.withUnsafeMutableBufferPointer { buf -> llama_batch in
            llama_batch_get_one(buf.baseAddress, Int32(buf.count))
        }
        guard llama_decode(ctx, batch) == 0 else {
            throw NSError(domain: "LocalLLM", code: 6, userInfo: [NSLocalizedDescriptionKey: "Prompt decode failed"])
        }

        let smpl = llama_sampler_chain_init(llama_sampler_chain_default_params())
        defer { llama_sampler_free(smpl) }
        llama_sampler_chain_add(smpl, llama_sampler_init_temp(0.35))
        llama_sampler_chain_add(smpl, llama_sampler_init_top_p(0.9, 1))
        llama_sampler_chain_add(smpl, llama_sampler_init_dist(UInt32.random(in: 1...99999)))

        var generatedText = ""
        var generatedCount = 0
        let maxGenTokens = 260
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

            // Stop cleanly if model emits end-of-turn markers as plain text
            if generatedText.contains("<|im_end|>") || generatedText.contains("<end_of_turn>") || generatedText.contains("<|eot_id|>") {
                break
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

        let cleanedRaw = generatedText
            .replacingOccurrences(of: "<|im_end|>", with: "")
            .replacingOccurrences(of: "<end_of_turn>", with: "")
            .replacingOccurrences(of: "<|eot_id|>", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let parsed = CommandSanitizer.extract(from: cleanedRaw)
        return LocalLLMResult(
            reply: parsed.reply.isEmpty ? "Done." : parsed.reply,
            command: parsed.command,
            risk: parsed.risk,
            tokensGenerated: generatedCount,
            tokensPerSecond: tps,
            loadTimeSec: loadTime
        )
    }

    private func buildFormattedPrompt(
        filename: String,
        userPrompt: String,
        deviceContext: String,
        history: [ChatTurn]
    ) -> String {
        let sys = """
        You are TVPilot, a smart, helpful Android TV assistant running locally on iPhone with Wireless ADB access to: \(deviceContext).
        Speak concisely in the user's language (English, Hindi, or Hinglish).
        CRITICAL RULES:
        1. If the user is greeting you, chatting, or asking a question (e.g. "hello", "what can you do?", "how to make TV faster?", "don't change anything"), ONLY reply in helpful plain text. Do NOT include any <adb> tag and do NOT run any command!
        2. ONLY when the user explicitly asks you to execute an action, tweak a setting, or inspect live data on the TV, write a short 1-line explanation followed by the single-line shell command wrapped inside <adb>...</adb> (WITHOUT the `adb shell` prefix).
        3. Never use infinite commands like `logcat` without `-d -t 40` or `top` without `-n 1`.
        4. Respect user constraints from conversation history (e.g. if they ask you to explain first or not change settings).
        """

        let recent = Array(history.suffix(6))

        if filename.contains("gemma") {
            var s = "<bos><start_of_turn>user\n\(sys)\n\n"
            for turn in recent {
                if turn.role == "user" {
                    s += "User: \(turn.text)\n"
                } else {
                    s += "Assistant: \(turn.text)\n"
                }
            }
            s += "User: \(userPrompt)<end_of_turn>\n<start_of_turn>model\n"
            return s
        } else if filename.contains("llama") {
            var s = "<|begin_of_text|><|start_header_id|>system<|end_header_id|>\n\n\(sys)<|eot_id|>"
            for turn in recent {
                s += "<|start_header_id|>\(turn.role)<|end_header_id|>\n\n\(turn.text)<|eot_id|>"
            }
            s += "<|start_header_id|>user<|end_header_id|>\n\n\(userPrompt)<|eot_id|><|start_header_id|>assistant<|end_header_id|>\n\n"
            return s
        } else {
            // Qwen 2.5 / Qwen 3 ChatML format (append /no_think for Qwen3 speed)
            let isQwen3 = filename.contains("qwen3")
            let finalUser = isQwen3 ? "\(userPrompt) /no_think" : userPrompt
            var s = "<|im_start|>system\n\(sys)<|im_end|>\n"
            for turn in recent {
                s += "<|im_start|>\(turn.role)\n\(turn.text)<|im_end|>\n"
            }
            s += "<|im_start|>user\n\(finalUser)<|im_end|>\n<|im_start|>assistant\n"
            return s
        }
    }
}
