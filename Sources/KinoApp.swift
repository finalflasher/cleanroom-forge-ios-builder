import SwiftUI

@main
struct KinoApp: App {
    init() {
        _ = PlaybackEngine.shared
        _ = CastManager.shared
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .fontDesign(.rounded)
                .onOpenURL { url in
                    if url.scheme == "kino", url.host == "player", PlaybackEngine.shared.currentMovie != nil {
                        PlaybackEngine.shared.isPresented = true
                    }
                }
        }
    }
}
