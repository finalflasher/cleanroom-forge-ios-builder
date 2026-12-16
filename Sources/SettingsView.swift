import SwiftUI
import UserNotifications

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var jobManager = StitchJobManager.shared
    @State private var rawCount: Int = 0
    @State private var rawTotalMB: Double = 0
    @State private var showClearConfirm = false

    private var customColorBinding: Binding<Color> {
        Binding(
            get: { ThemeColorHelper.color(fromHex: settings.customAccentHex) },
            set: { newColor in
                settings.customAccentHex = ThemeColorHelper.hex(from: newColor)
                settings.themePreset = .custom
            }
        )
    }

    var body: some View {
        NavigationStack {
            ZStack {
                settings.surfaceBackground.ignoresSafeArea()

                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        appearanceSection
                        smartCaptureSection
                        hudSection
                        processingSection
                        engineSection
                        rawLabSection
                        footerView
                    }
                    .padding(16)
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .fontWeight(.semibold)
                        .foregroundStyle(settings.accentColor)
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
                    RawSessionStore.listSessions().forEach { RawSessionStore.deleteSession($0) }
                    refreshRawStats()
                }
                Button("Cancel", role: .cancel) {}
            }
        }
        .preferredColorScheme(settings.preferredColorScheme)
    }

    // MARK: - Appearance & Color Theme Presets
    private var appearanceSection: some View {
        let cols = [
            GridItem(.flexible(), spacing: 10),
            GridItem(.flexible(), spacing: 10),
            GridItem(.flexible(), spacing: 10),
            GridItem(.flexible(), spacing: 10)
        ]

        return VStack(alignment: .leading, spacing: 10) {
            Text("APPEARANCE & COLOR THEME")
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundStyle(settings.secondaryText)
                .padding(.horizontal, 4)

            VStack(alignment: .leading, spacing: 14) {
                LazyVGrid(columns: cols, spacing: 10) {
                    ForEach(ThemePreset.allCases) { preset in
                        let isSelected = settings.themePreset == preset
                        let displaySwatch: Color = (preset == .custom)
                            ? ThemeColorHelper.color(fromHex: settings.customAccentHex)
                            : preset.swatchColor

                        Button {
                            settings.themePreset = preset
                        } label: {
                            VStack(spacing: 6) {
                                ZStack {
                                    if preset == .system {
                                        Circle()
                                            .fill(
                                                AngularGradient(
                                                    colors: [.blue, .purple, .pink, .orange, .yellow, .green, .blue],
                                                    center: .center
                                                )
                                            )
                                            .frame(width: 30, height: 30)
                                    } else {
                                        Circle()
                                            .fill(displaySwatch)
                                            .frame(width: 30, height: 30)
                                    }

                                    if isSelected {
                                        Image(systemName: "checkmark")
                                            .font(.system(size: 12, weight: .bold))
                                            .foregroundStyle(preset.needsDarkForeground ? .black : .white)
                                    }
                                }
                                .overlay(
                                    Circle()
                                        .stroke(isSelected ? settings.primaryText : Color.clear, lineWidth: 2)
                                        .padding(-3)
                                )

                                Text(preset.title)
                                    .font(.system(size: 10, weight: isSelected ? .bold : .medium))
                                    .foregroundStyle(isSelected ? settings.primaryText : settings.secondaryText)
                                    .lineLimit(1)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                        }
                        .buttonStyle(.plain)
                    }
                }

                if settings.themePreset == .custom {
                    Divider().overlay(settings.dividerColor)
                    ColorPicker("Match Wallpaper / Custom Accent", selection: customColorBinding, supportsOpacity: false)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(settings.primaryText)
                }

                Divider().overlay(settings.dividerColor)

                VStack(alignment: .leading, spacing: 6) {
                    Text("App Surface")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(settings.primaryText)
                    Picker("Surface", selection: Binding(
                        get: { settings.surfaceTheme },
                        set: { newVal in
                            withAnimation(.easeInOut(duration: 0.2)) {
                                settings.surfaceTheme = newVal
                            }
                        }
                    )) {
                        ForEach(SurfaceTheme.allCases) { s in
                            Text(s.rawValue).tag(s)
                        }
                    }
                    .pickerStyle(.segmented)
                    Text("Choose System to automatically follow iOS Light/Dark & Wallpaper theme")
                        .font(.caption2)
                        .foregroundStyle(settings.secondaryText)
                }
            }
            .padding(14)
            .background(settings.cardBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
    }

    private var smartCaptureSection: some View {
        let tierText = settings.qualityTierLabel.uppercased()
        return VStack(alignment: .leading, spacing: 10) {
            Text("SMART CAPTURE & NIGHT FUSION")
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundStyle(settings.secondaryText)
                .padding(.horizontal, 4)

            VStack(spacing: 0) {
                Toggle(isOn: $settings.adaptiveNightFusion) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Adaptive Multi-Frame Fusion")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(settings.primaryText)
                        Text("Auto-blends multiple frames like Night Mode when held still; switches to fast shutter automatically if shaking")
                            .font(.caption)
                            .foregroundStyle(settings.secondaryText)
                    }
                }
                .tint(settings.accentColor)
                .padding(14)

                Divider().overlay(settings.dividerColor)

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Capture Quality & Stillness Wait")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(settings.primaryText)
                        Spacer()
                        Text(tierText)
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundStyle(settings.accentForeground)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(settings.accentColor, in: Capsule())
                    }

                    Slider(value: $settings.captureQuality, in: 0.0...1.0, step: 0.05)
                        .tint(settings.accentColor)

                    HStack {
                        Text("Fast (1–2×)")
                        Spacer()
                        Text("Balanced (3×)")
                        Spacer()
                        Text("Max Detail (4×)")
                    }
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(settings.secondaryText)
                }
                .padding(14)
            }
            .background(settings.cardBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
    }

    private var hudSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("VIEWFINDER HUD")
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundStyle(settings.secondaryText)
                .padding(.horizontal, 4)

            VStack(spacing: 0) {
                Toggle(isOn: $settings.showTelemetryPill) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Top Telemetry Pill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(settings.primaryText)
                        Text("Show shutter speed, FPS & stability pill under Dynamic Island (turn off for ultra-clean viewfinder)")
                            .font(.caption)
                            .foregroundStyle(settings.secondaryText)
                    }
                }
                .tint(settings.accentColor)
                .padding(14)

                if settings.showTelemetryPill {
                    Divider().overlay(settings.dividerColor)

                    Toggle(isOn: $settings.showStabilityGraph) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Live Stability Graph")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(settings.primaryText)
                            Text("Color-coded mini shake graph (Green = Still, Amber = Moving, Red = Shaky)")
                                .font(.caption)
                                .foregroundStyle(settings.secondaryText)
                        }
                    }
                    .tint(settings.accentColor)
                    .padding(14)

                    if settings.showStabilityGraph {
                        Divider().overlay(settings.dividerColor)

                        VStack(alignment: .leading, spacing: 6) {
                            Text("Stability Graph Style")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(settings.primaryText)
                            Picker("Graph Style", selection: Binding(
                                get: { settings.stabilityGraphStyle },
                                set: { settings.stabilityGraphStyle = $0 }
                            )) {
                                ForEach(StabilityGraphStyle.allCases) { st in
                                    Text(st.rawValue).tag(st)
                                }
                            }
                            .pickerStyle(.segmented)
                        }
                        .padding(14)
                    }
                }

                Divider().overlay(settings.dividerColor)

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Guide Overlay Size")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(settings.primaryText)
                        Spacer()
                        Text(String(format: "%.1f×", settings.overlayScale))
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundStyle(settings.accentForeground)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(settings.accentColor, in: Capsule())
                    }

                    Slider(value: $settings.overlayScale, in: 0.6...2.5, step: 0.1)
                        .tint(settings.accentColor)

                    HStack {
                        Text("Small (0.6×)")
                        Spacer()
                        Text("2× Default")
                        Spacer()
                        Text("Max (2.5×)")
                    }
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(settings.secondaryText)
                }
                .padding(14)

                Divider().overlay(settings.dividerColor)

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Top Controls Panel Size")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(settings.primaryText)
                        Spacer()
                        Text(String(format: "%.1f×", settings.controlBarScale))
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundStyle(settings.accentForeground)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(settings.accentColor, in: Capsule())
                    }

                    Slider(value: $settings.controlBarScale, in: 0.8...2.0, step: 0.1)
                        .tint(settings.accentColor)

                    HStack {
                        Text("Compact (0.8×)")
                        Spacer()
                        Text("Medium (1.3×)")
                        Spacer()
                        Text("2× Large")
                    }
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(settings.secondaryText)
                }
                .padding(14)
            }
            .background(settings.cardBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
    }

    private var processingSection: some View {
        let liveSupported = StitchJobManager.shared.areLiveActivitiesSupported
        return VStack(alignment: .leading, spacing: 10) {
            Text("PROCESSING & DYNAMIC ISLAND")
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundStyle(settings.secondaryText)
                .padding(.horizontal, 4)

            VStack(spacing: 0) {
                Toggle(isOn: $settings.backgroundProcessing) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Background Stitching")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(settings.primaryText)
                        Text("Runs stitching minimized so you can keep shooting or switch apps immediately")
                            .font(.caption)
                            .foregroundStyle(settings.secondaryText)
                    }
                }
                .tint(settings.accentColor)
                .onChange(of: settings.backgroundProcessing) { _, enabled in
                    if enabled {
                        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
                    }
                }
                .padding(14)

                Divider().overlay(settings.dividerColor)

                VStack(alignment: .leading, spacing: 10) {
                    Toggle(isOn: $settings.dynamicIslandEnabled) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text("Dynamic Island Progress")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(settings.primaryText)
                                Text(liveSupported ? "READY" : "IN-APP PILL")
                                    .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                                    .foregroundStyle(settings.accentForeground)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(settings.accentColor, in: Capsule())
                            }
                            Text(liveSupported
                                 ? "Shows live stitching progress on Dynamic Island & Lock Screen when you swipe home or switch apps"
                                 : "Install standalone via SideStore (keep App Extensions) for system Dynamic Island; LiveContainer blocks extensions")
                                .font(.caption)
                                .foregroundStyle(settings.secondaryText)
                        }
                    }
                    .tint(settings.accentColor)

                    if settings.dynamicIslandEnabled {
                        HStack(spacing: 10) {
                            Button {
                                jobManager.runDynamicIslandTest()
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: "waveform.path.ecg")
                                    Text("Test Dynamic Island (10s)")
                                }
                                .font(.caption.weight(.bold))
                                .foregroundStyle(settings.accentForeground)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(settings.accentColor, in: Capsule())
                            }
                            .buttonStyle(.plain)

                            if !jobManager.liveActivityDiagnostic.isEmpty {
                                Text(jobManager.liveActivityDiagnostic)
                                    .font(.caption2)
                                    .foregroundStyle(settings.secondaryText)
                                    .lineLimit(2)
                            }
                        }
                    }
                }
                .padding(14)

                Divider().overlay(settings.dividerColor)

                Toggle(isOn: $settings.silentShutter) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Silent Shutter")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(settings.primaryText)
                        Text("Mutes camera shutter click during auto-capture")
                            .font(.caption)
                            .foregroundStyle(settings.secondaryText)
                    }
                }
                .tint(settings.accentColor)
                .padding(14)
            }
            .background(settings.cardBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
    }

    private var engineSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("STITCHING ENGINE")
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundStyle(settings.secondaryText)
                .padding(.horizontal, 4)

            HStack(alignment: .top, spacing: 12) {
                Image(systemName: settings.engine.iconName)
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(settings.accentForeground)
                    .frame(width: 36, height: 36)
                    .background(settings.accentColor, in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(settings.engine.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(settings.primaryText)
                        Text(settings.engine.badge)
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                            .foregroundStyle(settings.accentForeground)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(settings.accentColor, in: Capsule())
                    }
                    Text(settings.engine.subtitle)
                        .font(.caption)
                        .foregroundStyle(settings.secondaryText)
                }
                Spacer()
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 19))
                    .foregroundStyle(settings.accentColor)
            }
            .padding(14)
            .background(settings.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(settings.accentColor.opacity(0.65), lineWidth: 1.2)
            )
        }
    }

    private var rawLabSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("RAW DATA LAB")
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundStyle(settings.secondaryText)
                .padding(.horizontal, 4)

            VStack(spacing: 0) {
                Toggle(isOn: $settings.saveRawSessions) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Keep Raw EDR Sequences")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(settings.primaryText)
                        Text("Save captured linear HDR frames so you can re-stitch at 4K or 6K anytime")
                            .font(.caption)
                            .foregroundStyle(settings.secondaryText)
                    }
                }
                .tint(settings.accentColor)
                .padding(14)

                Divider().overlay(settings.dividerColor)

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Stored Raw Sequences")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(settings.primaryText)
                        Text("\(rawCount) session\(rawCount == 1 ? "" : "s") · \(String(format: "%.1f MB", rawTotalMB))")
                            .font(.caption)
                            .foregroundStyle(settings.secondaryText)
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
            .background(settings.cardBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
    }

    private var footerView: some View {
        VStack(spacing: 3) {
            Text("SphereHDR v10.0.0 · Pro Flagship Edition")
                .font(.caption2.monospaced())
                .foregroundStyle(settings.secondaryText.opacity(0.7))
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 4)
    }

    private func refreshRawStats() {
        let sessions = RawSessionStore.listSessions()
        rawCount = sessions.count
        let bytes = sessions.reduce(Int64(0)) { $0 + $1.totalBytes }
        rawTotalMB = Double(bytes) / (1024.0 * 1024.0)
    }
}
