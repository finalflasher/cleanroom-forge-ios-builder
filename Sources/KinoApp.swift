import SwiftUI
import UIKit
import Combine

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
            for win in scene.windows {
                win.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
            }
        }
    }

    static var isCurrentlyLandscape: Bool {
        guard let scene = activeWindowScene else { return false }
        return scene.interfaceOrientation.isLandscape
    }

    private static func setOrientation(_ mask: UIInterfaceOrientationMask) {
        KinoAppDelegate.orientationLock = mask
        guard let scene = activeWindowScene else { return }
        for win in scene.windows {
            win.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
        }
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { _ in }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
            // Allow natural rotation again after geometry update settles
            KinoAppDelegate.orientationLock = .allButUpsideDown
            for win in scene.windows {
                win.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
            }
        }
    }

    static var activeWindowScene: UIWindowScene? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first(where: { $0.activationState == .foregroundActive })
            ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
    }
}

/// Presents `KinoPlayerView` in a dedicated top-level `UIWindow` above any active SwiftUI `.sheet`,
/// eliminating the brief Home-screen flash when tapping Play from Movie or Series detail sheets.
@MainActor
final class KinoPlayerWindowManager {
    static let shared = KinoPlayerWindowManager()

    private var playerWindow: UIWindow?
    private var cancellable: AnyCancellable?
    var skipNextHideAnimation: Bool = false

    private init() {
        cancellable = PlaybackEngine.shared.$isPresented
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] presented in
                if presented {
                    self?.showPlayerWindow()
                } else {
                    self?.hidePlayerWindow()
                }
            }
    }

    func ensurePresented() {
        showPlayerWindow()
    }

    private func showPlayerWindow() {
        guard let scene = KinoOrientationHelper.activeWindowScene else { return }

        if let existing = playerWindow {
            existing.isHidden = false
            existing.makeKeyAndVisible()
            if let rootView = existing.rootViewController?.view {
                UIView.animate(
                    withDuration: 0.34,
                    delay: 0,
                    usingSpringWithDamping: 0.90,
                    initialSpringVelocity: 0.4,
                    options: [.curveEaseOut, .beginFromCurrentState]
                ) {
                    rootView.transform = .identity
                }
            }
            return
        }

        let window = UIWindow(windowScene: scene)
        window.windowLevel = .normal + 1
        window.backgroundColor = .clear

        let hosting = UIHostingController(
            rootView: KinoPlayerView()
                .fontDesign(.rounded)
                .preferredColorScheme(.dark)
        )
        hosting.view.backgroundColor = .clear
        hosting.view.isOpaque = false
        window.rootViewController = hosting
        window.isHidden = false
        window.makeKeyAndVisible()
        self.playerWindow = window

        let startHeight = max(window.bounds.height, UIScreen.main.bounds.height)
        hosting.view.transform = CGAffineTransform(translationX: 0, y: startHeight)
        UIView.animate(
            withDuration: 0.36,
            delay: 0,
            usingSpringWithDamping: 0.90,
            initialSpringVelocity: 0.4,
            options: [.curveEaseOut, .beginFromCurrentState]
        ) {
            hosting.view.transform = .identity
        }
    }

    private func hidePlayerWindow() {
        guard let window = playerWindow else { return }
        let scene = window.windowScene ?? KinoOrientationHelper.activeWindowScene

        let finishTearDown: () -> Void = { [weak self] in
            Task { @MainActor in
                guard let self, !PlaybackEngine.shared.isPresented else { return }
                window.isHidden = true
                window.rootViewController?.view.transform = .identity
                window.rootViewController = nil
                self.playerWindow = nil
                if let mainWindow = scene?.windows.first(where: { $0 !== window && !$0.isHidden }) {
                    mainWindow.makeKeyAndVisible()
                }
            }
        }

        if skipNextHideAnimation {
            skipNextHideAnimation = false
            finishTearDown()
            return
        }

        let endHeight = max(window.bounds.height, UIScreen.main.bounds.height)
        UIView.animate(
            withDuration: 0.26,
            delay: 0,
            options: [.curveEaseInOut, .beginFromCurrentState]
        ) {
            window.rootViewController?.view.transform = CGAffineTransform(translationX: 0, y: endHeight)
        } completion: { _ in
            finishTearDown()
        }
    }
}

@main
struct KinoApp: App {
    @UIApplicationDelegateAdaptor(KinoAppDelegate.self) var appDelegate

    init() {
        Self.configureUnifiedRoundedTypography()
        _ = PlaybackEngine.shared
        _ = CastManager.shared
        _ = KinoPlayerWindowManager.shared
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
