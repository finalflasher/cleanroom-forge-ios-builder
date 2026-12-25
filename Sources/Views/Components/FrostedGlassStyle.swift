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

// MARK: - Unified App-Wide Blur-Bleed Swipe-Down Dismiss (120fps GPU Soft-Edge Bleed + Background Unblur)

struct SoftBleedEdgeMask: View {
    var progress: CGFloat

    var body: some View {
        let clamped = min(max(progress, 0), 1)
        let edgeFrac = clamped * 0.22
        let sideFrac = clamped * 0.16
        let edgeAlpha = max(0.0, 1.0 - Double(min(1.0, clamped * 4.0)))

        ZStack {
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
            .blendMode(.destinationIn)
        }
        .compositingGroup()
        .ignoresSafeArea()
    }
}

struct KinoBlurBleedDismissModifier: ViewModifier {
    var showGrabber: Bool = false
    @Environment(\.dismiss) private var dismiss
    @State private var dragOffset: CGFloat = 0
    @State private var isDraggingDown: Bool = false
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
                .scrollDisabled(isDraggingDown)
                .mask {
                    SoftBleedEdgeMask(progress: progress)
                }
                .opacity(bleedOpacity)
                .scaleEffect(max(0.89, 1.0 - (dragOffset / 1350.0)))
                .offset(y: dragOffset)
        }
        .ignoresSafeArea()
        .presentationBackground(.clear)
        .simultaneousGesture(
            DragGesture(minimumDistance: 14, coordinateSpace: .global)
                .onChanged { value in
                    if !isDraggingDown {
                        guard value.startLocation.y < UIScreen.main.bounds.height * 0.58,
                              value.translation.height > 10,
                              abs(value.translation.height) > abs(value.translation.width) * 1.35 else {
                            return
                        }
                        isDraggingDown = true
                    }
                    dragOffset = max(0, value.translation.height)
                }
                .onEnded { value in
                    guard isDraggingDown else { return }
                    isDraggingDown = false
                    if dragOffset > 72 || value.predictedEndTranslation.height > 140 {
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
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                            dragOffset = 0
                        }
                    }
                }
        )
    }
}

extension View {
    func kinoBlurBleedDismiss(showGrabber: Bool = false) -> some View {
        modifier(KinoBlurBleedDismissModifier(showGrabber: showGrabber))
    }
}
