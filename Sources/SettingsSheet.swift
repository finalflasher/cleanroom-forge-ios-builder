import SwiftUI

struct SettingsSheet: View {
    @ObservedObject var controller: FluxaController
    @Environment(\.dismiss) private var dismiss
    @State private var copiedLogs = false

    private var uiS: CGFloat { CGFloat(controller.uiScale) }
    private var txtS: CGFloat { CGFloat(controller.textScale) }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16 * uiS) {
                    glassSection(title: "DISPLAY & TYPOGRAPHY", footer: "Drag sliders to scale UI and text live.") {
                        VStack(alignment: .leading, spacing: 6 * uiS) {
                            HStack {
                                Label("UI Scale", systemImage: "aspectratio")
                                    .font(.system(size: 14 * txtS, weight: .medium, design: .rounded))
                                    .foregroundStyle(.white)
                                Spacer()
                                Text("\(Int((controller.uiScale * 100).rounded()))%")
                                    .font(.system(size: 13 * txtS, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(.white.opacity(0.75))
                            }
                            Slider(value: $controller.uiScale, in: 0.80...1.25).tint(.white)
                        }

                        glassDivider

                        VStack(alignment: .leading, spacing: 6 * uiS) {
                            HStack {
                                Label("Text Size", systemImage: "textformat.size")
                                    .font(.system(size: 14 * txtS, weight: .medium, design: .rounded))
                                    .foregroundStyle(.white)
                                Spacer()
                                Text("\(Int((controller.textScale * 100).rounded()))%")
                                    .font(.system(size: 13 * txtS, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(.white.opacity(0.75))
                            }
                            Slider(value: $controller.textScale, in: 0.80...1.35).tint(.white)
                        }

                        if abs(controller.uiScale - 1.0) > 0.005 || abs(controller.textScale - 1.0) > 0.005 {
                            glassDivider
                            Button("Reset Scale to 100%") {
                                withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                                    controller.uiScale = 1.0
                                    controller.textScale = 1.0
                                }
                            }
                            .font(.system(size: 13 * txtS, weight: .semibold, design: .rounded))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8 * uiS)
                            .background(Capsule().fill(Color.white.opacity(0.12)))
                        }
                    }

                    glassSection(title: "DIAGNOSTICS & LOGS", footer: "Copies iPhone RAM, thermal state, Core ML models, video analysis, and render telemetry.") {
                        Button {
                            Task {
                                _ = await controller.copyFullDiagnosticsLog()
                                copiedLogs = true
                                try? await Task.sleep(nanoseconds: 2_200_000_000)
                                copiedLogs = false
                            }
                        } label: {
                            HStack(spacing: 8 * uiS) {
                                Image(systemName: copiedLogs ? "checkmark.circle.fill" : "doc.on.clipboard.fill")
                                Text(copiedLogs ? "Logs Copied" : "Copy Full Diagnostics Log")
                                    .font(.system(size: 13.5 * txtS, weight: .semibold, design: .rounded))
                            }
                            .foregroundStyle(copiedLogs ? .white : .black)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10 * uiS)
                            .background(Capsule().fill(copiedLogs ? Color.green.opacity(0.85) : Color.white))
                        }
                    }

                    glassSection(title: "ABOUT") {
                        HStack {
                            Text("Version")
                                .font(.system(size: 14 * txtS, weight: .medium, design: .rounded))
                                .foregroundStyle(.white)
                            Spacer()
                            Text("Fluxa \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?") (\(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"))")
                                .font(.system(size: 13 * txtS, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.6))
                        }
                    }
                }
                .padding(.horizontal, 16 * uiS)
                .padding(.top, 8 * uiS)
                .padding(.bottom, 24 * uiS)
            }
            .scrollContentBackground(.hidden)
            .background(Color.clear)
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.ultraThinMaterial, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .font(.system(size: 14 * txtS, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white)
                }
            }
        }
        .preferredColorScheme(.dark)
        .presentationBackground(.ultraThinMaterial)
        .presentationCornerRadius(28)
        .presentationDetents([.large, .medium])
        .presentationDragIndicator(.visible)
    }

    @ViewBuilder
    private func glassSection<Content: View>(title: String, footer: String? = nil, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 7 * uiS) {
            Text(title)
                .font(.system(size: 11 * txtS, weight: .semibold, design: .rounded))
                .foregroundStyle(.white.opacity(0.52))
                .tracking(0.6)
                .padding(.horizontal, 6 * uiS)

            VStack(alignment: .leading, spacing: 11 * uiS) {
                content()
            }
            .padding(14 * uiS)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 20 * uiS, style: .continuous).fill(.ultraThinMaterial))
            .overlay(RoundedRectangle(cornerRadius: 20 * uiS, style: .continuous).stroke(Color.white.opacity(0.16), lineWidth: 0.75))

            if let footer = footer, !footer.isEmpty {
                Text(footer)
                    .font(.system(size: 11.5 * txtS, design: .rounded))
                    .foregroundStyle(.white.opacity(0.45))
                    .padding(.horizontal, 6 * uiS)
            }
        }
    }

    private var glassDivider: some View {
        Rectangle().fill(Color.white.opacity(0.09)).frame(height: 0.6)
    }
}
