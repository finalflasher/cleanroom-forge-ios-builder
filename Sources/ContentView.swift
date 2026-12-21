import UIKit
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @EnvironmentObject var soundEngine: SitcomSoundEngine
    @EnvironmentObject var engine: PunchlineListeningEngine

    var body: some View {
        TabView {
            LiveStudioView()
                .tabItem {
                    Label("Live", systemImage: "waveform.circle.fill")
                }

            SoundPackView()
                .tabItem {
                    Label("SFX Pack", systemImage: "music.note.list")
                }

            SettingsView()
                .tabItem {
                    Label("Settings", systemImage: "slider.horizontal.3")
                }
        }
        .tint(Color(red: 1.0, green: 0.76, blue: 0.18))
    }
}

// MARK: - 1. LIVE SITCOM STUDIO VIEW

struct LiveStudioView: View {
    @EnvironmentObject var soundEngine: SitcomSoundEngine
    @EnvironmentObject var engine: PunchlineListeningEngine

    private let columns = [
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10)
    ]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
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
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private var micOrbCard: some View {
        VStack(spacing: 14) {
            ZStack {
                // Pulsing acoustic ring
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

                        VStack(spacing: 5) {
                            Image(systemName: engine.isListening ? "waveform" : "mic.fill")
                                .font(.system(size: 32, weight: .bold))
                                .foregroundStyle(.white)
                            Text(engine.isListening ? "STOP" : "LISTEN")
                                .font(.caption2.bold())
                                .tracking(1.2)
                                .foregroundStyle(.white.opacity(0.9))
                        }
                    }
                }
                .buttonStyle(.plain)
            }

            VStack(spacing: 4) {
                Text(engine.statusMessage)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)

                if let err = engine.permissionError {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                }
            }

            // Quick Sensitivity Segmented Picker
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
                Label("Live Dialogue", systemImage: "text.bubble.fill")
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)
                Spacer()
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
            Text(engine.liveTranscript.isEmpty ? "Baat karo — punchline ya pause aate hi SFX bajega…" : engine.liveTranscript)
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
                    .foregroundStyle(.white)
                Text("\(ev.mood.title) · \(ev.matchedCue)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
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
                Text("0ms Tap")
                    .font(.caption)
                    .foregroundStyle(.secondary)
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
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                                Text(mood.hindiTag)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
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
                .foregroundStyle(.secondary)
            ForEach(engine.history.prefix(6)) { ev in
                HStack {
                    Image(systemName: ev.mood.icon)
                        .foregroundStyle(ev.mood.accentColor)
                    Text(ev.clipName)
                        .font(.caption.bold())
                        .foregroundStyle(.white)
                    Text("· \(ev.matchedCue)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    Text(ev.timestamp, style: .time)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            }
        }
        .padding(14)
        .background(Color.white.opacity(0.03))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

// MARK: - 2. SFX PACK & CUSTOM TMKOC IMPORTER VIEW

struct SoundPackView: View {
    @EnvironmentObject var soundEngine: SitcomSoundEngine
    @EnvironmentObject var engine: PunchlineListeningEngine

    @State private var selectedMood: ComedyMood = .funny
    @State private var showFileImporter = false
    @State private var newKeyword = ""
    @State private var importNotice = ""

    var body: some View {
        NavigationStack {
            List {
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
                                    .foregroundStyle(selectedMood == mood ? .black : .white)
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
                        showFileImporter = true
                    } label: {
                        Label("Import Custom MP3 / WAV into \(selectedMood.title)", systemImage: "square.and.arrow.down.fill")
                            .font(.subheadline.bold())
                            .foregroundStyle(selectedMood.accentColor)
                    }

                    if !importNotice.isEmpty {
                        Text(importNotice)
                            .font(.caption)
                            .foregroundStyle(.green)
                    }

                    ForEach(soundEngine.clips(for: selectedMood)) { clip in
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
                                Text(clip.isCustom ? "Custom Imported Audio" : "Built-in Sitcom Synth")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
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
                } header: {
                    Text("\(selectedMood.title) Sounds · \(selectedMood.hindiTag)")
                } footer: {
                    Text("Custom imported clips (like TMKOC / meme MP3s) are automatically prioritized over built-in synth SFX.")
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
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(customWords, id: \.self) { kw in
                            HStack {
                                Text(kw)
                                Spacer()
                                Button(role: .destructive) {
                                    engine.removeCustomKeyword(kw, for: selectedMood)
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                } header: {
                    Text("Custom Trigger Words (\(selectedMood.title))")
                }
            }
            .navigationTitle("SFX Pack")
            .fileImporter(
                isPresented: $showFileImporter,
                allowedContentTypes: [.audio, .mp3, .wav, .mpeg4Audio],
                allowsMultipleSelection: true
            ) { result in
                switch result {
                case .success(let urls):
                    var imported = 0
                    for url in urls {
                        if (try? soundEngine.importCustomAudio(from: url, mood: selectedMood)) != nil {
                            imported += 1
                        }
                    }
                    importNotice = imported > 0
                        ? "Imported \(imported) clip(s) into \(selectedMood.title)!"
                        : "Could not import selected file(s)."
                case .failure(let err):
                    importNotice = "Import error: \(err.localizedDescription)"
                }
            }
        }
    }
}

// MARK: - 3. SETTINGS VIEW

struct SettingsView: View {
    @EnvironmentObject var engine: PunchlineListeningEngine

    var body: some View {
        NavigationStack {
            Form {
                Section("Speech Recognition") {
                    Picker("Language", selection: $engine.settings.locale) {
                        ForEach(SpeechLocaleOption.allCases) { opt in
                            Text(opt.label).tag(opt)
                        }
                    }
                    Toggle("Prefer On-Device Offline", isOn: $engine.settings.preferOnDevice)
                }

                Section("Comic Timing & Anti-Spam") {
                    VStack(alignment: .leading) {
                        HStack {
                            Text("Cooldown Between SFX")
                            Spacer()
                            Text(String(format: "%.1fs", engine.settings.cooldownSeconds))
                                .foregroundStyle(.secondary)
                        }
                        Slider(value: $engine.settings.cooldownSeconds, in: 1.5...12.0, step: 0.5)
                    }

                    VStack(alignment: .leading) {
                        HStack {
                            Text("Post-Punchline Pause Beat")
                            Spacer()
                            Text(String(format: "%.2fs", engine.settings.pauseBeatSeconds))
                                .foregroundStyle(.secondary)
                        }
                        Slider(value: $engine.settings.pauseBeatSeconds, in: 0.20...1.00, step: 0.05)
                    }

                    Toggle("Awkward Silence Auto-Crickets", isOn: $engine.settings.autoCricketsEnabled)
                    if engine.settings.autoCricketsEnabled {
                        VStack(alignment: .leading) {
                            HStack {
                                Text("Silence Trigger Gap")
                                Spacer()
                                Text(String(format: "%.1fs", engine.settings.awkwardSilenceSeconds))
                                    .foregroundStyle(.secondary)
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
                                .foregroundStyle(.secondary)
                        }
                        Slider(value: $engine.settings.sfxVolume, in: 0.2...1.0, step: 0.05)
                    }
                    Toggle("Bluetooth / Car Speaker Output", isOn: $engine.settings.useBluetoothSpeaker)
                }

                Section("About") {
                    HStack {
                        Text("Version")
                        Spacer()
                        Text("1.0.0 (Build 1)")
                            .foregroundStyle(.secondary)
                    }
                    Text("Punchline listens live on-device and drops sitcom sound effects right after punchlines. Import your favorite TMKOC/meme MP3 clips in the SFX Pack tab.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Settings")
        }
    }
}
