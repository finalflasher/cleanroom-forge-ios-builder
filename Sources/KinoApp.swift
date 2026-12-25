import SwiftUI
import UIKit

final class KinoAppDelegate: NSObject, UIApplicationDelegate {
    static var orientationLock: UIInterfaceOrientationMask = .allButUpsideDown

    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        Self.orientationLock
    }
}

@MainActor
enum KinoOrientationHelper {
    static var isForcedLandscape: Bool = false

    static func togglePlayerOrientation() {
        let currentlyLandscape = isCurrentlyLandscape
        if currentlyLandscape {
            setOrientation(.portrait)
            isForcedLandscape = false
        } else {
            setOrientation(.landscapeRight)
            isForcedLandscape = true
        }
    }

    static func resetToDefault() {
        isForcedLandscape = false
        KinoAppDelegate.orientationLock = .allButUpsideDown
        if let scene = activeWindowScene {
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) { _ in }
            scene.windows.first?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
        }
    }

    static var isCurrentlyLandscape: Bool {
        guard let scene = activeWindowScene else { return false }
        return scene.interfaceOrientation.isLandscape
    }

    private static func setOrientation(_ mask: UIInterfaceOrientationMask) {
        KinoAppDelegate.orientationLock = mask
        guard let scene = activeWindowScene else { return }
        scene.windows.first?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { _ in }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
            // Allow natural rotation again after geometry update settles
            KinoAppDelegate.orientationLock = .allButUpsideDown
            scene.windows.first?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
        }
    }

    private static var activeWindowScene: UIWindowScene? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first(where: { $0.activationState == .foregroundActive })
            ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
    }
}

@main
struct KinoApp: App {
    @UIApplicationDelegateAdaptor(KinoAppDelegate.self) var appDelegate

    init() {
        Self.configureUnifiedRoundedTypography()
        _ = PlaybackEngine.shared
        _ = CastManager.shared
    }

    private static func configureUnifiedRoundedTypography() {
        let largeBase = UIFont.systemFont(ofSize: 34, weight: .bold)
        let largeRounded: UIFont
        if let desc = largeBase.fontDescriptor.withDesign(.rounded) {
            largeRounded = UIFont(descriptor: desc, size: 34)
        } else {
            largeRounded = largeBase
        }

        let inlineBase = UIFont.systemFont(ofSize: 17, weight: .semibold)
        let inlineRounded: UIFont
        if let desc = inlineBase.fontDescriptor.withDesign(.rounded) {
            inlineRounded = UIFont(descriptor: desc, size: 17)
        } else {
            inlineRounded = inlineBase
        }

        let navAppearance = UINavigationBar.appearance()
        navAppearance.largeTitleTextAttributes = [
            .font: largeRounded,
            .foregroundColor: UIColor.white
        ]
        navAppearance.titleTextAttributes = [
            .font: inlineRounded,
            .foregroundColor: UIColor.white
        ]
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .fontDesign(.rounded)
                .onOpenURL { url in
                    if url.scheme == "kino", url.host == "player", PlaybackEngine.shared.currentMovie != nil {
                        PlaybackEngine.shared.expandFromMiniPlayer()
                    }
                }
        }
    }
}
