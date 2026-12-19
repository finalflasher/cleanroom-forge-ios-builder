import SwiftUI

struct SettingsSheet: View {
    @ObservedObject var controller: TVPilotController
    @ObservedObject var downloader: MultiStreamDownloader
    @Environment(\.dismiss) private var dismiss
    @State private var showKey = false

    var body: some View {
        NavigationStack {
            Form {
                Section("AI Mode") {
                    Picker("Routing", selection: $controller.aiMode) {
                        ForEach(AIMode.allCases) { mode in
                            Text(mode.displayLabel).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)

                    Toggle("Hands-Free Mode (Auto-Agree)", isOn: $controller.handsFreeMode)
                }

                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("UI Scale")
                            Spacer()
                            Text("\(Int(controller.uiScale * 100))%")
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                        Slider(value: $controller.uiScale, in: 0.85...1.20, step: 0.05)
                            .tint(.white)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Text Size")
                            Spacer()
                            Text("\(Int(controller.textScale * 100))%")
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                        Slider(value: $controller.textScale, in: 0.85...1.30, step: 0.05)
                            .tint(.white)
                    }

                    if controller.uiScale != 1.0 || controller.textScale != 1.0 {
                        Button("Reset Scale to 100%") {
                            controller.uiScale = 1.0
                            controller.textScale = 1.0
                        }
                    }
                } header: {
                    Text("Display & Typography")
                }

                Section {
                    HStack {
                        if showKey {
                            TextField("Gemini API Key", text: $controller.geminiAPIKey)
                                .autocorrectionDisabled()
                                .textInputAutocapitalization(.never)
                                .font(.system(.body, design: .monospaced))
                        } else {
                            SecureField("Paste Gemini API Key", text: $controller.geminiAPIKey)
                                .autocorrectionDisabled()
                                .textInputAutocapitalization(.never)
                        }
                        Button {
                            showKey.toggle()
                        } label: {
                            Image(systemName: showKey ? "eye.slash" : "eye")
                                .foregroundStyle(.secondary)
                        }
                    }

                    Button {
                        Task { await controller.refreshModels(silent: false) }
                    } label: {
                        HStack {
                            Label(controller.isRefreshingModels ? "Refreshing…" : "Refresh Available Models", systemImage: "arrow.clockwise")
                            Spacer()
                            if controller.isRefreshingModels {
                                ProgressView().scaleEffect(0.8)
                            }
                        }
                    }
                    .disabled(controller.isRefreshingModels || controller.geminiAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                } header: {
                    Text("Gemini API · Keychain Encrypted")
                } footer: {
                    Text(controller.modelsStatus)
                }

                Section {
                    ForEach(OfflineModelCatalog.all) { spec in
                        offlineModelRow(spec)
                    }
                } header: {
                    Text("Offline Models · 8-Stream High-Speed Download")
                } footer: {
                    Text("Models download over 8 parallel high-speed HTTP streams and stay saved locally on your iPhone.")
                }

                Section("Online Auto-Handover Priority") {
                    ForEach(Array(controller.availableModels.prefix(8).enumerated()), id: \.offset) { idx, model in
                        HStack {
                            Text("\(idx + 1).")
                                .foregroundStyle(.secondary)
                                .font(.caption.monospacedDigit())
                            Text(model)
                                .font(.system(.subheadline, design: .monospaced))
                            Spacer()
                            if idx == 0 {
                                Text("Primary")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                Section("ADB Authentication") {
                    HStack {
                        Text("RSA-2048 Key")
                        Spacer()
                        Text(controller.keyFingerprint)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    Button("Regenerate RSA Key", role: .destructive) {
                        Task { await controller.resetRSAKey() }
                    }
                }

                Section {
                    HStack {
                        Text("Version")
                        Spacer()
                        Text("TVPilot 1.2.0 (3)")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    @ViewBuilder
    private func offlineModelRow(_ spec: OfflineModelSpec) -> some View {
        let isDownloaded = downloader.downloadedIDs.contains(spec.id)
        let st = downloader.states[spec.id]
        let isActive = downloader.activeOfflineModelID == spec.id

        VStack(alignment: .leading, spacing: 8) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(spec.name)
                        .font(.subheadline.weight(.semibold))
                    Text("\(spec.subtitle) · \(spec.sizeLabel)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if let st = st, st.isDownloading {
                    Button("Cancel") {
                        downloader.cancelDownload(spec.id)
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.red)
                } else if isDownloaded {
                    HStack(spacing: 10) {
                        if isActive {
                            Text("Active")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.green)
                        } else {
                            Button("Use") {
                                downloader.activeOfflineModelID = spec.id
                            }
                            .font(.caption.weight(.semibold))
                        }
                        Button(role: .destructive) {
                            downloader.deleteModel(spec)
                        } label: {
                            Image(systemName: "trash")
                                .font(.caption)
                        }
                    }
                } else {
                    Button {
                        downloader.startDownload(spec)
                    } label: {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.title3)
                            .foregroundStyle(.white)
                    }
                }
            }

            if let st = st, st.isDownloading {
                ProgressView(value: st.progress)
                    .tint(.white)
                HStack {
                    Text(st.isMerging ? "Finalizing file…" : "\(st.activeStreams) streams · \(st.speedLabel)")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("\(Int(st.progress * 100))%\(st.etaLabel.isEmpty ? "" : " · " + st.etaLabel)")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                }
            } else if let err = st?.error {
                Text(err)
                    .font(.caption2)
                    .foregroundStyle(.red)
            }
        }
        .padding(.vertical, 3)
    }
}
