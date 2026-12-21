import Foundation
import WhisperKit

enum WhisperModelVariant: String, CaseIterable, Identifiable, Codable {
    case base = "openai_whisper-base"
    case small = "openai_whisper-small"
    case tiny = "openai_whisper-tiny"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .tiny: return "Whisper Tiny (~75 MB)"
        case .base: return "Whisper Base (~145 MB · Recommended)"
        case .small: return "Whisper Small (~480 MB · Best Hindi)"
        }
    }

    var subtitle: String {
        switch self {
        case .tiny: return "Fastest · Basic Hindi/English"
        case .base: return "Fast & accurate far-field Hindi/Hinglish"
        case .small: return "Best distant Hindi/Hinglish accuracy on ANE"
        }
    }
}

@MainActor
final class WhisperAIEngine: ObservableObject {
    @Published var isLoaded: Bool = false
    @Published var isLoading: Bool = false
    @Published var loadedVariant: WhisperModelVariant?
    @Published var statusText: String = "Offline Whisper AI not loaded yet"
    @Published var lastInferenceMs: Int = 0

    private var pipe: WhisperKit?
    private var isTranscribing: Bool = false

    func loadModel(_ variant: WhisperModelVariant) async {
        if isLoaded && loadedVariant == variant && pipe != nil { return }
        isLoading = true
        isLoaded = false
        statusText = "Downloading / compiling \(variant.title) for Neural Engine…"

        do {
            let config = WhisperKitConfig(
                model: variant.rawValue,
                verbose: false,
                logLevel: .none,
                prewarm: true,
                load: true,
                download: true
            )
            let instance = try await WhisperKit(config)
            self.pipe = instance
            self.loadedVariant = variant
            self.isLoaded = true
            self.isLoading = false
            self.statusText = "Offline \(variant.title) Ready (Apple Neural Engine)"
        } catch {
            self.isLoading = false
            self.isLoaded = false
            self.statusText = "Whisper load failed: \(error.localizedDescription)"
        }
    }

    func transcribe(samples16k: [Float], languageCode: String?) async -> String? {
        guard let pipe, isLoaded, !isTranscribing else { return nil }
        guard samples16k.count >= 6400 else { return nil } // >= 0.4s audio

        isTranscribing = true
        defer { isTranscribing = false }

        let t0 = Date()
        let options = DecodingOptions(
            verbose: false,
            task: .transcribe,
            language: languageCode,
            temperature: 0.0,
            usePrefillPrompt: true,
            usePrefillCache: true,
            skipSpecialTokens: true,
            withoutTimestamps: true,
            suppressBlank: true
        )

        do {
            let results = try await pipe.transcribe(audioArray: samples16k, decodeOptions: options)
            lastInferenceMs = Int(Date().timeIntervalSince(t0) * 1000)
            let text = results
                .map { $0.text }
                .joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : text
        } catch {
            return nil
        }
    }
}
