import SwiftUI

@main
struct SphereHDRApp: App {
    @ObservedObject private var settings = AppSettings.shared

    var body: some Scene {
        WindowGroup {
            CaptureView()
                .tint(settings.accentColor)
                .preferredColorScheme(settings.preferredColorScheme)
        }
    }
}
