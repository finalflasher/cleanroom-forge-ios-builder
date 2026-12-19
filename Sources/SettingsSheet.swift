import SwiftUI

struct SettingsSheet: View {
    @ObservedObject var controller: TVPilotController
    @Environment(\.dismiss) private var dismiss
    @State private var showKey = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack {
                        if showKey {
                            TextField("Paste Gemini API Key", text: $controller.geminiAPIKey)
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
                            Label(controller.isRefreshingModels ? "Refreshing Live Models…" : "Refresh Available Models", systemImage: "arrow.triangle.2.circlepath")
                            Spacer()
                            if controller.isRefreshingModels {
                                ProgressView().scaleEffect(0.8)
                            }
                        }
                    }
                    .disabled(controller.isRefreshingModels || controller.geminiAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                } header: {
                    Text("Gemini API (Encrypted in iOS Keychain)")
                } footer: {
                    Text(controller.modelsStatus)
                }

                Section("Automation & Fallback") {
                    Toggle(isOn: $controller.handsFreeMode) {
                        Label("Hands-Free Mode (Auto-Agree)", systemImage: "bolt.circle.fill")
                    }
                    Toggle(isOn: $controller.offlineAIMode) {
                        Label("Offline AI Mode (No Internet)", systemImage: "wifi.slash")
                    }
                }

                Section("Auto-Handover Chain (Best → Next Best)") {
                    ForEach(Array(controller.availableModels.prefix(10).enumerated()), id: \.offset) { idx, model in
                        HStack {
                            Text("\(idx + 1).")
                                .foregroundStyle(.secondary)
                                .font(.caption.monospacedDigit())
                            Text(model)
                                .font(.system(.subheadline, design: .monospaced))
                            Spacer()
                            if idx == 0 {
                                Text("Best")
                                    .font(.caption2.bold())
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(Color.green.opacity(0.2))
                                    .foregroundStyle(.green)
                                    .clipShape(Capsule())
                            }
                        }
                    }
                }

                Section("ADB RSA-2048 Key") {
                    HStack {
                        Text("Fingerprint")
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
                        Text("TVPilot v1.1.0 (b2)")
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
}
