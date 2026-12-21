import SwiftUI

@main
struct PunchlineApp: App {
    @StateObject private var soundEngine: SitcomSoundEngine
    @StateObject private var listeningEngine: PunchlineListeningEngine

    init() {
        let sfx = SitcomSoundEngine()
        _soundEngine = StateObject(wrappedValue: sfx)
        _listeningEngine = StateObject(wrappedValue: PunchlineListeningEngine(soundEngine: sfx))
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(soundEngine)
                .environmentObject(listeningEngine)
                .preferredColorScheme(.dark)
        }
    }
}
