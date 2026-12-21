import SwiftUI

/// Subtle Apple Pro dark ambient backdrop so native `.ultraThinMaterial` frosted glass
/// refracts genuine luminous depth without flashy colors.
struct AppleAmbientBackground: View {
    var body: some View {
        ZStack {
            Color(red: 0.035, green: 0.038, blue: 0.052)
            RadialGradient(
                colors: [Color(red: 0.14, green: 0.18, blue: 0.28).opacity(0.55), .clear],
                center: .topLeading,
                startRadius: 20,
                endRadius: 420
            )
            RadialGradient(
                colors: [Color(red: 0.10, green: 0.14, blue: 0.22).opacity(0.42), .clear],
                center: .bottomTrailing,
                startRadius: 30,
                endRadius: 460
            )
        }
        .ignoresSafeArea()
    }
}

struct AppleFrostedCardModifier: ViewModifier {
    var cornerRadius: CGFloat = 22
    var padding: CGFloat = 16
    var highlightBorder: Color? = nil

    func body(content: Content) -> some View {
        content
            .padding(padding)
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(.ultraThinMaterial)
                    .shadow(color: .black.opacity(0.28), radius: 14, y: 6)
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .stroke(
                        highlightBorder.map { LinearGradient(colors: [$0, $0.opacity(0.35)], startPoint: .topLeading, endPoint: .bottomTrailing) }
                            ?? LinearGradient(
                                colors: [Color.white.opacity(0.24), Color.white.opacity(0.06)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                        lineWidth: 0.6
                    )
            )
    }
}

struct AppleGlassDivider: View {
    var body: some View {
        Rectangle()
            .fill(Color.white.opacity(0.09))
            .frame(height: 0.5)
    }
}

extension View {
    func appleFrostedCard(cornerRadius: CGFloat = 22, padding: CGFloat = 16, highlightBorder: Color? = nil) -> some View {
        modifier(AppleFrostedCardModifier(cornerRadius: cornerRadius, padding: padding, highlightBorder: highlightBorder))
    }
}
