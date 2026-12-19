import Foundation
import SwiftUI
import UIKit

@MainActor
final class TVPilotController: ObservableObject {
    @Published var connectedDevice: TVDevice?
    @Published var isConnecting: Bool = false
    @Published var entries: [TerminalEntry] = []
    @Published var recentDevices: [TVDevice] = []
    @Published var isBusy: Bool = false
    @Published var isCopyingLogs: Bool = false
    @Published var availableModels: [String] = GeminiAIService.fallbackModels
    @Published var isRefreshingModels: Bool = false
    @Published var modelsStatus: String = "Default model list"
    @Published var pinnedOnlineModel: String {
        didSet { UserDefaults.standard.set(pinnedOnlineModel, forKey: "tvpilot.pinnedOnlineModel") }
    }
    @Published var loadedLocalModelName: String? = nil

    // TV Health & App Manager state
    @Published var tvHealth: TVHealthSnapshot?
    @Published var isRefreshingHealth: Bool = false
    @Published var tvApps: [TVAppItem] = []
    @Published var isLoadingApps: Bool = false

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

    private var chatHistory: [ChatTurn] = []
    private var lastDevice: TVDevice?
    let adb = ADBClient()
    let scanner = WiFiScanner()
    let downloader = MultiStreamDownloader.shared
    private let gemini = GeminiAIService()

    init() {
        if let kcKey = KeychainHelper.load(account: "gemini_api_key"), !kcKey.isEmpty {
            self.geminiAPIKey = kcKey
        } else if let legacy = UserDefaults.standard.string(forKey: "tvpilot.geminiAPIKey"), !legacy.isEmpty {
            KeychainHelper.save(legacy, account: "gemini_api_key")
            UserDefaults.standard.removeObject(forKey: "tvpilot.geminiAPIKey")
            self.geminiAPIKey = legacy
        } else {
            self.geminiAPIKey = ""
        }

        if let rawMode = UserDefaults.standard.string(forKey: "tvpilot.aiMode"),
           let parsedMode = AIMode(rawValue: rawMode) {
            self.aiMode = parsedMode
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
        self.pinnedOnlineModel = UserDefaults.standard.string(forKey: "tvpilot.pinnedOnlineModel") ?? "" 

        if let savedModels = UserDefaults.standard.stringArray(forKey: "tvpilot.availableModels"), !savedModels.isEmpty {
            let deprecated = Set(["gemini-2.5-flash", "gemini-2.5-pro", "gemini-2.5-flash-lite", "gemini-2.0-flash"])
            let cleaned = savedModels.filter { !deprecated.contains($0.lowercased()) }
            self.availableModels = cleaned.isEmpty ? GeminiAIService.fallbackModels : cleaned
        }
        if let data = UserDefaults.standard.data(forKey: "tvpilot.recentDevices"),
           let decoded = try? JSONDecoder().decode([TVDevice].self, from: data) {
            self.recentDevices = decoded
        }
        if let lastData = UserDefaults.standard.data(forKey: "tvpilot.lastConnectedDevice"),
           let lastDecoded = try? JSONDecoder().decode(TVDevice.self, from: lastData) {
            self.lastDevice = lastDecoded
        }

        self.entries = [
            TerminalEntry(
                kind: .system,
                title: "TVPilot",
                body: "Ask anything about your Android TV, request ADB tweaks, or prefix with ! for raw shell commands."
            )
        ]

        Task {
            self.keyFingerprint = await adb.keyFingerprint()
            if !self.geminiAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                await self.refreshModels(silent: true)
            }
            if let last = self.lastDevice ?? self.recentDevices.first {
                await self.connect(to: last, silentAttempt: true)
            }
        }
    }

    func refreshModels(silent: Bool = false) async {
        let key = geminiAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            modelsStatus = "Paste API key to fetch models"
            return
        }
        isRefreshingModels = true
        defer { isRefreshingModels = false }
        do {
            let live = try await gemini.fetchAvailableModels(apiKey: key)
            availableModels = live
            UserDefaults.standard.set(live, forKey: "tvpilot.availableModels")
            modelsStatus = "\(live.count) active models · Best: \(live.first ?? "none")"
            if !silent {
                entries.append(TerminalEntry(
                    kind: .system,
                    title: "AI Models Refreshed",
                    body: "Priority: \(live.prefix(5).joined(separator: " → "))",
                    badge: "\(live.count) live"
                ))
            }
        } catch {
            modelsStatus = "Refresh error: \(error.localizedDescription)"
            if !silent {
                entries.append(TerminalEntry(kind: .error, title: "Model Refresh Failed", body: error.localizedDescription))
            }
        }
    }

    func connect(to device: TVDevice, silentAttempt: Bool = false) async {
        isConnecting = true
        if !silentAttempt {
            entries.append(TerminalEntry(kind: .system, title: "Connecting", body: "\(device.host):\(String(device.port))"))
        }
        DiagnosticsLogger.shared.log("ADB", "Connecting to \(device.host):\(device.port) (auto=\(silentAttempt))")
        do {
            _ = try await adb.connect(host: device.host, port: device.port)
            let modelOut = (try? await adb.executeShell("getprop ro.product.model"))?.trimmingCharacters(in: .whitespacesAndNewlines)
            let verOut = (try? await adb.executeShell("getprop ro.build.version.release"))?.trimmingCharacters(in: .whitespacesAndNewlines)
            var updated = device
            if let m = modelOut, !m.isEmpty { updated.name = m; updated.model = m }
            if let v = verOut, !v.isEmpty { updated.androidVersion = "Android \(v)" }
            connectedDevice = updated
            lastDevice = updated
            if let encoded = try? JSONEncoder().encode(updated) {
                UserDefaults.standard.set(encoded, forKey: "tvpilot.lastConnectedDevice")
            }
            saveRecent(updated)
            DiagnosticsLogger.shared.log("ADB", "Connected to \(updated.name) (\(updated.host):\(updated.port), \(updated.androidVersion ?? "?"))")
            entries.append(TerminalEntry(
                kind: .system,
                title: updated.name,
                body: "\(silentAttempt ? "Auto-connected" : "Connected") · \(updated.host):\(String(updated.port)) · \(updated.androidVersion ?? "Android TV")"
            ))
            Task { await self.refreshTVHealth() }
        } catch {
            connectedDevice = nil
            DiagnosticsLogger.shared.log("ADB", "Connect failed (\(device.host):\(device.port)): \(error.localizedDescription)")
            if !silentAttempt {
                entries.append(TerminalEntry(kind: .error, title: "Connection Failed", body: error.localizedDescription))
            }
        }
        isConnecting = false
    }

    func disconnect() async {
        await adb.disconnect()
        connectedDevice = nil
        tvHealth = nil
        tvApps = []
        DiagnosticsLogger.shared.log("ADB", "Disconnected manually")
        entries.append(TerminalEntry(kind: .system, title: "Disconnected", body: "ADB session closed."))
    }

    func resetRSAKey() async {
        await adb.resetAuthKey()
        keyFingerprint = await adb.keyFingerprint()
        entries.append(TerminalEntry(kind: .system, title: "RSA Key Regenerated", body: "New key: \(keyFingerprint). Approve prompt on TV next connect."))
    }

    /// Executes an ADB shell command with transparent auto-reconnect + 1 retry if the idle TV TCP socket dropped (e.g. NWError 57)
    func executeShellWithAutoReconnect(
        _ command: String,
        onChunk: (@Sendable (String) -> Void)? = nil
    ) async throws -> String {
        do {
            return try await adb.executeShell(command, onChunk: onChunk)
        } catch {
            guard let target = connectedDevice ?? lastDevice else { throw error }
            DiagnosticsLogger.shared.log("ADB", "Socket dropped (\(error.localizedDescription)); auto-reconnecting to \(target.host):\(target.port)…")
            _ = try await adb.connect(host: target.host, port: target.port)
            connectedDevice = target
            DiagnosticsLogger.shared.log("ADB", "Auto-reconnected successfully; retrying command")
            return try await adb.executeShell(command, onChunk: onChunk)
        }
    }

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
        chatHistory.removeAll()
    }

    // MARK: - Remote, Keyboard, Health, Screenshot & App Manager

    func sendKeyEvent(_ keycode: Int) async {
        guard connectedDevice != nil || lastDevice != nil else { return }
        _ = try? await executeShellWithAutoReconnect("input keyevent \(keycode)")
    }

    func sendTVText(_ text: String) async {
        guard connectedDevice != nil || lastDevice != nil else { return }
        let escaped = text
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "'", with: "'\\''")
            .replacingOccurrences(of: " ", with: "%s")
        _ = try? await executeShellWithAutoReconnect("input text '\(escaped)'")
    }

    func refreshTVHealth() async {
        guard connectedDevice != nil || lastDevice != nil else { return }
        isRefreshingHealth = true
        defer { isRefreshingHealth = false }
        let cmd = "head -n 3 /proc/meminfo; echo '---'; df -h /data | tail -n 1; echo '---'; settings get global animator_duration_scale"
        guard let raw = try? await executeShellWithAutoReconnect(cmd) else { return }
        let parts = raw.components(separatedBy: "---")
        var snap = TVHealthSnapshot()

        if let memBlock = parts.first {
            var totalKB = 0
            var availKB = 0
            var freeKB = 0
            for line in memBlock.split(separator: "\n") {
                let nums = line.components(separatedBy: CharacterSet.decimalDigits.inverted).compactMap { Int($0) }
                if let val = nums.first {
                    if line.contains("MemTotal") { totalKB = val }
                    else if line.contains("MemAvailable") { availKB = val }
                    else if line.contains("MemFree") { freeKB = val }
                }
            }
            let totalMB = totalKB / 1024
            let freeMB = (availKB > 0 ? availKB : freeKB) / 1024
            snap.ramTotalMB = totalMB
            snap.ramUsedMB = max(0, totalMB - freeMB)
        }
        if parts.count > 1 {
            let cols = parts[1].trimmingCharacters(in: .whitespacesAndNewlines).split(whereSeparator: { $0.isWhitespace })
            if cols.count >= 5 {
                snap.storageFree = String(cols[3])
                snap.storageUsedPct = String(cols[4])
            }
        }
        if parts.count > 2 {
            let sc = parts[2].trimmingCharacters(in: .whitespacesAndNewlines)
            snap.animScale = (sc.isEmpty || sc == "null") ? "1.0x" : "\(sc)x"
        }
        tvHealth = snap
    }

    func captureTVScreenshot() async throws -> UIImage {
        let b64Raw = try await executeShellWithAutoReconnect("screencap -p | base64 -w 0 2>/dev/null || screencap -p | base64")
        let cleaned = b64Raw.components(separatedBy: .whitespacesAndNewlines).joined()
        guard let data = Data(base64Encoded: cleaned), let img = UIImage(data: data) else {
            throw NSError(domain: "TVPilot", code: 10, userInfo: [NSLocalizedDescriptionKey: "Could not decode TV screenshot frame"])
        }
        return img
    }

    func loadTVApps() async {
        guard connectedDevice != nil || lastDevice != nil else { return }
        isLoadingApps = true
        defer { isLoadingApps = false }
        let cmd = "pm list packages -3; echo '===SYS==='; pm list packages -s; echo '===DIS==='; pm list packages -d"
        guard let raw = try? await executeShellWithAutoReconnect(cmd) else { return }
        let sections = raw.components(separatedBy: "===SYS===")
        let userLines = sections.first?.split(separator: "\n") ?? []
        let rest = sections.count > 1 ? sections[1].components(separatedBy: "===DIS===") : []
        let sysLines = rest.first?.split(separator: "\n") ?? []
        let disLines = rest.count > 1 ? rest[1].split(separator: "\n") : []

        let cleanPkg: (Substring) -> String? = { line in
            let s = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard s.hasPrefix("package:") else { return nil }
            return String(s.dropFirst("package:".count))
        }

        let disabledSet = Set(disLines.compactMap(cleanPkg))
        var map: [String: TVAppItem] = [:]
        for p in userLines.compactMap(cleanPkg) {
            map[p] = TVAppItem(packageName: p, isSystem: false, isDisabled: disabledSet.contains(p))
        }
        for p in sysLines.compactMap(cleanPkg) where map[p] == nil {
            map[p] = TVAppItem(packageName: p, isSystem: true, isDisabled: disabledSet.contains(p))
        }
        tvApps = map.values.sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }

    func launchTVApp(_ pkg: String) async {
        _ = try? await executeShellWithAutoReconnect("monkey -p \(pkg) -c android.intent.category.LEANBACK_LAUNCHER 1 || monkey -p \(pkg) -c android.intent.category.LAUNCHER 1")
    }

    func forceStopTVApp(_ pkg: String) async {
        _ = try? await executeShellWithAutoReconnect("am force-stop \(pkg)")
    }

    func setTVAppEnabled(_ pkg: String, enabled: Bool) async {
        let cmd = enabled
            ? "pm enable \(pkg) && cmd package install-existing \(pkg) 2>/dev/null || true"
            : "pm disable-user --user 0 \(pkg)"
        _ = try? await executeShellWithAutoReconnect(cmd)
        if let idx = tvApps.firstIndex(where: { $0.packageName == pkg }) {
            tvApps[idx].isDisabled = !enabled
        }
    }

    // MARK: - AI Chat & Command Execution

    func submit(input rawInput: String) async {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if trimmed.hasPrefix("!") {
            let cmd = CommandSanitizer.sanitize(String(trimmed.dropFirst()))
            guard !cmd.isEmpty else { return }
            let entry = TerminalEntry(
                kind: .userRaw,
                title: "ADB Shell",
                body: "",
                badge: "Raw",
                command: cmd,
                isRunningCommand: true,
                commandRisk: CommandSanitizer.classifyRisk(cmd),
                originalPrompt: trimmed
            )
            entries.append(entry)
            await runEmbeddedADBCommand(entryID: entry.id, command: cmd, userPrompt: trimmed)
        } else if aiMode == .offlineOnly {
            entries.append(TerminalEntry(kind: .userAI, title: "You", body: trimmed, badge: "Offline"))
            await runOfflineAI(prompt: trimmed)
        } else {
            entries.append(TerminalEntry(kind: .userAI, title: "You", body: trimmed, badge: handsFreeMode ? "Auto" : "Confirm"))
            await runOnlineAI(prompt: trimmed)
        }
    }

    func runQuickTweak(_ tweak: QuickTweak) async {
        let entry = TerminalEntry(
            kind: .userRaw,
            title: tweak.label,
            body: "",
            badge: "Quick",
            command: tweak.command,
            isRunningCommand: true,
            commandRisk: CommandSanitizer.classifyRisk(tweak.command),
            originalPrompt: tweak.label
        )
        entries.append(entry)
        await runEmbeddedADBCommand(entryID: entry.id, command: tweak.command, userPrompt: tweak.label)
    }

    func approvePendingCommand(entryID: UUID) async {
        guard let idx = entries.firstIndex(where: { $0.id == entryID }),
              let cmd = entries[idx].command else { return }
        let orig = entries[idx].originalPrompt ?? cmd
        entries[idx].awaitingConfirmation = false
        entries[idx].isRunningCommand = true
        await runEmbeddedADBCommand(entryID: entryID, command: cmd, userPrompt: orig)
    }

    func dismissPendingCommand(entryID: UUID) {
        guard let idx = entries.firstIndex(where: { $0.id == entryID }) else { return }
        entries[idx].awaitingConfirmation = false
        entries[idx].commandOutput = "Dismissed — not executed on TV."
    }

    func runOfflineAI(prompt: String) async {
        isBusy = true
        let ctx = deviceContextString()

        guard let spec = downloader.catalog.first(where: { $0.id == downloader.activeOfflineModelID })
            ?? downloader.catalog.first(where: { downloader.downloadedIDs.contains($0.id) }) else {
            entries.append(TerminalEntry(
                kind: .assistant,
                title: "Local AI",
                body: "No offline model downloaded yet. Open Settings → Offline Models and download Qwen 2.5 · 3B Instruct or Gemma 3 · 4B Instruct to run smart AI locally on your iPhone.",
                badge: "Setup"
            ))
            isBusy = false
            return
        }

        let modelURL = downloader.fileURL(for: spec)
        guard FileManager.default.fileExists(atPath: modelURL.path) else {
            entries.append(TerminalEntry(
                kind: .error,
                title: "Model File Missing",
                body: "Re-download \(spec.name) from Settings → Offline Models."
            ))
            isBusy = false
            return
        }

        let statusEntry = TerminalEntry(
            kind: .system,
            title: spec.name,
            body: "Preparing on-device Metal GPU…",
            badge: "Local",
            isRunning: true
        )
        entries.append(statusEntry)
        let statusID = statusEntry.id

        do {
            let llmRes = try await LocalLLMEngine.shared.generateResponse(
                modelURL: modelURL,
                userPrompt: prompt,
                deviceContext: ctx,
                history: chatHistory,
                onStatus: { [weak self] msg in
                    Task { @MainActor [weak self] in
                        guard let self = self, let i = self.entries.firstIndex(where: { $0.id == statusID }) else { return }
                        self.entries[i].body = msg
                    }
                }
            )
            entries.removeAll { $0.id == statusID }
            loadedLocalModelName = spec.name

            appendChatTurn(user: prompt, assistant: llmRes.reply, command: llmRes.command)

            let speedTag = String(format: "%.0f tok/s", llmRes.tokensPerSecond)
            await presentAssistantResponse(
                title: spec.name,
                reply: llmRes.reply,
                badge: speedTag,
                command: llmRes.command,
                risk: llmRes.risk,
                originalPrompt: prompt
            )
        } catch {
            entries.removeAll { $0.id == statusID }
            DiagnosticsLogger.shared.log("LLM", "Local GGUF error: \(error.localizedDescription)")
            entries.append(TerminalEntry(
                kind: .error,
                title: "Local AI Error",
                body: error.localizedDescription
            ))
            isBusy = false
        }
    }

    private func runOnlineAI(prompt: String) async {
        isBusy = true
        let ctx = deviceContextString()

        let thinking = TerminalEntry(
            kind: .system,
            title: "Gemini AI",
            body: "Thinking…",
            badge: "Online",
            isRunning: true
        )
        entries.append(thinking)
        let thinkingID = thinking.id

        do {
            let aiRes = try await gemini.generateResponse(
                prompt: prompt,
                apiKey: geminiAPIKey,
                deviceContext: ctx,
                history: chatHistory,
                models: availableModels,
                pinnedModel: pinnedOnlineModel.isEmpty ? nil : pinnedOnlineModel,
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
                    title: "Model Handover",
                    body: aiRes.handoverLog.joined(separator: "\n"),
                    badge: "Synced"
                ))
            }

            appendChatTurn(user: prompt, assistant: aiRes.reply, command: aiRes.command)

            await presentAssistantResponse(
                title: "TVPilot",
                reply: aiRes.reply,
                badge: aiRes.modelUsed,
                command: aiRes.command,
                risk: aiRes.risk,
                originalPrompt: prompt
            )
        } catch {
            entries.removeAll { $0.id == thinkingID }
            if aiMode == .hybrid {
                entries.append(TerminalEntry(
                    kind: .handover,
                    title: "Switching to Local Metal AI",
                    body: error.localizedDescription,
                    badge: "Offline"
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

    private func presentAssistantResponse(
        title: String,
        reply: String,
        badge: String,
        command: String?,
        risk: CommandRisk,
        originalPrompt: String
    ) async {
        let shouldAutoRun = (command != nil) && handsFreeMode && (risk != .dangerous)
        let needsConfirm = (command != nil) && !shouldAutoRun

        let entry = TerminalEntry(
            kind: .assistant,
            title: title,
            body: reply,
            badge: badge,
            command: command,
            isRunningCommand: shouldAutoRun,
            awaitingConfirmation: needsConfirm,
            commandRisk: risk,
            originalPrompt: originalPrompt
        )
        entries.append(entry)

        if shouldAutoRun, let cmd = command {
            await runEmbeddedADBCommand(entryID: entry.id, command: cmd, userPrompt: originalPrompt)
        } else {
            isBusy = false
        }
    }

    private func runEmbeddedADBCommand(entryID: UUID, command: String, userPrompt: String) async {
        guard connectedDevice != nil || lastDevice != nil else {
            if let idx = entries.firstIndex(where: { $0.id == entryID }) {
                entries[idx].isRunningCommand = false
                entries[idx].commandOutput = "No TV connected. Tap Connect TV at the top first."
            }
            isBusy = false
            return
        }

        isBusy = true
        if let idx = entries.firstIndex(where: { $0.id == entryID }) {
            entries[idx].commandOutput = ""
            entries[idx].isRunningCommand = true
        }

        do {
            let finalOutput = try await executeShellWithAutoReconnect(command) { [weak self] chunk in
                Task { @MainActor [weak self] in
                    guard let self = self, let idx = self.entries.firstIndex(where: { $0.id == entryID }) else { return }
                    self.entries[idx].commandOutput = (self.entries[idx].commandOutput ?? "") + chunk
                }
            }
            if let idx = entries.firstIndex(where: { $0.id == entryID }) {
                let trimmed = finalOutput.trimmingCharacters(in: .whitespacesAndNewlines)
                entries[idx].commandOutput = trimmed.isEmpty ? "Done (no output)" : trimmed
                entries[idx].isRunningCommand = false
            }
        } catch {
            if let idx = entries.firstIndex(where: { $0.id == entryID }) {
                entries[idx].commandOutput = "ADB Error: \(error.localizedDescription)"
                entries[idx].isRunningCommand = false
            }
        }
        isBusy = false
    }

    func unloadLocalModel() async {
        await LocalLLMEngine.shared.unload()
        loadedLocalModelName = nil
    }

    private func deviceContextString() -> String {
        if let dev = connectedDevice {
            var base = "\(dev.name) (\(dev.androidVersion ?? "Android TV"), \(dev.host))"
            if let h = tvHealth, h.ramTotalMB > 0 {
                base += " | RAM \(h.ramUsedMB)/\(h.ramTotalMB)MB, Storage free \(h.storageFree), Anim \(h.animScale)"
            }
            return base
        }
        if let last = lastDevice {
            return "\(last.name) (last connected, \(last.host))"
        }
        return "Android TV (not connected)"
    }

    private func appendChatTurn(user: String, assistant: String, command: String?) {
        chatHistory.append(ChatTurn(role: "user", text: user))
        let assistantText = command.map { "\(assistant)\n<adb>\($0)</adb>" } ?? assistant
        chatHistory.append(ChatTurn(role: "assistant", text: assistantText))
        if chatHistory.count > 12 {
            chatHistory.removeFirst(chatHistory.count - 12)
        }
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
