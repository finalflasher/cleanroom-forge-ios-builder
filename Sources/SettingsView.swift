import SwiftUI
import UserNotifications

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var jobManager = StitchJobManager.shared
    @State private var rawCount: Int = 0
    @State private var rawTotalMB: Double = 0
    @State private var showClearConfirm = false

    var body: some View {
        NavigationStack {
            ZStack {
                settings.surfaceBackground.ignoresSafeArea()

                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        // Clean Categorized Settings Hub
                        VStack(spacing: 0) {
                            NavigationLink {
                                AppearanceSettingsPage()
                            } label: {
                                categoryRow(
                                    icon: "paintpalette.fill",
                                    title: "Appearance & Theme",
                                    subtitle: "\(settings.themePreset.title) · Material You Full-App Tint"
                                )
                            }
                            .buttonStyle(.plain)

                            Divider().overlay(settings.dividerColor)

                            NavigationLink {
                                CaptureSettingsPage()
                            } label: {
                                categoryRow(
                                    icon: "camera.aperture",
                                    title: "Capture & Timing",
                                    subtitle: "\(settings.enableHDR ? "HDR On" : "HDR Off") · \(settings.dotLockMode.rawValue) (\(String(format: "%.1fs", settings.dotLockDuration)))"
                                )
                            }
                            .buttonStyle(.plain)

                            Divider().overlay(settings.dividerColor)

                            NavigationLink {
                                ViewfinderHUDSettingsPage()
                            } label: {
                                categoryRow(
                                    icon: "viewfinder",
                                    title: "Viewfinder & HUD",
                                    subtitle: "Overlay \(String(format: "%.1f×", settings.overlayScale)) · Top Bar \(String(format: "%.1f×", settings.controlBarScale))"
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
                                    title: "Processing & Storage",
                                    subtitle: "\(settings.dynamicIslandEnabled ? "Dynamic Island On" : "Dynamic Island Off") · \(rawCount) Raw (\(String(format: "%.1f MB", rawTotalMB)))"
                                )
                            }
                            .buttonStyle(.plain)
                        }
                        .background(settings.cardBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(settings.tonalBorder, lineWidth: 0.9))

                        // Compact 4K / 6K / 8K Auto-Profile Legend
                        resolutionProfilesCard

                        // Quick Footer
                        Text("SphereHDR v11.6.0 · OpenCV AutoStitch · True Apple EDR")
                            .font(.caption2.monospaced())
                            .foregroundStyle(settings.secondaryText.opacity(0.75))
                            .frame(maxWidth: .infinity)
                            .padding(.top, 6)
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
        .tint(settings.accentColor)
        .preferredColorScheme(.dark)
        .animation(.easeInOut(duration: 0.25), value: settings.accentHex)
    }

    private func categoryRow(icon: String, title: String, subtitle: String) -> some View {
        HStack(spacing: 13) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(settings.accentForeground)
                .frame(width: 34, height: 34)
                .background(settings.accentColor, in: RoundedRectangle(cornerRadius: 9, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(settings.primaryText)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(settings.secondaryText)
                    .lineLimit(1)
            }

            Spacer()

            Image(systemName: "chevron.right")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(settings.secondaryText.opacity(0.7))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 13)
        .contentShape(Rectangle())
    }

    private var resolutionProfilesCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("AUTO QUALITY PROFILES (CAMERA TOP BAR)")
                .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                .foregroundStyle(settings.secondaryText)
                .padding(.horizontal, 4)

            VStack(spacing: 10) {
                profileRow(badge: "4K", title: "Fast · Handheld", detail: "12MP sensor · Quick shutter (≤1/60s) · Forgiving hold")
                Divider().overlay(settings.dividerColor)
                profileRow(badge: "6K", title: "Balanced · Pro", detail: "24MP sensor · Normal shutter (1/30–1/50s) · 3× fusion")
                Divider().overlay(settings.dividerColor)
                profileRow(badge: "8K", title: "Max Detail · Steady", detail: "48MP sensor · Slow shutter (≤1/8s) · 4× deep fusion")
            }
            .padding(14)
            .background(settings.cardBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(settings.tonalBorder, lineWidth: 0.9))
        }
    }

    private func profileRow(badge: String, title: String, detail: String) -> some View {
        HStack(spacing: 12) {
            Text(badge)
                .font(.system(size: 11, weight: .heavy, design: .monospaced))
                .foregroundStyle(settings.accentForeground)
                .frame(width: 34, height: 24)
                .background(settings.accentColor, in: RoundedRectangle(cornerRadius: 7, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.caption.weight(.bold))
                    .foregroundStyle(settings.primaryText)
                Text(detail)
                    .font(.caption2)
                    .foregroundStyle(settings.secondaryText)
            }
            Spacer()
        }
    }

    private func refreshRawStats() {
        let sessions = RawSessionStore.listSessions()
        rawCount = sessions.count
        let bytes = sessions.reduce(Int64(0)) { $0 + $1.totalBytes }
        rawTotalMB = Double(bytes) / (1024.0 * 1024.0)
    }
}

// MARK: - 1. Appearance & Theme Sub-Page
private struct AppearanceSettingsPage: View {
    @ObservedObject private var settings = AppSettings.shared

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
                VStack(alignment: .leading, spacing: 14) {
                    LazyVGrid(columns: cols, spacing: 10) {
                        ForEach(ThemePreset.allCases) { preset in
                            let isSelected = settings.themePreset == preset
                            let displaySwatch: Color = (preset == .custom)
                                ? ThemeColorHelper.color(fromHex: settings.customAccentHex)
                                : preset.swatchColor

                            Button {
                                withAnimation(.easeInOut(duration: 0.22)) {
                                    settings.themePreset = preset
                                }
                            } label: {
                                VStack(spacing: 6) {
                                    ZStack {
                                        Circle()
                                            .fill(displaySwatch)
                                            .frame(width: 34, height: 34)
                                        if isSelected {
                                            Image(systemName: "checkmark")
                                                .font(.system(size: 12, weight: .bold))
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
                                        .font(.system(size: 10.5, weight: isSelected ? .bold : .medium))
                                        .foregroundStyle(isSelected ? settings.primaryText : settings.secondaryText)
                                        .lineLimit(1)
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

                    ColorPicker("Custom Material Seed Color", selection: customColorBinding, supportsOpacity: false)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(settings.primaryText)

                    HStack(spacing: 6) {
                        Text("Tonal Palette")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(settings.secondaryText)
                        Spacer()
                        Circle().fill(settings.surfaceBackground).frame(width: 14, height: 14)
                            .overlay(Circle().stroke(settings.tonalBorder, lineWidth: 0.8))
                        Circle().fill(settings.cardBackground).frame(width: 14, height: 14)
                            .overlay(Circle().stroke(settings.tonalBorder, lineWidth: 0.8))
                        Circle().fill(settings.elevatedSurface).frame(width: 14, height: 14)
                            .overlay(Circle().stroke(settings.tonalBorder, lineWidth: 0.8))
                        Circle().fill(settings.accentColor).frame(width: 14, height: 14)
                    }
                }
                .padding(14)
                .background(settings.cardBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(settings.tonalBorder, lineWidth: 0.9))
                .padding(16)
            }
        }
        .navigationTitle("Appearance & Theme")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - 2. Capture & Timing Sub-Page
private struct CaptureSettingsPage: View {
    @ObservedObject private var settings = AppSettings.shared

    var body: some View {
        ZStack {
            settings.surfaceBackground.ignoresSafeArea()
            ScrollView {
                VStack(spacing: 18) {
                    VStack(spacing: 0) {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Text("Camera Brain Mode")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(settings.primaryText)
                                Spacer()
                                Text(settings.cameraBrainMode.rawValue)
                                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                                    .foregroundStyle(settings.accentForeground)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(settings.accentColor, in: Capsule())
                            }

                            HStack(spacing: 6) {
                                ForEach(CameraBrainMode.allCases) { mode in
                                    let selected = settings.cameraBrainMode == mode
                                    Button {
                                        withAnimation(.easeInOut(duration: 0.16)) {
                                            settings.cameraBrainModeRaw = mode.rawValue
                                        }
                                    } label: {
                                        Text(mode.rawValue)
                                            .font(.system(size: 12, weight: .bold, design: .monospaced))
                                            .foregroundStyle(selected ? settings.accentForeground : settings.primaryText.opacity(0.85))
                                            .frame(maxWidth: .infinity)
                                            .padding(.vertical, 9)
                                            .background(
                                                selected ? settings.accentColor : settings.elevatedSurface,
                                                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            )
                                    }
                                    .buttonStyle(.plain)
                                }
                            }

                            Text(
                                settings.cameraBrainMode == .autonomous
                                    ? "Auto: Dynamically tunes 48MP/24MP/12MP, shutter speed & fusion using live light (ISO) + 100Hz gyro."
                                    : (settings.cameraBrainMode == .hybrid
                                        ? "Hybrid: Keeps your manual overrides (EV/AE/FPS) and adapts all other settings around them."
                                        : "Manual: Full control using your 4K/6K/8K tier and manual controls without automatic changes.")
                            )
                            .font(.caption)
                            .foregroundStyle(settings.secondaryText)
                        }
                        .padding(14)

                        Divider().overlay(settings.dividerColor)

                        Toggle(isOn: $settings.enableHDR) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("True HDR / EDR Capture")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(settings.primaryText)
                                Text("3× exposure brackets + Apple ISO HDR Gain Map")
                                    .font(.caption)
                                    .foregroundStyle(settings.secondaryText)
                            }
                        }
                        .tint(settings.toggleTintColor)
                        .padding(14)

                        Divider().overlay(settings.dividerColor)

                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Text("Dot Lock Trigger Mode")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(settings.primaryText)
                                Spacer()
                                Text(settings.dotLockMode.rawValue)
                                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                                    .foregroundStyle(settings.accentForeground)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(settings.accentColor, in: Capsule())
                            }

                            HStack(spacing: 6) {
                                ForEach(DotLockMode.allCases) { mode in
                                    let selected = settings.dotLockMode == mode
                                    Button {
                                        withAnimation(.easeInOut(duration: 0.16)) {
                                            settings.dotLockModeRaw = mode.rawValue
                                        }
                                    } label: {
                                        Text(mode.rawValue)
                                            .font(.system(size: 12.5, weight: .bold, design: .monospaced))
                                            .foregroundStyle(selected ? settings.accentForeground : settings.primaryText.opacity(0.85))
                                            .frame(maxWidth: .infinity)
                                            .padding(.vertical, 9)
                                            .background(
                                                selected ? settings.accentColor : settings.elevatedSurface,
                                                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            )
                                    }
                                    .buttonStyle(.plain)
                                }
                            }

                            HStack {
                                Text("Dot Lock Timing")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(settings.primaryText)
                                Spacer()
                                Text(String(format: "%.1fs", settings.dotLockDuration))
                                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                                    .foregroundStyle(settings.accentForeground)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(settings.accentColor, in: Capsule())
                            }
                            .padding(.top, 4)

                            Slider(value: $settings.dotLockDuration, in: 0.5...2.5, step: 0.1)
                                .tint(settings.accentColor)

                            Text(
                                settings.dotLockMode == .autoGreen
                                    ? "Auto (Green): Waits until your hand reaches GREEN stability before filling the ring."
                                    : "Manual: Fills the ring in \(String(format: "%.1fs", settings.dotLockDuration)) once aligned on a dot."
                            )
                            .font(.caption)
                            .foregroundStyle(settings.secondaryText)
                        }
                        .padding(14)
                    }
                    .background(settings.cardBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(settings.tonalBorder, lineWidth: 0.9))

                    VStack(spacing: 0) {
                        Toggle(isOn: $settings.tagGPSLocation) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("GPS Location Tagging")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(settings.primaryText)
                                Text("Embeds EXIF GPS pin & True North heading")
                                    .font(.caption)
                                    .foregroundStyle(settings.secondaryText)
                            }
                        }
                        .tint(settings.toggleTintColor)
                        .padding(14)

                        Divider().overlay(settings.dividerColor)

                        Toggle(isOn: $settings.autoCapPoles) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Sky / Ceiling Auto-Cap")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(settings.primaryText)
                                Text("Smoothly fills uncaptured top & bottom poles")
                                    .font(.caption)
                                    .foregroundStyle(settings.secondaryText)
                            }
                        }
                        .tint(settings.toggleTintColor)
                        .padding(14)

                        Divider().overlay(settings.dividerColor)

                        Toggle(isOn: $settings.silentShutter) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Silent Shutter")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(settings.primaryText)
                                Text("Mutes shutter sound during auto-capture")
                                    .font(.caption)
                                    .foregroundStyle(settings.secondaryText)
                            }
                        }
                        .tint(settings.toggleTintColor)
                        .padding(14)
                    }
                    .background(settings.cardBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(settings.tonalBorder, lineWidth: 0.9))
                }
                .padding(16)
            }
        }
        .navigationTitle("Capture & Timing")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - 3. Viewfinder & HUD Sub-Page
private struct ViewfinderHUDSettingsPage: View {
    @ObservedObject private var settings = AppSettings.shared

    var body: some View {
        ZStack {
            settings.surfaceBackground.ignoresSafeArea()
            ScrollView {
                VStack(spacing: 18) {
                    VStack(spacing: 0) {
                        Toggle(isOn: $settings.showMiniRadar) {
                            Text("3D Mini-Radar Coverage Globe")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(settings.primaryText)
                        }
                        .tint(settings.toggleTintColor)
                        .padding(14)

                        Divider().overlay(settings.dividerColor)

                        Toggle(isOn: $settings.showGhostPreview) {
                            Text("AR Stitched Ghost Preview")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(settings.primaryText)
                        }
                        .tint(settings.toggleTintColor)
                        .padding(14)

                        Divider().overlay(settings.dividerColor)

                        Toggle(isOn: $settings.showTelemetryPill) {
                            Text("Top Telemetry Pill (Shutter & FPS)")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(settings.primaryText)
                        }
                        .tint(settings.toggleTintColor)
                        .padding(14)

                        if settings.showTelemetryPill {
                            Divider().overlay(settings.dividerColor)

                            Toggle(isOn: $settings.showStabilityGraph) {
                                Text("Live Stability Graph")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(settings.primaryText)
                            }
                            .tint(settings.toggleTintColor)
                            .padding(14)

                            if settings.showStabilityGraph {
                                Divider().overlay(settings.dividerColor)
                                VStack(alignment: .leading, spacing: 8) {
                                    Text("Graph Style")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(settings.secondaryText)
                                    HStack(spacing: 6) {
                                        ForEach(StabilityGraphStyle.allCases) { st in
                                            let selected = settings.stabilityGraphStyle == st
                                            Button {
                                                withAnimation(.easeInOut(duration: 0.16)) {
                                                    settings.stabilityGraphStyleRaw = st.rawValue
                                                }
                                            } label: {
                                                Text(st.rawValue)
                                                    .font(.system(size: 12, weight: .bold))
                                                    .foregroundStyle(selected ? settings.accentForeground : settings.primaryText.opacity(0.85))
                                                    .frame(maxWidth: .infinity)
                                                    .padding(.vertical, 8)
                                                    .background(
                                                        selected ? settings.accentColor : settings.elevatedSurface,
                                                        in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                                                    )
                                            }
                                            .buttonStyle(.plain)
                                        }
                                    }
                                }
                                .padding(14)
                            }
                        }
                    }
                    .background(settings.cardBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(settings.tonalBorder, lineWidth: 0.9))

                    VStack(spacing: 0) {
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
                        }
                        .padding(14)
                    }
                    .background(settings.cardBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(settings.tonalBorder, lineWidth: 0.9))
                }
                .padding(16)
            }
        }
        .navigationTitle("Viewfinder & HUD")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - 4. Processing & Storage Sub-Page
private struct ProcessingStorageSettingsPage: View {
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var jobManager = StitchJobManager.shared
    @Binding var rawCount: Int
    @Binding var rawTotalMB: Double
    @Binding var showClearConfirm: Bool

    var body: some View {
        let liveSupported = jobManager.areLiveActivitiesSupported
        ZStack {
            settings.surfaceBackground.ignoresSafeArea()
            ScrollView {
                VStack(spacing: 18) {
                    VStack(spacing: 0) {
                        Toggle(isOn: $settings.backgroundProcessing) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Background Stitching")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(settings.primaryText)
                                Text("Queues captures sequentially so you can keep shooting")
                                    .font(.caption)
                                    .foregroundStyle(settings.secondaryText)
                            }
                        }
                        .tint(settings.toggleTintColor)
                        .padding(14)

                        Divider().overlay(settings.dividerColor)

                        VStack(alignment: .leading, spacing: 10) {
                            Toggle(isOn: $settings.dynamicIslandEnabled) {
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text("System Dynamic Island")
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(settings.primaryText)
                                        Text(liveSupported ? "READY" : "OFF")
                                            .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                                            .foregroundStyle(settings.accentForeground)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(settings.accentColor, in: Capsule())
                                    }
                                    Text("Live stitching progress on Dynamic Island & Lock Screen")
                                        .font(.caption)
                                        .foregroundStyle(settings.secondaryText)
                                }
                            }
                            .tint(settings.toggleTintColor)

                            if settings.dynamicIslandEnabled {
                                Button {
                                    jobManager.runDynamicIslandTest()
                                } label: {
                                    Label("Test System Island (10s)", systemImage: "waveform.path.ecg")
                                        .font(.caption.weight(.bold))
                                        .foregroundStyle(settings.accentForeground)
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 7)
                                        .background(settings.accentColor, in: Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(14)
                    }
                    .background(settings.cardBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(settings.tonalBorder, lineWidth: 0.9))

                    VStack(spacing: 0) {
                        Toggle(isOn: $settings.saveRawSessions) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Keep Raw EDR Sequences")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(settings.primaryText)
                                Text("Save raw HDR frames for re-stitching in Gallery")
                                    .font(.caption)
                                    .foregroundStyle(settings.secondaryText)
                            }
                        }
                        .tint(settings.toggleTintColor)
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
                                .background(Color.red.opacity(0.16), in: Capsule())
                            }
                        }
                        .padding(14)
                    }
                    .background(settings.cardBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(settings.tonalBorder, lineWidth: 0.9))
                }
                .padding(16)
            }
        }
        .navigationTitle("Processing & Storage")
        .navigationBarTitleDisplayMode(.inline)
    }
}
