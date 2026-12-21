import AVFoundation
import Foundation

@MainActor
final class SitcomSoundEngine: ObservableObject {
    @Published var clips: [SFXClip] = []
    @Published var lastPlayedClipName: String = ""
    @Published var isPlayingSFX: Bool = false

    private var builtInURLs: [BuiltInSFXType: URL] = [:]
    private var activePlayers: [AVAudioPlayer] = []
    private let fm = FileManager.default

    var customClipCount: Int {
        clips.filter { $0.isCustom && $0.isEnabled }.count
    }

    private var customDir: URL {
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("CustomSFX", isDirectory: true)
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    private var builtInCacheDir: URL {
        let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let dir = caches.appendingPathComponent("BuiltInSitcomSFX_v1", isDirectory: true)
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    private var manifestURL: URL {
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("punchline_sfx_manifest.json")
    }

    init() {
        loadManifestOrDefaults()
        prepareBuiltInWavFiles()
        _ = rescanCustomFolder()
    }

    func clips(for mood: ComedyMood, realOnly: Bool = false) -> [SFXClip] {
        clips.filter { $0.mood == mood && (!realOnly || $0.isCustom) }
    }

    func toggleClip(_ clip: SFXClip) {
        guard let idx = clips.firstIndex(where: { $0.id == clip.id }) else { return }
        clips[idx].isEnabled.toggle()
        saveManifest()
    }

    func moveClip(_ clip: SFXClip, to mood: ComedyMood) {
        guard let idx = clips.firstIndex(where: { $0.id == clip.id }) else { return }
        clips[idx].mood = mood
        saveManifest()
    }

    func deleteCustomClip(_ clip: SFXClip) {
        guard clip.isCustom else { return }
        if let file = clip.customFileName {
            try? fm.removeItem(at: customDir.appendingPathComponent(file))
        }
        clips.removeAll { $0.id == clip.id }
        saveManifest()
    }

    /// Auto-detects the best comedy mood from a real TMKOC / meme filename.
    func inferMood(fromFileName name: String, fallback: ComedyMood) -> ComedyMood {
        let lower = name.lowercased()
        if lower.contains("shock") || lower.contains("hey maa") || lower.contains("hey_maa") || lower.contains("mataji") || lower.contains("jetha") || lower.contains("baap") || lower.contains("twist") || lower.contains("kya") {
            return .shock
        }
        if lower.contains("babita") || lower.contains("flirt") || lower.contains("roman") || lower.contains("love") || lower.contains("flute") || lower.contains("entry") {
            return .flirt
        }
        if lower.contains("popat") || lower.contains("sad") || lower.contains("fail") || lower.contains("cry") || lower.contains("cancel") || lower.contains("tragedy") {
            return .fail
        }
        if lower.contains("roast") || lower.contains("champak") || lower.contains("bapuji") || lower.contains("angry") || lower.contains("bhide") || lower.contains("slap") || lower.contains("burn") || lower.contains("nahane") {
            return .roast
        }
        if lower.contains("cricket") || lower.contains("sannata") || lower.contains("awkward") || lower.contains("silence") || lower.contains("iyer") {
            return .awkward
        }
        if lower.contains("drama") || lower.contains("dhoom") || lower.contains("tension") || lower.contains("suspense") || lower.contains("cid") {
            return .drama
        }
        if lower.contains("win") || lower.contains("swag") || lower.contains("garba") || lower.contains("party") || lower.contains("thug") || lower.contains("sodhi") {
            return .victory
        }
        if lower.contains("funny") || lower.contains("comedy") || lower.contains("laugh") || lower.contains("daya") || lower.contains("dhol") || lower.contains("tmkoc") || lower.contains("boing") {
            return .funny
        }
        return fallback
    }

    func importCustomAudio(from sourceURL: URL, mood: ComedyMood, autoSortByName: Bool = false) throws -> SFXClip {
        let accessed = sourceURL.startAccessingSecurityScopedResource()
        defer { if accessed { sourceURL.stopAccessingSecurityScopedResource() } }

        let ext = sourceURL.pathExtension.isEmpty ? "mp3" : sourceURL.pathExtension.lowercased()
        let baseName = sourceURL.deletingPathExtension().lastPathComponent
        let targetMood = autoSortByName ? inferMood(fromFileName: baseName, fallback: mood) : mood
        let uniqueFile = "\(UUID().uuidString.prefix(8))_\(baseName.replacingOccurrences(of: " ", with: "_")).\(ext)"
        let dest = customDir.appendingPathComponent(uniqueFile)

        if fm.fileExists(atPath: dest.path) {
            try fm.removeItem(at: dest)
        }
        try fm.copyItem(at: sourceURL, to: dest)

        let clip = SFXClip(
            id: "custom_\(UUID().uuidString)",
            name: baseName,
            mood: targetMood,
            builtInType: nil,
            customFileName: uniqueFile,
            isEnabled: true
        )
        clips.insert(clip, at: 0)
        saveManifest()
        return clip
    }

    /// Picks up any MP3/WAV/M4A files copied directly into Files > On My iPhone > Punchline > CustomSFX.
    @discardableResult
    func rescanCustomFolder() -> Int {
        let allowed = Set(["mp3", "wav", "m4a", "aac", "caf"])
        let existingFiles = Set(clips.compactMap { $0.customFileName })
        guard let urls = try? fm.contentsOfDirectory(at: customDir, includingPropertiesForKeys: nil) else {
            return 0
        }
        var added = 0
        for url in urls {
            let ext = url.pathExtension.lowercased()
            let fname = url.lastPathComponent
            guard allowed.contains(ext), !existingFiles.contains(fname) else { continue }
            let base = url.deletingPathExtension().lastPathComponent
            let mood = inferMood(fromFileName: base, fallback: .funny)
            let clip = SFXClip(
                id: "custom_\(UUID().uuidString)",
                name: base,
                mood: mood,
                builtInType: nil,
                customFileName: fname,
                isEnabled: true
            )
            clips.insert(clip, at: 0)
            added += 1
        }
        if added > 0 { saveManifest() }
        return added
    }

    @discardableResult
    func playRandomClip(for mood: ComedyMood, volume: Float = 0.95, realClipsOnly: Bool = false) -> SFXClip? {
        let customForMood = clips.filter { $0.mood == mood && $0.isCustom && $0.isEnabled }
        if !customForMood.isEmpty {
            let chosen = customForMood.randomElement()!
            play(clip: chosen, volume: volume)
            return chosen
        }

        if realClipsOnly {
            // If user strictly wants ONLY real imported audio (no generated sounds), fallback to any real clip if available
            let anyCustom = clips.filter { $0.isCustom && $0.isEnabled }
            if let chosen = anyCustom.randomElement() {
                play(clip: chosen, volume: volume)
                return chosen
            }
            return nil
        }

        let enabled = clips.filter { $0.mood == mood && $0.isEnabled }
        guard let chosen = enabled.randomElement() else { return nil }
        play(clip: chosen, volume: volume)
        return chosen
    }

    func play(clip: SFXClip, volume: Float = 0.95) {
        let url: URL?
        if let customFile = clip.customFileName {
            url = customDir.appendingPathComponent(customFile)
        } else if let builtIn = clip.builtInType {
            url = builtInURLs[builtIn]
        } else {
            url = nil
        }

        guard let audioURL = url, fm.fileExists(atPath: audioURL.path) else { return }

        do {
            let player = try AVAudioPlayer(contentsOf: audioURL)
            player.volume = max(0.05, min(1.0, volume))
            player.prepareToPlay()
            player.play()

            activePlayers.removeAll { !$0.isPlaying }
            activePlayers.append(player)

            lastPlayedClipName = clip.name
            isPlayingSFX = true
            let dur = max(0.25, player.duration)
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64((dur + 0.20) * 1_000_000_000))
                self.activePlayers.removeAll { !$0.isPlaying }
                if self.activePlayers.isEmpty {
                    self.isPlayingSFX = false
                }
            }
        } catch {
            // Ignore malformed clip gracefully
        }
    }

    func stopAll() {
        for p in activePlayers { p.stop() }
        activePlayers.removeAll()
        isPlayingSFX = false
    }

    private func loadManifestOrDefaults() {
        if let data = try? Data(contentsOf: manifestURL),
           let decoded = try? JSONDecoder().decode([SFXClip].self, from: data),
           !decoded.isEmpty {
            clips = decoded
            return
        }
        clips = BuiltInSFXType.allCases.map { t in
            SFXClip(
                id: "builtin_\(t.rawValue)",
                name: t.displayName,
                mood: t.defaultMood,
                builtInType: t,
                customFileName: nil,
                isEnabled: true
            )
        }
        saveManifest()
    }

    private func saveManifest() {
        if let data = try? JSONEncoder().encode(clips) {
            try? data.write(to: manifestURL, options: .atomic)
        }
    }

    // MARK: - Built-in Fallback Synth SFX

    private func prepareBuiltInWavFiles() {
        for type in BuiltInSFXType.allCases {
            let url = builtInCacheDir.appendingPathComponent("\(type.rawValue).wav")
            if !fm.fileExists(atPath: url.path) {
                let samples = synthesizeSamples(for: type, sampleRate: 44100)
                if let wav = encodeMono16BitWAV(samples: samples, sampleRate: 44100) {
                    try? wav.write(to: url, options: .atomic)
                }
            }
            builtInURLs[type] = url
        }
    }

    private func synthesizeSamples(for type: BuiltInSFXType, sampleRate: Double) -> [Float] {
        switch type {
        case .boingSpring:
            let dur = 0.72
            let n = Int(dur * sampleRate)
            var out = [Float](repeating: 0, count: n)
            var phase = 0.0
            for i in 0..<n {
                let t = Double(i) / sampleRate
                let env = exp(-3.4 * t) * min(1.0, t / 0.008)
                let freq = 145.0 + 360.0 * (1.0 - exp(-5.0 * t)) + 95.0 * sin(2.0 * .pi * 17.5 * t) * exp(-2.2 * t)
                phase += 2.0 * .pi * freq / sampleRate
                let sig = sin(phase) + 0.35 * sin(2.0 * phase) + 0.15 * sin(3.0 * phase)
                out[i] = Float(sig * env * 0.72)
            }
            return out

        case .slideWhistle:
            let dur = 0.85
            let n = Int(dur * sampleRate)
            var out = [Float](repeating: 0, count: n)
            var phase = 0.0
            for i in 0..<n {
                let t = Double(i) / sampleRate
                let env = min(1.0, t / 0.02) * min(1.0, (dur - t) / 0.06)
                let freq: Double = t < 0.36
                    ? 520.0 + 1380.0 * pow(t / 0.36, 2)
                    : 1900.0 - 1450.0 * ((t - 0.36) / (dur - 0.36))
                phase += 2.0 * .pi * freq / sampleRate
                out[i] = Float((sin(phase) + 0.18 * sin(2.0 * phase)) * env * 0.72)
            }
            return out

        case .tablaComicRiff:
            let dur = 0.92
            let n = Int(dur * sampleRate)
            var out = [Float](repeating: 0, count: n)
            let hits: [(Double, Double, Double, Double)] = [
                (0.00, 145.0, 290.0, 0.85),
                (0.18, 390.0, 340.0, 0.70),
                (0.34, 175.0, 320.0, 0.85),
                (0.50, 125.0, 240.0, 1.00)
            ]
            for (start, f0, f1, amp) in hits {
                let startIdx = Int(start * sampleRate)
                let hitLen = Int(0.28 * sampleRate)
                var ph = 0.0
                for j in 0..<hitLen where startIdx + j < n {
                    let t = Double(j) / sampleRate
                    let env = exp(-14.0 * t)
                    let freq = f0 + (f1 - f0) * exp(-18.0 * t)
                    ph += 2.0 * .pi * freq / sampleRate
                    let slap = t < 0.012 ? Double.random(in: -0.5...0.5) * (1.0 - t / 0.012) : 0.0
                    let tone = sin(ph) + 0.45 * sin(2.12 * ph) + 0.25 * sin(3.05 * ph) + slap
                    out[startIdx + j] += Float(tone * env * amp * 0.55)
                }
            }
            return normalize(out)

        case .shockBoom:
            let dur = 1.25
            let n = Int(dur * sampleRate)
            var out = [Float](repeating: 0, count: n)
            var phLow = 0.0
            for i in 0..<n {
                let t = Double(i) / sampleRate
                let boomEnv = exp(-3.1 * t)
                let fLow = 130.0 * exp(-7.5 * t) + 38.0
                phLow += 2.0 * .pi * fLow / sampleRate
                let boom = tanh(2.4 * sin(phLow)) * boomEnv
                let stingEnv = exp(-2.5 * t) * min(1.0, t / 0.005)
                let sting = (sin(2.0 * .pi * 440.0 * t) + sin(2.0 * .pi * 466.16 * t) + 0.7 * sin(2.0 * .pi * 622.25 * t)) * 0.26 * stingEnv
                out[i] = Float((boom * 0.85 + sting) * 0.85)
            }
            return normalize(out)

        case .rimshot:
            let dur = 1.05
            let n = Int(dur * sampleRate)
            var out = [Float](repeating: 0, count: n)
            addDrumHit(to: &out, at: 0.00, freq: 195, noiseAmt: 0.7, decay: 18, amp: 0.85, sr: sampleRate)
            addDrumHit(to: &out, at: 0.17, freq: 110, noiseAmt: 0.25, decay: 12, amp: 0.95, sr: sampleRate)
            let cStart = Int(0.36 * sampleRate)
            for i in cStart..<n {
                let t = Double(i - cStart) / sampleRate
                let env = exp(-4.8 * t)
                out[i] += Float(Double.random(in: -1...1) * env * 0.42)
            }
            return normalize(out)

        case .cricketChirps:
            let dur = 1.35
            let n = Int(dur * sampleRate)
            var out = [Float](repeating: 0, count: n)
            for b in [0.05, 0.22, 0.40, 0.72, 0.89, 1.06] {
                let start = Int(b * sampleRate)
                let len = Int(0.11 * sampleRate)
                for j in 0..<len where start + j < n {
                    let t = Double(j) / sampleRate
                    let env = sin(.pi * Double(j) / Double(len))
                    let pulse = 0.5 + 0.5 * sin(2.0 * .pi * 45.0 * t)
                    let carrier = sin(2.0 * .pi * 4350.0 * t) + 0.4 * sin(2.0 * .pi * 8700.0 * t)
                    out[start + j] += Float(carrier * pulse * env * 0.48)
                }
            }
            return normalize(out)

        case .sadTrombone:
            let dur = 1.65
            let n = Int(dur * sampleRate)
            var out = [Float](repeating: 0, count: n)
            let notes: [(Double, Double, Double, Bool)] = [
                (0.00, 0.32, 311.13, false), (0.35, 0.32, 293.66, false),
                (0.70, 0.32, 277.18, false), (1.05, 0.58, 261.63, true)
            ]
            for (start, lenSec, freq, slideDown) in notes {
                let sIdx = Int(start * sampleRate)
                let count = Int(lenSec * sampleRate)
                var ph = 0.0
                for j in 0..<count where sIdx + j < n {
                    let t = Double(j) / sampleRate
                    let env = min(1.0, t / 0.025) * min(1.0, (lenSec - t) / 0.07)
                    let vibrato = slideDown ? (1.0 - 0.14 * (t / lenSec)) + 0.015 * sin(2.0 * .pi * 6.0 * t) : 1.0
                    ph += 2.0 * .pi * (freq * vibrato) / sampleRate
                    let brass = sin(ph) + 0.55 * sin(2.0 * ph) + 0.32 * sin(3.0 * ph)
                    out[sIdx + j] += Float(brass * env * 0.38)
                }
            }
            return normalize(out)

        case .romanticShimmer:
            let dur = 1.40
            let n = Int(dur * sampleRate)
            var out = [Float](repeating: 0, count: n)
            let scale = [523.25, 587.33, 659.25, 783.99, 880.0, 1046.5, 1174.66, 1318.5, 1567.98]
            for (idx, freq) in scale.enumerated() {
                let start = Int(Double(idx) * 0.085 * sampleRate)
                let len = Int(0.65 * sampleRate)
                for j in 0..<len where start + j < n {
                    let t = Double(j) / sampleRate
                    let env = min(1.0, t / 0.01) * exp(-4.2 * t)
                    out[start + j] += Float((sin(2.0 * .pi * freq * t) + 0.25 * sin(4.0 * .pi * freq * t)) * env * 0.28)
                }
            }
            return normalize(out)

        case .recordScratch:
            let dur = 0.58
            let n = Int(dur * sampleRate)
            var out = [Float](repeating: 0, count: n)
            var ph = 0.0
            for i in 0..<n {
                let t = Double(i) / sampleRate
                let env = min(1.0, t / 0.015) * exp(-2.8 * t)
                let sweep = 240.0 + 1350.0 * abs(sin(2.0 * .pi * 4.5 * t))
                ph += 2.0 * .pi * sweep / sampleRate
                out[i] = Float((tanh(3.2 * sin(ph)) + 0.35 * Double.random(in: -1...1)) * env * 0.65)
            }
            return normalize(out)

        case .cartoonPopZip:
            let dur = 0.45
            let n = Int(dur * sampleRate)
            var out = [Float](repeating: 0, count: n)
            var ph = 0.0
            for i in 0..<n {
                let t = Double(i) / sampleRate
                let env = min(1.0, t / 0.008) * exp(-5.5 * t)
                ph += 2.0 * .pi * (220.0 * pow(9.5, t / dur)) / sampleRate
                out[i] = Float(sin(ph) * env * 0.85)
            }
            return normalize(out)

        case .swagFanfare:
            let dur = 1.10
            let n = Int(dur * sampleRate)
            var out = [Float](repeating: 0, count: n)
            let bursts: [(Double, Double, [Double])] = [
                (0.00, 0.16, [523.25, 659.25, 783.99]),
                (0.20, 0.16, [587.33, 739.99, 880.00]),
                (0.42, 0.62, [659.25, 783.99, 1046.50])
            ]
            for (st, lenSec, freqs) in bursts {
                let sIdx = Int(st * sampleRate)
                let cnt = Int(lenSec * sampleRate)
                for j in 0..<cnt where sIdx + j < n {
                    let t = Double(j) / sampleRate
                    let env = min(1.0, t / 0.012) * min(1.0, (lenSec - t) / 0.06)
                    var sum = 0.0
                    for f in freqs { sum += sin(2.0 * .pi * f * t) + 0.45 * sin(4.0 * .pi * f * t) }
                    out[sIdx + j] += Float(tanh(sum * 0.5) * env * 0.65)
                }
            }
            return normalize(out)

        case .laughBurst:
            let dur = 1.15
            let n = Int(dur * sampleRate)
            var out = [Float](repeating: 0, count: n)
            for (idx, st) in [0.02, 0.21, 0.40, 0.59, 0.78].enumerated() {
                let sIdx = Int(st * sampleRate)
                let cnt = Int(0.16 * sampleRate)
                let pitch = 360.0 - Double(idx) * 24.0
                for j in 0..<cnt where sIdx + j < n {
                    let t = Double(j) / sampleRate
                    let env = sin(.pi * Double(j) / Double(cnt))
                    let voice = sin(2.0 * .pi * pitch * t) + 0.5 * sin(4.0 * .pi * pitch * t)
                    out[sIdx + j] += Float((voice * 0.55 + Double.random(in: -0.35...0.35)) * env * 0.55)
                }
            }
            return normalize(out)
        }
    }

    private func addDrumHit(to out: inout [Float], at start: Double, freq: Double, noiseAmt: Double, decay: Double, amp: Double, sr: Double) {
        let sIdx = Int(start * sr)
        let cnt = Int(0.22 * sr)
        var ph = 0.0
        for j in 0..<cnt where sIdx + j < out.count {
            let t = Double(j) / sr
            let env = exp(-decay * t)
            ph += 2.0 * .pi * (freq * exp(-6.0 * t) + 55.0) / sr
            out[sIdx + j] += Float((sin(ph) * (1.0 - noiseAmt) + Double.random(in: -1...1) * noiseAmt) * env * amp)
        }
    }

    private func normalize(_ samples: [Float]) -> [Float] {
        let peak = samples.map { abs($0) }.max() ?? 1.0
        guard peak > 0.001 else { return samples }
        let scale = Float(0.88) / peak
        return samples.map { $0 * scale }
    }

    private func encodeMono16BitWAV(samples: [Float], sampleRate: Int) -> Data? {
        let dataSize = UInt32(samples.count * 2)
        var data = Data()
        data.append("RIFF".data(using: .ascii)!)
        var chunkSize = UInt32(36 + dataSize).littleEndian
        data.append(Data(bytes: &chunkSize, count: 4))
        data.append("WAVEfmt ".data(using: .ascii)!)
        var sub1 = UInt32(16).littleEndian
        data.append(Data(bytes: &sub1, count: 4))
        var fmt = UInt16(1).littleEndian
        data.append(Data(bytes: &fmt, count: 2))
        var ch = UInt16(1).littleEndian
        data.append(Data(bytes: &ch, count: 2))
        var sr = UInt32(sampleRate).littleEndian
        data.append(Data(bytes: &sr, count: 4))
        var br = UInt32(sampleRate * 2).littleEndian
        data.append(Data(bytes: &br, count: 4))
        var ba = UInt16(2).littleEndian
        data.append(Data(bytes: &ba, count: 2))
        var bps = UInt16(16).littleEndian
        data.append(Data(bytes: &bps, count: 2))
        data.append("data".data(using: .ascii)!)
        var sub2 = dataSize.littleEndian
        data.append(Data(bytes: &sub2, count: 4))
        for s in samples {
            var pcm = Int16(max(-1.0, min(1.0, s)) * 32767.0).littleEndian
            data.append(Data(bytes: &pcm, count: 2))
        }
        return data
    }
}
