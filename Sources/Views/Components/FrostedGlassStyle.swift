import SwiftUI
import UIKit
import CoreImage

// MARK: - Cinemon OLED Matte Frosted Glass Design System (Apple Dark OLED + SF Pro Rounded)

/// Pure OLED obsidian backdrop extending 300pt above the top bezel so swipe-down
/// on Settings, Archives, Shelf Grid & Franchise panels reveals seamless pure black
/// with zero gradients and zero hard top edge.
struct KinoAmbientBackdrop: View {
    var accent: Color = .clear

    var body: some View {
        Color.black
            .padding(.top, -300)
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
                        .fill(Color.black.opacity(0.46))
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(Color.white.opacity(0.035))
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
                    Capsule().fill(Color.black.opacity(0.38))
                    Capsule().fill(Color.white.opacity(0.04))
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
                    Circle().fill(Color.black.opacity(0.38))
                    Circle().fill(Color.white.opacity(0.04))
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

// MARK: - Unified App-Wide 1:1 Solid Swipe-Down Dismiss (Zero Fade, Zero Scale-Down, Locked 120fps)

/// Static frosted dark blur backdrop that stays constant during drag (zero GPU kernel churn)
/// and smoothly fades/unblurs ONLY when dismissed on release to reveal the previous page.
struct KinoStaticBlurBackdrop: UIViewRepresentable {
    var isVisible: Bool

    final class BackdropView: UIView {
        private let blurView = UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterialDark))
        private let dimView = UIView()

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .clear
            isUserInteractionEnabled = false
            blurView.isUserInteractionEnabled = false
            blurView.translatesAutoresizingMaskIntoConstraints = false
            dimView.isUserInteractionEnabled = false
            dimView.backgroundColor = UIColor.black.withAlphaComponent(0.36)
            dimView.translatesAutoresizingMaskIntoConstraints = false
            addSubview(blurView)
            addSubview(dimView)
            NSLayoutConstraint.activate([
                blurView.leadingAnchor.constraint(equalTo: leadingAnchor),
                blurView.trailingAnchor.constraint(equalTo: trailingAnchor),
                blurView.topAnchor.constraint(equalTo: topAnchor),
                blurView.bottomAnchor.constraint(equalTo: bottomAnchor),
                dimView.leadingAnchor.constraint(equalTo: leadingAnchor),
                dimView.trailingAnchor.constraint(equalTo: trailingAnchor),
                dimView.topAnchor.constraint(equalTo: topAnchor),
                dimView.bottomAnchor.constraint(equalTo: bottomAnchor)
            ])
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        func setVisible(_ visible: Bool, animated: Bool) {
            let target: CGFloat = visible ? 1.0 : 0.0
            guard abs(alpha - target) > 0.001 else { return }
            if animated {
                let dur: TimeInterval = visible ? 0.22 : 0.42
                UIView.animate(withDuration: dur, delay: 0, options: [.curveEaseInOut, .beginFromCurrentState]) {
                    self.alpha = target
                }
            } else {
                alpha = target
            }
        }
    }

    func makeUIView(context: Context) -> BackdropView {
        let v = BackdropView()
        v.setVisible(isVisible, animated: false)
        return v
    }

    func updateUIView(_ uiView: BackdropView, context: Context) {
        uiView.setVisible(isVisible, animated: true)
    }
}

/// 100% Native UIKit CALayer swipe-down dismiss bridge for full-screen modals.
/// - Pure 1:1 full-scale, 100% solid (alpha = 1.0, zero page fade, zero mask) slide-down at 120fps.
/// - Smoothly unblurs / fades the dark backdrop behind the modal on release to reveal the previous page.
private struct KinoNativeModalPanDismissBridge: UIViewRepresentable {
    var solidBlackBackdrop: Bool = false
    var onDismiss: () -> Void

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var solidBlackBackdrop: Bool
        var onDismiss: () -> Void
        weak var hostView: UIView?
        private var backdropContainer: UIView?
        private var startTranslationY: CGFloat = 0
        private var isDismissing = false
        private let impactHaptic = UIImpactFeedbackGenerator(style: .light)

        lazy var panGesture: UIPanGestureRecognizer = {
            let g = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
            g.delegate = self
            g.maximumNumberOfTouches = 1
            g.cancelsTouchesInView = true
            return g
        }()

        init(solidBlackBackdrop: Bool, onDismiss: @escaping () -> Void) {
            self.solidBlackBackdrop = solidBlackBackdrop
            self.onDismiss = onDismiss
        }

        func attach(to target: UIView) {
            guard hostView !== target else {
                ensureBackdrop(behind: target)
                return
            }
            detach()
            target.backgroundColor = .clear
            target.isOpaque = false
            target.clipsToBounds = false
            target.superview?.clipsToBounds = false
            target.layer.mask = nil
            target.alpha = 1.0
            target.addGestureRecognizer(panGesture)
            hostView = target
            ensureBackdrop(behind: target)
        }

        private func ensureBackdrop(behind target: UIView) {
            guard let parent = target.superview else { return }
            if let existing = backdropContainer {
                if existing.superview !== parent {
                    parent.insertSubview(existing, belowSubview: target)
                    existing.frame = parent.bounds
                    existing.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                }
                return
            }
            let container = UIView(frame: parent.bounds)
            container.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            container.alpha = 0.0
            container.isUserInteractionEnabled = false

            if solidBlackBackdrop {
                // Pure OLED solid black backdrop (zero blur); smoothly animates opacity 1 -> 0 on release
                container.backgroundColor = .black
            } else {
                container.backgroundColor = .clear
                let blur = UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterialDark))
                blur.frame = container.bounds
                blur.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                blur.isUserInteractionEnabled = false
                container.addSubview(blur)

                let dim = UIView(frame: container.bounds)
                dim.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                dim.backgroundColor = UIColor.black.withAlphaComponent(0.36)
                dim.isUserInteractionEnabled = false
                container.addSubview(dim)
            }

            parent.insertSubview(container, belowSubview: target)
            backdropContainer = container
        }

        func detach() {
            hostView?.layer.removeAllAnimations()
            hostView?.removeGestureRecognizer(panGesture)
            hostView?.layer.mask = nil
            hostView?.transform = .identity
            hostView?.alpha = 1.0
            hostView = nil
            backdropContainer?.layer.removeAllAnimations()
            backdropContainer?.removeFromSuperview()
            backdropContainer = nil
            isDismissing = false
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
            guard !isDismissing,
                  let pan = gestureRecognizer as? UIPanGestureRecognizer,
                  let host = hostView else { return false }
            let vel = pan.velocity(in: host)
            guard vel.y > 12, abs(vel.y) > abs(vel.x) * 1.15 else { return false }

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
            if let sv = otherGestureRecognizer.view as? UIScrollView {
                return !isHorizontalScrollView(sv)
            }
            return false
        }

        @objc private func handlePan(_ pan: UIPanGestureRecognizer) {
            guard !isDismissing, let host = hostView else { return }
            let coordSpace = host.superview ?? host
            let rawY = pan.translation(in: coordSpace).y
            let vy = pan.velocity(in: coordSpace).y

            switch pan.state {
            case .began:
                ensureBackdrop(behind: host)
                startTranslationY = rawY
                if let primarySV = findPrimaryVerticalScrollView(in: host) {
                    let topEdge = -primarySV.adjustedContentInset.top
                    if primarySV.contentOffset.y < topEdge {
                        primarySV.setContentOffset(CGPoint(x: primarySV.contentOffset.x, y: topEdge), animated: false)
                    }
                }
                host.clipsToBounds = false
                host.superview?.clipsToBounds = false
                host.layer.mask = nil
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                host.alpha = 1.0
                backdropContainer?.alpha = 1.0
                CATransaction.commit()

            case .changed:
                let ty = max(0, rawY - startTranslationY)
                // Pure 1:1 full-scale, 100% solid slide (ZERO fade, ZERO scale-down, ZERO mask!)
                let xform = CGAffineTransform(translationX: 0, y: ty)
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                host.transform = xform
                host.alpha = 1.0
                CATransaction.commit()

            case .ended, .cancelled, .failed:
                let ty = max(0, rawY - startTranslationY)
                startTranslationY = 0
                if pan.state == .ended && (ty > 78 || (ty > 28 && vy > 520)) {
                    isDismissing = true
                    impactHaptic.impactOccurred()
                    let refHeight = max(host.bounds.height, host.superview?.bounds.height ?? 0)
                    let dropY = max(refHeight + 340, ty + 340)
                    let dropXform = CGAffineTransform(translationX: 0, y: dropY)
                    UIView.animate(
                        withDuration: 0.36,
                        delay: 0,
                        options: [.curveEaseOut, .beginFromCurrentState]
                    ) {
                        host.transform = dropXform
                        host.alpha = 1.0
                    }
                    // Smoothly reveal & unblur the previous page behind the sliding modal
                    UIView.animate(
                        withDuration: 0.42,
                        delay: 0,
                        options: [.curveEaseInOut, .beginFromCurrentState]
                    ) {
                        self.backdropContainer?.alpha = 0.0
                    } completion: { _ in
                        self.backdropContainer?.removeFromSuperview()
                        self.backdropContainer = nil
                        self.onDismiss()
                    }
                } else {
                    UIView.animate(
                        withDuration: 0.28,
                        delay: 0,
                        usingSpringWithDamping: 0.88,
                        initialSpringVelocity: 0.3,
                        options: [.beginFromCurrentState]
                    ) {
                        host.transform = .identity
                        host.alpha = 1.0
                    } completion: { finished in
                        if finished && !self.isDismissing {
                            self.backdropContainer?.alpha = 0.0
                        }
                    }
                }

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
        Coordinator(solidBlackBackdrop: solidBlackBackdrop, onDismiss: onDismiss)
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
        context.coordinator.solidBlackBackdrop = solidBlackBackdrop
        context.coordinator.onDismiss = onDismiss
    }

    static func dismantleUIView(_ uiView: InstallerView, coordinator: Coordinator) {
        coordinator.detach()
    }
}

// MARK: - Seamless Pre-Baked CoreImage Top-Bleed & Dynamic-Island Blur (Zero Line, 120fps)

private enum KinoTopBleedGradientStops {
    /// Cosine-eased alpha ramp covering `-bleedAbove .. +(posterTopInset + bottomTail)` (total 360pt):
    /// Smoothly fades from pure black at `-300pt` up to full clamped top-edge color across the top bezel,
    /// and feathers gently into the sharp poster inside the Dynamic Island band (`14 .. 58pt`).
    static let locations: [NSNumber] = [
        0.00, 0.14, 0.30, 0.46, 0.62, 0.74, 0.83, 0.885, 0.915, 0.945, 0.972, 0.988, 1.00
    ]
    static let alphas: [CGFloat] = [
        0.00, 0.06, 0.22, 0.48, 0.76, 0.94, 1.00, 1.00, 0.84, 0.54, 0.22, 0.05, 0.00
    ]
    static var swiftUIStops: [Gradient.Stop] {
        zip(locations, alphas).map { loc, alpha in
            Gradient.Stop(color: Color.white.opacity(Double(alpha)), location: CGFloat(truncating: loc))
        }
    }
    static var cgColors: [CGColor] {
        alphas.map { UIColor.white.withAlphaComponent($0).cgColor }
    }
}

/// Single cached CoreImage `clampedToExtent()` Gaussian-blurred top bleed image.
/// Eliminates live GPU blur passes, duplicate `KinoCachedImage` fetches, width-mismatch zoom,
/// and horizontal seam lines during Home pull-down and hero carousel swipes.
struct KinoProgressiveTopPosterBlur: View {
    let posterUrl: String
    let fallbackUrl: String
    let width: CGFloat
    let posterHeight: CGFloat
    var posterTopInset: CGFloat = 14
    var bleedAbove: CGFloat = 300
    var bottomTail: CGFloat = 46

    @State private var bakedImage: UIImage?
    @State private var bakedKey: String = ""

    private var totalHeight: CGFloat { bleedAbove + posterTopInset + bottomTail }

    private var cacheKey: String {
        "topbleed|\(posterUrl)|\(fallbackUrl)|\(Int(width))|\(Int(posterHeight))|\(Int(posterTopInset))|\(Int(bleedAbove))"
    }

    var body: some View {
        let key = cacheKey
        let displayImage = (bakedKey == key ? bakedImage : nil) ?? KinoImageMemoryCache.shared.blurredImage(for: key)

        Group {
            if let img = displayImage {
                Image(uiImage: img)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: width, height: totalHeight, alignment: .top)
            } else {
                Color.clear
                    .frame(width: width, height: totalHeight)
            }
        }
        .mask(
            LinearGradient(
                stops: KinoTopBleedGradientStops.swiftUIStops,
                startPoint: .top,
                endPoint: .bottom
            )
        )
        .frame(width: width, height: totalHeight, alignment: .top)
        .allowsHitTesting(false)
        .task(id: key) {
            if let cached = KinoImageMemoryCache.shared.blurredImage(for: key) {
                bakedKey = key
                bakedImage = cached
                return
            }
            guard let source = await KinoCachedImage.fetchAndDecode(
                urlString: posterUrl,
                fallbackUrlString: fallbackUrl,
                maxPixelSize: 1200
            ), !Task.isCancelled else { return }

            let w = width
            let ph = posterHeight
            let topInset = posterTopInset
            let bleed = bleedAbove
            let tail = bottomTail
            let result = await Task.detached(priority: .userInitiated) {
                KinoImageProcessor.makeTopBleedBlur(
                    from: source,
                    targetWidth: w,
                    posterHeight: ph,
                    posterTopInset: topInset,
                    bleedAbove: bleed,
                    bottomTail: tail
                )
            }.value

            if let result, !Task.isCancelled {
                KinoImageMemoryCache.shared.setBlurredImage(result, for: key)
                bakedKey = key
                bakedImage = result
            }
        }
    }
}

/// Lightweight `UIImageView` + `CAGradientLayer` top-bleed overlay glued directly to the modal host view
/// at `y = -bleedAbove` (height ends at `y = posterTopInset + 44pt = 58pt`, cleanly above the toolbar close button!).
/// - Moves 1:1 physically with the modal on swipe-down at 120fps (zero separate animation or clipping).
/// - Smoothly fades out via KVO as the user scrolls down past the hero poster.
/// - Zero heavyweight secondary `UIHostingController`, zero duplicate `KinoCachedImage` downloads, zero live GPU blur!
struct KinoExtendedTopPosterBlur: View {
    let posterUrl: String
    let fallbackUrl: String
    var posterHeight: CGFloat = 436
    var posterTopInset: CGFloat = 14
    var bleedAbove: CGFloat = 300

    var body: some View {
        KinoGluedTopBleedBridge(
            posterUrl: posterUrl,
            fallbackUrl: fallbackUrl,
            posterHeight: posterHeight,
            posterTopInset: posterTopInset,
            bleedAbove: bleedAbove
        )
        .frame(height: 1)
        .allowsHitTesting(false)
    }
}

private struct KinoGluedTopBleedBridge: UIViewRepresentable {
    let posterUrl: String
    let fallbackUrl: String
    let posterHeight: CGFloat
    let posterTopInset: CGFloat
    let bleedAbove: CGFloat

    final class MaskedBleedImageView: UIImageView {
        private let gradientMask = CAGradientLayer()

        override init(frame: CGRect) {
            super.init(frame: frame)
            contentMode = .scaleToFill
            isUserInteractionEnabled = false
            isOpaque = false
            backgroundColor = .clear
            clipsToBounds = true
            gradientMask.colors = KinoTopBleedGradientStops.cgColors
            gradientMask.locations = KinoTopBleedGradientStops.locations
            gradientMask.startPoint = CGPoint(x: 0.5, y: 0.0)
            gradientMask.endPoint = CGPoint(x: 0.5, y: 1.0)
            layer.mask = gradientMask
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func layoutSubviews() {
            super.layoutSubviews()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            gradientMask.frame = bounds
            CATransaction.commit()
        }
    }

    final class Coordinator {
        weak var hostView: UIView?
        var bleedView: MaskedBleedImageView?
        var posterUrl: String
        var fallbackUrl: String
        var posterHeight: CGFloat
        var posterTopInset: CGFloat
        var bleedAbove: CGFloat
        private var lastRenderedKey: String = ""
        private var bakeTask: Task<Void, Never>?
        private var scrollObservation: NSKeyValueObservation?
        private weak var observedScrollView: UIScrollView?
        private let bottomTail: CGFloat = 44 // 14 + 44 = 58pt (Dynamic Island bottom, never touches X button!)

        init(posterUrl: String, fallbackUrl: String, posterHeight: CGFloat, posterTopInset: CGFloat, bleedAbove: CGFloat) {
            self.posterUrl = posterUrl
            self.fallbackUrl = fallbackUrl
            self.posterHeight = posterHeight
            self.posterTopInset = posterTopInset
            self.bleedAbove = bleedAbove
        }

        func attach(to host: UIView) {
            host.clipsToBounds = false
            host.superview?.clipsToBounds = false
            hostView = host
            syncBleedView(on: host)
            attachScrollObserverIfNeeded(on: host)
        }

        func update(posterUrl: String, fallbackUrl: String, posterHeight: CGFloat, posterTopInset: CGFloat, bleedAbove: CGFloat) {
            self.posterUrl = posterUrl
            self.fallbackUrl = fallbackUrl
            self.posterHeight = posterHeight
            self.posterTopInset = posterTopInset
            self.bleedAbove = bleedAbove
            if let host = hostView {
                syncBleedView(on: host)
                attachScrollObserverIfNeeded(on: host)
            }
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

        private func attachScrollObserverIfNeeded(on host: UIView) {
            guard let sv = findPrimaryVerticalScrollView(in: host), sv !== observedScrollView else { return }
            scrollObservation?.invalidate()
            observedScrollView = sv
            scrollObservation = sv.observe(\.contentOffset, options: [.new]) { [weak self] scrollView, _ in
                let topEdge = -scrollView.adjustedContentInset.top
                let scrolledDown = max(0, scrollView.contentOffset.y - topEdge)
                let targetAlpha = max(0.0, min(1.0, 1.0 - (scrolledDown / 200.0)))
                DispatchQueue.main.async {
                    guard let bv = self?.bleedView else { return }
                    if abs(bv.alpha - targetAlpha) > 0.008 {
                        bv.alpha = targetAlpha
                    }
                }
            }
        }

        private func syncBleedView(on host: UIView) {
            let screenWidthFallback = host.window?.windowScene?.screen.bounds.width ?? 393
            let w = max(host.bounds.width, screenWidthFallback, 320)
            let totalH = bleedAbove + posterTopInset + bottomTail
            let targetFrame = CGRect(x: 0, y: -bleedAbove, width: w, height: totalH)
            let key = "topbleed|\(posterUrl)|\(fallbackUrl)|\(Int(w))|\(Int(posterHeight))|\(Int(posterTopInset))|\(Int(bleedAbove))"

            let view: MaskedBleedImageView
            if let existing = bleedView {
                view = existing
            } else {
                view = MaskedBleedImageView(frame: targetFrame)
                view.autoresizingMask = [.flexibleWidth]
                bleedView = view
            }

            if view.frame != targetFrame {
                view.frame = targetFrame
            }
            if view.superview !== host {
                view.removeFromSuperview()
                host.addSubview(view)
            }
            host.bringSubviewToFront(view)

            guard lastRenderedKey != key else { return }
            lastRenderedKey = key

            if let cached = KinoImageMemoryCache.shared.blurredImage(for: key) {
                view.image = cached
                return
            }

            bakeTask?.cancel()
            let pUrl = posterUrl
            let fbUrl = fallbackUrl
            let ph = posterHeight
            let topInset = posterTopInset
            let bleed = bleedAbove
            let tail = bottomTail

            bakeTask = Task { [weak self, weak view] in
                guard let source = await KinoCachedImage.fetchAndDecode(
                    urlString: pUrl,
                    fallbackUrlString: fbUrl,
                    maxPixelSize: 1200
                ), !Task.isCancelled else { return }

                let baked = await Task.detached(priority: .userInitiated) {
                    KinoImageProcessor.makeTopBleedBlur(
                        from: source,
                        targetWidth: w,
                        posterHeight: ph,
                        posterTopInset: topInset,
                        bleedAbove: bleed,
                        bottomTail: tail
                    )
                }.value

                guard let baked, !Task.isCancelled else { return }
                await MainActor.run {
                    KinoImageMemoryCache.shared.setBlurredImage(baked, for: key)
                    guard let self, self.lastRenderedKey == key, let view else { return }
                    view.image = baked
                }
            }
        }

        func detach() {
            bakeTask?.cancel()
            bakeTask = nil
            scrollObservation?.invalidate()
            scrollObservation = nil
            observedScrollView = nil
            bleedView?.removeFromSuperview()
            bleedView = nil
            hostView = nil
            lastRenderedKey = ""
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
        Coordinator(
            posterUrl: posterUrl,
            fallbackUrl: fallbackUrl,
            posterHeight: posterHeight,
            posterTopInset: posterTopInset,
            bleedAbove: bleedAbove
        )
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
        context.coordinator.update(
            posterUrl: posterUrl,
            fallbackUrl: fallbackUrl,
            posterHeight: posterHeight,
            posterTopInset: posterTopInset,
            bleedAbove: bleedAbove
        )
    }

    static func dismantleUIView(_ uiView: InstallerView, coordinator: Coordinator) {
        coordinator.detach()
    }
}

struct KinoBlurBleedDismissModifier: ViewModifier {
    var showGrabber: Bool = false
    var solidBlackBackdrop: Bool = false
    @Environment(\.dismiss) private var dismiss

    func body(content: Content) -> some View {
        content
            .background(
                KinoNativeModalPanDismissBridge(solidBlackBackdrop: solidBlackBackdrop) {
                    var tx = Transaction()
                    tx.disablesAnimations = true
                    withTransaction(tx) {
                        dismiss()
                    }
                }
                .ignoresSafeArea()
                .allowsHitTesting(false)
            )
            .presentationBackground(.clear)
    }
}

extension View {
    func kinoBlurBleedDismiss(showGrabber: Bool = false, solidBlackBackdrop: Bool = false) -> some View {
        modifier(KinoBlurBleedDismissModifier(showGrabber: showGrabber, solidBlackBackdrop: solidBlackBackdrop))
    }
}
