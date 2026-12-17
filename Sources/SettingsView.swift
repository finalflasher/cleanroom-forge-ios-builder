import SwiftUI
import UserNotifications

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var aiModels = AIModelManager.shared
    @ObservedObject private var jobManager = StitchJobManager.shared
    @State private var rawCount: Int = 0
    @State private var rawTotalMB: Double = 0
    @State private var showClearConfirm = false

    private var tScale: CGFloat { CGFloat(max(0.8, min(1.4, settings.uiTextScale))) }
    private var uScale: CGFloat { CGFloat(max(0.8, min(1.3, settings.uiScale))) }

    var body: some View {
        NavigationStack {
            ZStack {
                settings.surfaceBackground.ignoresSafeArea()

                ScrollView {
                    VStack(alignment: .leading, spacing: 18 * uScale) {
                        coreCaptureCard

                        appearanceCard

                        // 3. Secondary Sub-Panels (Viewfinder & Processing)
                        VStack(spacing: 0) {
                            NavigationLink {
                                ViewfinderHUDSettingsPage()
                            } label: {
                                subPanelRow(
                                    icon: "viewfinder",
                                    title: "Viewfinder & HUD",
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
                                subPanelRow(
                                    icon: "cpu",
                                    title: "Processing & Storage",
                                    value: rawCount > 0 ? "\(rawCount) Raw" : "Clean"
                                )
                            }
                            .buttonStyle(.plain)
                        }
                        .background(settings.cardBackground, in: RoundedRectangle(cornerRadius: 18 * uScale, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 18 * uScale, style: .continuous).stroke(settings.tonalBorder, lineWidth: 0.9))

                        Text("SphereHDR v12.4.0")
                            .font(.system(size: 11 * tScale, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(settings.secondaryText.opacity(0.55))
                            .frame(maxWidth: .infinity)
                            .padding(.top, 4)
                    }
                    .padding(16)
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .font(.system(size: 13.5 * tScale, weight: .semibold))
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

    private var coreCaptureCard: some View {
                        // 1. Core Capture Controls (Right on main screen — zero digging)
                        VStack(spacing: 0) {
                            VStack(alignment: .leading, spacing: 11) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Camera Mode")
                                        .font(.system(size: 13.5 * tScale, weight: .semibold))
                                        .foregroundStyle(settings.primaryText)
                                    Text("Auto picks 8K–16K by light · Manual locks resolution")
                                        .font(.system(size: 11 * tScale))
                                        .foregroundStyle(settings.secondaryText)
                                }

                                HStack(spacing: 8) {
                                    ForEach(CameraBrainMode.allCases) { mode in
                                        let selected = settings.cameraBrainMode == mode
                                        Button {
                                            withAnimation(.easeInOut(duration: 0.16)) {
                                                settings.cameraBrainModeRaw = mode.rawValue
                                            }
                                        } label: {
                                            Text(mode.rawValue)
                                                .font(.system(size: 11.5 * tScale, weight: .bold))
                                                .tracking(0.3)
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
                            .padding(13 * uScale)

                            Divider().overlay(settings.dividerColor)

                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Stitch Engine")
                                        .font(.system(size: 13.5 * tScale, weight: .semibold))
                                        .foregroundStyle(settings.primaryText)
                                    Text(settings.engine.subtitle)
                                        .font(.system(size: 11 * tScale))
                                        .foregroundStyle(settings.secondaryText)
                                        .lineLimit(2)
                                }
                                Spacer(minLength: 8)
                                Menu {
                                    ForEach(StitchingEngine.allCases) { eng in
                                        Button {
                                            settings.engine = eng
                                        } label: {
                                            HStack {
                                                Text(eng.title)
                                                if settings.engine == eng {
                                                    Image(systemName: "checkmark")
                                                }
                                            }
                                        }
                                    }
                                } label: {
                                    HStack(spacing: 5) {
                                        Text(settings.engine.title)
                                            .font(.system(size: 12 * tScale, weight: .semibold))
                                        Image(systemName: "chevron.up.chevron.down")
                                            .font(.system(size: 9.5 * tScale, weight: .bold))
                                    }
                                    .foregroundStyle(settings.primaryText)
                                    .padding(.horizontal, 11)
                                    .padding(.vertical, 5)
                                    .background(settings.elevatedSurface, in: Capsule())
                                    .overlay(Capsule().stroke(settings.tonalBorder, lineWidth: 0.7))
                                }
                            }
                            .padding(13 * uScale)

                            if settings.engine == .superPointLightGlue {
                                Divider().overlay(settings.dividerColor)
                                lightGlueModelRow
                            }

                            Divider().overlay(settings.dividerColor)

                            overlapDotsRow

                            Divider().overlay(settings.dividerColor)

                            Toggle(isOn: $settings.enableHDR) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("True HDR")
                                        .font(.system(size: 13.5 * tScale, weight: .semibold))
                                        .foregroundStyle(settings.primaryText)
                                    Text("Brighter highlights & richer shadows")
                                        .font(.system(size: 11 * tScale))
                                        .foregroundStyle(settings.secondaryText)
                                }
                            }
                            .tint(settings.toggleTintColor)
                            .padding(13 * uScale)

                            Divider().overlay(settings.dividerColor)

                            VStack(alignment: .leading, spacing: 11) {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("Auto-Capture Hold")
                                            .font(.system(size: 13.5 * tScale, weight: .semibold))
                                            .foregroundStyle(settings.primaryText)
                                        Text("Hold time on each dot before shooting")
                                            .font(.system(size: 11 * tScale))
                                            .foregroundStyle(settings.secondaryText)
                                    }
                                    Spacer()
                                    Text(String(format: "%.1fs", settings.dotLockDuration))
                                        .font(.system(size: 11.5 * tScale, weight: .bold))
                                        .monospacedDigit()
                                        .foregroundStyle(settings.accentForeground)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 3)
                                        .background(settings.accentColor, in: Capsule())
                                }

                                HStack(spacing: 8) {
                                    ForEach(DotLockMode.allCases) { mode in
                                        let selected = settings.dotLockMode == mode
                                        Button {
                                            withAnimation(.easeInOut(duration: 0.16)) {
                                                settings.dotLockModeRaw = mode.rawValue
                                            }
                                        } label: {
                                            Text(mode.rawValue)
                                                .font(.system(size: 11.5 * tScale, weight: .bold))
                                                .foregroundStyle(selected ? settings.accentForeground : settings.primaryText.opacity(0.85))
                                                .frame(maxWidth: .infinity)
                                                .padding(.vertical, 9 * uScale)
                                                .background(
                                                    selected ? settings.accentColor : settings.elevatedSurface,
                                                    in: RoundedRectangle(cornerRadius: 11, style: .continuous)
                                                )
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }

                                Slider(value: $settings.dotLockDuration, in: 0.5...2.5, step: 0.1)
                                    .tint(settings.accentColor)
                            }
                            .padding(13 * uScale)

                            Divider().overlay(settings.dividerColor)

                            Toggle(isOn: $settings.silentShutter) {
                                Text("Silent Shutter")
                                    .font(.system(size: 13.5 * tScale, weight: .semibold))
                                    .foregroundStyle(settings.primaryText)
                            }
                            .tint(settings.toggleTintColor)
                            .padding(13 * uScale)
                        }
                        .background(settings.cardBackground, in: RoundedRectangle(cornerRadius: 18 * uScale, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 18 * uScale, style: .continuous).stroke(settings.tonalBorder, lineWidth: 0.9))

    }


    private var overlapDotsRow: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Overlap Dots")
                    .font(.system(size: 13.5 * tScale, weight: .semibold))
                    .foregroundStyle(settings.primaryText)
                Text(settings.targetDensity.subtitle)
                    .font(.system(size: 11 * tScale))
                    .foregroundStyle(settings.secondaryText)
            }

            HStack(spacing: 8) {
                ForEach(SphereTargetDensity.allCases) { d in
                    let selected = settings.targetDensity == d
                    Button {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            settings.targetDensity = d
                        }
                    } label: {
                        Text("\(d.title) · \(d.shortLabel)")
                            .font(.system(size: 11.5 * tScale, weight: .bold))
                            .monospacedDigit()
                            .foregroundStyle(selected ? settings.accentForeground : settings.primaryText.opacity(0.85))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 9 * uScale)
                            .background(
                                selected ? settings.accentColor : settings.elevatedSurface,
                                in: RoundedRectangle(cornerRadius: 11, style: .continuous)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(13 * uScale)
    }

    private var lightGlueModelRow: some View {
        VStack(alignment: .leading, spacing: 8 * uScale) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("SuperPoint + LightGlue CoreML")
                        .font(.system(size: 12.5 * tScale, weight: .semibold))
                        .foregroundStyle(settings.primaryText)
                    Text(aiModels.errorMessage ?? aiModels.statusMessage)
                        .font(.system(size: 11 * tScale))
                        .foregroundStyle(aiModels.errorMessage != nil ? Color.red : settings.secondaryText)
                }
                Spacer()
                if aiModels.isDownloading {
                    Button {
                        aiModels.cancelDownload()
                    } label: {
                        Text("Cancel")
                            .font(.system(size: 11.5 * tScale, weight: .semibold))
                            .foregroundStyle(.red)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Color.red.opacity(0.14), in: Capsule())
                    }
                } else if aiModels.isCompiling {
                    ProgressView()
                        .controlSize(.small)
                } else if aiModels.isInstalled {
                    Button {
                        aiModels.deleteModels()
                    } label: {
                        Text("Delete")
                            .font(.system(size: 11.5 * tScale, weight: .semibold))
                            .foregroundStyle(.red)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Color.red.opacity(0.14), in: Capsule())
                    }
                } else {
                    Button {
                        aiModels.startDownload()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.down.circle.fill")
                                .font(.system(size: 11 * tScale))
                            Text("Download")
                                .font(.system(size: 11.5 * tScale, weight: .semibold))
                        }
                        .foregroundStyle((ThemeColorHelper.isBrightHex(settings.accentHex) ? Color.black : Color.white))
                        .padding(.horizontal, 11)
                        .padding(.vertical, 5)
                        .background(settings.accentColor, in: Capsule())
                    }
                }
            }
            if aiModels.isDownloading {
                ProgressView(value: aiModels.downloadProgress)
                    .tint(settings.accentColor)
            }
        }
        .padding(.horizontal, 13 * uScale)
        .padding(.vertical, 10 * uScale)
    }

    private var appearanceCard: some View {
                        // 2. Quick Theme & Display Scale (Right on main screen)
                        VStack(spacing: 0) {
                            VStack(alignment: .leading, spacing: 12) {
                                Text("Theme")
                                    .font(.system(size: 13.5 * tScale, weight: .semibold))
                                    .foregroundStyle(settings.primaryText)

                                ScrollView(.horizontal, showsIndicators: false) {
                                    HStack(spacing: 12 * uScale) {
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
                                                ZStack {
                                                    Circle()
                                                        .fill(displaySwatch)
                                                        .frame(width: 34 * uScale, height: 34 * uScale)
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
                                                .padding(3)
                                            }
                                            .buttonStyle(.plain)
                                        }
                                    }
                                }
                            }
                            .padding(13 * uScale)

                            Divider().overlay(settings.dividerColor)

                            HStack {
                                Text("Font")
                                    .font(.system(size: 13.5 * tScale, weight: .semibold))
                                    .foregroundStyle(settings.primaryText)
                                Spacer()
                                Menu {
                                    ForEach(AppFontStyle.allCases) { style in
                                        Button {
                                            settings.fontStyle = style
                                        } label: {
                                            HStack {
                                                Text(style.title)
                                                if settings.fontStyle == style {
                                                    Image(systemName: "checkmark")
                                                }
                                            }
                                        }
                                    }
                                } label: {
                                    HStack(spacing: 5) {
                                        Text(settings.fontStyle.title)
                                            .font(.system(size: 12 * tScale, weight: .semibold, design: settings.fontStyle.design))
                                        Image(systemName: "chevron.up.chevron.down")
                                            .font(.system(size: 9.5 * tScale, weight: .bold))
                                    }
                                    .foregroundStyle(settings.primaryText)
                                    .padding(.horizontal, 11)
                                    .padding(.vertical, 5)
                                    .background(settings.elevatedSurface, in: Capsule())
                                    .overlay(Capsule().stroke(settings.tonalBorder, lineWidth: 0.7))
                                }
                            }
                            .padding(13 * uScale)

                            Divider().overlay(settings.dividerColor)

                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    Text("UI Text Size")
                                        .font(.system(size: 13.5 * tScale, weight: .semibold))
                                        .foregroundStyle(settings.primaryText)
                                    Spacer()
                                    Text(String(format: "%.0f%%", settings.uiTextScale * 100))
                                        .font(.system(size: 11.5 * tScale, weight: .bold))
                                        .monospacedDigit()
                                        .foregroundStyle(settings.accentForeground)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 3)
                                        .background(settings.accentColor, in: Capsule())
                                }
                                Slider(value: $settings.uiTextScale, in: 0.8...1.4, step: 0.05)
                                    .tint(settings.accentColor)
                            }
                            .padding(13 * uScale)

                            Divider().overlay(settings.dividerColor)

                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    Text("UI Scale")
                                        .font(.system(size: 13.5 * tScale, weight: .semibold))
                                        .foregroundStyle(settings.primaryText)
                                    Spacer()
                                    Text(String(format: "%.0f%%", settings.uiScale * 100))
                                        .font(.system(size: 11.5 * tScale, weight: .bold))
                                        .monospacedDigit()
                                        .foregroundStyle(settings.accentForeground)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 3)
                                        .background(settings.accentColor, in: Capsule())
                                }
                                Slider(value: $settings.uiScale, in: 0.8...1.3, step: 0.05)
                                    .tint(settings.accentColor)
                            }
                            .padding(13 * uScale)
                        }
                        .background(settings.cardBackground, in: RoundedRectangle(cornerRadius: 18 * uScale, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 18 * uScale, style: .continuous).stroke(settings.tonalBorder, lineWidth: 0.9))

    }

    private func subPanelRow(icon: String, title: String, value: String) -> some View {
        HStack(spacing: 14 * uScale) {
            Image(systemName: icon)
                .font(.system(size: 16 * uScale, weight: .semibold))
                .foregroundStyle(settings.accentForeground)
                .frame(width: 36 * uScale, height: 36 * uScale)
                .background(settings.accentColor, in: RoundedRectangle(cornerRadius: 10 * uScale, style: .continuous))

            Text(title)
                .font(.system(size: 13.5 * tScale, weight: .semibold))
                .foregroundStyle(settings.primaryText)

            Spacer()

            Text(value)
                .font(.system(size: 11.5 * tScale, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(settings.secondaryText)

            Image(systemName: "chevron.right")
                .font(.system(size: 13 * uScale, weight: .semibold))
                .foregroundStyle(settings.secondaryText.opacity(0.6))
        }
        .padding(.horizontal, 16 * uScale)
        .padding(.vertical, 14 * uScale)
        .contentShape(Rectangle())
    }

    private func refreshRawStats() {
        let sessions = RawSessionStore.listSessions()
        rawCount = sessions.count
        let bytes = sessions.reduce(Int64(0)) { $0 + $1.totalBytes }
        rawTotalMB = Double(bytes) / (1024.0 * 1024.0)
    }
}

// MARK: - Viewfinder & HUD Sub-Panel
private struct ViewfinderHUDSettingsPage: View {
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var aiModels = AIModelManager.shared

    private var tScale: CGFloat { CGFloat(max(0.8, min(1.4, settings.uiTextScale))) }
    private var uScale: CGFloat { CGFloat(max(0.8, min(1.3, settings.uiScale))) }

    var body: some View {
        ZStack {
            settings.surfaceBackground.ignoresSafeArea()
            ScrollView {
                VStack(spacing: 18 * uScale) {
                    VStack(spacing: 0) {
                        Toggle(isOn: $settings.showMiniRadar) {
                            Text("Mini Globe")
                                .font(.system(size: 13.5 * tScale, weight: .semibold))
                                .foregroundStyle(settings.primaryText)
                        }
                        .tint(settings.toggleTintColor)
                        .padding(13 * uScale)

                        Divider().overlay(settings.dividerColor)

                        Toggle(isOn: $settings.showGhostPreview) {
                            Text("Overlap Preview")
                                .font(.system(size: 13.5 * tScale, weight: .semibold))
                                .foregroundStyle(settings.primaryText)
                        }
                        .tint(settings.toggleTintColor)
                        .padding(13 * uScale)

                        Divider().overlay(settings.dividerColor)

                        Toggle(isOn: $settings.showTelemetryPill) {
                            Text("Live Info Bar")
                                .font(.system(size: 13.5 * tScale, weight: .semibold))
                                .foregroundStyle(settings.primaryText)
                        }
                        .tint(settings.toggleTintColor)
                        .padding(13 * uScale)

                        if settings.showTelemetryPill {
                            Divider().overlay(settings.dividerColor)

                            Toggle(isOn: $settings.showStabilityGraph) {
                                Text("Steadiness Meter")
                                    .font(.system(size: 13.5 * tScale, weight: .semibold))
                                    .foregroundStyle(settings.primaryText)
                            }
                            .tint(settings.toggleTintColor)
                            .padding(13 * uScale)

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
                                                .font(.system(size: 11.5 * tScale, weight: .bold))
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
                                .padding(13 * uScale)
                            }
                        }
                    }
                    .background(settings.cardBackground, in: RoundedRectangle(cornerRadius: 18 * uScale, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 18 * uScale, style: .continuous).stroke(settings.tonalBorder, lineWidth: 0.9))

                    VStack(spacing: 0) {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Text("Circle & Dot Size")
                                    .font(.system(size: 13.5 * tScale, weight: .semibold))
                                    .foregroundStyle(settings.primaryText)
                                Spacer()
                                Text(String(format: "%.1f×", settings.overlayScale))
                                    .font(.system(size: 11.5 * tScale, weight: .bold))
                                    .monospacedDigit()
                                    .foregroundStyle(settings.accentForeground)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 3)
                                    .background(settings.accentColor, in: Capsule())
                            }
                            Slider(value: $settings.overlayScale, in: 0.6...2.5, step: 0.1)
                                .tint(settings.accentColor)
                        }
                        .padding(13 * uScale)

                        Divider().overlay(settings.dividerColor)

                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Text("Control Bar")
                                    .font(.system(size: 13.5 * tScale, weight: .semibold))
                                    .foregroundStyle(settings.primaryText)
                                Spacer()
                                Text(String(format: "%.1f×", settings.controlBarScale))
                                    .font(.system(size: 11.5 * tScale, weight: .bold))
                                    .monospacedDigit()
                                    .foregroundStyle(settings.accentForeground)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 3)
                                    .background(settings.accentColor, in: Capsule())
                            }
                            Slider(value: $settings.controlBarScale, in: 0.8...2.0, step: 0.1)
                                .tint(settings.accentColor)
                        }
                        .padding(13 * uScale)
                    }
                    .background(settings.cardBackground, in: RoundedRectangle(cornerRadius: 18 * uScale, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 18 * uScale, style: .continuous).stroke(settings.tonalBorder, lineWidth: 0.9))
                }
                .padding(16)
            }
        }
        .navigationTitle("Viewfinder & HUD")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Processing & Storage Sub-Panel
private struct ProcessingStorageSettingsPage: View {
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var aiModels = AIModelManager.shared
    @ObservedObject private var jobManager = StitchJobManager.shared
    @Binding var rawCount: Int
    @Binding var rawTotalMB: Double
    @Binding var showClearConfirm: Bool

    private var tScale: CGFloat { CGFloat(max(0.8, min(1.4, settings.uiTextScale))) }
    private var uScale: CGFloat { CGFloat(max(0.8, min(1.3, settings.uiScale))) }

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
        let liveSupported = jobManager.areLiveActivitiesSupported
        ZStack {
            settings.surfaceBackground.ignoresSafeArea()
            ScrollView {
                VStack(spacing: 18 * uScale) {
                    VStack(spacing: 0) {
                        Toggle(isOn: $settings.backgroundProcessing) {
                            Text("Background Stitch")
                                .font(.system(size: 13.5 * tScale, weight: .semibold))
                                .foregroundStyle(settings.primaryText)
                        }
                        .tint(settings.toggleTintColor)
                        .padding(13 * uScale)

                        Divider().overlay(settings.dividerColor)

                        VStack(alignment: .leading, spacing: 12) {
                            Toggle(isOn: $settings.dynamicIslandEnabled) {
                                HStack(spacing: 8) {
                                    Text("Dynamic Island")
                                        .font(.system(size: 13.5 * tScale, weight: .semibold))
                                        .foregroundStyle(settings.primaryText)
                                    Text(liveSupported ? "ON" : "OFF")
                                        .font(.system(size: 10 * tScale, weight: .bold))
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
                                        .font(.system(size: 11.5 * tScale, weight: .bold))
                                        .foregroundStyle(settings.accentForeground)
                                        .padding(.horizontal, 14)
                                        .padding(.vertical, 8)
                                        .background(settings.accentColor, in: Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(13 * uScale)

                        Divider().overlay(settings.dividerColor)

                        Toggle(isOn: $settings.tagGPSLocation) {
                            Text("GPS Location")
                                .font(.system(size: 13.5 * tScale, weight: .semibold))
                                .foregroundStyle(settings.primaryText)
                        }
                        .tint(settings.toggleTintColor)
                        .padding(13 * uScale)

                        Divider().overlay(settings.dividerColor)

                        Toggle(isOn: $settings.autoCapPoles) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Auto-Fill Ceiling & Floor")
                                    .font(.system(size: 13.5 * tScale, weight: .semibold))
                                    .foregroundStyle(settings.primaryText)
                                Text("Smoothly fills small gaps at top & bottom")
                                    .font(.system(size: 11 * tScale))
                                    .foregroundStyle(settings.secondaryText)
                            }
                        }
                        .tint(settings.toggleTintColor)
                        .padding(13 * uScale)
                    }
                    .background(settings.cardBackground, in: RoundedRectangle(cornerRadius: 18 * uScale, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 18 * uScale, style: .continuous).stroke(settings.tonalBorder, lineWidth: 0.9))

                    VStack(spacing: 0) {
                        Toggle(isOn: $settings.saveRawSessions) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Save Raw Captures")
                                    .font(.system(size: 13.5 * tScale, weight: .semibold))
                                    .foregroundStyle(settings.primaryText)
                                Text("Re-stitch anytime at 8K–16K or try another AI engine")
                                    .font(.system(size: 11 * tScale))
                                    .foregroundStyle(settings.secondaryText)
                            }
                        }
                        .tint(settings.toggleTintColor)
                        .padding(13 * uScale)

                        Divider().overlay(settings.dividerColor)

                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("Raw Storage")
                                    .font(.system(size: 13.5 * tScale, weight: .semibold))
                                    .foregroundStyle(settings.primaryText)
                                Text("\(rawCount) · \(String(format: "%.1f MB", rawTotalMB))")
                                    .font(.system(size: 11.5 * tScale, weight: .medium))
                                    .monospacedDigit()
                                    .foregroundStyle(settings.secondaryText)
                            }
                            Spacer()
                            if rawCount > 0 {
                                Button("Clear") {
                                    showClearConfirm = true
                                }
                                .font(.system(size: 11 * tScale, weight: .bold))
                                .foregroundStyle(.red)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 7)
                                .background(Color.red.opacity(0.16), in: Capsule())
                            }
                        }
                        .padding(13 * uScale)

                        Divider().overlay(settings.dividerColor)

                        ColorPicker("Custom Accent Color", selection: customColorBinding, supportsOpacity: false)
                            .font(.system(size: 13.5 * tScale, weight: .semibold))
                            .foregroundStyle(settings.primaryText)
                            .padding(13 * uScale)
                    }
                    .background(settings.cardBackground, in: RoundedRectangle(cornerRadius: 18 * uScale, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 18 * uScale, style: .continuous).stroke(settings.tonalBorder, lineWidth: 0.9))
                }
                .padding(16)
            }
        }
        .navigationTitle("Processing & Storage")
        .navigationBarTitleDisplayMode(.inline)
    }
}
