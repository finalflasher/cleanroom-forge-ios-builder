import Foundation
import SwiftUI
import UIKit

@MainActor
final class TVPilotController: ObservableObject {
    @Published var connectedDevice: TVDevice?
    @Published var isConnecting: Bool = false
    @Published var isBusy: Bool = false
    @Published var entries: [TerminalEntry] = []
    @Published var recentDevices: [TVDevice] = []
    @Published var availableModels: [String] = GeminiAIService.fallbackModels
    @Published var isRefreshingModels: Bool = false
    @Published var modelsStatus: String = "Tap Refresh to fetch active models"

    @Published var aiMode: AIMode {
        didSet { UserDefaults.standard.set(aiMode.rawValue, forKey: "tvpilot.aiMode") }
    }
    @Published var handsFreeMode: Bool {
        didSet { UserDefaults.standard.set(handsFreeMode, forKey: "tvpilot.handsFreeMode") }
    }
    @Published var uiScale: Double {
        didSet { UserDefaults.standard.set(uiScale, forKey: "tvpilot.uiScale") }
    }
    @Published var textScale: Double {
        didSet { UserDefaults.standard.set(textScale, forKey: "tvpilot.textScale") }
    }
    @Published var geminiAPIKey: String {
        didSet { KeychainHelper.save(geminiAPIKey, account: "gemini_api_key") }
    }
    @Published var keyFingerprint: String = "…"

    private var handshakeHistory: [HandshakeTurn] = []
    let adb = ADBClient()
    let scanner = WiFiScanner()
    let downloader = MultiStreamDownloader.shared
    private let gemini = GeminiAIService()

    init() {
        if let kcKey = KeychainHelper.load(account: "gemini_api_key"), !kcKey.isEmpty {
            self.geminiAPIKey = kcKey
        } else if let legacy = UserDefaults.standard.string(forKey: "tvpilot.geminiApiKey"), !legacy.isEmpty {
            self.geminiAPIKey = legacy
            KeychainHelper.save(legacy, account: "gemini_api_key")
            UserDefaults.standard.removeObject(forKey: "tvpilot.geminiApiKey")
        } else {
            self.geminiAPIKey = ""
        }

        if let rawMode = UserDefaults.standard.string(forKey: "tvpilot.aiMode"), let m = AIMode(rawValue: rawMode) {
            self.aiMode = m
        } else {
            self.aiMode = .hybrid
        }

        if UserDefaults.standard.object(forKey: "tvpilot.handsFreeMode") == nil {
            self.handsFreeMode = true
        } else {
            self.handsFreeMode = UserDefaults.standard.bool(forKey: "tvpilot.handsFreeMode")
        }

        let savedUI = UserDefaults.standard.double(forKey: "tvpilot.uiScale")
        self.uiScale = (savedUI >= 0.80 && savedUI <= 1.25) ? savedUI : 1.0

        let savedTxt = UserDefaults.standard.double(forKey: "tvpilot.textScale")
        self.textScale = (savedTxt >= 0.80 && savedTxt <= 1.35) ? savedTxt : 1.0

        if let savedModels = UserDefaults.standard.stringArray(forKey: "tvpilot.availableModels"), !savedModels.isEmpty {
            self.availableModels = savedModels
        }
        if let data = UserDefaults.standard.data(forKey: "tvpilot.recentDevices"),
           let saved = try? JSONDecoder().decode([TVDevice].self, from: data) {
            self.recentDevices = saved
        }

        entries.append(TerminalEntry(
            kind: .system,
            title: "TVPilot",
            body: "Select your Android TV above to begin. Type normally for AI control, or prefix with ! for raw ADB."
        ))

        Task {
            self.keyFingerprint = await adb.keyFingerprint()
            if !self.geminiAPIKey.isEmpty {
                await self.refreshModels(silent: true)
            }
        }
    }

    func refreshModels(silent: Bool = false) async {
        guard !geminiAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            modelsStatus = "Enter Gemini API Key first"
            return
        }
        isRefreshingModels = true
        modelsStatus = "Fetching active models…"
        do {
            let live = try await gemini.fetchAvailableModels(apiKey: geminiAPIKey)
            availableModels = live
            UserDefaults.standard.set(live, forKey: "tvpilot.availableModels")
            modelsStatus = "\(live.count) active models · Best: \(live.first ?? "-")"
            if !silent {
                entries.append(TerminalEntry(
                    kind: .system,
                    title: "Models Updated (\(live.count))",
                    body: live.prefix(5).joined(separator: " → ")
                ))
            }
        } catch {
            modelsStatus = error.localizedDescription
            if !silent {
                entries.append(TerminalEntry(kind: .error, title: "Model Refresh Failed", body: error.localizedDescription))
            }
        }
        isRefreshingModels = false
    }

    func connect(to device: TVDevice) async {
        isConnecting = true
        entries.append(TerminalEntry(kind: .system, title: "Connecting", body: "\(device.host):\(String(device.port))"))
        do {
            let banner = try await adb.connect(host: device.host, port: device.port)
            var updated = device
            if let model = try? await adb.executeShell("getprop ro.product.model").trimmingCharacters(in: .whitespacesAndNewlines), !model.isEmpty {
                updated.model = model
                updated.name = model
            }
            if let ver = try? await adb.executeShell("getprop ro.build.version.release").trimmingCharacters(in: .whitespacesAndNewlines), !ver.isEmpty {
                updated.androidVersion = "Android \(ver)"
            }
            connectedDevice = updated
            saveRecent(updated)
            entries.append(TerminalEntry(
                kind: .system,
                title: updated.name,
                body: "Connected · \(updated.host):\(String(updated.port)) · \(updated.androidVersion ?? banner)"
            ))
        } catch {
            connectedDevice = nil
            entries.append(TerminalEntry(kind: .error, title: "Connection Failed", body: error.localizedDescription))
        }
        isConnecting = false
    }

    func disconnect() async {
        await adb.disconnect()
        connectedDevice = nil
        entries.append(TerminalEntry(kind: .system, title: "Disconnected", body: "ADB session closed."))
    }

    func resetRSAKey() async {
        await adb.resetAuthKey()
        keyFingerprint = await adb.keyFingerprint()
        entries.append(TerminalEntry(kind: .system, title: "RSA Key Reset", body: keyFingerprint))
    }

    @Published var isCopyingLogs: Bool = false

    func copyFullDiagnosticsLog() async -> Int {
        isCopyingLogs = true
        defer { isCopyingLogs = false }
        let report = await DiagnosticsLogger.shared.buildFullReport(controller: self)
        UIPasteboard.general.string = report
        DiagnosticsLogger.shared.log("LOG", "Copied full diagnostics log (\(report.count) chars)")
        return report.count
    }

    func clearTerminal() {
        entries.removeAll()
        handshakeHistory.removeAll()
    }

    func submit(input rawInput: String) async {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if trimmed.hasPrefix("!") {
            let cmd = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cmd.isEmpty else { return }
            entries.append(TerminalEntry(kind: .userRaw, title: "Raw ADB", body: cmd, badge: "ADB"))
            await runADBCommand(cmd, userPrompt: trimmed)
        } else if aiMode == .offlineOnly {
            entries.append(TerminalEntry(kind: .userAI, title: "Prompt", body: trimmed, badge: "Offline"))
            await runOfflineAI(prompt: trimmed)
        } else {
            entries.append(TerminalEntry(kind: .userAI, title: "Prompt", body: trimmed, badge: handsFreeMode ? "Auto" : "Preview"))
            await runOnlineAI(prompt: trimmed)
        }
    }

    func runQuickTweak(_ tweak: QuickTweak) async {
        entries.append(TerminalEntry(kind: .userRaw, title: tweak.label, body: tweak.command, badge: "Quick"))
        await runADBCommand(tweak.command, userPrompt: tweak.label)
    }

    func approvePendingCommand(entryID: UUID) async {
        guard let idx = entries.firstIndex(where: { $0.id == entryID }),
              let cmd = entries[idx].pendingCommand else { return }
        let orig = entries[idx].originalPrompt ?? cmd
        entries[idx].pendingCommand = nil
        await runADBCommand(cmd, userPrompt: orig)
    }

    func runOfflineAI(prompt: String) async {
        isBusy = true
        let ctx = "\(connectedDevice?.name ?? "Android TV") (\(connectedDevice?.androidVersion ?? "Android"))"

        // Use real downloaded GGUF model via on-device Metal llama.cpp if available
        if let spec = OfflineModelCatalog.all.first(where: { $0.id == downloader.activeOfflineModelID })
            ?? OfflineModelCatalog.all.first(where: { downloader.downloadedIDs.contains($0.id) }) {
            let modelURL = downloader.fileURL(for: spec)
            if FileManager.default.fileExists(atPath: modelURL.path) {
                let statusEntry = TerminalEntry(
                    kind: .system,
                    title: "Local Metal AI · \(spec.name)",
                    body: "Preparing on-device GGUF model…",
                    badge: "Metal GPU",
                    isRunning: true
                )
                entries.append(statusEntry)
                let statusID = statusEntry.id

                do {
                    let llmRes = try await LocalLLMEngine.shared.generateADBCommand(
                        modelURL: modelURL,
                        userPrompt: prompt,
                        deviceContext: ctx,
                        onStatus: { [weak self] msg in
                            Task { @MainActor [weak self] in
                                guard let self = self, let i = self.entries.firstIndex(where: { $0.id == statusID }) else { return }
                                self.entries[i].body = msg
                            }
                        }
                    )
                    entries.removeAll { $0.id == statusID }
                    let speedTag = String(format: "%@ · %.0f tok/s", spec.id, llmRes.tokensPerSecond)
                    if handsFreeMode {
                        entries.append(TerminalEntry(
                            kind: .aiCommand,
                            title: llmRes.summary,
                            body: llmRes.command,
                            badge: speedTag
                        ))
                        await runADBCommand(llmRes.command, userPrompt: prompt)
                    } else {
                        entries.append(TerminalEntry(
                            kind: .aiCommand,
                            title: llmRes.summary,
                            body: llmRes.command,
                            badge: speedTag,
                            pendingCommand: llmRes.command,
                            originalPrompt: prompt
                        ))
                        isBusy = false
                    }
                    return
                } catch {
                    entries.removeAll { $0.id == statusID }
                    DiagnosticsLogger.shared.log("LLM", "Local GGUF fallback to Rule Engine: \(error.localizedDescription)")
                }
            }
        }

        // Instant Rule Engine fallback when no GGUF is downloaded or if local JSON parse failed
        let offline = GeminiAIService.offlineFallbackCommand(for: prompt)
        if handsFreeMode {
            entries.append(TerminalEntry(
                kind: .aiCommand,
                title: offline.summary,
                body: offline.command,
                badge: "Rule Engine"
            ))
            await runADBCommand(offline.command, userPrompt: prompt)
        } else {
            entries.append(TerminalEntry(
                kind: .aiCommand,
                title: offline.summary,
                body: offline.command,
                badge: "Rule Engine",
                pendingCommand: offline.command,
                originalPrompt: prompt
            ))
            isBusy = false
        }
    }

    private func runOnlineAI(prompt: String) async {
        guard connectedDevice != nil else {
            entries.append(TerminalEntry(kind: .error, title: "No TV Connected", body: "Connect to your Android TV from the top bar first."))
            return
        }
        isBusy = true
        let ctx = "\(connectedDevice?.name ?? "Android TV") (\(connectedDevice?.androidVersion ?? "Android"))"

        let thinking = TerminalEntry(
            kind: .system,
            title: "Gemini AI",
            body: "Connecting to best available model…",
            badge: "Thinking",
            isRunning: true
        )
        entries.append(thinking)
        let thinkingID = thinking.id

        do {
            let aiRes = try await gemini.generateADBCommand(
                prompt: prompt,
                apiKey: geminiAPIKey,
                deviceContext: ctx,
                handshakeHistory: handshakeHistory,
                models: availableModels,
                onStatus: { [weak self] msg in
                    Task { @MainActor [weak self] in
                        guard let self = self, let i = self.entries.firstIndex(where: { $0.id == thinkingID }) else { return }
                        self.entries[i].body = msg
                    }
                }
            )
            entries.removeAll { $0.id == thinkingID }
            if !aiRes.handoverLog.isEmpty {
                entries.append(TerminalEntry(
                    kind: .handover,
                    title: "Model Handover · Data Handshake Synced",
                    body: aiRes.handoverLog.joined(separator: "\n"),
                    badge: "Handover"
                ))
            }
            if handsFreeMode {
                entries.append(TerminalEntry(
                    kind: .aiCommand,
                    title: aiRes.summary,
                    body: aiRes.command,
                    badge: aiRes.modelUsed
                ))
                await runADBCommand(aiRes.command, userPrompt: prompt)
            } else {
                entries.append(TerminalEntry(
                    kind: .aiCommand,
                    title: aiRes.summary,
                    body: aiRes.command,
                    badge: aiRes.modelUsed,
                    pendingCommand: aiRes.command,
                    originalPrompt: prompt
                ))
                isBusy = false
            }
        } catch {
            entries.removeAll { $0.id == thinkingID }
            if aiMode == .hybrid {
                entries.append(TerminalEntry(
                    kind: .handover,
                    title: "Online Unavailable · Switching to Local AI",
                    body: error.localizedDescription,
                    badge: "Fallback"
                ))
                await runOfflineAI(prompt: prompt)
            } else {
                entries.append(TerminalEntry(kind: .error, title: "Online AI Unavailable", body: error.localizedDescription))
                entries.append(TerminalEntry(
                    kind: .offlineSuggestion,
                    title: "Use Local Offline AI?",
                    body: "No online model responded. Switch to Local AI to run directly on your iPhone.",
                    badge: "Offline",
                    originalPrompt: prompt
                ))
                isBusy = false
            }
        }
    }

    private func runADBCommand(_ command: String, userPrompt: String) async {
        guard connectedDevice != nil else {
            entries.append(TerminalEntry(kind: .error, title: "No TV Connected", body: "Connect to your Android TV first."))
            isBusy = false
            return
        }
        isBusy = true
        let outEntry = TerminalEntry(kind: .output, title: "$ \(command)", body: "", isRunning: true)
        entries.append(outEntry)
        let entryID = outEntry.id

        do {
            let finalOut = try await adb.executeShell(command) { [weak self] chunk in
                Task { @MainActor in
                    guard let self = self,
                          let idx = self.entries.firstIndex(where: { $0.id == entryID }) else { return }
                    self.entries[idx].body += chunk
                }
            }
            let cleaned = finalOut.trimmingCharacters(in: .whitespacesAndNewlines)
            if let idx = entries.firstIndex(where: { $0.id == entryID }) {
                entries[idx].body = cleaned.isEmpty ? "Done (no output)" : cleaned
                entries[idx].isRunning = false
            }
            handshakeHistory.append(HandshakeTurn(
                prompt: userPrompt,
                command: command,
                resultSnippet: String((cleaned.isEmpty ? "OK" : cleaned).prefix(120))
            ))
            if handshakeHistory.count > 8 {
                handshakeHistory.removeFirst()
            }
        } catch {
            if let idx = entries.firstIndex(where: { $0.id == entryID }) {
                entries[idx].isRunning = false
                if entries[idx].body.isEmpty { entries.remove(at: idx) }
            }
            entries.append(TerminalEntry(kind: .error, title: "ADB Error", body: error.localizedDescription))
        }
        isBusy = false
    }

    private func saveRecent(_ device: TVDevice) {
        recentDevices.removeAll { $0.id == device.id }
        recentDevices.insert(device, at: 0)
        if recentDevices.count > 6 { recentDevices = Array(recentDevices.prefix(6)) }
        if let data = try? JSONEncoder().encode(recentDevices) {
            UserDefaults.standard.set(data, forKey: "tvpilot.recentDevices")
        }
    }
}
