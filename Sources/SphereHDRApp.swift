import SwiftUI

@main
struct SphereHDRApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject private var settings = AppSettings.shared

    var body: some Scene {
        WindowGroup {
            CaptureView()
                .tint(settings.accentColor)
                .fontDesign(settings.fontStyle.design)
                .preferredColorScheme(settings.preferredColorScheme)
                .onOpenURL { url in
                    if url.host == "resume" {
                        StitchJobManager.shared.handleAppDidBecomeActive()
                    }
                }
        }
        .onChange(of: scenePhase) { _, newPhase in
            switch newPhase {
            case .active:
                StitchJobManager.shared.handleAppDidBecomeActive()
            case .background:
                StitchJobManager.shared.handleAppDidEnterBackground()
            case .inactive:
                break
            @unknown default:
                break
            }
        }
    }
}
