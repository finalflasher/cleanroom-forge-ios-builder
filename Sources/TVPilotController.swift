import Foundation
import SwiftUI

@MainActor
final class TVPilotController: ObservableObject {
    @Published var connectedDevice: TVDevice?
    @Published var isConnecting: Bool = false
    @Published var isBusy: Bool = false
    @Published var entries: [TerminalEntry] = []
    @Published var recentDevices: [TVDevice] = []
    @Published var geminiAPIKey: String {
        didSet { UserDefaults.standard.set(geminiAPIKey, forKey: "tvpilot.geminiApiKey") }
    }
    @Published var keyFingerprint: String = "…"

    let adb = ADBClient()
    let scanner = WiFiScanner()
    private let gemini = GeminiAIService()

    init() {
        self.geminiAPIKey = UserDefaults.standard.string(forKey: "tvpilot.geminiApiKey") ?? ""
        if let data = UserDefaults.standard.data(forKey: "tvpilot.recentDevices"),
           let saved = try? JSONDecoder().decode([TVDevice].self, from: data) {
            self.recentDevices = saved
        }
        entries.append(TerminalEntry(
            kind: .system,
            title: "TVPilot Ready",
            body: "Tap the top bar to scan Wi-Fi (port 5555) and connect to your Android TV.\n• Normal text → Gemini AI Auto-Push\n• !command → Direct Raw ADB Shell"
        ))
        Task {
            self.keyFingerprint = await adb.keyFingerprint()
        }
    }

    func connect(to device: TVDevice) async {
        isConnecting = true
        entries.append(TerminalEntry(kind: .system, title: "Connecting", body: "Connecting to \(device.host):\(device.port)… (Approve 'Allow USB debugging' on TV if prompted)"))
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
                body: "\(updated.host):\(updated.port) • \(updated.androidVersion ?? banner)"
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
    }

    /// Dual Mode entry point:
    /// - Prefix `!` => Direct Raw ADB Shell command
    /// - Normal text => Gemini AI translates & auto-pushes directly to TV without confirmation
    func submit(input rawInput: String) async {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if trimmed.hasPrefix("!") {
            let cmd = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cmd.isEmpty else { return }
            entries.append(TerminalEntry(kind: .userRaw, title: "Raw ADB", body: cmd, badge: "!RAW"))
            await runADBCommand(cmd)
        } else {
            entries.append(TerminalEntry(kind: .userAI, title: "AI Auto-Push", body: trimmed, badge: "AI"))
            await runAIAutoPush(prompt: trimmed)
        }
    }

    func runQuickTweak(_ tweak: QuickTweak) async {
        entries.append(TerminalEntry(kind: .userRaw, title: tweak.label, body: tweak.command, badge: "QUICK"))
        await runADBCommand(tweak.command)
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
                deviceContext: ctx
            )
            entries.append(TerminalEntry(
                kind: .aiCommand,
                title: aiRes.summary,
                body: aiRes.command,
                badge: aiRes.modelUsed
            ))
            await runADBCommand(aiRes.command)
        } catch {
            entries.append(TerminalEntry(kind: .error, title: "Gemini AI Error", body: error.localizedDescription))
            isBusy = false
        }
    }

    private func runADBCommand(_ command: String) async {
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
            if let idx = entries.firstIndex(where: { $0.id == entryID }) {
                let cleaned = finalOut.trimmingCharacters(in: .whitespacesAndNewlines)
                entries[idx].body = cleaned.isEmpty ? "(Command executed — no output)" : cleaned
                entries[idx].isRunning = false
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
