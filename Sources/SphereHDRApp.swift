import SwiftUI
import UIKit

@main
struct SphereHDRApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject private var settings = AppSettings.shared

    init() {
        Self.applyNavigationBarFont(AppSettings.shared.fontStyle)
    }

    var body: some Scene {
        WindowGroup {
            CaptureView()
                .tint(settings.accentColor)
                .fontDesign(settings.fontStyle.design)
                .preferredColorScheme(settings.preferredColorScheme)
                .onChange(of: settings.fontStyle) { _, newStyle in
                    Self.applyNavigationBarFont(newStyle)
                }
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

    private static func applyNavigationBarFont(_ style: AppFontStyle) {
        let uiDesign: UIFontDescriptor.SystemDesign
        switch style {
        case .sfPro: uiDesign = .default
        case .sfRounded: uiDesign = .rounded
        case .newYork: uiDesign = .serif
        case .sfMono: uiDesign = .monospaced
        }

        func makeFont(size: CGFloat, weight: UIFont.Weight) -> UIFont {
            let base = UIFont.systemFont(ofSize: size, weight: weight)
            if let desc = base.fontDescriptor.withDesign(uiDesign) {
                return UIFont(descriptor: desc, size: size)
            }
            return base
        }

        let inlineFont = makeFont(size: 17, weight: .semibold)
        let largeFont = makeFont(size: 34, weight: .bold)
        let buttonFont = makeFont(size: 16, weight: .medium)

        let appearance = UINavigationBarAppearance()
        appearance.configureWithDefaultBackground()
        appearance.titleTextAttributes = [.font: inlineFont]
        appearance.largeTitleTextAttributes = [.font: largeFont]
        appearance.buttonAppearance.normal.titleTextAttributes = [.font: buttonFont]
        appearance.backButtonAppearance.normal.titleTextAttributes = [.font: buttonFont]
        appearance.doneButtonAppearance.normal.titleTextAttributes = [.font: makeFont(size: 16, weight: .semibold)]

        let navBar = UINavigationBar.appearance()
        navBar.standardAppearance = appearance
        navBar.compactAppearance = appearance
        navBar.scrollEdgeAppearance = appearance
    }
}
