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
    private let classifier = ComedyMoodClassifier()

    private var audioEngine: AVAudioEngine?
    private var speechRecognizer: SFSpeechRecognizer?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?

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

    private let settingsKey = "punchline_settings_v1"

    init(soundEngine: SitcomSoundEngine) {
        self.soundEngine = soundEngine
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

        let speechStatus = await requestSpeechAuthorization()
        guard speechStatus == .authorized else {
            permissionError = "Speech Recognition permission denied. Enable it in Settings > Punchline."
            statusMessage = "Speech recognition access required"
            return
        }

        do {
            try configureAudioSession()
            try beginAudioAndRecognition()
            isListening = true
            statusMessage = "Listening live (\(settings.locale.label))…"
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
        statusMessage = "Paused · Tap orb to resume"
    }

    func triggerManual(mood: ComedyMood) {
        configurePlaybackSessionIfIdle()
        if let clip = soundEngine.playRandomClip(for: mood, volume: Float(settings.sfxVolume)) {
            recordEvent(mood: mood, clipName: clip.name, cue: "Manual Pad", isManual: true)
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
        try session.setCategory(.playAndRecord, mode: .measurement, options: opts)
        try session.setActive(true, options: .notifyOthersOnDeactivation)
    }

    private func beginAudioAndRecognition() throws {
        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        let format = inputNode.outputFormat(forBus: 0)

        audioEngine = engine
        startFreshRecognitionSession()

        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            guard let self else { return }
            let rms = Self.computeRMS(buffer: buffer)
            Task { @MainActor in
                self.handleAudioBuffer(buffer: buffer, rms: rms)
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
                    let text = result.bestTranscription.formattedString
                    self.handleTranscriptUpdate(text)
                }
                if error != nil && self.isListening {
                    // Gracefully recycle recognition task if Apple ends the session.
                    self.startFreshRecognitionSession()
                }
            }
        }
    }

    private func handleAudioBuffer(buffer: AVAudioPCMBuffer, rms: Float) {
        // Don't feed our own SFX playback back into the detector.
        if soundEngine.isPlayingSFX {
            audioLevel = max(0.05, rms * 0.25)
            return
        }

        recognitionRequest?.append(buffer)
        let normalized = min(1.0, rms * 5.2)
        audioLevel = audioLevel * 0.55 + normalized * 0.45

        let now = Date()
        if normalized > 0.11 {
            lastSpeechActivityDate = now
            spokeSinceLastCricket = true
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
            // Keep the strongest mood detected in this sentence so it fires right on the beat!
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

        // Apple SFSpeechRecognizer caps tasks around ~60s; rollover cleanly every 50s.
        rolloverTimer?.invalidate()
        rolloverTimer = Timer.scheduledTimer(withTimeInterval: 50.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isListening else { return }
                self.startFreshRecognitionSession()
            }
        }
    }

    private func evaluateComicTimingBeat() {
        guard isListening, !soundEngine.isPlayingSFX else { return }
        let now = Date()
        let sinceLastTrigger = now.timeIntervalSince(lastTriggerDate)
        guard sinceLastTrigger >= settings.cooldownSeconds else { return }

        let silenceGap = now.timeIntervalSince(max(lastSpeechActivityDate, lastTranscriptUpdateDate))

        // 1. Fire armed punchline SFX right after the speaker pauses (comic beat!)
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

        // 2. Pure loud laughter / shout peak with no keyword match
        if hadLoudBurstRecently && silenceGap >= 0.30 && settings.sensitivity != .chill {
            fireAutoSFX(mood: .funny, cue: "Laugh / Energy Peak")
            hadLoudBurstRecently = false
            spokeSinceLastCricket = false
            return
        }

        // 3. Awkward Silence Auto-Crickets (when someone finishes talking and nobody replies!)
        if settings.autoCricketsEnabled && spokeSinceLastCricket && silenceGap >= settings.awkwardSilenceSeconds {
            fireAutoSFX(mood: .awkward, cue: "Awkward Silence (\(String(format: "%.1fs", silenceGap)))")
            spokeSinceLastCricket = false
        }
    }

    private func fireAutoSFX(mood: ComedyMood, cue: String) {
        lastTriggerDate = Date()
        if let clip = soundEngine.playRandomClip(for: mood, volume: Float(settings.sfxVolume)) {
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

    nonisolated private static func computeRMS(buffer: AVAudioPCMBuffer) -> Float {
        guard let channelData = buffer.floatChannelData?[0] else { return 0 }
        let frameCount = Int(buffer.frameLength)
        guard frameCount > 0 else { return 0 }
        var sum: Float = 0
        for i in 0..<frameCount {
            let s = channelData[i]
            sum += s * s
        }
        return sqrt(sum / Float(frameCount))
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
