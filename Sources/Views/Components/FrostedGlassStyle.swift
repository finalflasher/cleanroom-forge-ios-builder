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
            hostView?.removeGestureRecognizer(panGesture)
            hostView?.layer.mask = nil
            hostView?.transform = .identity
            hostView?.alpha = 1.0
            hostView = nil
            backdropContainer?.removeFromSuperview()
            backdropContainer = nil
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
                    let dropY = max(host.bounds.height + 340, ty + 340)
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

// MARK: - True Progressive Dynamic-Island Blur (58pt -> 0pt) + Top-Edge Last-Color Bleed (-300pt..0pt)

/// Renders:
/// 1. 3-stage pixel-aligned progressive blur strictly inside the Dynamic Island band (14..58pt):
///    0% blur at y = 58pt -> soft (8pt) -> medium (18pt) -> heavy (34pt) at y = 14pt.
///    100% pixel-aligned with the real poster (never shifted by 300pt, so zero dark middle-poster bands!).
/// 2. Above y = 14pt up to -300pt: strictly samples ONLY the top-most 22pt edge strip of the poster,
///    stretches & heavily blurs it so ONLY the exact top-edge color (e.g. pure teal sky on Dune)
///    bleeds upward and gently fades to pure OLED black.
struct KinoProgressiveTopPosterBlur: View {
    let posterUrl: String
    let fallbackUrl: String
    let width: CGFloat
    let posterHeight: CGFloat
    var posterTopInset: CGFloat = 14
    var bleedAbove: CGFloat = 300

    private var cacheId: String { posterUrl + "|" + fallbackUrl }

    /// Single flat GPU-flattened continuous canvas combining:
    /// - Top-most 4pt edge clamped/stretched smoothly across (-300 .. +14pt)
    /// - Real poster directly touching at (+14pt .. +82pt)
    /// Flattened via .drawingGroup() before ONE Gaussian blur so ZERO horizontal seam
    /// or flipped-strip boundary can ever appear on pull-down!
    private func seamlessCanvas(extraWidth: CGFloat) -> some View {
        let w = width + extraWidth
        let topStretchH = bleedAbove + posterTopInset
        let posterSliceH: CGFloat = 68

        return VStack(spacing: 0) {
            // Pure top-4pt edge clamped upward (-300 .. +14pt) — exact same row-0 color touching y=14pt
            KinoCachedImage(urlString: posterUrl, fallbackUrlString: fallbackUrl)
                .id(cacheId)
                .frame(width: w, height: posterHeight, alignment: .top)
                .frame(width: w, height: 4, alignment: .top)
                .clipped()
                .scaleEffect(x: 1.0, y: max(1.0, topStretchH / 4.0), anchor: .top)
                .frame(width: w, height: topStretchH, alignment: .top)
                .clipped()

            // Real poster top slice (+14 .. +82pt) flush below row-0 extension
            KinoCachedImage(urlString: posterUrl, fallbackUrlString: fallbackUrl)
                .id(cacheId)
                .frame(width: w, height: posterHeight, alignment: .top)
                .frame(width: w, height: posterSliceH, alignment: .top)
                .clipped()
        }
        .frame(width: w, height: topStretchH + posterSliceH, alignment: .top)
    }

    var body: some View {
        let totalH = bleedAbove + 60 // covers -300 .. +60pt continuously

        // ONE single continuous blur layer over a single GPU-flattened texture with cosine-eased mask:
        // Zero seam lines, zero double layers, zero stepped interpolation!
        return seamlessCanvas(extraWidth: 84)
            .blur(radius: 36, opaque: true)
            .frame(width: width, height: totalH, alignment: .top)
            .clipped()
            .mask(
                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0.00),
                        .init(color: .white.opacity(0.06), location: 0.14),
                        .init(color: .white.opacity(0.22), location: 0.30),
                        .init(color: .white.opacity(0.48), location: 0.46),
                        .init(color: .white.opacity(0.76), location: 0.62),
                        .init(color: .white.opacity(0.94), location: 0.74),
                        .init(color: .white, location: 0.83),
                        .init(color: .white, location: 0.885),
                        .init(color: .white.opacity(0.84), location: 0.915),
                        .init(color: .white.opacity(0.54), location: 0.945),
                        .init(color: .white.opacity(0.22), location: 0.972),
                        .init(color: .white.opacity(0.05), location: 0.988),
                        .init(color: .clear, location: 1.00)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
            .frame(width: width, height: totalH, alignment: .top)
            .allowsHitTesting(false)
    }
}

/// Overlay wrapper for MovieDetailView & SeriesDetailView that attaches a dedicated
/// child UIHostingController subview directly to the modal's host UIView at
/// `frame = CGRect(x: 0, y: -bleedAbove, width: host.bounds.width, height: bleedAbove + 60)`.
/// Because the child view renders in 100% positive local bounds (`0..360pt`), SwiftUI's
/// `.blur()` + `.mask()` Metal pass NEVER clips at `y = 0`, and because it is a subview
/// of `host`, it stays physically glued 1:1 to the page on drag & dismiss with zero separate animation.
struct KinoExtendedTopPosterBlur: View {
    let posterUrl: String
    let fallbackUrl: String
    var posterHeight: CGFloat = 436
    var bleedAbove: CGFloat = 300

    var body: some View {
        KinoGluedTopBleedBridge(
            posterUrl: posterUrl,
            fallbackUrl: fallbackUrl,
            posterHeight: posterHeight,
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
    let bleedAbove: CGFloat

    final class Coordinator {
        weak var hostView: UIView?
        var bleedHostVC: UIHostingController<KinoProgressiveTopPosterBlur>?
        var posterUrl: String
        var fallbackUrl: String
        var posterHeight: CGFloat
        var bleedAbove: CGFloat
        private var lastRenderedKey: String = ""

        init(posterUrl: String, fallbackUrl: String, posterHeight: CGFloat, bleedAbove: CGFloat) {
            self.posterUrl = posterUrl
            self.fallbackUrl = fallbackUrl
            self.posterHeight = posterHeight
            self.bleedAbove = bleedAbove
        }

        func attach(to host: UIView) {
            host.clipsToBounds = false
            host.superview?.clipsToBounds = false
            hostView = host
            syncBleedView(on: host)
        }

        func update(posterUrl: String, fallbackUrl: String, posterHeight: CGFloat, bleedAbove: CGFloat) {
            self.posterUrl = posterUrl
            self.fallbackUrl = fallbackUrl
            self.posterHeight = posterHeight
            self.bleedAbove = bleedAbove
            if let host = hostView {
                syncBleedView(on: host)
            }
        }

        private func syncBleedView(on host: UIView) {
            let w = max(host.bounds.width, UIScreen.main.bounds.width, 320)
            let totalH = bleedAbove + 60
            let key = "\(posterUrl)|\(fallbackUrl)|\(Int(w))|\(Int(posterHeight))|\(Int(bleedAbove))"
            let root = KinoProgressiveTopPosterBlur(
                posterUrl: posterUrl,
                fallbackUrl: fallbackUrl,
                width: w,
                posterHeight: posterHeight,
                posterTopInset: 14,
                bleedAbove: bleedAbove
            )

            if let vc = bleedHostVC {
                if lastRenderedKey != key {
                    vc.rootView = root
                    lastRenderedKey = key
                }
                let targetFrame = CGRect(x: 0, y: -bleedAbove, width: w, height: totalH)
                if vc.view.frame != targetFrame {
                    vc.view.frame = targetFrame
                }
                if vc.view.superview !== host {
                    vc.view.removeFromSuperview()
                    host.addSubview(vc.view)
                }
                host.bringSubviewToFront(vc.view)
                return
            }

            let vc = UIHostingController(rootView: root)
            vc.safeAreaRegions = []
            vc.view.backgroundColor = .clear
            vc.view.isOpaque = false
            vc.view.isUserInteractionEnabled = false
            vc.view.clipsToBounds = false
            vc.view.frame = CGRect(x: 0, y: -bleedAbove, width: w, height: totalH)
            vc.view.autoresizingMask = [.flexibleWidth]
            host.addSubview(vc.view)
            host.bringSubviewToFront(vc.view)
            bleedHostVC = vc
            lastRenderedKey = key
        }

        func detach() {
            bleedHostVC?.view.removeFromSuperview()
            bleedHostVC = nil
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
