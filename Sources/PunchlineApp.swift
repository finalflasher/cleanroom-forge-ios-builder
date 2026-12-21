import SwiftUI

@main
struct PunchlineApp: App {
    @StateObject private var soundEngine: SitcomSoundEngine
    @StateObject private var whisperEngine: WhisperAIEngine
    @StateObject private var listeningEngine: PunchlineListeningEngine

    init() {
        let sfx = SitcomSoundEngine()
        let whisper = WhisperAIEngine()
        _soundEngine = StateObject(wrappedValue: sfx)
        _whisperEngine = StateObject(wrappedValue: whisper)
        _listeningEngine = StateObject(wrappedValue: PunchlineListeningEngine(soundEngine: sfx, whisperEngine: whisper))
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(soundEngine)
                .environmentObject(whisperEngine)
                .environmentObject(listeningEngine)
                .preferredColorScheme(.dark)
        }
    }
}
