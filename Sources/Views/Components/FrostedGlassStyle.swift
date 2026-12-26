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

/// Pre-rendered single-texture 128x256 cosine-feathered alpha mask (cached once).
/// Zero per-frame mask recomputation, zero hard edges on all 4 sides & corners, locked 120fps.
enum KinoSoftBleedMaskFactory {
    static let sharedUIImage: UIImage = {
        let w = 160
        let h = 320
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        // True circular / super-rounded oval radial vignette (L2.4 norm):
        // Solid opaque core inside r <= 0.54, smooth quintic radial fade to 0.0 at r == 1.0.
        // Never collapses into a hard rectangular box when pulled down!
        let innerR: Float = 0.54
        let pNorm: Float = 2.4

        for y in 0..<h {
            let ny = ((Float(y) + 0.5) / Float(h)) * 2.0 - 1.0
            let py = powf(fabsf(ny), pNorm)
            for x in 0..<w {
                let nx = ((Float(x) + 0.5) / Float(w)) * 2.0 - 1.0
                let d = powf(powf(fabsf(nx), pNorm) + py, 1.0 / pNorm)
                let alphaF: Float
                if d <= innerR {
                    alphaF = 1.0
                } else if d >= 1.0 {
                    alphaF = 0.0
                } else {
                    let t = 1.0 - (d - innerR) / (1.0 - innerR)
                    // Quintic smootherstep for buttery circular dissolve
                    alphaF = t * t * t * (t * (t * 6.0 - 15.0) + 10.0)
                }
                let a = UInt8(max(0, min(255, Int((alphaF * 255.0).rounded()))))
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

    private static let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    /// Generates a lightweight, pre-blurred outward top bleed-out texture from the top strip of a modal.
    /// Positioned outside the window top edge (`y = -bleedHeight...overlapHeight`) behind the modal so:
    /// - At rest (`dy = 0`) it sits completely off-screen / behind the opaque modal (100% crisp normal UI).
    /// - From the very first 1px of pull-down it glides seamlessly into view from outside the top bezel,
    ///   eliminating any hard horizontal seam before handing off to the circular/oval radial dissolve.
    static func makeOutwardTopBleedImage(
        from host: UIView,
        bleedHeight: CGFloat = 84,
        overlapHeight: CGFloat = 66
    ) -> UIImage? {
        let w = host.bounds.width
        let sampleTopY: CGFloat = 56
        let sampleH: CGFloat = 88
        guard w > 16, host.bounds.height > (sampleTopY + sampleH) else { return nil }
        let totalH = bleedHeight + overlapHeight

        // Capture the 100% opaque artwork/header strip right below Dynamic Island (y = 56..144)
        // so the top-cut mask on content (y = 0..62) never leaks transparency into the sample
        let sampleFormat = UIGraphicsImageRendererFormat()
        sampleFormat.scale = 0.25
        sampleFormat.opaque = true
        let sampleRenderer = UIGraphicsImageRenderer(
            size: CGSize(width: w, height: sampleH),
            format: sampleFormat
        )
        let opaqueStrip = sampleRenderer.image { _ in
            let shifted = CGRect(
                x: 0,
                y: -sampleTopY,
                width: host.bounds.width,
                height: host.bounds.height
            )
            host.drawHierarchy(in: shifted, afterScreenUpdates: false)
        }

        let combinedFormat = UIGraphicsImageRendererFormat()
        combinedFormat.scale = 0.25
        combinedFormat.opaque = true
        let combinedRenderer = UIGraphicsImageRenderer(
            size: CGSize(width: w, height: totalH),
            format: combinedFormat
        )
        let combined = combinedRenderer.image { ctx in
            let cg = ctx.cgContext
            // Top bleedHeight (y: 0..bleedHeight -> off-screen -84..0): mirrored upward
            cg.saveGState()
            cg.clip(to: CGRect(x: 0, y: 0, width: w, height: bleedHeight))
            cg.translateBy(x: 0, y: bleedHeight)
            cg.scaleBy(x: 1, y: -1)
            opaqueStrip.draw(in: CGRect(x: 0, y: 0, width: w, height: sampleH))
            cg.restoreGState()

            // Bottom overlapHeight (y: bleedHeight..totalH -> on-screen 0..+66): seamless continuation down to Dynamic Island
            cg.saveGState()
            cg.clip(to: CGRect(x: 0, y: bleedHeight, width: w, height: overlapHeight))
            opaqueStrip.draw(in: CGRect(x: 0, y: bleedHeight, width: w, height: sampleH))
            cg.restoreGState()
        }

        guard let combinedCG = combined.cgImage else { return nil }
        let ciInput = CIImage(cgImage: combinedCG)
        let clamped = ciInput.clampedToExtent()
        guard let blurFilter = CIFilter(name: "CIGaussianBlur") else { return nil }
        blurFilter.setValue(clamped, forKey: kCIInputImageKey)
        blurFilter.setValue(11.0, forKey: kCIInputRadiusKey)
        guard let blurredCI = blurFilter.outputImage?.cropped(to: ciInput.extent),
              let blurredCG = ciContext.createCGImage(blurredCI, from: ciInput.extent) else {
            return nil
        }

        let pw = blurredCG.width
        let ph = blurredCG.height
        guard pw > 0, ph > 0 else { return nil }

        var pixels = [UInt8](repeating: 0, count: pw * ph * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        guard let bmpCtx = CGContext(
            data: &pixels,
            width: pw,
            height: ph,
            bitsPerComponent: 8,
            bytesPerRow: pw * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo.rawValue
        ) else { return nil }

        bmpCtx.draw(blurredCG, in: CGRect(x: 0, y: 0, width: pw, height: ph))

        // Complementary to the top-cut content mask (content is 0% at y=0..18, 0->1 at y=18..64):
        // - Off-screen (-84..-8pt): smooth outward bleed-out (0 -> 1)
        // - Top zone (-8..+24pt): 100% opaque blur (zero overlap with cut content -> zero 0.80 vs 0.96 step at y=0!)
        // - Dynamic Island transition (+24..+66pt): smooth complementary cross-fade (1 -> 0) into crisp content
        let bleedRampEnd = max(1.0, bleedHeight - 8.0)
        let overlapFadeStart = bleedHeight + 24.0
        let overlapFadeSpan = max(1.0, overlapHeight - 24.0)

        for y in 0..<ph {
            let vPt = (CGFloat(y) + 0.5) / CGFloat(ph) * totalH
            let vy: CGFloat
            if vPt < bleedRampEnd {
                let t = max(0, min(1, vPt / bleedRampEnd))
                vy = t * t * t * (t * (t * 6.0 - 15.0) + 10.0)
            } else if vPt > overlapFadeStart {
                let t = max(0, min(1, 1.0 - (vPt - overlapFadeStart) / overlapFadeSpan))
                vy = t * t * t * (t * (t * 6.0 - 15.0) + 10.0)
            } else {
                vy = 1.0
            }

            for x in 0..<pw {
                let a = vy
                let off = (y * pw + x) * 4
                pixels[off] = UInt8(max(0, min(255, Int((CGFloat(pixels[off]) * a).rounded()))))
                pixels[off + 1] = UInt8(max(0, min(255, Int((CGFloat(pixels[off + 1]) * a).rounded()))))
                pixels[off + 2] = UInt8(max(0, min(255, Int((CGFloat(pixels[off + 2]) * a).rounded()))))
                pixels[off + 3] = UInt8(max(0, min(255, Int((CGFloat(pixels[off + 3]) * a).rounded()))))
            }
        }

        guard let outCG = bmpCtx.makeImage() else { return nil }
        return UIImage(cgImage: outCG)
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

    private var maskScale: CGFloat {
        let clamped = min(max(progress, 0), 1)
        if clamped <= 0.16 {
            let t = clamped / 0.16
            let eased = 1.0 - pow(1.0 - t, 2.0)
            return 2.48 - eased * 1.40
        } else {
            let t = (clamped - 0.16) / 0.84
            return max(0.34, 1.08 - t * 0.74)
        }
    }

    var body: some View {
        Image(uiImage: KinoSoftBleedMaskFactory.sharedUIImage)
            .resizable()
            .scaleEffect(maskScale)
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
        private var topBleedContainer: UIView?
        private var topBleedImageView: UIImageView?
        private var bleedMaskLayer: CALayer?
        private var maskLayer: CALayer?
        private var refreshWorkItems: [DispatchWorkItem] = []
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
            target.addGestureRecognizer(panGesture)
            hostView = target
            ensureBackdrop(behind: target)
            schedulePermanentTopBleedRefresh(for: target)
        }

        private func schedulePermanentTopBleedRefresh(for target: UIView) {
            refreshWorkItems.forEach { $0.cancel() }
            refreshWorkItems.removeAll()
            for delay in [0.05, 0.35, 0.85] {
                let item = DispatchWorkItem { [weak self, weak target] in
                    guard let self, let target, !self.isDismissing, target.transform == .identity else { return }
                    self.installOrUpdateTopBleed(above: target, attachCircularMask: false)
                }
                refreshWorkItems.append(item)
                DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
            }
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
            refreshWorkItems.forEach { $0.cancel() }
            refreshWorkItems.removeAll()
            topBleedContainer?.layer.mask = nil
            topBleedContainer?.removeFromSuperview()
            topBleedContainer = nil
            topBleedImageView = nil
            bleedMaskLayer = nil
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

        private func installOrUpdateTopBleed(above target: UIView, attachCircularMask: Bool) {
            guard let parent = target.superview, target.bounds.width > 16 else { return }
            let bleedH: CGFloat = 84
            let overlapH: CGFloat = 66

            let wasHidden = topBleedContainer?.isHidden ?? false
            topBleedContainer?.isHidden = true
            let bleedImg = KinoSoftBleedMaskFactory.makeOutwardTopBleedImage(
                from: target,
                bleedHeight: bleedH,
                overlapHeight: overlapH
            )
            topBleedContainer?.isHidden = wasHidden
            guard let bleedImg else { return }

            if let existing = topBleedContainer, let imgView = topBleedImageView {
                existing.frame = target.frame
                imgView.image = bleedImg
                imgView.frame = CGRect(x: 0, y: -bleedH, width: target.bounds.width, height: bleedH + overlapH)
                if existing.superview !== parent {
                    parent.insertSubview(existing, aboveSubview: target)
                }
            } else {
                // Same frame & center as target so applying target.transform stays 100% pixel-locked with zero drift
                let wrapper = UIView(frame: target.frame)
                wrapper.backgroundColor = .clear
                wrapper.clipsToBounds = false
                wrapper.isUserInteractionEnabled = false

                let imgView = UIImageView(image: bleedImg)
                imgView.frame = CGRect(x: 0, y: -bleedH, width: target.bounds.width, height: bleedH + overlapH)
                imgView.contentMode = .scaleToFill
                imgView.isUserInteractionEnabled = false
                wrapper.addSubview(imgView)

                parent.insertSubview(wrapper, aboveSubview: target)
                topBleedContainer = wrapper
                topBleedImageView = imgView
            }

            if attachCircularMask, let wrapper = topBleedContainer {
                let bMask = bleedMaskLayer ?? {
                    let m = CALayer()
                    m.contents = KinoSoftBleedMaskFactory.sharedCGImage
                    m.contentsGravity = .resize
                    return m
                }()
                bMask.frame = maskFrame(for: target.bounds, pullDistance: 0)
                wrapper.layer.mask = bMask
                bleedMaskLayer = bMask
            }
        }

        private func maskFrame(for bounds: CGRect, pullDistance: CGFloat) -> CGRect {
            // 0pt: oval mask expanded outside bounds (scale 2.48 -> 100% solid screen, zero rest bleed)
            // 0..60pt: glides smoothly from outside into top/corners (blending seamlessly into outward topBleedContainer)
            // 60..380pt: continuously shrinks inward as a soft circular/oval vignette toward center
            let p = min(max(pullDistance / 380.0, 0), 1)
            let scale: CGFloat
            if p <= 0.16 {
                let t = p / 0.16
                let eased = 1.0 - pow(1.0 - t, 2.4)
                scale = 2.48 - eased * 1.42
            } else {
                let t = (p - 0.16) / 0.84
                scale = max(0.34, 1.06 - t * 0.72)
            }
            let insetFactor = (1.0 - scale) * 0.5
            return bounds.insetBy(dx: bounds.width * insetFactor, dy: bounds.height * insetFactor)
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
                if topBleedContainer == nil {
                    installOrUpdateTopBleed(above: host, attachCircularMask: true)
                } else if let wrapper = topBleedContainer {
                    let bMask = bleedMaskLayer ?? {
                        let m = CALayer()
                        m.contents = KinoSoftBleedMaskFactory.sharedCGImage
                        m.contentsGravity = .resize
                        return m
                    }()
                    wrapper.layer.mask = bMask
                    bleedMaskLayer = bMask
                }
                let initMaskFrame = maskFrame(for: host.bounds, pullDistance: 0)
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                let ml = ensureMaskLayer(on: host)
                ml.frame = initMaskFrame
                bleedMaskLayer?.frame = initMaskFrame
                topBleedContainer?.transform = .identity
                topBleedContainer?.alpha = 1.0
                backdropContainer?.alpha = 1.0
                CATransaction.commit()

            case .changed:
                let ty = max(0, rawY - startTranslationY)
                let progress = min(max(ty / 260.0, 0), 1)
                let scale = max(0.88, 1.0 - (ty / 1350.0))
                let contentAlpha = max(0.35, 1.0 - progress * 0.60)

                let xform = CGAffineTransform(translationX: 0, y: ty).scaledBy(x: scale, y: scale)
                let mf = maskFrame(for: host.bounds, pullDistance: ty)

                CATransaction.begin()
                CATransaction.setDisableActions(true)
                host.transform = xform
                host.alpha = contentAlpha
                topBleedContainer?.transform = xform
                topBleedContainer?.alpha = contentAlpha
                let ml = ensureMaskLayer(on: host)
                ml.frame = mf
                bleedMaskLayer?.frame = mf
                // Backdrop stays 100% statically blurred during drag — zero GPU blur kernel stutter
                CATransaction.commit()

            case .ended, .cancelled, .failed:
                let ty = max(0, rawY - startTranslationY)
                startTranslationY = 0
                if pan.state == .ended && (ty > 78 || (ty > 28 && vy > 520)) {
                    isDismissing = true
                    impactHaptic.impactOccurred()
                    let dropY = max(host.bounds.height * 0.42, ty + 140)
                    let dropXform = CGAffineTransform(translationX: 0, y: dropY).scaledBy(x: 0.84, y: 0.84)
                    UIView.animate(
                        withDuration: 0.34,
                        delay: 0,
                        options: [.curveEaseOut, .beginFromCurrentState]
                    ) {
                        host.transform = dropXform
                        host.alpha = 0.0
                        self.topBleedContainer?.transform = dropXform
                        self.topBleedContainer?.alpha = 0.0
                    }
                    // 2x slower, silky smooth unblur into the crisp previous page ONLY on release
                    UIView.animate(
                        withDuration: 0.60,
                        delay: 0,
                        options: [.curveEaseInOut, .beginFromCurrentState]
                    ) {
                        self.backdropContainer?.alpha = 0.0
                    } completion: { _ in
                        self.topBleedContainer?.layer.mask = nil
                        self.topBleedContainer?.removeFromSuperview()
                        self.topBleedContainer = nil
                        self.bleedMaskLayer = nil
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
                        self.topBleedContainer?.transform = .identity
                        self.topBleedContainer?.alpha = 1.0
                        self.maskLayer?.frame = resetMF
                        self.bleedMaskLayer?.frame = resetMF
                    } completion: { finished in
                        if finished && !self.isDismissing {
                            host.layer.mask = nil
                            self.topBleedContainer?.layer.mask = nil
                            self.bleedMaskLayer = nil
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

struct KinoBlurBleedDismissModifier: ViewModifier {
    var showGrabber: Bool = false
    @Environment(\.dismiss) private var dismiss

    func body(content: Content) -> some View {
        content
            .mask {
                // Softly cuts crisp window above Dynamic Island (0..18pt = 0%, 18..64pt = 0->100%)
                // so the permanent blurred top bleed (-84..+66pt) takes over cleanly with ZERO y=0 seam
                VStack(spacing: 0) {
                    LinearGradient(
                        stops: [
                            .init(color: .clear, location: 0.0),
                            .init(color: .clear, location: 0.28),
                            .init(color: .white.opacity(0.55), location: 0.68),
                            .init(color: .white, location: 1.0)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: 64)
                    Rectangle().fill(.white)
                }
                .ignoresSafeArea()
            }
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
