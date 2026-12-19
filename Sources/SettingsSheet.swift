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
                            TextField("AIzaSy...", text: $controller.geminiAPIKey)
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
                } header: {
                    Text("Online Gemini AI")
                } footer: {
                    Text("Normal messages are translated by Gemini and auto-executed directly on your TV. Prefix any command with ! for raw ADB shell.")
                }

                Section("Multi-Model Failover Chain") {
                    ForEach(Array(GeminiAIService.defaultModels.enumerated()), id: \.offset) { idx, model in
                        HStack {
                            Text("\(idx + 1).")
                                .foregroundStyle(.secondary)
                                .font(.caption.monospacedDigit())
                            Text(model)
                                .font(.system(.subheadline, design: .monospaced))
                            Spacer()
                            if idx == 0 {
                                Text("Primary")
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
                        Text("TVPilot v1.0.0 (b1)")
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
