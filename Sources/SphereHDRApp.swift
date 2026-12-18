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
                .onAppear {
                    TouchIndicatorManager.shared.setEnabled(settings.showTouchIndicator)
                }
                .onChange(of: settings.showTouchIndicator) { _, enabled in
                    TouchIndicatorManager.shared.setEnabled(enabled)
                }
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

// MARK: - App-Wide Pass-Through Touch Visualizer (Testing Mode, Default OFF)
private final class TouchObserverRecognizer: UIGestureRecognizer {
    var onTouchesChanged: ((Set<UITouch>) -> Void)?

    override init(target: Any?, action: Selector?) {
        super.init(target: target, action: action)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        if let all = event.allTouches { onTouchesChanged?(all) }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesMoved(touches, with: event)
        if let all = event.allTouches { onTouchesChanged?(all) }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesEnded(touches, with: event)
        if let all = event.allTouches { onTouchesChanged?(all) }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesCancelled(touches, with: event)
        if let all = event.allTouches { onTouchesChanged?(all) }
    }

    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }
}

private final class TouchOverlayCanvasView: UIView {
    struct TrailPoint {
        let point: CGPoint
        let time: CFTimeInterval
    }

    var activePoints: [ObjectIdentifier: CGPoint] = [:]
    var trails: [ObjectIdentifier: [TrailPoint]] = [:]

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        isOpaque = false
        autoresizingMask = [.flexibleWidth, .flexibleHeight]
    }

    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext() else { return }
        let now = CACurrentMediaTime()

        // Draw smooth fading swipe trails
        for (_, pts) in trails where pts.count >= 2 {
            for i in 1..<pts.count {
                let age = now - pts[i].time
                if age > 0.45 { continue }
                let alpha = CGFloat(max(0.0, 1.0 - age / 0.45)) * 0.72
                ctx.setStrokeColor(UIColor.systemYellow.withAlphaComponent(alpha).cgColor)
                ctx.setLineWidth(4.5 * alpha + 1.5)
                ctx.setLineCap(.round)
                ctx.beginPath()
                ctx.move(to: pts[i - 1].point)
                ctx.addLine(to: pts[i].point)
                ctx.strokePath()
            }
        }

        // Draw crisp glowing touch rings + center dots
        for (_, pt) in activePoints {
            let outer = CGRect(x: pt.x - 22, y: pt.y - 22, width: 44, height: 44)
            ctx.setFillColor(UIColor.systemYellow.withAlphaComponent(0.24).cgColor)
            ctx.fillEllipse(in: outer)
            ctx.setStrokeColor(UIColor.white.withAlphaComponent(0.92).cgColor)
            ctx.setLineWidth(2.2)
            ctx.strokeEllipse(in: outer)

            let inner = CGRect(x: pt.x - 6, y: pt.y - 6, width: 12, height: 12)
            ctx.setFillColor(UIColor.systemYellow.withAlphaComponent(0.95).cgColor)
            ctx.fillEllipse(in: inner)
        }
    }
}

final class TouchIndicatorManager: NSObject, UIGestureRecognizerDelegate {
    static let shared = TouchIndicatorManager()

    private var enabled = false
    private weak var attachedWindow: UIWindow?
    private var recognizer: TouchObserverRecognizer?
    private var overlayView: TouchOverlayCanvasView?
    private var fadeTimer: Timer?

    func setEnabled(_ on: Bool) {
        enabled = on
        DispatchQueue.main.async {
            if on {
                self.attachIfNeeded()
                self.overlayView?.isHidden = false
            } else {
                self.detach()
            }
        }
    }

    private func findKeyWindow() -> UIWindow? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first(where: { $0.isKeyWindow })
            ?? UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .flatMap { $0.windows }
                .first
    }

    private func attachIfNeeded() {
        guard enabled else { return }
        guard let win = findKeyWindow() else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                self?.attachIfNeeded()
            }
            return
        }
        if attachedWindow === win, recognizer != nil, overlayView != nil {
            win.bringSubviewToFront(overlayView!)
            return
        }
        detach()
        attachedWindow = win

        let ov = TouchOverlayCanvasView(frame: win.bounds)
        ov.layer.zPosition = 99999
        win.addSubview(ov)
        overlayView = ov

        let rec = TouchObserverRecognizer(target: nil, action: nil)
        rec.delegate = self
        rec.onTouchesChanged = { [weak self] touches in
            self?.handleTouches(touches)
        }
        win.addGestureRecognizer(rec)
        recognizer = rec
    }

    private func detach() {
        fadeTimer?.invalidate()
        fadeTimer = nil
        if let rec = recognizer, let win = attachedWindow {
            win.removeGestureRecognizer(rec)
        }
        overlayView?.removeFromSuperview()
        recognizer = nil
        overlayView = nil
        attachedWindow = nil
    }

    private func handleTouches(_ touches: Set<UITouch>) {
        guard enabled, let win = attachedWindow, let ov = overlayView else { return }
        win.bringSubviewToFront(ov)
        let now = CACurrentMediaTime()

        var nextActive: [ObjectIdentifier: CGPoint] = [:]
        for t in touches {
            let id = ObjectIdentifier(t)
            let pt = t.location(in: win)
            switch t.phase {
            case .began, .moved, .stationary:
                nextActive[id] = pt
                var arr = ov.trails[id] ?? []
                arr.append(.init(point: pt, time: now))
                if arr.count > 28 { arr.removeFirst(arr.count - 28) }
                ov.trails[id] = arr
            case .ended, .cancelled:
                var arr = ov.trails[id] ?? []
                arr.append(.init(point: pt, time: now))
                ov.trails[id] = arr
            @unknown default:
                break
            }
        }
        ov.activePoints = nextActive
        ov.setNeedsDisplay()

        if fadeTimer == nil {
            fadeTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] timer in
                guard let self = self, let ov = self.overlayView else {
                    timer.invalidate()
                    return
                }
                let tNow = CACurrentMediaTime()
                for key in Array(ov.trails.keys) {
                    let filtered = (ov.trails[key] ?? []).filter { tNow - $0.time <= 0.45 }
                    if filtered.isEmpty {
                        ov.trails.removeValue(forKey: key)
                    } else {
                        ov.trails[key] = filtered
                    }
                }
                ov.setNeedsDisplay()
                if ov.activePoints.isEmpty && ov.trails.isEmpty {
                    timer.invalidate()
                    self.fadeTimer = nil
                }
            }
        }
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        true
    }
}
