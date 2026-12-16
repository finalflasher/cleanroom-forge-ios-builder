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
        .tint(settings.accentColor)
        .preferredColorScheme(.dark)
        .animation(.easeInOut(duration: 0.25), value: settings.accentHex)
    }

    // MARK: - Material You Dynamic Theme
    private var appearanceSection: some View {
        let cols = [
            GridItem(.flexible(), spacing: 10),
            GridItem(.flexible(), spacing: 10),
            GridItem(.flexible(), spacing: 10),
            GridItem(.flexible(), spacing: 10)
        ]

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("DYNAMIC MATERIAL THEME")
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundStyle(settings.secondaryText)
                Spacer()
                Text("FULL-APP TINT")
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundStyle(settings.accentForeground)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(settings.accentColor, in: Capsule())
            }
            .padding(.horizontal, 4)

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
                                        .frame(width: 32, height: 32)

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
                                    .font(.system(size: 10, weight: isSelected ? .bold : .medium))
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
        }
    }

    // MARK: - Smart Capture, 48MP Sensor & Metadata
    private var smartCaptureSection: some View {
        let tierText = settings.qualityTierLabel.uppercased()
        return VStack(alignment: .leading, spacing: 10) {
            Text("PRO CAPTURE & METADATA")
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundStyle(settings.secondaryText)
                .padding(.horizontal, 4)

            VStack(spacing: 0) {
                Toggle(isOn: $settings.enableHDR) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("True HDR / EDR Capture")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(settings.primaryText)
                        Text("Captures 3× exposure brackets & embeds Apple ISO HDR Gain Map (glows in Apple Photos)")
                            .font(.caption)
                            .foregroundStyle(settings.secondaryText)
                    }
                }
                .tint(settings.toggleTintColor)
                .padding(14)

                Divider().overlay(settings.dividerColor)

                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("Sensor Capture Detail")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(settings.primaryText)
                        Spacer()
                        Text(settings.captureDetailMode.rawValue)
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundStyle(settings.accentForeground)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(settings.accentColor, in: Capsule())
                    }

                    // Reliable Material You segmented button bar (zero ScrollView/Picker conflict)
                    HStack(spacing: 6) {
                        ForEach(CaptureDetailMode.allCases) { mode in
                            let selected = settings.captureDetailMode == mode
                            Button {
                                withAnimation(.easeInOut(duration: 0.16)) {
                                    settings.captureDetailModeRaw = mode.rawValue
                                }
                            } label: {
                                Text(mode.rawValue)
                                    .font(.system(size: 13, weight: .bold, design: .monospaced))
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

                    Text("Uses iPhone 16 Pro 48MP / 24MP high-detail sensor readout for sharper 6K & 8K PhotoSpheres")
                        .font(.caption)
                        .foregroundStyle(settings.secondaryText)
                }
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
                            ? "Auto (Green): Waits until your hand reaches GREEN stability before filling the ring — prevents shaky shots."
                            : "Manual: Fills the capture ring over your chosen duration (\(String(format: "%.1fs", settings.dotLockDuration))) once aligned on a dot."
                    )
                        .font(.caption)
                        .foregroundStyle(settings.secondaryText)
                }
                .padding(14)

                Divider().overlay(settings.dividerColor)

                Toggle(isOn: $settings.tagGPSLocation) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("GPS Location Tagging")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(settings.primaryText)
                        Text("Embeds exact EXIF GPS coordinates & Photos map pin + True North compass heading")
                            .font(.caption)
                            .foregroundStyle(settings.secondaryText)
                    }
                }
                .tint(settings.toggleTintColor)
                .padding(14)

                Divider().overlay(settings.dividerColor)

                Toggle(isOn: $settings.autoCapPoles) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("On-Device Sky / Ceiling Auto-Cap")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(settings.primaryText)
                        Text("Smoothly fills uncaptured zenith & nadir poles with natural color gradients")
                            .font(.caption)
                            .foregroundStyle(settings.secondaryText)
                    }
                }
                .tint(settings.toggleTintColor)
                .padding(14)

                Divider().overlay(settings.dividerColor)

                Toggle(isOn: $settings.adaptiveNightFusion) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Adaptive Multi-Frame Fusion")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(settings.primaryText)
                        Text("Auto-blends multiple frames like Night Mode when still; switches to fast shutter if shaking")
                            .font(.caption)
                            .foregroundStyle(settings.secondaryText)
                    }
                }
                .tint(settings.toggleTintColor)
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
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(settings.tonalBorder, lineWidth: 0.9))
        }
    }

    // MARK: - Viewfinder HUD
    private var hudSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("VIEWFINDER HUD & AR GUIDES")
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundStyle(settings.secondaryText)
                .padding(.horizontal, 4)

            VStack(spacing: 0) {
                Toggle(isOn: $settings.showMiniRadar) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("3D Mini-Radar Coverage Globe")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(settings.primaryText)
                        Text("Live rotating corner wireframe sphere showing captured vs remaining angles")
                            .font(.caption)
                            .foregroundStyle(settings.secondaryText)
                    }
                }
                .tint(settings.toggleTintColor)
                .padding(14)

                Divider().overlay(settings.dividerColor)

                Toggle(isOn: $settings.showGhostPreview) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("AR Stitched Ghost Preview")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(settings.primaryText)
                        Text("Projects translucent 3D footprints of already-captured shots right in the viewfinder")
                            .font(.caption)
                            .foregroundStyle(settings.secondaryText)
                    }
                }
                .tint(settings.toggleTintColor)
                .padding(14)

                Divider().overlay(settings.dividerColor)

                Toggle(isOn: $settings.showTelemetryPill) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Top Telemetry Pill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(settings.primaryText)
                        Text("Show shutter speed, FPS & stability pill below top controls")
                            .font(.caption)
                            .foregroundStyle(settings.secondaryText)
                    }
                }
                .tint(settings.toggleTintColor)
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
                    .tint(settings.toggleTintColor)
                    .padding(14)

                    if settings.showStabilityGraph {
                        Divider().overlay(settings.dividerColor)

                        VStack(alignment: .leading, spacing: 8) {
                            Text("Stability Graph Style")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(settings.primaryText)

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
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(settings.tonalBorder, lineWidth: 0.9))
        }
    }

    // MARK: - Processing & System Dynamic Island
    private var processingSection: some View {
        let liveSupported = StitchJobManager.shared.areLiveActivitiesSupported
        return VStack(alignment: .leading, spacing: 10) {
            Text("PROCESSING & SYSTEM DYNAMIC ISLAND")
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundStyle(settings.secondaryText)
                .padding(.horizontal, 4)

            VStack(spacing: 0) {
                Toggle(isOn: $settings.backgroundProcessing) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Background Stitching")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(settings.primaryText)
                        Text("Runs stitching in the background so you can keep shooting or switch apps immediately")
                            .font(.caption)
                            .foregroundStyle(settings.secondaryText)
                    }
                }
                .tint(settings.toggleTintColor)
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
                                Text("System Dynamic Island")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(settings.primaryText)
                                Text(liveSupported ? "ENABLED" : "NEEDS EXTENSION")
                                    .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                                    .foregroundStyle(settings.accentForeground)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(settings.accentColor, in: Capsule())
                            }
                            Text(liveSupported
                                 ? "Real iOS Live Activity on Dynamic Island & Lock Screen (visible when you swipe Home or switch apps — iOS hides it while the app itself is open)"
                                 : "Enable Live Activities in iOS Settings -> SphereHDR and choose 'Keep App Extensions (Register App ID for Each Extension)' in SideStore")
                                .font(.caption)
                                .foregroundStyle(settings.secondaryText)
                        }
                    }
                    .tint(settings.toggleTintColor)

                    if settings.dynamicIslandEnabled {
                        HStack(spacing: 10) {
                            Button {
                                jobManager.runDynamicIslandTest()
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: "waveform.path.ecg")
                                    Text("Test System Island (10s)")
                                }
                                .font(.caption.weight(.bold))
                                .foregroundStyle(settings.accentForeground)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(settings.accentColor, in: Capsule())
                            }
                            .buttonStyle(.plain)

                            if !jobManager.liveActivityDiagnostic.isEmpty {
                                Text(jobManager.liveActivityDiagnostic)
                                    .font(.caption2)
                                    .foregroundStyle(settings.secondaryText)
                                    .lineLimit(3)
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
                .tint(settings.toggleTintColor)
                .padding(14)
            }
            .background(settings.cardBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(settings.tonalBorder, lineWidth: 0.9))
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
            .background(settings.elevatedSurface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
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
                        Text("Save captured linear HDR frames for 4K / 6K / 8K single or batch re-stitching")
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
    }

    private var footerView: some View {
        VStack(spacing: 3) {
            Text("SphereHDR v11.4.0 · True EDR Gain Map + BG Lock")
                .font(.caption2.monospaced())
                .foregroundStyle(settings.secondaryText.opacity(0.75))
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
