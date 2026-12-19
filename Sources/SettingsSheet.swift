import SwiftUI
import Darwin

struct SettingsSheet: View {
    @ObservedObject var controller: TVPilotController
    @ObservedObject var downloader: MultiStreamDownloader
    @Environment(\.dismiss) private var dismiss
    @State private var showKey = false
    @State private var copiedLogs = false
    @State private var offlineFilter: OfflineModelFilter = .all
    @State private var showCustomInput = false
    @State private var customRepoText = ""
    @State private var isAddingCustom = false
    @State private var customError: String? = nil

    private var uiS: CGFloat { CGFloat(controller.uiScale) }
    private var txtS: CGFloat { CGFloat(controller.textScale) }

    private var availableRAMGB: Double {
        Double(os_proc_available_memory()) / (1024.0 * 1024.0 * 1024.0)
    }

    private var filteredOfflineModels: [OfflineModelSpec] {
        switch offlineFilter {
        case .all: return downloader.catalog
        case .standard: return downloader.catalog.filter { !$0.isUncensored }
        case .uncensored: return downloader.catalog.filter { $0.isUncensored }
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16 * uiS) {
                    displayTypographyCard
                    aiModeCard
                    geminiAPICard
                    offlineModelsCard
                    handoverPriorityCard
                    adbAuthCard
                    diagnosticsCard
                    versionCard
                }
                .padding(.horizontal, 16 * uiS)
                .padding(.top, 8 * uiS)
                .padding(.bottom, 28 * uiS)
            }
            .scrollContentBackground(.hidden)
            .background(Color.clear)
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.ultraThinMaterial, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        dismiss()
                    } label: {
                        Text("Done")
                            .font(.system(size: 14 * txtS, weight: .semibold, design: .rounded))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12 * uiS)
                            .padding(.vertical, 5 * uiS)
                            .background(Capsule().fill(.ultraThinMaterial))
                            .overlay(Capsule().stroke(Color.white.opacity(0.20), lineWidth: 0.75))
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
        .presentationBackground(.ultraThinMaterial)
        .presentationCornerRadius(28)
        .presentationDetents([.large, .medium])
        .presentationDragIndicator(.visible)
    }

    // MARK: - 1. Display & Typography (Live Scaling + Preview)

    private var displayTypographyCard: some View {
        glassSection(title: "DISPLAY & TYPOGRAPHY", footer: "Drag sliders to see UI and text scale live. Pull sheet halfway down to preview the main screen behind.") {
            VStack(alignment: .leading, spacing: 8 * uiS) {
                HStack(spacing: 8 * uiS) {
                    Circle()
                        .fill(Color.green)
                        .frame(width: 8 * uiS, height: 8 * uiS)
                    Text(controller.connectedDevice?.name ?? "BRAVIA TV")
                        .font(.system(size: 13 * txtS, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white)
                    Spacer()
                    Text("LIVE PREVIEW")
                        .font(.system(size: 9.5 * txtS, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.6))
                        .padding(.horizontal, 7 * uiS)
                        .padding(.vertical, 2.5 * uiS)
                        .background(Capsule().fill(Color.white.opacity(0.08)))
                }

                Text("settings put global animator_duration_scale 0.5")
                    .font(.system(size: 12 * txtS, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.88))
                    .lineLimit(2)

                HStack(spacing: 8 * uiS) {
                    Label("0.5x Speed", systemImage: "hare.fill")
                        .font(.system(size: 11.5 * txtS, weight: .medium, design: .rounded))
                        .foregroundStyle(.white.opacity(0.92))
                        .padding(.horizontal, 10 * uiS)
                        .padding(.vertical, 5.5 * uiS)
                        .background(Capsule().fill(Color.white.opacity(0.10)))
                        .overlay(Capsule().stroke(Color.white.opacity(0.18), lineWidth: 0.75))

                    Text("Run")
                        .font(.system(size: 11.5 * txtS, weight: .semibold, design: .rounded))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 12 * uiS)
                        .padding(.vertical, 5.5 * uiS)
                        .background(Capsule().fill(Color.white))
                }
            }
            .padding(12 * uiS)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 14 * uiS, style: .continuous)
                    .fill(Color.black.opacity(0.28))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14 * uiS, style: .continuous)
                    .stroke(Color.white.opacity(0.12), lineWidth: 0.75)
            )

            glassDivider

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
                Slider(value: $controller.uiScale, in: 0.80...1.25)
                    .tint(.white)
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
                Slider(value: $controller.textScale, in: 0.80...1.35)
                    .tint(.white)
            }

            if abs(controller.uiScale - 1.0) > 0.005 || abs(controller.textScale - 1.0) > 0.005 {
                glassDivider
                Button {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                        controller.uiScale = 1.0
                        controller.textScale = 1.0
                    }
                } label: {
                    Text("Reset Scale to 100%")
                        .font(.system(size: 13 * txtS, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8 * uiS)
                        .background(Capsule().fill(Color.white.opacity(0.12)))
                        .overlay(Capsule().stroke(Color.white.opacity(0.18), lineWidth: 0.75))
                }
            }
        }
    }

    // MARK: - 2. AI Mode

    private var aiModeCard: some View {
        glassSection(title: "AI ROUTING") {
            HStack(spacing: 6 * uiS) {
                ForEach(AIMode.allCases) { mode in
                    let selected = controller.aiMode == mode
                    Button {
                        withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                            controller.aiMode = mode
                        }
                    } label: {
                        Text(mode.displayLabel)
                            .font(.system(size: 12 * txtS, weight: selected ? .semibold : .medium, design: .rounded))
                            .foregroundStyle(selected ? .black : .white.opacity(0.8))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8 * uiS)
                            .padding(.horizontal, 6 * uiS)
                            .background(
                                Capsule().fill(selected ? Color.white : Color.white.opacity(0.06))
                            )
                    }
                }
            }
            .padding(4 * uiS)
            .background(Capsule().fill(Color.black.opacity(0.25)))
            .overlay(Capsule().stroke(Color.white.opacity(0.12), lineWidth: 0.75))

            glassDivider

            Toggle(isOn: $controller.handsFreeMode) {
                VStack(alignment: .leading, spacing: 2 * uiS) {
                    Text("Hands-Free Mode")
                        .font(.system(size: 14 * txtS, weight: .medium, design: .rounded))
                        .foregroundStyle(.white)
                    Text("Auto-runs safe/tweak commands (dangerous ones always ask)")
                        .font(.system(size: 11.5 * txtS, design: .rounded))
                        .foregroundStyle(.white.opacity(0.55))
                }
            }
            .tint(.white.opacity(0.85))
        }
    }

    // MARK: - 3. Gemini API

    private var geminiAPICard: some View {
        glassSection(title: "GEMINI API · KEYCHAIN ENCRYPTED", footer: controller.modelsStatus) {
            HStack(spacing: 10 * uiS) {
                if showKey {
                    TextField("Gemini API Key", text: $controller.geminiAPIKey)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .font(.system(size: 13.5 * txtS, design: .monospaced))
                        .foregroundStyle(.white)
                } else {
                    SecureField("Paste Gemini API Key", text: $controller.geminiAPIKey)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .font(.system(size: 14 * txtS, design: .rounded))
                        .foregroundStyle(.white)
                }
                Button {
                    showKey.toggle()
                } label: {
                    Image(systemName: showKey ? "eye.slash" : "eye")
                        .font(.system(size: 14 * uiS))
                        .foregroundStyle(.white.opacity(0.65))
                }
            }
            .padding(.horizontal, 12 * uiS)
            .padding(.vertical, 10 * uiS)
            .background(RoundedRectangle(cornerRadius: 12 * uiS, style: .continuous).fill(Color.black.opacity(0.25)))
            .overlay(RoundedRectangle(cornerRadius: 12 * uiS, style: .continuous).stroke(Color.white.opacity(0.12), lineWidth: 0.75))

            Button {
                Task { await controller.refreshModels(silent: false) }
            } label: {
                HStack {
                    Label(controller.isRefreshingModels ? "Refreshing Online Models…" : "Refresh Online Models", systemImage: "arrow.clockwise")
                        .font(.system(size: 13.5 * txtS, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white)
                    Spacer()
                    if controller.isRefreshingModels {
                        ProgressView().scaleEffect(0.8 * uiS).tint(.white)
                    }
                }
                .padding(.horizontal, 12 * uiS)
                .padding(.vertical, 10 * uiS)
                .background(RoundedRectangle(cornerRadius: 12 * uiS, style: .continuous).fill(Color.white.opacity(0.08)))
                .overlay(RoundedRectangle(cornerRadius: 12 * uiS, style: .continuous).stroke(Color.white.opacity(0.14), lineWidth: 0.75))
            }
            .disabled(controller.isRefreshingModels || controller.geminiAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .opacity(controller.geminiAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0.45 : 1.0)
        }
    }

    // MARK: - 4. Offline Models (Live HF Refresh + Uncensored + Custom URL + RAM Guard)

    private var offlineModelsCard: some View {
        glassSection(
            title: "OFFLINE MODELS · METAL GPU · 8-STREAM",
            footer: "\(downloader.catalogStatus). Available app RAM: \(String(format: "%.1f GB", availableRAMGB))."
        ) {
            // Refresh + Custom Paste action row
            HStack(spacing: 8 * uiS) {
                Button {
                    Task { await downloader.refreshLatestCatalog() }
                } label: {
                    HStack(spacing: 6 * uiS) {
                        if downloader.isRefreshingCatalog {
                            ProgressView().scaleEffect(0.75 * uiS).tint(.black)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 12.5 * uiS, weight: .semibold))
                        }
                        Text(downloader.isRefreshingCatalog ? "Refreshing…" : "Refresh Latest")
                            .font(.system(size: 12.5 * txtS, weight: .semibold, design: .rounded))
                    }
                    .foregroundStyle(.black)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8.5 * uiS)
                    .background(Capsule().fill(Color.white))
                }
                .disabled(downloader.isRefreshingCatalog)

                Button {
                    withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                        showCustomInput.toggle()
                        customError = nil
                    }
                } label: {
                    Label("Custom HF", systemImage: showCustomInput ? "xmark" : "plus")
                        .font(.system(size: 12.5 * txtS, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12 * uiS)
                        .padding(.vertical, 8.5 * uiS)
                        .background(Capsule().fill(Color.white.opacity(0.12)))
                        .overlay(Capsule().stroke(Color.white.opacity(0.18), lineWidth: 0.75))
                }
            }

            if showCustomInput {
                VStack(alignment: .leading, spacing: 8 * uiS) {
                    TextField("bartowski/Dolphin3.0-Llama3.2-3B-GGUF or .gguf URL", text: $customRepoText)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .font(.system(size: 12.5 * txtS, design: .monospaced))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10 * uiS)
                        .padding(.vertical, 8 * uiS)
                        .background(RoundedRectangle(cornerRadius: 10 * uiS, style: .continuous).fill(Color.black.opacity(0.30)))
                        .overlay(RoundedRectangle(cornerRadius: 10 * uiS, style: .continuous).stroke(Color.white.opacity(0.14), lineWidth: 0.75))

                    HStack {
                        Button {
                            Task {
                                isAddingCustom = true
                                customError = nil
                                do {
                                    _ = try await downloader.addCustomModel(input: customRepoText)
                                    customRepoText = ""
                                    showCustomInput = false
                                } catch {
                                    customError = error.localizedDescription
                                }
                                isAddingCustom = false
                            }
                        } label: {
                            HStack(spacing: 6) {
                                if isAddingCustom {
                                    ProgressView().scaleEffect(0.7).tint(.black)
                                }
                                Text(isAddingCustom ? "Resolving…" : "Resolve & Download")
                                    .font(.system(size: 12 * txtS, weight: .semibold, design: .rounded))
                            }
                            .foregroundStyle(.black)
                            .padding(.horizontal, 14 * uiS)
                            .padding(.vertical, 7 * uiS)
                            .background(Capsule().fill(Color.white))
                        }
                        .disabled(isAddingCustom || customRepoText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                        Spacer()
                    }

                    if let err = customError {
                        Text(err)
                            .font(.system(size: 11 * txtS, design: .rounded))
                            .foregroundStyle(.red.opacity(0.9))
                    }
                }
                .padding(10 * uiS)
                .background(RoundedRectangle(cornerRadius: 12 * uiS, style: .continuous).fill(Color.white.opacity(0.05)))
            }

            // Filter Pill: All · Standard · Uncensored
            HStack(spacing: 5 * uiS) {
                ForEach(OfflineModelFilter.allCases) { f in
                    let active = offlineFilter == f
                    Button {
                        withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                            offlineFilter = f
                        }
                    } label: {
                        Text(f.rawValue)
                            .font(.system(size: 11.5 * txtS, weight: active ? .semibold : .medium, design: .rounded))
                            .foregroundStyle(active ? .black : .white.opacity(0.78))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6.5 * uiS)
                            .background(Capsule().fill(active ? Color.white : Color.clear))
                    }
                }
            }
            .padding(3.5 * uiS)
            .background(Capsule().fill(Color.black.opacity(0.25)))
            .overlay(Capsule().stroke(Color.white.opacity(0.12), lineWidth: 0.75))

            // Loaded model RAM Unload pill
            if let loadedName = controller.loadedLocalModelName {
                HStack {
                    Label("Loaded in RAM: \(loadedName)", systemImage: "memorychip")
                        .font(.system(size: 11.5 * txtS, weight: .medium, design: .rounded))
                        .foregroundStyle(.white.opacity(0.8))
                        .lineLimit(1)
                    Spacer()
                    Button("Unload") {
                        Task { await controller.unloadLocalModel() }
                    }
                    .font(.system(size: 11 * txtS, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10 * uiS)
                    .padding(.vertical, 4 * uiS)
                    .background(Capsule().fill(Color.white.opacity(0.14)))
                }
                .padding(.horizontal, 10 * uiS)
                .padding(.vertical, 7 * uiS)
                .background(RoundedRectangle(cornerRadius: 11 * uiS, style: .continuous).fill(Color.white.opacity(0.06)))
            }

            glassDivider

            ForEach(Array(filteredOfflineModels.enumerated()), id: \.element.id) { idx, spec in
                if idx > 0 { glassDivider }
                offlineModelRow(spec)
            }
        }
    }

    @ViewBuilder
    private func offlineModelRow(_ spec: OfflineModelSpec) -> some View {
        let isDownloaded = downloader.downloadedIDs.contains(spec.id)
        let st = downloader.states[spec.id]
        let isActive = downloader.activeOfflineModelID == spec.id
        let fitsRAM = spec.estimatedRAMGB <= max(2.8, availableRAMGB + 0.3)

        VStack(alignment: .leading, spacing: 8 * uiS) {
            HStack(spacing: 10 * uiS) {
                VStack(alignment: .leading, spacing: 3 * uiS) {
                    HStack(spacing: 6 * uiS) {
                        Text(spec.name)
                            .font(.system(size: 14 * txtS, weight: .semibold, design: .rounded))
                            .foregroundStyle(.white)
                            .lineLimit(1)

                        if spec.isUncensored {
                            Text("Uncensored")
                                .font(.system(size: 9.5 * txtS, weight: .semibold, design: .rounded))
                                .foregroundStyle(.orange)
                                .padding(.horizontal, 6 * uiS)
                                .padding(.vertical, 2 * uiS)
                                .background(Capsule().fill(Color.orange.opacity(0.16)))
                        }
                    }

                    HStack(spacing: 6 * uiS) {
                        Text("\(spec.subtitle) · \(spec.sizeLabel)")
                            .font(.system(size: 11 * txtS, design: .rounded))
                            .foregroundStyle(.white.opacity(0.55))
                            .lineLimit(2)
                    }

                    Text(fitsRAM ? "Fits iPhone · ~\(String(format: "%.1f GB", spec.estimatedRAMGB)) RAM" : "Tight RAM · ~\(String(format: "%.1f GB", spec.estimatedRAMGB))")
                        .font(.system(size: 10 * txtS, weight: .medium, design: .monospaced))
                        .foregroundStyle(fitsRAM ? Color.green.opacity(0.85) : Color.orange.opacity(0.85))
                }
                Spacer()
                if let st = st, st.isDownloading {
                    Button("Cancel") {
                        downloader.cancelDownload(spec.id)
                    }
                    .font(.system(size: 12 * txtS, weight: .semibold, design: .rounded))
                    .foregroundStyle(.red.opacity(0.9))
                } else if isDownloaded {
                    HStack(spacing: 10 * uiS) {
                        if isActive {
                            Text("Active")
                                .font(.system(size: 12 * txtS, weight: .semibold, design: .rounded))
                                .foregroundStyle(.green)
                        } else {
                            Button("Use") {
                                downloader.activeOfflineModelID = spec.id
                            }
                            .font(.system(size: 12 * txtS, weight: .semibold, design: .rounded))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10 * uiS)
                            .padding(.vertical, 4 * uiS)
                            .background(Capsule().fill(Color.white.opacity(0.14)))
                        }
                        Button(role: .destructive) {
                            downloader.deleteModel(spec)
                        } label: {
                            Image(systemName: "trash")
                                .font(.system(size: 12.5 * uiS))
                                .foregroundStyle(.red.opacity(0.85))
                        }
                    }
                } else {
                    Button {
                        downloader.startDownload(spec)
                    } label: {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.system(size: 22 * uiS))
                            .foregroundStyle(.white)
                    }
                }
            }

            if let st = st, st.isDownloading {
                ProgressView(value: st.progress)
                    .tint(.white)
                HStack {
                    Text(st.isMerging ? "Finalizing file…" : "\(st.activeStreams) streams · \(st.speedLabel)")
                        .font(.system(size: 10.5 * txtS, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.6))
                    Spacer()
                    Text("\(Int(st.progress * 100))%\(st.etaLabel.isEmpty ? "" : " · " + st.etaLabel)")
                        .font(.system(size: 10.5 * txtS, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.6))
                }
            } else if let err = st?.error {
                Text(err)
                    .font(.system(size: 11 * txtS, design: .rounded))
                    .foregroundStyle(.red.opacity(0.9))
            }
        }
        .padding(.vertical, 2 * uiS)
    }

    // MARK: - 5. Online Handover Priority (Tap to Pin Primary)

    private var handoverPriorityCard: some View {
        glassSection(
            title: "ONLINE AUTO-HANDOVER PRIORITY",
            footer: "Tap any model to pin it as #1 Primary, or tap Auto to let TVPilot pick the fastest working model."
        ) {
            HStack {
                Text(controller.pinnedOnlineModel.isEmpty ? "Mode: Auto Best-First" : "Pinned: \(controller.pinnedOnlineModel)")
                    .font(.system(size: 12 * txtS, weight: .medium, design: .rounded))
                    .foregroundStyle(.white.opacity(0.75))
                    .lineLimit(1)
                Spacer()
                if !controller.pinnedOnlineModel.isEmpty {
                    Button("Auto") {
                        controller.pinnedOnlineModel = ""
                    }
                    .font(.system(size: 11 * txtS, weight: .semibold, design: .rounded))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 10 * uiS)
                    .padding(.vertical, 4 * uiS)
                    .background(Capsule().fill(Color.white))
                }
            }

            glassDivider

            ForEach(Array(controller.availableModels.prefix(8).enumerated()), id: \.offset) { idx, model in
                if idx > 0 { glassDivider }
                let isPinned = controller.pinnedOnlineModel == model
                Button {
                    controller.pinnedOnlineModel = isPinned ? "" : model
                } label: {
                    HStack(spacing: 8 * uiS) {
                        Text("\(idx + 1).")
                            .foregroundStyle(.white.opacity(0.45))
                            .font(.system(size: 12 * txtS, design: .monospaced))
                        Text(model)
                            .font(.system(size: 13 * txtS, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.92))
                            .lineLimit(1)
                        Spacer()
                        if isPinned {
                            Label("Pinned", systemImage: "pin.fill")
                                .font(.system(size: 10 * txtS, weight: .semibold, design: .rounded))
                                .foregroundStyle(.black)
                                .padding(.horizontal, 8 * uiS)
                                .padding(.vertical, 3 * uiS)
                                .background(Capsule().fill(Color.white))
                        } else if idx == 0 && controller.pinnedOnlineModel.isEmpty {
                            Text("Primary")
                                .font(.system(size: 10.5 * txtS, weight: .semibold, design: .rounded))
                                .foregroundStyle(.white.opacity(0.75))
                                .padding(.horizontal, 8 * uiS)
                                .padding(.vertical, 3 * uiS)
                                .background(Capsule().fill(Color.white.opacity(0.10)))
                        }
                    }
                    .padding(.vertical, 2 * uiS)
                }
            }
        }
    }

    // MARK: - 6. ADB Auth

    private var adbAuthCard: some View {
        glassSection(title: "ADB AUTHENTICATION") {
            HStack {
                Text("RSA-2048 Key")
                    .font(.system(size: 14 * txtS, weight: .medium, design: .rounded))
                    .foregroundStyle(.white)
                Spacer()
                Text(controller.keyFingerprint)
                    .font(.system(size: 12 * txtS, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.55))
            }
            glassDivider
            Button(role: .destructive) {
                Task { await controller.resetRSAKey() }
            } label: {
                Text("Regenerate RSA Key")
                    .font(.system(size: 13.5 * txtS, weight: .semibold, design: .rounded))
                    .foregroundStyle(.red.opacity(0.92))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 2 * uiS)
            }
        }
    }

    // MARK: - 6b. Diagnostics & Logs

    private var diagnosticsCard: some View {
        glassSection(
            title: "DIAGNOSTICS & TELEMETRY",
            footer: "Copies full iPhone hardware, OS, RAM, network, Live Activity, offline download, and connected Android TV ADB telemetry (API key redacted)."
        ) {
            Button {
                Task {
                    _ = await controller.copyFullDiagnosticsLog()
                    copiedLogs = true
                    try? await Task.sleep(nanoseconds: 2_500_000_000)
                    copiedLogs = false
                }
            } label: {
                HStack(spacing: 8 * uiS) {
                    if controller.isCopyingLogs {
                        ProgressView().scaleEffect(0.8 * uiS).tint(.black)
                    } else {
                        Image(systemName: copiedLogs ? "checkmark.circle.fill" : "doc.on.clipboard.fill")
                            .font(.system(size: 14 * uiS, weight: .semibold))
                    }
                    Text(copiedLogs ? "Full Logs Copied" : "Copy Full App & Device Logs")
                        .font(.system(size: 13.5 * txtS, weight: .semibold, design: .rounded))
                }
                .foregroundStyle(copiedLogs ? .white : .black)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10 * uiS)
                .background(Capsule().fill(copiedLogs ? Color.green.opacity(0.85) : Color.white))
            }
            .disabled(controller.isCopyingLogs)
        }
    }

    // MARK: - 7. Version

    private var versionCard: some View {
        glassSection(title: "ABOUT") {
            HStack {
                Text("Version")
                    .font(.system(size: 14 * txtS, weight: .medium, design: .rounded))
                    .foregroundStyle(.white)
                Spacer()
                Text("TVPilot 2.1.0 (11)")
                    .font(.system(size: 13 * txtS, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.6))
            }
        }
    }

    // MARK: - Reusable Frosted Glass Section

    @ViewBuilder
    private func glassSection<Content: View>(
        title: String,
        footer: String? = nil,
        @ViewBuilder content: () -> Content
    ) -> some View {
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
            .background(
                RoundedRectangle(cornerRadius: 20 * uiS, style: .continuous)
                    .fill(.ultraThinMaterial)
                    .overlay(
                        RoundedRectangle(cornerRadius: 20 * uiS, style: .continuous)
                            .fill(Color.white.opacity(0.03))
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 20 * uiS, style: .continuous)
                    .stroke(
                        LinearGradient(
                            colors: [Color.white.opacity(0.20), Color.white.opacity(0.05)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 0.75
                    )
            )

            if let footer = footer, !footer.isEmpty {
                Text(footer)
                    .font(.system(size: 11.5 * txtS, design: .rounded))
                    .foregroundStyle(.white.opacity(0.45))
                    .padding(.horizontal, 6 * uiS)
            }
        }
    }

    private var glassDivider: some View {
        Rectangle()
            .fill(Color.white.opacity(0.09))
            .frame(height: 0.6)
    }
}
