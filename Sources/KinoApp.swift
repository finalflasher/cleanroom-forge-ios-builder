import SwiftUI

@main
struct KinoApp: App {
    init() {
        // Initialize audio session & external display observers immediately on launch
        _ = PlaybackEngine.shared
        _ = CastManager.shared
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
