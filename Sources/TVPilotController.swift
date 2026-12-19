import Foundation
import SwiftUI

@MainActor
final class TVPilotController: ObservableObject {
    @Published var connectedDevice: TVDevice?
    @Published var isConnecting: Bool = false
    @Published var isBusy: Bool = false
    @Published var entries: [TerminalEntry] = []
    @Published var recentDevices: [TVDevice] = []
    @Published var availableModels: [String] = GeminiAIService.fallbackModels
    @Published var isRefreshingModels: Bool = false
    @Published var modelsStatus: String = "Tap Refresh to load live models"
    @Published var handsFreeMode: Bool {
        didSet { UserDefaults.standard.set(handsFreeMode, forKey: "tvpilot.handsFreeMode") }
    }
    @Published var offlineAIMode: Bool {
        didSet { UserDefaults.standard.set(offlineAIMode, forKey: "tvpilot.offlineAIMode") }
    }
    @Published var geminiAPIKey: String {
        didSet { KeychainHelper.save(geminiAPIKey, account: "gemini_api_key") }
    }
    @Published var keyFingerprint: String = "…"

    private var handshakeHistory: [HandshakeTurn] = []
    let adb = ADBClient()
    let scanner = WiFiScanner()
    private let gemini = GeminiAIService()

    init() {
        // Load hardware-encrypted API key from iOS Keychain (migrate any old UserDefaults value securely)
        if let kcKey = KeychainHelper.load(account: "gemini_api_key"), !kcKey.isEmpty {
            self.geminiAPIKey = kcKey
        } else if let legacy = UserDefaults.standard.string(forKey: "tvpilot.geminiApiKey"), !legacy.isEmpty {
            self.geminiAPIKey = legacy
            KeychainHelper.save(legacy, account: "gemini_api_key")
            UserDefaults.standard.removeObject(forKey: "tvpilot.geminiApiKey")
        } else {
            self.geminiAPIKey = ""
        }

        if UserDefaults.standard.object(forKey: "tvpilot.handsFreeMode") == nil {
            self.handsFreeMode = true
        } else {
            self.handsFreeMode = UserDefaults.standard.bool(forKey: "tvpilot.handsFreeMode")
        }
        self.offlineAIMode = UserDefaults.standard.bool(forKey: "tvpilot.offlineAIMode")

        if let savedModels = UserDefaults.standard.stringArray(forKey: "tvpilot.availableModels"), !savedModels.isEmpty {
            self.availableModels = savedModels
        }
        if let data = UserDefaults.standard.data(forKey: "tvpilot.recentDevices"),
           let saved = try? JSONDecoder().decode([TVDevice].self, from: data) {
            self.recentDevices = saved
        }

        entries.append(TerminalEntry(
            kind: .system,
            title: "TVPilot v1.1 Ready",
            body: "• Normal text → Gemini AI Best-First Auto-Handover (Hands-Free: \(handsFreeMode ? "ON" : "OFF"))\n• !command → Direct Raw ADB Shell\n• API key is stored hardware-encrypted in iOS Keychain."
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
        modelsStatus = "Fetching live available models…"
        do {
            let live = try await gemini.fetchAvailableModels(apiKey: geminiAPIKey)
            availableModels = live
            UserDefaults.standard.set(live, forKey: "tvpilot.availableModels")
            modelsStatus = "Loaded \(live.count) live models (Best: \(live.first ?? "-"))"
            if !silent {
                entries.append(TerminalEntry(
                    kind: .system,
                    title: "Live Models Refreshed (\(live.count))",
                    body: "Priority order: " + live.prefix(6).joined(separator: " → ")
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
        entries.append(TerminalEntry(kind: .system, title: "Connecting", body: "Connecting to \(device.host):\(String(device.port))…"))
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
                title: "Connected: \(updated.name)",
                body: "\(updated.host):\(String(updated.port)) • \(updated.androidVersion ?? banner)"
            ))
        } catch {
            connectedDevice = nil
            entries.append(TerminalEntry(kind: .error, title: "Connect Failed", body: error.localizedDescription))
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
        entries.append(TerminalEntry(kind: .system, title: "RSA Key Regenerated", body: "New ADB key fingerprint: \(keyFingerprint)"))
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
            entries.append(TerminalEntry(kind: .userRaw, title: "Raw ADB", body: cmd, badge: "!RAW"))
            await runADBCommand(cmd, userPrompt: trimmed)
        } else if offlineAIMode {
            entries.append(TerminalEntry(kind: .userAI, title: "Offline AI", body: trimmed, badge: "OFFLINE"))
            await runOfflineAI(prompt: trimmed)
        } else {
            entries.append(TerminalEntry(kind: .userAI, title: handsFreeMode ? "Hands-Free AI" : "AI Preview", body: trimmed, badge: handsFreeMode ? "AUTO" : "AI"))
            await runAIAutoPush(prompt: trimmed)
        }
    }

    func runQuickTweak(_ tweak: QuickTweak) async {
        entries.append(TerminalEntry(kind: .userRaw, title: tweak.label, body: tweak.command, badge: "QUICK"))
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
        let offline = GeminiAIService.offlineFallbackCommand(for: prompt)
        entries.append(TerminalEntry(
            kind: .aiCommand,
            title: offline.summary,
            body: offline.command,
            badge: "OFFLINE AI"
        ))
        await runADBCommand(offline.command, userPrompt: prompt)
    }

    private func runAIAutoPush(prompt: String) async {
        guard connectedDevice != nil else {
            entries.append(TerminalEntry(kind: .error, title: "No TV Connected", body: "Pehle top bar se Android TV connect karo."))
            return
        }
        isBusy = true
        let ctx = "\(connectedDevice?.name ?? "Android TV") (\(connectedDevice?.androidVersion ?? "Android"))"
        do {
            let aiRes = try await gemini.generateADBCommand(
                prompt: prompt,
                apiKey: geminiAPIKey,
                deviceContext: ctx,
                handshakeHistory: handshakeHistory,
                models: availableModels
            )
            if !aiRes.handoverLog.isEmpty {
                entries.append(TerminalEntry(
                    kind: .handover,
                    title: "Auto-Handover (Data Handshake Synced)",
                    body: aiRes.handoverLog.joined(separator: "\n"),
                    badge: "FAILOVER"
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
            entries.append(TerminalEntry(kind: .error, title: "Online AI Unavailable", body: error.localizedDescription))
            entries.append(TerminalEntry(
                kind: .offlineSuggestion,
                title: "Switch to Offline AI Mode?",
                body: "Koi bhi online Gemini model respond nahi kar paya. Neeche tap karke built-in Offline AI Engine se turant run kar sakte ho (ya Settings mein Refresh Models karo).",
                badge: "OFFLINE",
                originalPrompt: prompt
            ))
            isBusy = false
        }
    }

    private func runADBCommand(_ command: String, userPrompt: String) async {
        guard connectedDevice != nil else {
            entries.append(TerminalEntry(kind: .error, title: "No TV Connected", body: "Tap the top bar to scan & connect to your TV."))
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
                entries[idx].body = cleaned.isEmpty ? "(Command executed — no output)" : cleaned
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
            entries.append(TerminalEntry(kind: .error, title: "ADB Shell Error", body: error.localizedDescription))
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
