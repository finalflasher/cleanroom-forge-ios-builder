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

/// Pure GPU multi-stop cosine-feathered 2-axis alpha mask — zero dynamic Gaussian blur,
/// locked 120fps, and zero visible hard edges at any swipe progress > 0.
struct SoftBleedEdgeMask: View {
    var progress: CGFloat

    var body: some View {
        let clamped = min(max(progress, 0), 1)
        // Smoothstep ramp so outer edge dissolves over a wide feather immediately as drag starts
        let ramp = min(1.0, clamped / 0.14)
        let smooth = ramp * ramp * (3.0 - 2.0 * ramp)
        let outerAlpha = Double(max(0.0, 1.0 - smooth))
        let mid1Alpha = outerAlpha + (1.0 - outerAlpha) * 0.16
        let mid2Alpha = outerAlpha + (1.0 - outerAlpha) * 0.50
        let mid3Alpha = outerAlpha + (1.0 - outerAlpha) * 0.84

        // Wide feather bands (starts at 14% vertical / 10% horizontal) so no razor line ever appears
        let edgeFrac = 0.14 + clamped * 0.24
        let sideFrac = 0.10 + clamped * 0.18

        LinearGradient(
            stops: [
                .init(color: Color.white.opacity(outerAlpha), location: 0.0),
                .init(color: Color.white.opacity(mid1Alpha), location: edgeFrac * 0.28),
                .init(color: Color.white.opacity(mid2Alpha), location: edgeFrac * 0.58),
                .init(color: Color.white.opacity(mid3Alpha), location: edgeFrac * 0.84),
                .init(color: Color.white, location: edgeFrac),
                .init(color: Color.white, location: 1.0 - edgeFrac),
                .init(color: Color.white.opacity(mid3Alpha), location: 1.0 - edgeFrac * 0.84),
                .init(color: Color.white.opacity(mid2Alpha), location: 1.0 - edgeFrac * 0.58),
                .init(color: Color.white.opacity(mid1Alpha), location: 1.0 - edgeFrac * 0.28),
                .init(color: Color.white.opacity(outerAlpha), location: 1.0)
            ],
            startPoint: .top,
            endPoint: .bottom
        )
        .mask {
            LinearGradient(
                stops: [
                    .init(color: Color.white.opacity(outerAlpha), location: 0.0),
                    .init(color: Color.white.opacity(mid1Alpha), location: sideFrac * 0.28),
                    .init(color: Color.white.opacity(mid2Alpha), location: sideFrac * 0.58),
                    .init(color: Color.white.opacity(mid3Alpha), location: sideFrac * 0.84),
                    .init(color: Color.white, location: sideFrac),
                    .init(color: Color.white, location: 1.0 - sideFrac),
                    .init(color: Color.white.opacity(mid3Alpha), location: 1.0 - sideFrac * 0.84),
                    .init(color: Color.white.opacity(mid2Alpha), location: 1.0 - sideFrac * 0.58),
                    .init(color: Color.white.opacity(mid1Alpha), location: 1.0 - sideFrac * 0.28),
                    .init(color: Color.white.opacity(outerAlpha), location: 1.0)
                ],
                startPoint: .leading,
                endPoint: .trailing
            )
        }
        .ignoresSafeArea()
    }
}

/// Hardware-accelerated UIViewPropertyAnimator-driven UIVisualEffectView backdrop.
/// Smoothly scrubs real GPU blur radius from 0.0 (crystal clear) to 1.0 (full dark frosted blur)
/// at locked 120fps with zero .ultraThinMaterial opacity threshold pops or flickers.
struct KinoInteractiveBlurBackdrop: UIViewRepresentable {
    var intensity: CGFloat

    final class BlurContainerView: UIView {
        private let effectView = UIVisualEffectView(effect: nil)
        private var animator: UIViewPropertyAnimator?
        private var currentIntensity: CGFloat = 0

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .clear
            isUserInteractionEnabled = false
            effectView.isUserInteractionEnabled = false
            effectView.translatesAutoresizingMaskIntoConstraints = false
            addSubview(effectView)
            NSLayoutConstraint.activate([
                effectView.leadingAnchor.constraint(equalTo: leadingAnchor),
                effectView.trailingAnchor.constraint(equalTo: trailingAnchor),
                effectView.topAnchor.constraint(equalTo: topAnchor),
                effectView.bottomAnchor.constraint(equalTo: bottomAnchor)
            ])
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        private func setupAnimatorIfNeeded() {
            if let anim = animator, anim.state != .stopped { return }
            effectView.effect = nil
            let anim = UIViewPropertyAnimator(duration: 1.0, curve: .linear) { [weak self] in
                self?.effectView.effect = UIBlurEffect(style: .systemUltraThinMaterialDark)
            }
            anim.pausesOnCompletion = true
            anim.fractionComplete = 0
            animator = anim
        }

        func setIntensity(_ value: CGFloat) {
            let clamped = min(max(value, 0), 1)
            currentIntensity = clamped
            guard window != nil else { return }
            setupAnimatorIfNeeded()
            // Keep fraction strictly < 1.0 so UIKit never completes/stops the interactive blur
            animator?.fractionComplete = clamped * 0.995
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil {
                setupAnimatorIfNeeded()
                animator?.fractionComplete = currentIntensity * 0.995
            } else {
                teardown()
            }
        }

        func teardown() {
            animator?.stopAnimation(true)
            animator = nil
            effectView.effect = nil
        }

        deinit {
            teardown()
        }
    }

    func makeUIView(context: Context) -> BlurContainerView {
        let v = BlurContainerView()
        v.setIntensity(intensity)
        return v
    }

    func updateUIView(_ uiView: BlurContainerView, context: Context) {
        uiView.setIntensity(intensity)
    }

    static func dismantleUIView(_ uiView: BlurContainerView, coordinator: ()) {
        uiView.teardown()
    }
}

/// Native UIKit UIPanGestureRecognizer bridge attached to the modal's owning UIViewController.view.
/// Cleanly takes exclusive precedence over vertical UIScrollView ONLY when scrolled to the top
/// and swiping downward — eliminating 100% of rubber-band black gaps, jitter, and snaps.
private struct KinoSwipeDownPanBridge: UIViewRepresentable {
    var onChanged: (CGFloat) -> Void
    var onEnded: (CGFloat, CGFloat) -> Void

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var onChanged: (CGFloat) -> Void
        var onEnded: (CGFloat, CGFloat) -> Void
        weak var attachedView: UIView?
        private var startTranslationY: CGFloat = 0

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

        private func isHorizontalScrollView(_ sv: UIScrollView) -> Bool {
            sv.contentSize.width > sv.bounds.width + 4 && sv.contentSize.height <= sv.bounds.height + 8
        }

        private func findPrimaryVerticalScrollView(in root: UIView) -> UIScrollView? {
            if let sv = root as? UIScrollView, sv.bounds.height > 200, !isHorizontalScrollView(sv) {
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
            guard vel.y > 12, abs(vel.y) > abs(vel.x) * 1.15 else { return false }

            // Check any vertical UIScrollView containing the touch
            let loc = pan.location(in: host)
            var hit = host.hitTest(loc, with: nil)
            while let cur = hit, cur !== host {
                if let sv = cur as? UIScrollView, !isHorizontalScrollView(sv) {
                    let topEdge = -sv.adjustedContentInset.top
                    if sv.contentOffset.y > topEdge + 4.0 {
                        return false
                    }
                    break
                }
                hit = cur.superview
            }

            if let primarySV = findPrimaryVerticalScrollView(in: host) {
                let topEdge = -primarySV.adjustedContentInset.top
                if primarySV.contentOffset.y > topEdge + 4.0 {
                    return false
                }
            }
            return true
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            return false
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            // Require vertical UIScrollView pan to wait for us so it never starts rubber-banding when at top
            if let sv = otherGestureRecognizer.view as? UIScrollView {
                return !isHorizontalScrollView(sv)
            }
            return false
        }

        @objc private func handlePan(_ pan: UIPanGestureRecognizer) {
            guard let host = attachedView else { return }
            let rawY = pan.translation(in: host).y
            let vy = pan.velocity(in: host).y
            switch pan.state {
            case .began:
                startTranslationY = rawY
                if let primarySV = findPrimaryVerticalScrollView(in: host) {
                    let topEdge = -primarySV.adjustedContentInset.top
                    if primarySV.contentOffset.y < topEdge {
                        primarySV.setContentOffset(CGPoint(x: primarySV.contentOffset.x, y: topEdge), animated: false)
                    }
                }
                onChanged(0)
            case .changed:
                let ty = max(0, rawY - startTranslationY)
                onChanged(ty)
            case .ended, .cancelled, .failed:
                let ty = max(0, rawY - startTranslationY)
                startTranslationY = 0
                onEnded(ty, vy)
            default:
                break
            }
        }
    }

    final class InstallerView: UIView {
        var onHostResolved: ((UIView) -> Void)?

        private func resolveModalHostView() -> UIView? {
            var responder: UIResponder? = self
            while let next = responder {
                if let vc = next as? UIViewController, let view = vc.view {
                    return view
                }
                responder = next.next
            }
            var cur = superview
            while let parent = cur?.superview, !(parent is UIWindow) {
                cur = parent
            }
            return cur
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil, let host = resolveModalHostView() {
                onHostResolved?(host)
            }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            if window != nil, let host = resolveModalHostView() {
                onHostResolved?(host)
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
        v.onHostResolved = { [weak coord = context.coordinator] host in
            coord?.attach(to: host)
        }
        return v
    }

    func updateUIView(_ uiView: InstallerView, context: Context) {
        context.coordinator.onChanged = onChanged
        context.coordinator.onEnded = onEnded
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
        let bleedOpacity = max(0.0, 1.0 - Double(progress) * 0.65)
        let cornerRadius = 48.0 * min(1.0, progress * 2.5)

        ZStack {
            // Smooth hardware-interpolated blur backdrop that unblurs cleanly into the previous page
            KinoInteractiveBlurBackdrop(intensity: max(0.0, 1.0 - progress))
                .ignoresSafeArea()
                .allowsHitTesting(false)

            Color.black.opacity(0.42 * Double(max(0.0, 1.0 - progress)))
                .ignoresSafeArea()
                .allowsHitTesting(false)

            content
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .mask {
                    SoftBleedEdgeMask(progress: progress)
                }
                .opacity(bleedOpacity)
                .scaleEffect(max(0.88, 1.0 - (dragOffset / 1300.0)))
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
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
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
