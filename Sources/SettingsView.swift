import SwiftUI
import UserNotifications

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var jobManager = StitchJobManager.shared
    @State private var rawCount: Int = 0
    @State private var rawTotalMB: Double = 0
    @State private var showClearConfirm = false

    private var tScale: CGFloat { CGFloat(max(0.9, min(1.8, settings.uiTextScale))) }
    private var uScale: CGFloat { CGFloat(max(0.8, min(1.4, settings.uiScale))) }

    var body: some View {
        NavigationStack {
            ZStack {
                settings.surfaceBackground.ignoresSafeArea()

                ScrollView {
                    VStack(alignment: .leading, spacing: 18 * uScale) {
                        VStack(spacing: 0) {
                            NavigationLink {
                                AppearanceSettingsPage()
                            } label: {
                                categoryRow(
                                    icon: "paintpalette.fill",
                                    title: "Appearance",
                                    value: settings.themePreset.title
                                )
                            }
                            .buttonStyle(.plain)

                            Divider().overlay(settings.dividerColor)

                            NavigationLink {
                                CaptureSettingsPage()
                            } label: {
                                categoryRow(
                                    icon: "camera.aperture",
                                    title: "Capture",
                                    value: settings.cameraBrainMode.rawValue
                                )
                            }
                            .buttonStyle(.plain)

                            Divider().overlay(settings.dividerColor)

                            NavigationLink {
                                ViewfinderHUDSettingsPage()
                            } label: {
                                categoryRow(
                                    icon: "viewfinder",
                                    title: "Viewfinder",
                                    value: String(format: "%.1f×", settings.overlayScale)
                                )
                            }
                            .buttonStyle(.plain)

                            Divider().overlay(settings.dividerColor)

                            NavigationLink {
                                ProcessingStorageSettingsPage(
                                    rawCount: $rawCount,
                                    rawTotalMB: $rawTotalMB,
                                    showClearConfirm: $showClearConfirm
                                )
                            } label: {
                                categoryRow(
                                    icon: "cpu",
                                    title: "Processing",
                                    value: rawCount > 0 ? "\(rawCount) Raw" : "Clean"
                                )
                            }
                            .buttonStyle(.plain)
                        }
                        .background(settings.cardBackground, in: RoundedRectangle(cornerRadius: 18 * uScale, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 18 * uScale, style: .continuous).stroke(settings.tonalBorder, lineWidth: 0.9))

                        Text("SphereHDR v11.8.0")
                            .font(.system(size: 12 * tScale, weight: .medium, design: .monospaced))
                            .foregroundStyle(settings.secondaryText.opacity(0.6))
                            .frame(maxWidth: .infinity)
                            .padding(.top, 8)
                    }
                    .padding(16)
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .font(.system(size: 16 * min(1.3, tScale), weight: .semibold))
                        .foregroundStyle(settings.accentColor)
                }
            }
            .onAppear {
                refreshRawStats()
                if settings.backgroundProcessing {
                    UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
                }
            }
            .confirmationDialog("Delete all raw sequences?", isPresented: $showClearConfirm, titleVisibility: .visible) {
                Button("Delete All", role: .destructive) {
                    RawSessionStore.listSessions().forEach { RawSessionStore.deleteSession($0) }
                    refreshRawStats()
                }
                Button("Cancel", role: .cancel) {}
            }
        }
        .tint(settings.accentColor)
        .preferredColorScheme(.dark)
        .animation(.easeInOut(duration: 0.22), value: settings.accentHex)
    }

    private func categoryRow(icon: String, title: String, value: String) -> some View {
        HStack(spacing: 14 * uScale) {
            Image(systemName: icon)
                .font(.system(size: 17 * uScale, weight: .semibold))
                .foregroundStyle(settings.accentForeground)
                .frame(width: 38 * uScale, height: 38 * uScale)
                .background(settings.accentColor, in: RoundedRectangle(cornerRadius: 10 * uScale, style: .continuous))

            Text(title)
                .font(.system(size: 16 * tScale, weight: .semibold))
                .foregroundStyle(settings.primaryText)

            Spacer()

            Text(value)
                .font(.system(size: 13 * tScale, weight: .medium, design: .monospaced))
                .foregroundStyle(settings.secondaryText)

            Image(systemName: "chevron.right")
                .font(.system(size: 13 * uScale, weight: .semibold))
                .foregroundStyle(settings.secondaryText.opacity(0.6))
        }
        .padding(.horizontal, 16 * uScale)
        .padding(.vertical, 15 * uScale)
        .contentShape(Rectangle())
    }

    private func refreshRawStats() {
        let sessions = RawSessionStore.listSessions()
        rawCount = sessions.count
        let bytes = sessions.reduce(Int64(0)) { $0 + $1.totalBytes }
        rawTotalMB = Double(bytes) / (1024.0 * 1024.0)
    }
}

// MARK: - 1. Appearance Sub-Page
private struct AppearanceSettingsPage: View {
    @ObservedObject private var settings = AppSettings.shared

    private var tScale: CGFloat { CGFloat(max(0.9, min(1.8, settings.uiTextScale))) }
    private var uScale: CGFloat { CGFloat(max(0.8, min(1.4, settings.uiScale))) }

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
        let cols = Array(repeating: GridItem(.flexible(), spacing: 10), count: 4)
        ZStack {
            settings.surfaceBackground.ignoresSafeArea()
            ScrollView {
                VStack(spacing: 18 * uScale) {
                    // Theme Palette Card
                    VStack(alignment: .leading, spacing: 14 * uScale) {
                        LazyVGrid(columns: cols, spacing: 10) {
                            ForEach(ThemePreset.allCases) { preset in
                                let isSelected = settings.themePreset == preset
                                let displaySwatch: Color = (preset == .custom)
                                    ? ThemeColorHelper.color(fromHex: settings.customAccentHex)
                                    : preset.swatchColor

                                Button {
                                    withAnimation(.easeInOut(duration: 0.2)) {
                                        settings.themePreset = preset
                                    }
                                } label: {
                                    VStack(spacing: 6) {
                                        ZStack {
                                            Circle()
                                                .fill(displaySwatch)
                                                .frame(width: 36 * uScale, height: 36 * uScale)
                                            if isSelected {
                                                Image(systemName: "checkmark")
                                                    .font(.system(size: 13 * uScale, weight: .bold))
                                                    .foregroundStyle(
                                                        preset == .custom
                                                            ? (ThemeColorHelper.isBrightHex(settings.customAccentHex) ? .black : .white)
                                                            : (preset.needsDarkForeground ? .black : .white)
                                                    )
                                            }
                                        }
                                        .overlay(
                                            Circle()
                                                .stroke(isSelected ? settings.primaryText : Color.clear, lineWidth: 2)
                                                .padding(-3)
                                        )

                                        Text(preset.title)
                                            .font(.system(size: 11 * tScale, weight: isSelected ? .bold : .medium))
                                            .foregroundStyle(isSelected ? settings.primaryText : settings.secondaryText)
                                            .lineLimit(1)
                                            .minimumScaleFactor(0.75)
                                    }
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 6)
                                    .background(
                                        isSelected ? settings.elevatedSurface : Color.clear,
                                        in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }

                        Divider().overlay(settings.dividerColor)

                        ColorPicker("Custom Seed", selection: customColorBinding, supportsOpacity: false)
                            .font(.system(size: 16 * tScale, weight: .semibold))
                            .foregroundStyle(settings.primaryText)
                    }
                    .padding(16 * uScale)
                    .background(settings.cardBackground, in: RoundedRectangle(cornerRadius: 18 * uScale, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 18 * uScale, style: .continuous).stroke(settings.tonalBorder, lineWidth: 0.9))

                    // UI Text & UI Scale Sliders
                    VStack(spacing: 0) {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Text("UI Text Size")
                                    .font(.system(size: 16 * tScale, weight: .semibold))
                                    .foregroundStyle(settings.primaryText)
                                Spacer()
                                Text(String(format: "%.0f%%", settings.uiTextScale * 100))
                                    .font(.system(size: 13 * tScale, weight: .bold, design: .monospaced))
                                    .foregroundStyle(settings.accentForeground)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 4)
                                    .background(settings.accentColor, in: Capsule())
                            }
                            Slider(value: $settings.uiTextScale, in: 0.9...1.8, step: 0.05)
                                .tint(settings.accentColor)
                        }
                        .padding(16 * uScale)

                        Divider().overlay(settings.dividerColor)

                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Text("UI Scale")
                                    .font(.system(size: 16 * tScale, weight: .semibold))
                                    .foregroundStyle(settings.primaryText)
                                Spacer()
                                Text(String(format: "%.0f%%", settings.uiScale * 100))
                                    .font(.system(size: 13 * tScale, weight: .bold, design: .monospaced))
                                    .foregroundStyle(settings.accentForeground)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 4)
                                    .background(settings.accentColor, in: Capsule())
                            }
                            Slider(value: $settings.uiScale, in: 0.8...1.4, step: 0.05)
                                .tint(settings.accentColor)
                        }
                        .padding(16 * uScale)
                    }
                    .background(settings.cardBackground, in: RoundedRectangle(cornerRadius: 18 * uScale, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 18 * uScale, style: .continuous).stroke(settings.tonalBorder, lineWidth: 0.9))
                }
                .padding(16)
            }
        }
        .navigationTitle("Appearance")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - 2. Capture Sub-Page
private struct CaptureSettingsPage: View {
    @ObservedObject private var settings = AppSettings.shared

    private var tScale: CGFloat { CGFloat(max(0.9, min(1.8, settings.uiTextScale))) }
    private var uScale: CGFloat { CGFloat(max(0.8, min(1.4, settings.uiScale))) }

    var body: some View {
        ZStack {
            settings.surfaceBackground.ignoresSafeArea()
            ScrollView {
                VStack(spacing: 18 * uScale) {
                    VStack(spacing: 0) {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("Camera Mode")
                                .font(.system(size: 16 * tScale, weight: .semibold))
                                .foregroundStyle(settings.primaryText)

                            HStack(spacing: 8) {
                                ForEach(CameraBrainMode.allCases) { mode in
                                    let selected = settings.cameraBrainMode == mode
                                    Button {
                                        withAnimation(.easeInOut(duration: 0.16)) {
                                            settings.cameraBrainModeRaw = mode.rawValue
                                        }
                                    } label: {
                                        Text(mode.rawValue)
                                            .font(.system(size: 13 * tScale, weight: .bold, design: .monospaced))
                                            .foregroundStyle(selected ? settings.accentForeground : settings.primaryText.opacity(0.85))
                                            .frame(maxWidth: .infinity)
                                            .padding(.vertical, 10 * uScale)
                                            .background(
                                                selected ? settings.accentColor : settings.elevatedSurface,
                                                in: RoundedRectangle(cornerRadius: 11, style: .continuous)
                                            )
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                        .padding(16 * uScale)

                        Divider().overlay(settings.dividerColor)

                        Toggle(isOn: $settings.enableHDR) {
                            Text("True HDR / EDR")
                                .font(.system(size: 16 * tScale, weight: .semibold))
                                .foregroundStyle(settings.primaryText)
                        }
                        .tint(settings.toggleTintColor)
                        .padding(16 * uScale)

                        Divider().overlay(settings.dividerColor)

                        VStack(alignment: .leading, spacing: 12) {
                            Text("Dot Lock")
                                .font(.system(size: 16 * tScale, weight: .semibold))
                                .foregroundStyle(settings.primaryText)

                            HStack(spacing: 8) {
                                ForEach(DotLockMode.allCases) { mode in
                                    let selected = settings.dotLockMode == mode
                                    Button {
                                        withAnimation(.easeInOut(duration: 0.16)) {
                                            settings.dotLockModeRaw = mode.rawValue
                                        }
                                    } label: {
                                        Text(mode.rawValue)
                                            .font(.system(size: 13 * tScale, weight: .bold, design: .monospaced))
                                            .foregroundStyle(selected ? settings.accentForeground : settings.primaryText.opacity(0.85))
                                            .frame(maxWidth: .infinity)
                                            .padding(.vertical, 10 * uScale)
                                            .background(
                                                selected ? settings.accentColor : settings.elevatedSurface,
                                                in: RoundedRectangle(cornerRadius: 11, style: .continuous)
                                            )
                                    }
                                    .buttonStyle(.plain)
                                }
                            }

                            HStack {
                                Text("Lock Timing")
                                    .font(.system(size: 15 * tScale, weight: .medium))
                                    .foregroundStyle(settings.secondaryText)
                                Spacer()
                                Text(String(format: "%.1fs", settings.dotLockDuration))
                                    .font(.system(size: 13 * tScale, weight: .bold, design: .monospaced))
                                    .foregroundStyle(settings.accentForeground)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 4)
                                    .background(settings.accentColor, in: Capsule())
                            }
                            .padding(.top, 4)

                            Slider(value: $settings.dotLockDuration, in: 0.5...2.5, step: 0.1)
                                .tint(settings.accentColor)
                        }
                        .padding(16 * uScale)
                    }
                    .background(settings.cardBackground, in: RoundedRectangle(cornerRadius: 18 * uScale, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 18 * uScale, style: .continuous).stroke(settings.tonalBorder, lineWidth: 0.9))

                    VStack(spacing: 0) {
                        Toggle(isOn: $settings.tagGPSLocation) {
                            Text("GPS Location")
                                .font(.system(size: 16 * tScale, weight: .semibold))
                                .foregroundStyle(settings.primaryText)
                        }
                        .tint(settings.toggleTintColor)
                        .padding(16 * uScale)

                        Divider().overlay(settings.dividerColor)

                        Toggle(isOn: $settings.autoCapPoles) {
                            Text("Pole Auto-Cap")
                                .font(.system(size: 16 * tScale, weight: .semibold))
                                .foregroundStyle(settings.primaryText)
                        }
                        .tint(settings.toggleTintColor)
                        .padding(16 * uScale)

                        Divider().overlay(settings.dividerColor)

                        Toggle(isOn: $settings.silentShutter) {
                            Text("Silent Shutter")
                                .font(.system(size: 16 * tScale, weight: .semibold))
                                .foregroundStyle(settings.primaryText)
                        }
                        .tint(settings.toggleTintColor)
                        .padding(16 * uScale)
                    }
                    .background(settings.cardBackground, in: RoundedRectangle(cornerRadius: 18 * uScale, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 18 * uScale, style: .continuous).stroke(settings.tonalBorder, lineWidth: 0.9))
                }
                .padding(16)
            }
        }
        .navigationTitle("Capture")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - 3. Viewfinder Sub-Page
private struct ViewfinderHUDSettingsPage: View {
    @ObservedObject private var settings = AppSettings.shared

    private var tScale: CGFloat { CGFloat(max(0.9, min(1.8, settings.uiTextScale))) }
    private var uScale: CGFloat { CGFloat(max(0.8, min(1.4, settings.uiScale))) }

    var body: some View {
        ZStack {
            settings.surfaceBackground.ignoresSafeArea()
            ScrollView {
                VStack(spacing: 18 * uScale) {
                    VStack(spacing: 0) {
                        Toggle(isOn: $settings.showMiniRadar) {
                            Text("Mini Radar")
                                .font(.system(size: 16 * tScale, weight: .semibold))
                                .foregroundStyle(settings.primaryText)
                        }
                        .tint(settings.toggleTintColor)
                        .padding(16 * uScale)

                        Divider().overlay(settings.dividerColor)

                        Toggle(isOn: $settings.showGhostPreview) {
                            Text("Ghost Frames")
                                .font(.system(size: 16 * tScale, weight: .semibold))
                                .foregroundStyle(settings.primaryText)
                        }
                        .tint(settings.toggleTintColor)
                        .padding(16 * uScale)

                        Divider().overlay(settings.dividerColor)

                        Toggle(isOn: $settings.showTelemetryPill) {
                            Text("Telemetry")
                                .font(.system(size: 16 * tScale, weight: .semibold))
                                .foregroundStyle(settings.primaryText)
                        }
                        .tint(settings.toggleTintColor)
                        .padding(16 * uScale)

                        if settings.showTelemetryPill {
                            Divider().overlay(settings.dividerColor)

                            Toggle(isOn: $settings.showStabilityGraph) {
                                Text("Stability Graph")
                                    .font(.system(size: 16 * tScale, weight: .semibold))
                                    .foregroundStyle(settings.primaryText)
                            }
                            .tint(settings.toggleTintColor)
                            .padding(16 * uScale)

                            if settings.showStabilityGraph {
                                Divider().overlay(settings.dividerColor)
                                HStack(spacing: 8) {
                                    ForEach(StabilityGraphStyle.allCases) { st in
                                        let selected = settings.stabilityGraphStyle == st
                                        Button {
                                            withAnimation(.easeInOut(duration: 0.16)) {
                                                settings.stabilityGraphStyleRaw = st.rawValue
                                            }
                                        } label: {
                                            Text(st.rawValue)
                                                .font(.system(size: 13 * tScale, weight: .bold))
                                                .foregroundStyle(selected ? settings.accentForeground : settings.primaryText.opacity(0.85))
                                                .frame(maxWidth: .infinity)
                                                .padding(.vertical, 9 * uScale)
                                                .background(
                                                    selected ? settings.accentColor : settings.elevatedSurface,
                                                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                                                )
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                                .padding(16 * uScale)
                            }
                        }
                    }
                    .background(settings.cardBackground, in: RoundedRectangle(cornerRadius: 18 * uScale, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 18 * uScale, style: .continuous).stroke(settings.tonalBorder, lineWidth: 0.9))

                    VStack(spacing: 0) {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Text("Reticle & Dots")
                                    .font(.system(size: 16 * tScale, weight: .semibold))
                                    .foregroundStyle(settings.primaryText)
                                Spacer()
                                Text(String(format: "%.1f×", settings.overlayScale))
                                    .font(.system(size: 13 * tScale, weight: .bold, design: .monospaced))
                                    .foregroundStyle(settings.accentForeground)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 4)
                                    .background(settings.accentColor, in: Capsule())
                            }
                            Slider(value: $settings.overlayScale, in: 0.6...2.5, step: 0.1)
                                .tint(settings.accentColor)
                        }
                        .padding(16 * uScale)

                        Divider().overlay(settings.dividerColor)

                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Text("Control Bar")
                                    .font(.system(size: 16 * tScale, weight: .semibold))
                                    .foregroundStyle(settings.primaryText)
                                Spacer()
                                Text(String(format: "%.1f×", settings.controlBarScale))
                                    .font(.system(size: 13 * tScale, weight: .bold, design: .monospaced))
                                    .foregroundStyle(settings.accentForeground)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 4)
                                    .background(settings.accentColor, in: Capsule())
                            }
                            Slider(value: $settings.controlBarScale, in: 0.8...2.0, step: 0.1)
                                .tint(settings.accentColor)
                        }
                        .padding(16 * uScale)
                    }
                    .background(settings.cardBackground, in: RoundedRectangle(cornerRadius: 18 * uScale, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 18 * uScale, style: .continuous).stroke(settings.tonalBorder, lineWidth: 0.9))
                }
                .padding(16)
            }
        }
        .navigationTitle("Viewfinder")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - 4. Processing Sub-Page
private struct ProcessingStorageSettingsPage: View {
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var jobManager = StitchJobManager.shared
    @Binding var rawCount: Int
    @Binding var rawTotalMB: Double
    @Binding var showClearConfirm: Bool

    private var tScale: CGFloat { CGFloat(max(0.9, min(1.8, settings.uiTextScale))) }
    private var uScale: CGFloat { CGFloat(max(0.8, min(1.4, settings.uiScale))) }

    var body: some View {
        let liveSupported = jobManager.areLiveActivitiesSupported
        ZStack {
            settings.surfaceBackground.ignoresSafeArea()
            ScrollView {
                VStack(spacing: 18 * uScale) {
                    VStack(spacing: 0) {
                        Toggle(isOn: $settings.backgroundProcessing) {
                            Text("Background Stitch")
                                .font(.system(size: 16 * tScale, weight: .semibold))
                                .foregroundStyle(settings.primaryText)
                        }
                        .tint(settings.toggleTintColor)
                        .padding(16 * uScale)

                        Divider().overlay(settings.dividerColor)

                        VStack(alignment: .leading, spacing: 12) {
                            Toggle(isOn: $settings.dynamicIslandEnabled) {
                                HStack(spacing: 8) {
                                    Text("Dynamic Island")
                                        .font(.system(size: 16 * tScale, weight: .semibold))
                                        .foregroundStyle(settings.primaryText)
                                    Text(liveSupported ? "ON" : "OFF")
                                        .font(.system(size: 10 * tScale, weight: .bold, design: .monospaced))
                                        .foregroundStyle(settings.accentForeground)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 3)
                                        .background(settings.accentColor, in: Capsule())
                                }
                            }
                            .tint(settings.toggleTintColor)

                            if settings.dynamicIslandEnabled {
                                Button {
                                    jobManager.runDynamicIslandTest()
                                } label: {
                                    Label("Test Island", systemImage: "waveform.path.ecg")
                                        .font(.system(size: 13 * tScale, weight: .bold))
                                        .foregroundStyle(settings.accentForeground)
                                        .padding(.horizontal, 14)
                                        .padding(.vertical, 8)
                                        .background(settings.accentColor, in: Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(16 * uScale)
                    }
                    .background(settings.cardBackground, in: RoundedRectangle(cornerRadius: 18 * uScale, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 18 * uScale, style: .continuous).stroke(settings.tonalBorder, lineWidth: 0.9))

                    VStack(spacing: 0) {
                        Toggle(isOn: $settings.saveRawSessions) {
                            Text("Keep Raw EDR")
                                .font(.system(size: 16 * tScale, weight: .semibold))
                                .foregroundStyle(settings.primaryText)
                        }
                        .tint(settings.toggleTintColor)
                        .padding(16 * uScale)

                        Divider().overlay(settings.dividerColor)

                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("Raw Storage")
                                    .font(.system(size: 16 * tScale, weight: .semibold))
                                    .foregroundStyle(settings.primaryText)
                                Text("\(rawCount) · \(String(format: "%.1f MB", rawTotalMB))")
                                    .font(.system(size: 13 * tScale, weight: .medium, design: .monospaced))
                                    .foregroundStyle(settings.secondaryText)
                            }
                            Spacer()
                            if rawCount > 0 {
                                Button("Clear") {
                                    showClearConfirm = true
                                }
                                .font(.system(size: 14 * tScale, weight: .bold))
                                .foregroundStyle(.red)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 7)
                                .background(Color.red.opacity(0.16), in: Capsule())
                            }
                        }
                        .padding(16 * uScale)
                    }
                    .background(settings.cardBackground, in: RoundedRectangle(cornerRadius: 18 * uScale, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 18 * uScale, style: .continuous).stroke(settings.tonalBorder, lineWidth: 0.9))
                }
                .padding(16)
            }
        }
        .navigationTitle("Processing")
        .navigationBarTitleDisplayMode(.inline)
    }
}
