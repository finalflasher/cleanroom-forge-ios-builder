import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct ContentView: View {
    @EnvironmentObject var soundEngine: SitcomSoundEngine
    @EnvironmentObject var whisperEngine: WhisperAIEngine
    @EnvironmentObject var engine: PunchlineListeningEngine

    var body: some View {
        TabView {
            LiveStudioView()
                .tabItem {
                    Label("Live", systemImage: "waveform.circle.fill")
                }

            SoundPackView()
                .tabItem {
                    Label("TMKOC Pack", systemImage: "music.note.list")
                }

            SettingsView()
                .tabItem {
                    Label("AI & Audio", systemImage: "cpu.fill")
                }
        }
        .tint(Color(red: 1.0, green: 0.76, blue: 0.18))
    }
}

// MARK: - 1. LIVE SITCOM STUDIO VIEW

struct LiveStudioView: View {
    @EnvironmentObject var soundEngine: SitcomSoundEngine
    @EnvironmentObject var whisperEngine: WhisperAIEngine
    @EnvironmentObject var engine: PunchlineListeningEngine

    private let columns = [
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10)
    ]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    aiStatusStrip
                    micOrbCard
                    liveTranscriptCard
                    if let ev = engine.lastEvent {
                        lastTriggeredBanner(ev)
                    }
                    manualSoundboardSection
                    if !engine.history.isEmpty {
                        recentTriggersSection
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .background(Color(red: 0.05, green: 0.055, blue: 0.08).ignoresSafeArea())
            .navigationTitle("Punchline")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Text(engine.isListening ? "LIVE" : "IDLE")
                        .font(.caption2.bold())
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(engine.isListening ? Color.red.opacity(0.22) : Color.white.opacity(0.08))
                        .foregroundStyle(engine.isListening ? Color.red : Color.secondary)
                        .clipShape(Capsule())
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        soundEngine.stopAll()
                    } label: {
                        Image(systemName: "speaker.slash.fill")
                            .foregroundStyle(Color.secondary)
                    }
                }
            }
        }
    }

    private var aiStatusStrip: some View {
        HStack(spacing: 8) {
            Image(systemName: engine.settings.engineMode == .whisperOfflineAI ? "cpu.fill" : "waveform")
                .foregroundStyle(Color.orange)
            Text(engine.settings.engineMode == .whisperOfflineAI
                 ? (whisperEngine.isLoaded ? "Whisper AI · ANE \(whisperEngine.lastInferenceMs > 0 ? "(\(whisperEngine.lastInferenceMs)ms)" : "Ready")" : "Whisper AI · Auto-loads on Listen")
                 : "Apple Speech · Instant")
                .font(.caption.bold())
                .foregroundStyle(Color.white)
                .lineLimit(1)
            Spacer()
            if engine.settings.farFieldBoostEnabled {
                Text("FAR-FIELD +23dB")
                    .font(.caption2.bold())
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Color.cyan.opacity(0.18))
                    .foregroundStyle(Color.cyan)
                    .clipShape(Capsule())
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Color.white.opacity(0.045))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Color.white.opacity(0.08), lineWidth: 1)
        )
    }

    private var micOrbCard: some View {
        VStack(spacing: 14) {
            ZStack {
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [
                                (engine.pendingMood?.accentColor ?? Color.orange).opacity(engine.isListening ? 0.36 : 0.12),
                                .clear
                            ],
                            center: .center,
                            startRadius: 30,
                            endRadius: 95
                        )
                    )
                    .frame(width: 170, height: 170)
                    .scaleEffect(engine.isListening ? CGFloat(0.95 + engine.audioLevel * 0.45) : 0.92)
                    .animation(.easeOut(duration: 0.12), value: engine.audioLevel)

                Button {
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    engine.toggleListening()
                } label: {
                    ZStack {
                        Circle()
                            .fill(
                                LinearGradient(
                                    colors: engine.isListening
                                        ? [Color(red: 1.0, green: 0.32, blue: 0.28), Color(red: 0.96, green: 0.56, blue: 0.12)]
                                        : [Color(red: 0.16, green: 0.18, blue: 0.26), Color(red: 0.10, green: 0.12, blue: 0.18)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                            .frame(width: 112, height: 112)
                            .overlay(
                                Circle()
                                    .stroke(Color.white.opacity(engine.isListening ? 0.35 : 0.14), lineWidth: 2)
                            )
                            .shadow(color: (engine.isListening ? Color.orange : Color.black).opacity(0.45), radius: 18, y: 6)

                        if whisperEngine.isLoading {
                            ProgressView()
                                .tint(.white)
                        } else {
                            VStack(spacing: 5) {
                                Image(systemName: engine.isListening ? "waveform" : "mic.fill")
                                    .font(.system(size: 32, weight: .bold))
                                    .foregroundStyle(Color.white)
                                Text(engine.isListening ? "STOP" : "LISTEN")
                                    .font(.caption2.bold())
                                    .tracking(1.2)
                                    .foregroundStyle(Color.white.opacity(0.9))
                            }
                        }
                    }
                }
                .buttonStyle(.plain)
            }

            VStack(spacing: 4) {
                Text(whisperEngine.isLoading ? whisperEngine.statusText : engine.statusMessage)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Color.white)
                    .multilineTextAlignment(.center)

                if let err = engine.permissionError {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(Color.red)
                        .multilineTextAlignment(.center)
                }
            }

            Picker("Sensitivity", selection: $engine.settings.sensitivity) {
                ForEach(SensitivityMode.allCases) { mode in
                    Text(mode.label).tag(mode)
                }
            }
            .pickerStyle(.segmented)
        }
        .padding(18)
        .background(Color.white.opacity(0.045))
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .stroke(Color.white.opacity(0.08), lineWidth: 1)
        )
    }

    private var liveTranscriptCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Captured Dialogue", systemImage: "text.bubble.fill")
                    .font(.caption.bold())
                    .foregroundStyle(Color.secondary)
                Spacer()
                if engine.settings.realClipsOnlyMode {
                    Text("REAL SFX ONLY")
                        .font(.caption2.bold())
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color.green.opacity(0.2))
                        .foregroundStyle(Color.green)
                        .clipShape(Capsule())
                }
                if let armed = engine.pendingMood {
                    Text("Armed: \(armed.title)")
                        .font(.caption2.bold())
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(armed.accentColor.opacity(0.22))
                        .foregroundStyle(armed.accentColor)
                        .clipShape(Capsule())
                }
            }
            Text(engine.liveTranscript.isEmpty ? "Door se bhi baat karo — Far-Field Whisper AI dialogue capture karega…" : engine.liveTranscript)
                .font(.callout)
                .foregroundStyle(engine.liveTranscript.isEmpty ? Color.secondary : Color.white)
                .lineLimit(3)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(14)
        .background(Color.white.opacity(0.04))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Color.white.opacity(0.07), lineWidth: 1)
        )
    }

    private func lastTriggeredBanner(_ ev: TriggerEvent) -> some View {
        HStack(spacing: 12) {
            Image(systemName: ev.mood.icon)
                .font(.title3.bold())
                .foregroundStyle(ev.mood.accentColor)
                .frame(width: 40, height: 40)
                .background(ev.mood.accentColor.opacity(0.16))
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(ev.clipName)
                    .font(.subheadline.bold())
                    .foregroundStyle(Color.white)
                Text("\(ev.mood.title) · \(ev.matchedCue)")
                    .font(.caption)
                    .foregroundStyle(Color.secondary)
            }
            Spacer()
            Text(ev.isManual ? "TAP" : "AUTO")
                .font(.caption2.bold())
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(ev.mood.accentColor.opacity(0.2))
                .foregroundStyle(ev.mood.accentColor)
                .clipShape(Capsule())
        }
        .padding(12)
        .background(ev.mood.accentColor.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(ev.mood.accentColor.opacity(0.28), lineWidth: 1)
        )
    }

    private var manualSoundboardSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Instant Sitcom Pads")
                    .font(.headline)
                Spacer()
                Text(soundEngine.customClipCount > 0 ? "\(soundEngine.customClipCount) Real Clips Ready" : "0ms Tap")
                    .font(.caption)
                    .foregroundStyle(soundEngine.customClipCount > 0 ? Color.green : Color.secondary)
            }

            LazyVGrid(columns: columns, spacing: 10) {
                ForEach(ComedyMood.allCases) { mood in
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        engine.triggerManual(mood: mood)
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: mood.icon)
                                .font(.title3.bold())
                                .foregroundStyle(mood.accentColor)
                                .frame(width: 34, height: 34)
                                .background(mood.accentColor.opacity(0.15))
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

                            VStack(alignment: .leading, spacing: 2) {
                                Text(mood.title)
                                    .font(.subheadline.bold())
                                    .foregroundStyle(Color.white)
                                    .lineLimit(1)
                                Text(mood.hindiTag)
                                    .font(.caption2)
                                    .foregroundStyle(Color.secondary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(12)
                        .background(Color.white.opacity(0.045))
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .stroke(mood.accentColor.opacity(0.22), lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var recentTriggersSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Recent Reactions")
                .font(.subheadline.bold())
                .foregroundStyle(Color.secondary)
            ForEach(engine.history.prefix(6)) { ev in
                HStack {
                    Image(systemName: ev.mood.icon)
                        .foregroundStyle(ev.mood.accentColor)
                    Text(ev.clipName)
                        .font(.caption.bold())
                        .foregroundStyle(Color.white)
                    Text("· \(ev.matchedCue)")
                        .font(.caption2)
                        .foregroundStyle(Color.secondary)
                        .lineLimit(1)
                    Spacer()
                    Text(ev.timestamp, style: .time)
                        .font(.caption2)
                        .foregroundStyle(Color.secondary)
                }
                .padding(.vertical, 4)
            }
        }
        .padding(14)
        .background(Color.white.opacity(0.03))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

// MARK: - 2. REAL TMKOC SFX PACK & AUTO-SORT IMPORTER VIEW

struct SoundPackView: View {
    @EnvironmentObject var soundEngine: SitcomSoundEngine
    @EnvironmentObject var engine: PunchlineListeningEngine

    @State private var selectedMood: ComedyMood = .funny
    @State private var showSmartImporter = false
    @State private var showMoodImporter = false
    @State private var newKeyword = ""
    @State private var importNotice = ""

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        showSmartImporter = true
                    } label: {
                        Label("Bulk Import Real TMKOC MP3s (Auto-Sort)", systemImage: "sparkles.rectangle.stack.fill")
                            .font(.subheadline.bold())
                            .foregroundStyle(Color.orange)
                    }

                    Button {
                        let added = soundEngine.rescanCustomFolder()
                        importNotice = added > 0
                            ? "Found & auto-sorted \(added) new audio file(s) from Files > Punchline > CustomSFX!"
                            : "No new files found in Files > On My iPhone > Punchline > CustomSFX."
                    } label: {
                        Label("Rescan Files > Punchline > CustomSFX", systemImage: "folder.badge.plus")
                            .font(.subheadline)
                    }

                    Toggle("Real Imported Clips Only (Disable Synth)", isOn: $engine.settings.realClipsOnlyMode)

                    if !importNotice.isEmpty {
                        Text(importNotice)
                            .font(.caption)
                            .foregroundStyle(Color.green)
                    }
                } header: {
                    Text("Real Show SFX Pack")
                } footer: {
                    Text("Select multiple real TMKOC / comedy MP3/WAV clips at once — Punchline auto-sorts them by filename (e.g., jethalal_shock.mp3, babita_entry.mp3, popat_sad.mp3) and disables generated synth sounds when 'Real Imported Clips Only' is ON.")
                }

                Section {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(ComedyMood.allCases) { mood in
                                Button {
                                    selectedMood = mood
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: mood.icon)
                                        Text(mood.title)
                                    }
                                    .font(.caption.bold())
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 8)
                                    .background(selectedMood == mood ? mood.accentColor : Color.white.opacity(0.08))
                                    .foregroundStyle(selectedMood == mood ? Color.black : Color.white)
                                    .clipShape(Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))
                    .listRowBackground(Color.clear)
                }

                Section {
                    Button {
                        showMoodImporter = true
                    } label: {
                        Label("Add MP3 / WAV specifically to \(selectedMood.title)", systemImage: "square.and.arrow.down.fill")
                            .font(.subheadline.bold())
                            .foregroundStyle(selectedMood.accentColor)
                    }

                    let list = soundEngine.clips(for: selectedMood, realOnly: engine.settings.realClipsOnlyMode)
                    if list.isEmpty {
                        Text("No real clips in \(selectedMood.title) yet. Tap Bulk Import above to add real TMKOC MP3s.")
                            .font(.caption)
                            .foregroundStyle(Color.secondary)
                    } else {
                        ForEach(list) { clip in
                            HStack(spacing: 12) {
                                Button {
                                    engine.triggerManualClip(clip)
                                } label: {
                                    Image(systemName: "play.circle.fill")
                                        .font(.title2)
                                        .foregroundStyle(selectedMood.accentColor)
                                }
                                .buttonStyle(.plain)

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(clip.name)
                                        .font(.subheadline.weight(.semibold))
                                    Text(clip.isCustom ? "Real Imported Clip" : "Built-in Synth Fallback")
                                        .font(.caption2)
                                        .foregroundStyle(clip.isCustom ? Color.green : Color.secondary)
                                }
                                Spacer()
                                Toggle("", isOn: Binding(
                                    get: { clip.isEnabled },
                                    set: { _ in soundEngine.toggleClip(clip) }
                                ))
                                .labelsHidden()
                            }
                            .swipeActions(edge: .trailing) {
                                if clip.isCustom {
                                    Button(role: .destructive) {
                                        soundEngine.deleteCustomClip(clip)
                                    } label: {
                                        Label("Delete", systemImage: "trash")
                                    }
                                }
                            }
                        }
                    }
                } header: {
                    Text("\(selectedMood.title) Clips · \(selectedMood.hindiTag)")
                }

                Section {
                    HStack {
                        TextField("Add Hindi/Hinglish trigger word…", text: $newKeyword)
                            .textInputAutocapitalization(.never)
                        Button("Add") {
                            engine.addCustomKeyword(newKeyword, for: selectedMood)
                            newKeyword = ""
                        }
                        .disabled(newKeyword.trimmingCharacters(in: .whitespaces).isEmpty)
                    }

                    let customWords = engine.settings.customKeywords[selectedMood.rawValue] ?? []
                    if customWords.isEmpty {
                        Text("Built-in Hindi/Hinglish triggers are active. Add inside-joke words here!")
                            .font(.caption)
                            .foregroundStyle(Color.secondary)
                    } else {
                        ForEach(customWords, id: \.self) { kw in
                            HStack {
                                Text(kw)
                                Spacer()
                                Button(role: .destructive) {
                                    engine.removeCustomKeyword(kw, for: selectedMood)
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundStyle(Color.secondary)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                } header: {
                    Text("Custom Trigger Words (\(selectedMood.title))")
                }
            }
            .navigationTitle("TMKOC SFX Pack")
            .fileImporter(
                isPresented: $showSmartImporter,
                allowedContentTypes: [.audio, .mp3, .wav, .mpeg4Audio],
                allowsMultipleSelection: true
            ) { result in
                handleImport(result: result, autoSort: true)
            }
            .fileImporter(
                isPresented: $showMoodImporter,
                allowedContentTypes: [.audio, .mp3, .wav, .mpeg4Audio],
                allowsMultipleSelection: true
            ) { result in
                handleImport(result: result, autoSort: false)
            }
        }
    }

    private func handleImport(result: Result<[URL], Error>, autoSort: Bool) {
        switch result {
        case .success(let urls):
            var imported = 0
            for url in urls {
                if (try? soundEngine.importCustomAudio(from: url, mood: selectedMood, autoSortByName: autoSort)) != nil {
                    imported += 1
                }
            }
            if imported > 0 {
                engine.settings.realClipsOnlyMode = true
                importNotice = autoSort
                    ? "Imported & auto-sorted \(imported) real clip(s)! Real Clips Only mode enabled."
                    : "Imported \(imported) real clip(s) into \(selectedMood.title)! Real Clips Only mode enabled."
            } else {
                importNotice = "Could not import selected file(s)."
            }
        case .failure(let err):
            importNotice = "Import error: \(err.localizedDescription)"
        }
    }
}

// MARK: - 3. AI & AUDIO SETTINGS VIEW

struct SettingsView: View {
    @EnvironmentObject var whisperEngine: WhisperAIEngine
    @EnvironmentObject var engine: PunchlineListeningEngine

    var body: some View {
        NavigationStack {
            Form {
                Section("Offline AI Speech Engine") {
                    Picker("Recognition Engine", selection: $engine.settings.engineMode) {
                        ForEach(SpeechEngineMode.allCases) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }

                    if engine.settings.engineMode == .whisperOfflineAI {
                        Picker("Whisper AI Model", selection: $engine.settings.whisperModel) {
                            ForEach(WhisperModelVariant.allCases) { v in
                                Text(v.title).tag(v)
                            }
                        }

                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(whisperEngine.statusText)
                                    .font(.caption)
                                    .foregroundStyle(whisperEngine.isLoaded ? Color.green : Color.secondary)
                            }
                            Spacer()
                            if whisperEngine.isLoading {
                                ProgressView()
                            } else {
                                Button(whisperEngine.loadedVariant == engine.settings.whisperModel && whisperEngine.isLoaded ? "Loaded" : "Download / Load") {
                                    Task { await whisperEngine.loadModel(engine.settings.whisperModel) }
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(.orange)
                                .disabled(whisperEngine.loadedVariant == engine.settings.whisperModel && whisperEngine.isLoaded)
                            }
                        }
                    }

                    Picker("Language", selection: $engine.settings.locale) {
                        ForEach(SpeechLocaleOption.allCases) { opt in
                            Text(opt.label).tag(opt)
                        }
                    }
                }

                Section {
                    Toggle("Far-Field Voice Boost (+23dB AGC)", isOn: $engine.settings.farFieldBoostEnabled)
                } header: {
                    Text("Distant Voice Capture")
                } footer: {
                    Text("Enables Apple hardware Acoustic Echo Cancellation (AEC), room noise suppression, 85Hz rumble filter, and +23dB adaptive gain so voices 2–4 meters away are captured clearly.")
                }

                Section("Comic Timing & Anti-Spam") {
                    VStack(alignment: .leading) {
                        HStack {
                            Text("Cooldown Between SFX")
                            Spacer()
                            Text(String(format: "%.1fs", engine.settings.cooldownSeconds))
                                .foregroundStyle(Color.secondary)
                        }
                        Slider(value: $engine.settings.cooldownSeconds, in: 1.5...12.0, step: 0.5)
                    }

                    VStack(alignment: .leading) {
                        HStack {
                            Text("Post-Punchline Pause Beat")
                            Spacer()
                            Text(String(format: "%.2fs", engine.settings.pauseBeatSeconds))
                                .foregroundStyle(Color.secondary)
                        }
                        Slider(value: $engine.settings.pauseBeatSeconds, in: 0.25...1.00, step: 0.05)
                    }

                    Toggle("Awkward Silence Auto-Crickets", isOn: $engine.settings.autoCricketsEnabled)
                    if engine.settings.autoCricketsEnabled {
                        VStack(alignment: .leading) {
                            HStack {
                                Text("Silence Trigger Gap")
                                Spacer()
                                Text(String(format: "%.1fs", engine.settings.awkwardSilenceSeconds))
                                    .foregroundStyle(Color.secondary)
                            }
                            Slider(value: $engine.settings.awkwardSilenceSeconds, in: 2.0...6.5, step: 0.2)
                        }
                    }
                }

                Section("Audio Output") {
                    VStack(alignment: .leading) {
                        HStack {
                            Text("SFX Volume")
                            Spacer()
                            Text("\(Int(engine.settings.sfxVolume * 100))%")
                                .foregroundStyle(Color.secondary)
                        }
                        Slider(value: $engine.settings.sfxVolume, in: 0.2...1.0, step: 0.05)
                    }
                    Toggle("Bluetooth / Car Speaker Output", isOn: $engine.settings.useBluetoothSpeaker)
                }

                Section("About") {
                    HStack {
                        Text("Version")
                        Spacer()
                        Text("1.1.0 (Build 2)")
                            .foregroundStyle(Color.secondary)
                    }
                }
            }
            .navigationTitle("AI & Audio")
        }
    }
}
