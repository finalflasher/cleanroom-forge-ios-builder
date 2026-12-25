import SwiftUI

// MARK: - Kino Frosted Glass Design System (Matte Frosted Glass + SF Pro Rounded)

struct KinoAmbientBackdrop: View {
    var accent: Color = Color(red: 0.16, green: 0.22, blue: 0.34)

    var body: some View {
        ZStack {
            Color(red: 0.03, green: 0.035, blue: 0.05)
            RadialGradient(
                colors: [accent.opacity(0.28), Color.clear],
                center: .topLeading,
                startRadius: 20,
                endRadius: 420
            )
            RadialGradient(
                colors: [Color(red: 0.12, green: 0.14, blue: 0.20).opacity(0.24), Color.clear],
                center: .bottomTrailing,
                startRadius: 30,
                endRadius: 380
            )
        }
        .ignoresSafeArea()
    }
}

struct FrostedSurfaceModifier: ViewModifier {
    var cornerRadius: CGFloat = 18
    var strokeOpacity: Double = 0.09

    func body(content: Content) -> some View {
        content
            .background(
                ZStack {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(.ultraThinMaterial)
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(Color.white.opacity(0.03))
                }
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(Color.white.opacity(strokeOpacity), lineWidth: 0.5)
            )
    }
}

struct FrostedCapsuleModifier: ViewModifier {
    var strokeOpacity: Double = 0.10

    func body(content: Content) -> some View {
        content
            .background(
                ZStack {
                    Capsule().fill(.ultraThinMaterial)
                    Capsule().fill(Color.white.opacity(0.03))
                }
            )
            .overlay(
                Capsule()
                    .strokeBorder(Color.white.opacity(strokeOpacity), lineWidth: 0.5)
            )
    }
}

struct FrostedCircleModifier: ViewModifier {
    var strokeOpacity: Double = 0.10

    func body(content: Content) -> some View {
        content
            .background(
                ZStack {
                    Circle().fill(.ultraThinMaterial)
                    Circle().fill(Color.white.opacity(0.03))
                }
            )
            .overlay(
                Circle()
                    .strokeBorder(Color.white.opacity(strokeOpacity), lineWidth: 0.5)
            )
    }
}

extension View {
    func frostedSurface(cornerRadius: CGFloat = 18, strokeOpacity: Double = 0.09) -> some View {
        modifier(FrostedSurfaceModifier(cornerRadius: cornerRadius, strokeOpacity: strokeOpacity))
    }

    func frostedCapsule(strokeOpacity: Double = 0.10) -> some View {
        modifier(FrostedCapsuleModifier(strokeOpacity: strokeOpacity))
    }

    func frostedCircle(strokeOpacity: Double = 0.10) -> some View {
        modifier(FrostedCircleModifier(strokeOpacity: strokeOpacity))
    }
}

// MARK: - Unified App-Wide Blur-Bleed Swipe-Down Dismiss (Native UIPanGestureRecognizer + 120fps Soft-Edge Bleed)

struct SoftBleedEdgeMask: View {
    var progress: CGFloat

    var body: some View {
        let clamped = min(max(progress, 0), 1)
        let edgeFrac = clamped * 0.22
        let sideFrac = clamped * 0.16
        let edgeAlpha = max(0.0, 1.0 - Double(min(1.0, clamped * 4.0)))

        LinearGradient(
            stops: [
                .init(color: Color.white.opacity(edgeAlpha), location: 0.0),
                .init(color: Color.white, location: max(0.001, edgeFrac)),
                .init(color: Color.white, location: min(0.999, 1.0 - edgeFrac)),
                .init(color: Color.white.opacity(edgeAlpha), location: 1.0)
            ],
            startPoint: .top,
            endPoint: .bottom
        )
        .mask {
            LinearGradient(
                stops: [
                    .init(color: Color.white.opacity(edgeAlpha), location: 0.0),
                    .init(color: Color.white, location: max(0.001, sideFrac)),
                    .init(color: Color.white, location: min(0.999, 1.0 - sideFrac)),
                    .init(color: Color.white.opacity(edgeAlpha), location: 1.0)
                ],
                startPoint: .leading,
                endPoint: .trailing
            )
        }
        .ignoresSafeArea()
    }
}

/// Native UIKit UIPanGestureRecognizer bridge that cleanly takes precedence over vertical UIScrollView
/// ONLY when the page is scrolled to the top and the user swipes downward — eliminating 100% of
/// ScrollView rubber-band jitter, start teleport jumps, and release snaps.
private struct KinoSwipeDownPanBridge: UIViewRepresentable {
    var onChanged: (CGFloat) -> Void
    var onEnded: (CGFloat, CGFloat) -> Void

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var onChanged: (CGFloat) -> Void
        var onEnded: (CGFloat, CGFloat) -> Void
        weak var attachedView: UIView?
        lazy var panGesture: UIPanGestureRecognizer = {
            let g = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
            g.delegate = self
            g.maximumNumberOfTouches = 1
            g.cancelsTouchesInView = true
            return g
        }()

        init(onChanged: @escaping (CGFloat) -> Void, onEnded: @escaping (CGFloat, CGFloat) -> Void) {
            self.onChanged = onChanged
            self.onEnded = onEnded
        }

        func attach(to target: UIView) {
            guard attachedView !== target else { return }
            attachedView?.removeGestureRecognizer(panGesture)
            target.addGestureRecognizer(panGesture)
            attachedView = target
        }

        func detach() {
            attachedView?.removeGestureRecognizer(panGesture)
            attachedView = nil
        }

        private func findPrimaryVerticalScrollView(in root: UIView) -> UIScrollView? {
            if let sv = root as? UIScrollView, sv.bounds.height > 260, sv.contentSize.height >= sv.bounds.height - 20 {
                return sv
            }
            for sub in root.subviews {
                if let found = findPrimaryVerticalScrollView(in: sub) {
                    return found
                }
            }
            return nil
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer,
                  let host = attachedView else { return false }
            let vel = pan.velocity(in: host)
            // Must be a clear downward vertical swipe
            guard vel.y > 20, abs(vel.y) > abs(vel.x) * 1.35 else { return false }

            // Check if the touch is inside a horizontal ScrollView (e.g. "More Like This" shelf)
            let loc = pan.location(in: host)
            var hit = host.hitTest(loc, with: nil)
            while let cur = hit, cur !== host {
                if let sv = cur as? UIScrollView {
                    let isHorizontal = sv.contentSize.width > sv.bounds.width + 4 && sv.contentSize.height <= sv.bounds.height + 4
                    if !isHorizontal {
                        let topEdge = -sv.adjustedContentInset.top
                        if sv.contentOffset.y > topEdge + 3.0 {
                            return false
                        }
                        break
                    }
                }
                hit = cur.superview
            }

            if let primarySV = findPrimaryVerticalScrollView(in: host) {
                let topEdge = -primarySV.adjustedContentInset.top
                if primarySV.contentOffset.y > topEdge + 3.0 {
                    return false
                }
            }
            return true
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            return false
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            // Require UIScrollView's vertical pan to wait for us when at the top, preventing simultaneous rubber-band jitter
            if let sv = otherGestureRecognizer.view as? UIScrollView {
                let isHorizontal = sv.contentSize.width > sv.bounds.width + 4 && sv.contentSize.height <= sv.bounds.height + 4
                return !isHorizontal
            }
            return false
        }

        @objc private func handlePan(_ pan: UIPanGestureRecognizer) {
            guard let host = attachedView else { return }
            let ty = max(0, pan.translation(in: host).y)
            let vy = pan.velocity(in: host).y
            switch pan.state {
            case .began, .changed:
                onChanged(ty)
            case .ended, .cancelled, .failed:
                onEnded(ty, vy)
            default:
                break
            }
        }
    }

    final class InstallerView: UIView {
        var onWindowAttached: ((UIView) -> Void)?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil, let parent = superview {
                onWindowAttached?(parent)
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onChanged: onChanged, onEnded: onEnded)
    }

    func makeUIView(context: Context) -> InstallerView {
        let v = InstallerView()
        v.backgroundColor = .clear
        v.isUserInteractionEnabled = false
        v.onWindowAttached = { [weak coord = context.coordinator] parent in
            coord?.attach(to: parent)
        }
        return v
    }

    func updateUIView(_ uiView: InstallerView, context: Context) {
        context.coordinator.onChanged = onChanged
        context.coordinator.onEnded = onEnded
        if let parent = uiView.superview {
            context.coordinator.attach(to: parent)
        }
    }

    static func dismantleUIView(_ uiView: InstallerView, coordinator: Coordinator) {
        coordinator.detach()
    }
}

struct KinoBlurBleedDismissModifier: ViewModifier {
    var showGrabber: Bool = false
    @Environment(\.dismiss) private var dismiss
    @State private var dragOffset: CGFloat = 0
    private let impactHaptic = UIImpactFeedbackGenerator(style: .light)

    func body(content: Content) -> some View {
        let progress = min(max(dragOffset / 260.0, 0), 1)
        let bleedOpacity = max(0.0, 1.0 - Double(progress) * 0.72)

        ZStack {
            // Live frosted blur behind the modal that smoothly unblurs into the previous page as you swipe down
            ZStack {
                Rectangle().fill(.ultraThinMaterial)
                Color.black.opacity(0.42)
            }
            .opacity(max(0.0, 1.0 - Double(progress)))
            .ignoresSafeArea()
            .allowsHitTesting(false)

            content
                .mask {
                    SoftBleedEdgeMask(progress: progress)
                }
                .opacity(bleedOpacity)
                .scaleEffect(max(0.89, 1.0 - (dragOffset / 1350.0)))
                .offset(y: dragOffset)
        }
        .ignoresSafeArea()
        .background(
            KinoSwipeDownPanBridge(
                onChanged: { dy in
                    var tx = Transaction()
                    tx.disablesAnimations = true
                    withTransaction(tx) {
                        dragOffset = dy
                    }
                },
                onEnded: { dy, vy in
                    if dy > 78 || (dy > 28 && vy > 520) {
                        impactHaptic.impactOccurred()
                        let offscreenY = UIScreen.main.bounds.height + 60
                        withAnimation(.easeIn(duration: 0.16)) {
                            dragOffset = offscreenY
                        }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
                            var tx = Transaction()
                            tx.disablesAnimations = true
                            withTransaction(tx) {
                                dismiss()
                            }
                        }
                    } else {
                        withAnimation(.spring(response: 0.26, dampingFraction: 0.88)) {
                            dragOffset = 0
                        }
                    }
                }
            )
            .allowsHitTesting(false)
        )
        .presentationBackground(.clear)
    }
}

extension View {
    func kinoBlurBleedDismiss(showGrabber: Bool = false) -> some View {
        modifier(KinoBlurBleedDismissModifier(showGrabber: showGrabber))
    }
}
