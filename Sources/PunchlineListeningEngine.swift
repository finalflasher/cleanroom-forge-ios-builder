import AVFoundation
import Foundation
import Speech
import SwiftUI

@MainActor
final class PunchlineListeningEngine: ObservableObject {
    @Published var isListening: Bool = false
    @Published var liveTranscript: String = ""
    @Published var audioLevel: Float = 0.0
    @Published var statusMessage: String = "Tap the mic orb to start live sitcom mode"
    @Published var lastEvent: TriggerEvent?
    @Published var history: [TriggerEvent] = []
    @Published var pendingMood: ComedyMood?
    @Published var permissionError: String?
    @Published var settings: PunchlineSettings = PunchlineSettings() {
        didSet { saveSettings() }
    }

    let soundEngine: SitcomSoundEngine
    let whisperEngine: WhisperAIEngine
    private let classifier = ComedyMoodClassifier()
    private let farFieldDSP = FarFieldAudioProcessor()

    private var audioEngine: AVAudioEngine?
    private var speechRecognizer: SFSpeechRecognizer?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?

    // Whisper 16kHz utterance buffer
    private var whisperUtteranceSamples: [Float] = []
    private var hasActiveUtterance: Bool = false
    private var isRunningWhisperInference: Bool = false

    private var lastSpeechActivityDate: Date = Date.distantPast
    private var lastTriggerDate: Date = Date.distantPast
    private var lastTranscriptUpdateDate: Date = Date.distantPast
    private var lastProcessedWordCount: Int = 0
    private var hadLoudBurstRecently: Bool = false
    private var lastLoudBurstDate: Date = Date.distantPast
    private var armedDetection: MoodDetectionResult?
    private var spokeSinceLastCricket: Bool = false

    private var beatTimer: Timer?
    private var rolloverTimer: Timer?

    private let settingsKey = "punchline_settings_v2"

    init(soundEngine: SitcomSoundEngine, whisperEngine: WhisperAIEngine) {
        self.soundEngine = soundEngine
        self.whisperEngine = whisperEngine
        loadSettings()
    }

    func toggleListening() {
        if isListening {
            stopListening()
        } else {
            Task { await startListening() }
        }
    }

    func startListening() async {
        permissionError = nil

        let micGranted = await AVAudioApplication.requestRecordPermission()
        guard micGranted else {
            permissionError = "Microphone permission denied. Enable it in Settings > Punchline."
            statusMessage = "Microphone access required"
            return
        }

        if settings.engineMode == .appleSpeechInstant {
            let speechStatus = await requestSpeechAuthorization()
            guard speechStatus == .authorized else {
                permissionError = "Speech Recognition permission denied. Enable it in Settings > Punchline."
                statusMessage = "Speech recognition access required"
                return
            }
        } else if !whisperEngine.isLoaded {
            statusMessage = "Loading Offline Whisper AI (\(settings.whisperModel.title))…"
            await whisperEngine.loadModel(settings.whisperModel)
            if !whisperEngine.isLoaded {
                permissionError = whisperEngine.statusText
                statusMessage = "Whisper load failed"
                return
            }
        }

        do {
            farFieldDSP.reset()
            whisperUtteranceSamples.removeAll(keepingCapacity: true)
            hasActiveUtterance = false
            try configureAudioSession()
            try beginAudioAndRecognition()
            isListening = true
            let modeLabel = settings.engineMode == .whisperOfflineAI
                ? "Offline Whisper AI (Far-Field)"
                : "Apple Speech (\(settings.locale.label))"
            statusMessage = "Listening · \(modeLabel)"
            startTimers()
        } catch {
            permissionError = "Could not start live audio: \(error.localizedDescription)"
            statusMessage = "Audio start failed"
            stopListening()
        }
    }

    func stopListening() {
        beatTimer?.invalidate()
        beatTimer = nil
        rolloverTimer?.invalidate()
        rolloverTimer = nil

        recognitionTask?.cancel()
        recognitionTask = nil
        recognitionRequest?.endAudio()
        recognitionRequest = nil

        if let engine = audioEngine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        audioEngine = nil
        isListening = false
        audioLevel = 0.0
        pendingMood = nil
        armedDetection = nil
        whisperUtteranceSamples.removeAll()
        hasActiveUtterance = false
        statusMessage = "Paused · Tap orb to resume"
    }

    func triggerManual(mood: ComedyMood) {
        configurePlaybackSessionIfIdle()
        if let clip = soundEngine.playRandomClip(
            for: mood,
            volume: Float(settings.sfxVolume),
            realClipsOnly: settings.realClipsOnlyMode
        ) {
            recordEvent(mood: mood, clipName: clip.name, cue: "Manual Pad", isManual: true)
        } else if settings.realClipsOnlyMode {
            statusMessage = "Import real TMKOC MP3s in SFX Pack tab first!"
        }
    }

    func triggerManualClip(_ clip: SFXClip) {
        configurePlaybackSessionIfIdle()
        soundEngine.play(clip: clip, volume: Float(settings.sfxVolume))
        recordEvent(mood: clip.mood, clipName: clip.name, cue: "Manual Test", isManual: true)
    }

    func addCustomKeyword(_ keyword: String, for mood: ComedyMood) {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var list = settings.customKeywords[mood.rawValue] ?? []
        if !list.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            list.append(trimmed)
            settings.customKeywords[mood.rawValue] = list
        }
    }

    func removeCustomKeyword(_ keyword: String, for mood: ComedyMood) {
        var list = settings.customKeywords[mood.rawValue] ?? []
        list.removeAll { $0 == keyword }
        settings.customKeywords[mood.rawValue] = list
    }

    // MARK: - Audio & Speech Internals

    private func requestSpeechAuthorization() async -> SFSpeechRecognizerAuthorizationStatus {
        await withCheckedContinuation { cont in
            SFSpeechRecognizer.requestAuthorization { status in
                cont.resume(returning: status)
            }
        }
    }

    private func configurePlaybackSessionIfIdle() {
        guard !isListening else { return }
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try? session.setActive(true)
    }

    private func configureAudioSession() throws {
        let session = AVAudioSession.sharedInstance()
        var opts: AVAudioSession.CategoryOptions = [.defaultToSpeaker, .mixWithOthers]
        if settings.useBluetoothSpeaker {
            opts.insert(.allowBluetoothA2DP)
            opts.insert(.allowBluetooth)
        }
        // .voiceChat activates hardware Acoustic Echo Cancellation (AEC) + Far-Field Noise Suppression!
        let mode: AVAudioSession.Mode = settings.farFieldBoostEnabled ? .voiceChat : .measurement
        try session.setCategory(.playAndRecord, mode: mode, options: opts)
        try session.setActive(true, options: .notifyOthersOnDeactivation)
    }

    private func beginAudioAndRecognition() throws {
        let engine = AVAudioEngine()
        let inputNode = engine.inputNode

        if settings.farFieldBoostEnabled {
            try? inputNode.setVoiceProcessingEnabled(true)
        }

        let format = inputNode.outputFormat(forBus: 0)
        audioEngine = engine

        if settings.engineMode == .appleSpeechInstant {
            startFreshRecognitionSession()
        }

        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            guard let self else { return }
            let farField = self.settings.farFieldBoostEnabled
            let chunk = self.farFieldDSP.process(buffer: buffer, farFieldBoostEnabled: farField)
            Task { @MainActor in
                self.handleProcessedChunk(buffer: buffer, chunk: chunk)
            }
        }

        engine.prepare()
        try engine.start()
    }

    private func startFreshRecognitionSession() {
        recognitionTask?.cancel()
        recognitionTask = nil
        recognitionRequest?.endAudio()
        recognitionRequest = nil

        lastProcessedWordCount = 0

        let recognizer = SFSpeechRecognizer(locale: Locale(identifier: settings.locale.rawValue))
            ?? SFSpeechRecognizer(locale: Locale(identifier: "en-IN"))
        speechRecognizer = recognizer

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        if settings.preferOnDevice, recognizer?.supportsOnDeviceRecognition == true {
            request.requiresOnDeviceRecognition = true
        }
        recognitionRequest = request

        recognitionTask = recognizer?.recognitionTask(with: request) { [weak self] result, error in
            guard let self else { return }
            Task { @MainActor in
                if let result {
                    self.handleTranscriptUpdate(result.bestTranscription.formattedString)
                }
                if error != nil && self.isListening && self.settings.engineMode == .appleSpeechInstant {
                    self.startFreshRecognitionSession()
                }
            }
        }
    }

    private func handleProcessedChunk(buffer: AVAudioPCMBuffer, chunk: FarFieldAudioProcessor.ProcessedChunk) {
        if soundEngine.isPlayingSFX {
            audioLevel = max(0.04, chunk.boostedRMS * 0.2)
            return
        }

        if settings.engineMode == .appleSpeechInstant {
            recognitionRequest?.append(buffer)
        }

        let normalized = min(1.0, chunk.boostedRMS * 3.8)
        audioLevel = audioLevel * 0.55 + normalized * 0.45

        let now = Date()
        if chunk.isSpeechLikely || normalized > 0.14 {
            lastSpeechActivityDate = now
            spokeSinceLastCricket = true
            hasActiveUtterance = true
        }

        // Accumulate clean boosted 16kHz audio for Offline Whisper AI (cap at 6 seconds rolling)
        if settings.engineMode == .whisperOfflineAI && (hasActiveUtterance || chunk.isSpeechLikely) {
            whisperUtteranceSamples.append(contentsOf: chunk.samples16k)
            let maxSamples = 16000 * 6
            if whisperUtteranceSamples.count > maxSamples {
                whisperUtteranceSamples.removeFirst(whisperUtteranceSamples.count - maxSamples)
            }
        }

        if normalized >= settings.sensitivity.acousticPeakThreshold {
            hadLoudBurstRecently = true
            lastLoudBurstDate = now
        } else if now.timeIntervalSince(lastLoudBurstDate) > 1.6 {
            hadLoudBurstRecently = false
        }
    }

    private func handleTranscriptUpdate(_ fullText: String) {
        guard !soundEngine.isPlayingSFX else { return }
        liveTranscript = fullText
        lastTranscriptUpdateDate = Date()

        let words = fullText.split(whereSeparator: { $0.isWhitespace })
        guard words.count > lastProcessedWordCount else { return }
        let deltaWords = words.suffix(max(1, words.count - lastProcessedWordCount))
        let deltaText = deltaWords.joined(separator: " ")

        if let hit = classifier.classify(
            recentText: deltaText,
            customKeywords: settings.customKeywords,
            sensitivity: settings.sensitivity,
            hadLoudBurst: hadLoudBurstRecently
        ) {
            if armedDetection == nil || hit.score >= (armedDetection?.score ?? 0) {
                armedDetection = hit
                pendingMood = hit.mood
            }
            lastProcessedWordCount = words.count
        }
    }

    private func startTimers() {
        beatTimer?.invalidate()
        beatTimer = Timer.scheduledTimer(withTimeInterval: 0.12, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.evaluateComicTimingBeat()
            }
        }

        rolloverTimer?.invalidate()
        if settings.engineMode == .appleSpeechInstant {
            rolloverTimer = Timer.scheduledTimer(withTimeInterval: 50.0, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.isListening else { return }
                    self.startFreshRecognitionSession()
                }
            }
        }
    }

    private func evaluateComicTimingBeat() {
        guard isListening, !soundEngine.isPlayingSFX else { return }
        let now = Date()
        let sinceLastTrigger = now.timeIntervalSince(lastTriggerDate)
        let silenceGap = now.timeIntervalSince(max(lastSpeechActivityDate, lastTranscriptUpdateDate))

        // MODE A: Offline Whisper AI — run Neural Engine transcription right when speaker pauses!
        if settings.engineMode == .whisperOfflineAI {
            if hasActiveUtterance && !isRunningWhisperInference && whisperUtteranceSamples.count >= 8000 {
                if silenceGap >= settings.pauseBeatSeconds || whisperUtteranceSamples.count >= 16000 * 5 {
                    let clipSamples = whisperUtteranceSamples
                    whisperUtteranceSamples.removeAll(keepingCapacity: true)
                    hasActiveUtterance = false
                    isRunningWhisperInference = true

                    let lang = settings.locale.whisperLangCode
                    let burst = hadLoudBurstRecently
                    Task { @MainActor in
                        defer { self.isRunningWhisperInference = false }
                        if let text = await self.whisperEngine.transcribe(samples16k: clipSamples, languageCode: lang) {
                            self.liveTranscript = text
                            self.lastTranscriptUpdateDate = Date()
                            if let hit = self.classifier.classify(
                                recentText: text,
                                customKeywords: self.settings.customKeywords,
                                sensitivity: self.settings.sensitivity,
                                hadLoudBurst: burst
                            ), Date().timeIntervalSince(self.lastTriggerDate) >= self.settings.cooldownSeconds {
                                self.fireAutoSFX(mood: hit.mood, cue: hit.matchedCue)
                                self.hadLoudBurstRecently = false
                                self.spokeSinceLastCricket = false
                            }
                        }
                    }
                    return
                }
            }
        }

        guard sinceLastTrigger >= settings.cooldownSeconds else { return }

        // MODE B: Apple Speech Instant armed detection
        if let detection = armedDetection {
            if silenceGap >= settings.pauseBeatSeconds || (hadLoudBurstRecently && silenceGap >= 0.18) {
                fireAutoSFX(mood: detection.mood, cue: detection.matchedCue)
                armedDetection = nil
                pendingMood = nil
                hadLoudBurstRecently = false
                spokeSinceLastCricket = false
                return
            }
        }

        // Pure loud laughter peak fallback
        if hadLoudBurstRecently && silenceGap >= 0.35 && settings.sensitivity != .chill {
            fireAutoSFX(mood: .funny, cue: "Laugh / Energy Peak")
            hadLoudBurstRecently = false
            spokeSinceLastCricket = false
            return
        }

        // Awkward Silence Auto-Crickets
        if settings.autoCricketsEnabled && spokeSinceLastCricket && silenceGap >= settings.awkwardSilenceSeconds {
            fireAutoSFX(mood: .awkward, cue: "Awkward Silence (\(String(format: "%.1fs", silenceGap)))")
            spokeSinceLastCricket = false
        }
    }

    private func fireAutoSFX(mood: ComedyMood, cue: String) {
        lastTriggerDate = Date()
        if let clip = soundEngine.playRandomClip(
            for: mood,
            volume: Float(settings.sfxVolume),
            realClipsOnly: settings.realClipsOnlyMode
        ) {
            recordEvent(mood: mood, clipName: clip.name, cue: cue, isManual: false)
        }
    }

    private func recordEvent(mood: ComedyMood, clipName: String, cue: String, isManual: Bool) {
        let ev = TriggerEvent(
            timestamp: Date(),
            mood: mood,
            clipName: clipName,
            matchedCue: cue,
            isManual: isManual
        )
        lastEvent = ev
        history.insert(ev, at: 0)
        if history.count > 25 {
            history = Array(history.prefix(25))
        }
    }

    private func saveSettings() {
        if let data = try? JSONEncoder().encode(settings) {
            UserDefaults.standard.set(data, forKey: settingsKey)
        }
    }

    private func loadSettings() {
        if let data = UserDefaults.standard.data(forKey: settingsKey),
           let decoded = try? JSONDecoder().decode(PunchlineSettings.self, from: data) {
            settings = decoded
        }
    }
}
