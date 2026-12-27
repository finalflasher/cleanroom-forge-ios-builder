import SwiftUI
import UIKit
import CoreImage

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
        ZStack(alignment: .top) {
            KinoExtendedObsidianTopBleed()
            content
        }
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

/// Pre-rendered single-texture 128x256 cosine-feathered alpha mask (cached once).
/// Zero per-frame mask recomputation, zero hard edges on all 4 sides & corners, locked 120fps.
enum KinoSoftBleedMaskFactory {
    static let sharedUIImage: UIImage = {
        let w = 16
        let h = 256
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        // Pure TOP-EDGE-ONLY vertical quintic fade (ZERO oval, ZERO left/right fade, ZERO bottom fade!)
        // Top 38% glides smoothly from alpha 0.0 -> 1.0; remaining 62% is 100% solid full-width.
        let fadeFraction: Float = 0.52

        for y in 0..<h {
            let u = (Float(y) + 0.5) / Float(h)
            let alphaF: Float
            if u >= fadeFraction {
                alphaF = 1.0
            } else {
                let t = max(0.0, min(1.0, u / fadeFraction))
                alphaF = t * t * t * (t * (t * 6.0 - 15.0) + 10.0)
            }
            let a = UInt8(max(0, min(255, Int((alphaF * 255.0).rounded()))))
            for x in 0..<w {
                let off = (y * w + x) * 4
                pixels[off] = 255
                pixels[off + 1] = 255
                pixels[off + 2] = 255
                pixels[off + 3] = a
            }
        }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        if let provider = CGDataProvider(data: Data(pixels) as CFData),
           let cg = CGImage(
               width: w,
               height: h,
               bitsPerComponent: 8,
               bitsPerPixel: 32,
               bytesPerRow: w * 4,
               space: colorSpace,
               bitmapInfo: bitmapInfo,
               provider: provider,
               decode: nil,
               shouldInterpolate: true,
               intent: .defaultIntent
           ) {
            return UIImage(cgImage: cg)
        }
        return UIImage()
    }()

    static var sharedCGImage: CGImage? {
        sharedUIImage.cgImage
    }

}

/// Single-texture GPU soft-bleed mask for SwiftUI views (e.g. KinoPlayerView).
/// At progress == 0 the solid center expands past screen bounds (100% opaque, zero pop);
/// as progress grows, the cosine feather glides smoothly inward with zero hard edges.
/// Single-texture GPU soft-bleed mask for SwiftUI views (e.g. KinoPlayerView).
/// Pre-feathered at rest (progress == 0 -> scale 1.0, zero sharp 1px line) and continuously
/// shrinks inward toward the center (1.0 -> 0.22) as you pull further down.
struct SoftBleedEdgeMask: View {
    var progress: CGFloat

    private var topFadeLocation: CGFloat {
        let clamped = min(max(progress, 0), 1)
        let eased = 1.0 - pow(1.0 - clamped, 2.0)
        return eased * 0.34
    }

    var body: some View {
        let loc = topFadeLocation
        LinearGradient(
            stops: [
                .init(color: loc > 0.002 ? .clear : .white, location: 0.0),
                .init(color: .white, location: max(0.001, loc)),
                .init(color: .white, location: 1.0)
            ],
            startPoint: .top,
            endPoint: .bottom
        )
        .ignoresSafeArea()
    }
}

/// Static frosted dark blur backdrop that stays 100% constant during drag (zero GPU kernel churn)
/// and smoothly fades/unblurs ONLY when dismissed on release.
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
            dimView.backgroundColor = UIColor.black.withAlphaComponent(0.32)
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
                let dur: TimeInterval = visible ? 0.24 : 0.58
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
/// - Drives transform, alpha, and cached single-texture soft-bleed CALayer mask directly on
///   the modal's UIHostingController.view with ZERO SwiftUI @State re-renders during drag (locked 120fps).
/// - Keeps a static frosted dark blur behind the modal during drag, and smoothly unblurs ONLY
///   after the user releases to dismiss.
private struct KinoNativeModalPanDismissBridge: UIViewRepresentable {
    var onDismiss: () -> Void

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var onDismiss: () -> Void
        weak var hostView: UIView?
        private var backdropContainer: UIView?
        private var maskLayer: CALayer?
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

        init(onDismiss: @escaping () -> Void) {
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
            container.backgroundColor = .clear
            container.alpha = 0.0
            container.isUserInteractionEnabled = false

            let blur = UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterialDark))
            blur.frame = container.bounds
            blur.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            blur.isUserInteractionEnabled = false
            container.addSubview(blur)

            let dim = UIView(frame: container.bounds)
            dim.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            dim.backgroundColor = UIColor.black.withAlphaComponent(0.32)
            dim.isUserInteractionEnabled = false
            container.addSubview(dim)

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
            maskLayer = nil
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

        private func maskFrame(for bounds: CGRect, pullDistance: CGFloat) -> CGRect {
            // Pure TOP-EDGE-ONLY fade (100% full-width left/right, 100% solid bottom, zero oval!)
            // At 0pt: top feather sits completely above bounds.minY (100% solid at rest, zero rest bleed).
            // As pullDistance increases: top feather glides smoothly downward across the top edge.
            let p = min(max(pullDistance / 340.0, 0), 1)
            let eased = 1.0 - pow(1.0 - p, 1.85)
            let startTopY = -bounds.height * 0.56
            let endTopY = bounds.height * 0.04
            let topY = startTopY + eased * (endTopY - startTopY)
            return CGRect(
                x: bounds.minX,
                y: bounds.minY + topY,
                width: bounds.width,
                height: bounds.height - topY
            )
        }

        private func ensureMaskLayer(on target: UIView) -> CALayer {
            if let existing = maskLayer {
                if target.layer.mask !== existing {
                    target.layer.mask = existing
                }
                return existing
            }
            let layer = CALayer()
            layer.contents = KinoSoftBleedMaskFactory.sharedCGImage
            layer.contentsGravity = .resize
            layer.frame = maskFrame(for: target.bounds, pullDistance: 0)
            target.layer.mask = layer
            maskLayer = layer
            return layer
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
                let initMaskFrame = maskFrame(for: host.bounds, pullDistance: 0)
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                let ml = ensureMaskLayer(on: host)
                ml.frame = initMaskFrame
                backdropContainer?.alpha = 1.0
                CATransaction.commit()

            case .changed:
                let ty = max(0, rawY - startTranslationY)
                let progress = min(max(ty / 260.0, 0), 1)
                let contentAlpha = max(0.35, 1.0 - progress * 0.60)

                // 1:1 full scale (zero scale-down — left & right edges stay pinned to screen bezel!)
                let xform = CGAffineTransform(translationX: 0, y: ty)
                let mf = maskFrame(for: host.bounds, pullDistance: ty)

                CATransaction.begin()
                CATransaction.setDisableActions(true)
                host.transform = xform
                host.alpha = contentAlpha
                let ml = ensureMaskLayer(on: host)
                ml.frame = mf
                // Backdrop stays 100% statically blurred during drag — zero GPU blur kernel stutter
                CATransaction.commit()

            case .ended, .cancelled, .failed:
                let ty = max(0, rawY - startTranslationY)
                startTranslationY = 0
                if pan.state == .ended && (ty > 78 || (ty > 28 && vy > 520)) {
                    isDismissing = true
                    impactHaptic.impactOccurred()
                    let dropY = max(host.bounds.height * 0.42, ty + 140)
                    let dropXform = CGAffineTransform(translationX: 0, y: dropY)
                    UIView.animate(
                        withDuration: 0.34,
                        delay: 0,
                        options: [.curveEaseOut, .beginFromCurrentState]
                    ) {
                        host.transform = dropXform
                        host.alpha = 0.0
                    }
                    // 2x slower, silky smooth unblur into the crisp previous page ONLY on release
                    UIView.animate(
                        withDuration: 0.60,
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
                        withDuration: 0.30,
                        delay: 0,
                        usingSpringWithDamping: 0.88,
                        initialSpringVelocity: 0.3,
                        options: [.beginFromCurrentState]
                    ) {
                        let resetMF = self.maskFrame(for: host.bounds, pullDistance: 0)
                        host.transform = .identity
                        host.alpha = 1.0
                        self.maskLayer?.frame = resetMF
                    } completion: { finished in
                        if finished && !self.isDismissing {
                            host.layer.mask = nil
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
        Coordinator(onDismiss: onDismiss)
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
        context.coordinator.onDismiss = onDismiss
    }

    static func dismantleUIView(_ uiView: InstallerView, coordinator: Coordinator) {
        coordinator.detach()
    }
}

/// One single continuous live-blurred extension of the current movie/series poster
/// extending seamlessly from -190pt ABOVE the screen top bezel down to +55pt (Dynamic Island bottom only, v1.13.5) , heavy blur; fade-to-black only in bleed above top border (v1.13.6).
/// - Uses the actual live poster (never a stale snapshot from a previous movie!)
/// - One single blur inside vs outside the top border (zero double-alpha seam, zero pop on drag/release)
/// - Rides natively inside the modal hostView so it dissolves inside the exact same unified circular mask.
struct KinoExtendedTopPosterBlur: View {
    let posterUrl: String
    let fallbackUrl: String

    var body: some View {
        GeometryReader { geo in
            KinoCachedImage(
                urlString: posterUrl,
                fallbackUrlString: fallbackUrl
            )
            .id(posterUrl + "|" + fallbackUrl)
            .frame(width: geo.size.width + 104, height: 500, alignment: .top)
            .blur(radius: 38, opaque: true)
            .frame(width: geo.size.width, height: 428, alignment: .top)
            .clipped()
            .mask(
                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0.0),
                        .init(color: .white.opacity(0.24), location: 0.18),
                        .init(color: .white.opacity(0.62), location: 0.40),
                        .init(color: .white.opacity(0.90), location: 0.58),
                        .init(color: .white, location: 0.70),
                        .init(color: .white, location: 0.84),
                        .init(color: .white.opacity(0.38), location: 0.94),
                        .init(color: .clear, location: 1.0)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
            .offset(y: -300)
        }
        .frame(height: 128)
        .ignoresSafeArea(edges: .top)
        .allowsHitTesting(false)
    }
}

/// Unified 300pt tall outward obsidian top bleed for every swipe-back modal panel
/// (Settings, Archives, Collections/Franchise, See All Grid) so zero top edge ever shows on pull-down.
struct KinoExtendedObsidianTopBleed: View {
    var body: some View {
        GeometryReader { geo in
            LinearGradient(
                stops: [
                    .init(color: .clear, location: 0.0),
                    .init(color: Color(red: 0.03, green: 0.035, blue: 0.05).opacity(0.26), location: 0.22),
                    .init(color: Color(red: 0.03, green: 0.035, blue: 0.05).opacity(0.64), location: 0.48),
                    .init(color: Color(red: 0.03, green: 0.035, blue: 0.05).opacity(0.92), location: 0.72),
                    .init(color: Color(red: 0.03, green: 0.035, blue: 0.05), location: 0.86),
                    .init(color: .clear, location: 1.0)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .frame(width: geo.size.width, height: 348)
            .offset(y: -300)
        }
        .frame(height: 48)
        .ignoresSafeArea(edges: .top)
        .allowsHitTesting(false)
    }
}

struct KinoBlurBleedDismissModifier: ViewModifier {
    var showGrabber: Bool = false
    @Environment(\.dismiss) private var dismiss

    func body(content: Content) -> some View {
        content
            .background(
                KinoNativeModalPanDismissBridge {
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
    func kinoBlurBleedDismiss(showGrabber: Bool = false) -> some View {
        modifier(KinoBlurBleedDismissModifier(showGrabber: showGrabber))
    }
}
