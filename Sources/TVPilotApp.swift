import SwiftUI
import UIKit

final class TVPilotAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        Task { @MainActor in
            MultiStreamDownloader.shared.attachBackgroundCompletionHandler(
                identifier: identifier,
                completionHandler: completionHandler
            )
        }
    }
}

@main
struct TVPilotApp: App {
    @UIApplicationDelegateAdaptor(TVPilotAppDelegate.self) var appDelegate

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
