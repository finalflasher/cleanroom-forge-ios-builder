import SwiftUI
import UserNotifications

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var settings = AppSettings.shared
    @State private var rawCount: Int = 0
    @State private var rawTotalMB: Double = 0
    @State private var showClearConfirm = false

    private let accentGold = Color(red: 1.0, green: 0.84, blue: 0.04)

    var body: some View {
        NavigationStack {
            ZStack {
                Color(red: 0.04, green: 0.05, blue: 0.08).ignoresSafeArea()

                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        // Active Engine Summary Card (OpenCV AutoStitch Only)
                        VStack(alignment: .leading, spacing: 10) {
                            Text("STITCHING ENGINE")
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.5))
                                .padding(.horizontal, 4)

                            HStack(alignment: .top, spacing: 12) {
                                Image(systemName: settings.engine.iconName)
                                    .font(.system(size: 18, weight: .medium))
                                    .foregroundStyle(.black)
                                    .frame(width: 36, height: 36)
                                    .background(accentGold, in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 6) {
                                        Text(settings.engine.title)
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(.white)
                                        Text(settings.engine.badge)
                                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                                            .foregroundStyle(.black)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(accentGold, in: Capsule())
                                    }
                                    Text(settings.engine.subtitle)
                                        .font(.caption)
                                        .foregroundStyle(.white.opacity(0.65))
                                }
                                Spacer()
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.system(size: 19))
                                    .foregroundStyle(accentGold)
                            }
                            .padding(14)
                            .background(accentGold.opacity(0.10), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .stroke(accentGold.opacity(0.65), lineWidth: 1.2)
                            )
                        }

                        // Adaptive Night-Mode Multi-Frame Fusion + Quality Slider
                        VStack(alignment: .leading, spacing: 10) {
                            Text("SMART CAPTURE & NIGHT FUSION")
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.5))
                                .padding(.horizontal, 4)

                            VStack(spacing: 0) {
                                Toggle(isOn: $settings.adaptiveNightFusion) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("Adaptive Multi-Frame Fusion")
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(.white)
                                        Text("Auto-blends multiple frames like Night Mode when held still; switches to fast shutter automatically if shaking")
                                            .font(.caption)
                                            .foregroundStyle(.white.opacity(0.6))
                                    }
                                }
                                .tint(accentGold)
                                .padding(14)

                                Divider().overlay(Color.white.opacity(0.08))

                                VStack(alignment: .leading, spacing: 8) {
                                    HStack {
                                        Text("Capture Quality & Stillness Wait")
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(.white)
                                        Spacer()
                                        Text(settings.qualityTierLabel.uppercased())
                                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                                            .foregroundStyle(.black)
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 3)
                                            .background(accentGold, in: Capsule())
                                    }

                                    Slider(value: $settings.captureQuality, in: 0.0...1.0, step: 0.05)
                                        .tint(accentGold)

                                    HStack {
                                        Text("Fast (1–2×)")
                                        Spacer()
                                        Text("Balanced (3×)")
                                        Spacer()
                                        Text("Max Detail (4×)")
                                    }
                                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                                    .foregroundStyle(.white.opacity(0.5))
                                }
                                .padding(14)
                            }
                            .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        }

                        // Background Processing & Silent Shutter
                        VStack(alignment: .leading, spacing: 10) {
                            Text("PROCESSING & CAMERA")
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.5))
                                .padding(.horizontal, 4)

                            VStack(spacing: 0) {
                                Toggle(isOn: $settings.backgroundProcessing) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("Background Stitching")
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(.white)
                                        Text("Runs stitching minimized in a top status pill so you can keep shooting or switch apps immediately")
                                            .font(.caption)
                                            .foregroundStyle(.white.opacity(0.6))
                                    }
                                }
                                .tint(accentGold)
                                .onChange(of: settings.backgroundProcessing) { _, enabled in
                                    if enabled {
                                        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
                                    }
                                }
                                .padding(14)

                                Divider().overlay(Color.white.opacity(0.08))

                                Toggle(isOn: $settings.silentShutter) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("Silent Shutter")
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(.white)
                                        Text("Mutes camera shutter click during auto-capture")
                                            .font(.caption)
                                            .foregroundStyle(.white.opacity(0.6))
                                    }
                                }
                                .tint(accentGold)
                                .padding(14)
                            }
                            .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        }

                        // Raw Data Lab
                        VStack(alignment: .leading, spacing: 10) {
                            Text("RAW DATA LAB")
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.5))
                                .padding(.horizontal, 4)

                            VStack(spacing: 0) {
                                Toggle(isOn: $settings.saveRawSessions) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("Keep Raw EDR Sequences")
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(.white)
                                        Text("Save captured linear HDR frames so you can re-stitch at 4K or 6K anytime")
                                            .font(.caption)
                                            .foregroundStyle(.white.opacity(0.6))
                                    }
                                }
                                .tint(accentGold)
                                .padding(14)

                                Divider().overlay(Color.white.opacity(0.08))

                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("Stored Raw Sequences")
                                            .font(.subheadline.weight(.medium))
                                            .foregroundStyle(.white)
                                        Text("\(rawCount) session\(rawCount == 1 ? "" : "s") · \(String(format: "%.1f MB", rawTotalMB))")
                                            .font(.caption)
                                            .foregroundStyle(.white.opacity(0.55))
                                    }
                                    Spacer()
                                    if rawCount > 0 {
                                        Button("Clear All") {
                                            showClearConfirm = true
                                        }
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.red)
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 6)
                                        .background(Color.red.opacity(0.14), in: Capsule())
                                    }
                                }
                                .padding(14)
                            }
                            .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        }

                        VStack(spacing: 3) {
                            Text("SphereHDR v8.0.0 · OpenCV 5.1 AutoStitch + Night Fusion")
                                .font(.caption2.monospaced())
                                .foregroundStyle(.white.opacity(0.4))
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 4)
                    }
                    .padding(16)
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .fontWeight(.semibold)
                        .foregroundStyle(accentGold)
                }
            }
            .onAppear {
                refreshRawStats()
                if settings.backgroundProcessing {
                    UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
                }
            }
            .confirmationDialog("Delete all saved raw sequences?", isPresented: $showClearConfirm, titleVisibility: .visible) {
                Button("Delete All Raw Data", role: .destructive) {
                    RawSessionStore.deleteAll()
                    refreshRawStats()
                }
                Button("Cancel", role: .cancel) {}
            }
        }
    }

    private func refreshRawStats() {
        let sessions = RawSessionStore.listSessions()
        rawCount = sessions.count
        let bytes = sessions.reduce(Int64(0)) { $0 + $1.totalBytes }
        rawTotalMB = Double(bytes) / (1024.0 * 1024.0)
    }
}
