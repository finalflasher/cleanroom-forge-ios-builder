import SwiftUI

struct ContentView: View {
    @StateObject private var controller = TVPilotController()
    @State private var inputText: String = ""
    @State private var showScanner: Bool = false
    @State private var showSettings: Bool = false
    @FocusState private var inputFocused: Bool

    private var isRawMode: Bool {
        inputText.trimmingCharacters(in: .whitespaces).hasPrefix("!")
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            quickTweaksBar
            terminalFeed
            inputBar
        }
        .background(Color(red: 0.06, green: 0.06, blue: 0.07).ignoresSafeArea())
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showScanner) {
            ScannerSheet(controller: controller, scanner: controller.scanner)
        }
        .sheet(isPresented: $showSettings) {
            SettingsSheet(controller: controller)
        }
    }

    private var topBar: some View {
        HStack(spacing: 8) {
            Button {
                showScanner = true
            } label: {
                HStack(spacing: 8) {
                    Circle()
                        .fill(controller.connectedDevice != nil ? Color.green : (controller.isConnecting ? Color.yellow : Color.red.opacity(0.85)))
                        .frame(width: 9, height: 9)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(controller.connectedDevice?.name ?? (controller.isConnecting ? "Connecting…" : "Scan Wi-Fi TVs"))
                            .font(.system(.subheadline, design: .rounded).weight(.semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Text(controller.connectedDevice.map { "\($0.host):\(String($0.port))" } ?? "Port 5555 • Tap to connect")
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    Image(systemName: "chevron.down")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(.ultraThinMaterial)
                .clipShape(Capsule())
                .overlay(Capsule().stroke(Color.white.opacity(0.12), lineWidth: 1))
            }

            Spacer()

            Button {
                controller.handsFreeMode.toggle()
            } label: {
                Image(systemName: controller.handsFreeMode ? "bolt.circle.fill" : "bolt.slash.circle")
                    .font(.subheadline)
                    .foregroundStyle(controller.handsFreeMode ? .green : .secondary)
                    .frame(width: 34, height: 34)
                    .background(.ultraThinMaterial)
                    .clipShape(Circle())
            }

            Button {
                controller.clearTerminal()
            } label: {
                Image(systemName: "trash")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(width: 34, height: 34)
                    .background(.ultraThinMaterial)
                    .clipShape(Circle())
            }

            Button {
                showSettings = true
            } label: {
                Image(systemName: "gearshape.fill")
                    .font(.subheadline)
                    .foregroundStyle(.white)
                    .frame(width: 34, height: 34)
                    .background(.ultraThinMaterial)
                    .clipShape(Circle())
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var quickTweaksBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(QuickTweakLibrary.all) { tweak in
                    Button {
                        Task { await controller.runQuickTweak(tweak) }
                    } label: {
                        Label(tweak.label, systemImage: tweak.icon)
                            .font(.system(.caption, design: .rounded).weight(.medium))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 7)
                            .background(Color.white.opacity(0.08))
                            .clipShape(Capsule())
                            .overlay(Capsule().stroke(Color.white.opacity(0.1), lineWidth: 1))
                    }
                    .disabled(controller.isBusy)
                }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 8)
        }
    }

    private var terminalFeed: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(controller.entries) { entry in
                        entryCard(entry)
                            .id(entry.id)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
            .onChange(of: controller.entries.count) { _, _ in
                if let last = controller.entries.last {
                    withAnimation(.easeOut(duration: 0.2)) {
                        proxy.scrollTo(last.id, anchor: .bottom)
                    }
                }
            }
            .onTapGesture { inputFocused = false }
        }
    }

    @ViewBuilder
    private func entryCard(_ entry: TerminalEntry) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(entry.title)
                    .font(.system(.caption, design: entry.kind == .output ? .monospaced : .rounded).weight(.semibold))
                    .foregroundStyle(titleColor(for: entry.kind))
                    .lineLimit(1)
                if let badge = entry.badge {
                    Text(badge)
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(badgeColor(for: entry.kind).opacity(0.2))
                        .foregroundStyle(badgeColor(for: entry.kind))
                        .clipShape(Capsule())
                }
                Spacer()
                if entry.isRunning {
                    ProgressView().scaleEffect(0.7)
                } else if !entry.body.isEmpty {
                    Button {
                        UIPasteboard.general.string = entry.body
                    } label: {
                        Image(systemName: "doc.on.doc")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if !entry.body.isEmpty {
                Text(entry.body)
                    .font(.system(entry.kind == .output || entry.kind == .aiCommand || entry.kind == .userRaw || entry.kind == .handover ? .caption : .subheadline,
                                  design: entry.kind == .output || entry.kind == .aiCommand || entry.kind == .userRaw || entry.kind == .handover ? .monospaced : .rounded))
                    .foregroundStyle(entry.kind == .error ? Color.red.opacity(0.95) : Color.white.opacity(0.9))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            if entry.pendingCommand != nil {
                Button {
                    Task { await controller.approvePendingCommand(entryID: entry.id) }
                } label: {
                    Label("Run on TV", systemImage: "play.fill")
                        .font(.caption.bold())
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Color.green.opacity(0.25))
                        .foregroundStyle(.green)
                        .clipShape(Capsule())
                }
                .padding(.top, 4)
            }

            if entry.kind == .offlineSuggestion, let orig = entry.originalPrompt {
                HStack(spacing: 8) {
                    Button {
                        controller.offlineAIMode = true
                        Task { await controller.runOfflineAI(prompt: orig) }
                    } label: {
                        Label("Use Offline AI Now", systemImage: "wifi.slash")
                            .font(.caption.bold())
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Color.yellow.opacity(0.22))
                            .foregroundStyle(.yellow)
                            .clipShape(Capsule())
                    }
                    Button {
                        Task { await controller.refreshModels(silent: false) }
                    } label: {
                        Label("Refresh Models", systemImage: "arrow.clockwise")
                            .font(.caption.bold())
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Color.white.opacity(0.12))
                            .foregroundStyle(.white)
                            .clipShape(Capsule())
                    }
                }
                .padding(.top, 4)
            }
        }
        .padding(12)
        .background(cardBackground(for: entry.kind))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.white.opacity(0.08), lineWidth: 1)
        )
    }

    private func titleColor(for kind: EntryKind) -> Color {
        switch kind {
        case .userAI: return .cyan
        case .userRaw: return .orange
        case .aiCommand: return .mint
        case .handover: return .yellow
        case .output: return .green
        case .error: return .red
        case .offlineSuggestion: return .yellow
        case .system: return .secondary
        }
    }

    private func badgeColor(for kind: EntryKind) -> Color {
        switch kind {
        case .userAI: return .cyan
        case .userRaw: return .orange
        case .aiCommand: return .mint
        case .handover, .offlineSuggestion: return .yellow
        default: return .secondary
        }
    }

    private func cardBackground(for kind: EntryKind) -> Color {
        switch kind {
        case .output: return Color.black.opacity(0.65)
        case .error: return Color.red.opacity(0.12)
        case .aiCommand: return Color.mint.opacity(0.08)
        case .handover, .offlineSuggestion: return Color.yellow.opacity(0.09)
        default: return Color.white.opacity(0.06)
        }
    }

    private var inputBar: some View {
        VStack(spacing: 6) {
            HStack {
                Label(
                    isRawMode ? "Direct Raw ADB Mode (!)" : (controller.offlineAIMode ? "Offline AI Mode" : (controller.handsFreeMode ? "Hands-Free Gemini AI (\(controller.availableModels.first ?? "auto"))" : "Gemini AI Preview Mode")),
                    systemImage: isRawMode ? "terminal.fill" : (controller.offlineAIMode ? "wifi.slash" : "sparkles")
                )
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .foregroundStyle(isRawMode ? .orange : (controller.offlineAIMode ? .yellow : .mint))
                .lineLimit(1)
                Spacer()
                Text("Prefix ! for raw ADB")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16)

            HStack(spacing: 10) {
                TextField(isRawMode ? "!pm list packages -3" : "Bolo kya karna hai TV pe… (ya !raw cmd)", text: $inputText, axis: .vertical)
                    .lineLimit(1...3)
                    .font(.system(.subheadline, design: isRawMode ? .monospaced : .rounded))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(Color.white.opacity(0.09))
                    .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .focused($inputFocused)
                    .submitLabel(.send)
                    .onSubmit { sendCurrent() }

                Button(action: sendCurrent) {
                    Image(systemName: isRawMode ? "terminal.fill" : "arrow.up.circle.fill")
                        .font(.system(size: 30))
                        .foregroundStyle(inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || controller.isBusy ? Color.gray : (isRawMode ? Color.orange : Color.white))
                }
                .disabled(inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || controller.isBusy)
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 10)
        }
        .padding(.top, 8)
        .background(.ultraThinMaterial)
    }

    private func sendCurrent() {
        let text = inputText
        inputText = ""
        Task { await controller.submit(input: text) }
    }
}
