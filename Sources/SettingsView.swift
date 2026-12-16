import SwiftUI
import UserNotifications

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var modelManager = AIModelManager.shared

    @State private var rawSessionCount: Int = 0
    @State private var rawStorageMB: Double = 0
    @State private var showClearConfirm = false

    private let accentGold = Color(red: 1.0, green: 0.84, blue: 0.04)
    private let bgDark = Color(red: 0.04, green: 0.05, blue: 0.08)

    var body: some View {
        NavigationStack {
            ZStack {
                bgDark.ignoresSafeArea()

                ScrollView {
                    VStack(alignment: .leading, spacing: 22) {
                        // SECTION 1: 4 Distinct Offline Stitching Engines
                        VStack(alignment: .leading, spacing: 10) {
                            Text("STITCHING ENGINE")
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.55))
                                .padding(.horizontal, 4)

                            ForEach(StitchingEngine.allCases) { engine in
                                engineCard(engine)
                            }
                        }

                        // SECTION 2: Offline AI Model Downloads (ONNX Runtime)
                        VStack(alignment: .leading, spacing: 10) {
                            Text("OFFLINE AI MODEL DOWNLOADS (ONNX)")
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.55))
                                .padding(.horizontal, 4)

                            VStack(spacing: 0) {
                                ForEach(Array(OfflineAIModel.allCases.enumerated()), id: \.element.id) { idx, model in
                                    modelDownloadRow(model)
                                    if idx < OfflineAIModel.allCases.count - 1 {
                                        Divider().overlay(Color.white.opacity(0.08))
                                    }
                                }
                            }
                            .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .stroke(Color.white.opacity(0.08), lineWidth: 0.75)
                            )

                            if let err = modelManager.lastError {
                                Text(err)
                                    .font(.caption)
                                    .foregroundStyle(.red.opacity(0.9))
                                    .padding(.horizontal, 4)
                            }
                        }

                        // SECTION 3: Capture & Background AI
                        VStack(alignment: .leading, spacing: 10) {
                            Text("CAPTURE & BACKGROUND AI")
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.55))
                                .padding(.horizontal, 4)

                            VStack(spacing: 0) {
                                Toggle(isOn: $settings.backgroundProcessing) {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text("Background AI Processing")
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(.white)
                                        Text("Continues stitching if you switch apps or lock your phone, and notifies you when done.")
                                            .font(.caption)
                                            .foregroundStyle(.white.opacity(0.58))
                                    }
                                }
                                .tint(accentGold)
                                .padding(14)
                                .onChange(of: settings.backgroundProcessing) { _, enabled in
                                    if enabled {
                                        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
                                    }
                                }

                                Divider().overlay(Color.white.opacity(0.08))

                                Toggle(isOn: $settings.silentShutter) {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text("Silent Shutter")
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(.white)
                                        Text("Mutes the camera shutter click sound during auto-capture sequences.")
                                            .font(.caption)
                                            .foregroundStyle(.white.opacity(0.58))
                                    }
                                }
                                .tint(accentGold)
                                .padding(14)
                            }
                            .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .stroke(Color.white.opacity(0.08), lineWidth: 0.75)
                            )
                        }

                        // SECTION 4: Raw Sequence Lab
                        VStack(alignment: .leading, spacing: 10) {
                            Text("RAW SEQUENCE LAB")
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.55))
                                .padding(.horizontal, 4)

                            VStack(spacing: 0) {
                                Toggle(isOn: $settings.saveRawSessions) {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text("Auto-Save Raw HDR Sequences")
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(.white)
                                        Text("Saves Float16 linear EDR frames + gyro poses so you can test & compare all engines anytime without re-shooting.")
                                            .font(.caption)
                                            .foregroundStyle(.white.opacity(0.58))
                                    }
                                }
                                .tint(accentGold)
                                .padding(14)

                                Divider().overlay(Color.white.opacity(0.08))

                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("Saved Raw Captures")
                                            .font(.subheadline.weight(.medium))
                                            .foregroundStyle(.white)
                                        Text("\(rawSessionCount) sequence\(rawSessionCount == 1 ? "" : "s") · \(String(format: "%.1f MB", rawStorageMB))")
                                            .font(.caption.monospacedDigit())
                                            .foregroundStyle(.white.opacity(0.55))
                                    }
                                    Spacer()
                                    if rawSessionCount > 0 {
                                        Button("Clear All") {
                                            showClearConfirm = true
                                        }
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.red.opacity(0.9))
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 6)
                                        .background(Color.red.opacity(0.14), in: Capsule())
                                    }
                                }
                                .padding(14)
                            }
                            .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .stroke(Color.white.opacity(0.08), lineWidth: 0.75)
                            )
                        }

                        // Footer Info
                        VStack(spacing: 4) {
                            Text("SphereHDR v7.0.0 (Build 8)")
                                .font(.caption.weight(.semibold).monospaced())
                                .foregroundStyle(.white.opacity(0.45))
                            Text("OpenCV 5.1 AutoStitch · ONNX Runtime (SuperPoint / DISK + LightGlue) · 6-Band EDR")
                                .font(.caption2)
                                .foregroundStyle(.white.opacity(0.32))
                                .multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 8)
                    }
                    .padding(16)
                }
            }
            .navigationTitle("Stitch Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .fontWeight(.semibold)
                        .foregroundStyle(accentGold)
                }
            }
            .onAppear { refreshStorageStats() }
            .confirmationDialog(
                "Delete all saved raw capture sequences?",
                isPresented: $showClearConfirm,
                titleVisibility: .visible
            ) {
                Button("Delete All Raw Sequences", role: .destructive) {
                    RawSessionStore.clearAllSessions()
                    refreshStorageStats()
                }
                Button("Cancel", role: .cancel) {}
            }
        }
    }

    private func engineCard(_ engine: StitchingEngine) -> some View {
        let _ = modelManager.revision
        let isSelected = settings.engine == engine
        let isReady = engine.isReadyToUse

        return Button {
            if isReady {
                withAnimation(.easeInOut(duration: 0.16)) {
                    settings.engine = engine
                }
            } else if let req = engine.requiredModel {
                modelManager.startDownload(req)
            }
        } label: {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: engine.iconName)
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(isSelected ? accentGold : (isReady ? .white.opacity(0.75) : .white.opacity(0.35)))
                    .frame(width: 34, height: 34)
                    .background(
                        (isSelected ? accentGold.opacity(0.16) : Color.white.opacity(0.07)),
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                    )

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(engine.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(isReady ? .white : .white.opacity(0.7))

                        Text(isReady ? engine.badge : "TAP TO DOWNLOAD")
                            .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(isSelected ? .black : (isReady ? accentGold : Color.orange))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2.5)
                            .background(
                                isSelected ? accentGold : (isReady ? accentGold.opacity(0.16) : Color.orange.opacity(0.18)),
                                in: Capsule()
                            )

                        Spacer()

                        if isReady {
                            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                .font(.system(size: 18))
                                .foregroundStyle(isSelected ? accentGold : .white.opacity(0.28))
                        } else {
                            Image(systemName: "arrow.down.circle.fill")
                                .font(.system(size: 18))
                                .foregroundStyle(accentGold)
                        }
                    }

                    Text(engine.subtitle)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.6))
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(14)
            .background(
                isSelected ? accentGold.opacity(0.08) : Color.white.opacity(0.05),
                in: RoundedRectangle(cornerRadius: 16, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(isSelected ? accentGold.opacity(0.65) : Color.white.opacity(0.08), lineWidth: isSelected ? 1.2 : 0.75)
            )
        }
        .buttonStyle(.plain)
    }

    private func modelDownloadRow(_ model: OfflineAIModel) -> some View {
        let _ = modelManager.revision
        let installed = modelManager.isInstalled(model)
        let isDownloading = modelManager.activeDownloads.contains(model)
        let pct = modelManager.downloadProgress[model] ?? 0

        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.displayName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                    Text(installed ? "Installed offline · \(model.sizeLabel)" : "Not downloaded · \(model.sizeLabel)")
                        .font(.caption)
                        .foregroundStyle(installed ? .green.opacity(0.85) : .white.opacity(0.55))
                }
                Spacer()

                if isDownloading {
                    Button("Cancel") {
                        modelManager.cancelDownload(model)
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 6)
                    .background(Color.orange.opacity(0.15), in: Capsule())
                } else if installed {
                    Button("Delete") {
                        modelManager.deleteModel(model)
                        if settings.engine.requiredModel == model {
                            settings.engine = .opencvAutoStitch
                        }
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.red.opacity(0.9))
                    .padding(.horizontal, 11)
                    .padding(.vertical, 6)
                    .background(Color.red.opacity(0.14), in: Capsule())
                } else {
                    Button {
                        modelManager.startDownload(model)
                    } label: {
                        Label("Download", systemImage: "arrow.down.circle.fill")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(accentGold, in: Capsule())
                    }
                }
            }

            if isDownloading {
                HStack(spacing: 8) {
                    ProgressView(value: pct)
                        .tint(accentGold)
                    Text("\(Int(pct * 100))%")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(accentGold)
                        .frame(width: 34, alignment: .trailing)
                }
            }
        }
        .padding(14)
    }

    private func refreshStorageStats() {
        let sessions = RawSessionStore.listSessions()
        rawSessionCount = sessions.count
        let bytes = sessions.reduce(Int64(0)) { $0 + $1.totalBytes }
        rawStorageMB = Double(bytes) / (1024.0 * 1024.0)
    }
}
