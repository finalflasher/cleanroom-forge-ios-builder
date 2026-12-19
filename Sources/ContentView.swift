import SwiftUI
import UIKit

struct ContentView: View {
    @StateObject private var controller = TVPilotController()
    @State private var selectedTab: TVPilotTab = .shell
    @State private var inputText: String = ""
    @State private var showScanner: Bool = false
    @State private var showSettings: Bool = false
    @State private var showQuickActions: Bool = false
    @State private var copiedLogsToast: Bool = false
    @State private var expandedEntries: Set<UUID> = []
    @FocusState private var inputFocused: Bool

    private var isRawMode: Bool {
        inputText.trimmingCharacters(in: .whitespaces).hasPrefix("!")
    }

    private var uiS: CGFloat { CGFloat(controller.uiScale) }
    private var txtS: CGFloat { CGFloat(controller.textScale) }

    var body: some View {
        ZStack {
            // Subtle Apple-native obsidian glass backdrop with gentle connected ambient depth
            LinearGradient(
                colors: [
                    Color(red: 0.045, green: 0.048, blue: 0.06),
                    controller.connectedDevice != nil
                        ? Color(red: 0.065, green: 0.08, blue: 0.095)
                        : Color(red: 0.075, green: 0.075, blue: 0.09),
                    Color(red: 0.035, green: 0.038, blue: 0.048)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .ignoresSafeArea()

            VStack(spacing: 0) {
                topGlassBar

                switch selectedTab {
                case .shell:
                    if showQuickActions {
                        quickActionsStrip
                            .transition(.move(edge: .top).combined(with: .opacity))
                    }
                    terminalFeed
                    floatingGlassInputBar
                case .remote:
                    RemoteDeckView(controller: controller)
                case .apps:
                    AppManagerView(controller: controller)
                }

                if !inputFocused {
                    floatingGlassTabBar
                }
            }
        }
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showScanner) {
            ScannerSheet(controller: controller, scanner: controller.scanner)
        }
        .sheet(isPresented: $showSettings) {
            SettingsSheet(controller: controller, downloader: controller.downloader)
        }
    }

    private var topGlassBar: some View {
        HStack(spacing: 8 * uiS) {
            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                showScanner = true
            } label: {
                HStack(spacing: 9 * uiS) {
                    Circle()
                        .fill(controller.connectedDevice != nil ? Color.green : (controller.isConnecting ? Color.white.opacity(0.6) : Color.white.opacity(0.28)))
                        .frame(width: 8 * uiS, height: 8 * uiS)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(controller.connectedDevice?.name ?? (controller.isConnecting ? "Connecting…" : "Connect TV"))
                            .font(.system(size: 14 * txtS, weight: .semibold, design: .rounded))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Text(controller.connectedDevice.map { "\($0.host):\(String($0.port))" } ?? "Wi-Fi Port 5555")
                            .font(.system(size: 10.5 * txtS, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.55))
                    }
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10 * uiS, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.45))
                }
                .padding(.horizontal, 13 * uiS)
                .padding(.vertical, 8 * uiS)
                .background(liquidGlassCapsule)
            }

            Spacer()

            if selectedTab == .shell {
                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                        showQuickActions.toggle()
                    }
                } label: {
                    Image(systemName: showQuickActions ? "slider.horizontal.3" : "bolt.horizontal")
                        .font(.system(size: 14 * uiS, weight: .medium))
                        .foregroundStyle(showQuickActions ? .white : .white.opacity(0.78))
                        .frame(width: 36 * uiS, height: 36 * uiS)
                        .background(liquidGlassCircle)
                }
            }

            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                showSettings = true
            } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 15 * uiS, weight: .medium))
                    .foregroundStyle(.white.opacity(0.85))
                    .frame(width: 36 * uiS, height: 36 * uiS)
                    .background(liquidGlassCircle)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 10)
    }

    private var floatingGlassTabBar: some View {
        HStack(spacing: 6 * uiS) {
            ForEach(TVPilotTab.allCases) { tab in
                let active = selectedTab == tab
                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                        selectedTab = tab
                    }
                } label: {
                    HStack(spacing: 6 * uiS) {
                        Image(systemName: tab.icon)
                            .font(.system(size: 13 * uiS, weight: .semibold))
                        Text(tab.rawValue)
                            .font(.system(size: 12.5 * txtS, weight: active ? .semibold : .medium, design: .rounded))
                    }
                    .foregroundStyle(active ? .black : .white.opacity(0.75))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 9 * uiS)
                    .background(Capsule().fill(active ? Color.white : Color.clear))
                }
            }
        }
        .padding(4 * uiS)
        .background(liquidGlassCapsule)
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
        .padding(.top, 4)
    }

    private var quickActionsStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8 * uiS) {
                ForEach(QuickTweakLibrary.all) { tweak in
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        Task { await controller.runQuickTweak(tweak) }
                    } label: {
                        Label(tweak.label, systemImage: tweak.icon)
                            .font(.system(size: 12 * txtS, weight: .medium, design: .rounded))
                            .foregroundStyle(.white.opacity(0.9))
                            .padding(.horizontal, 12 * uiS)
                            .padding(.vertical, 7 * uiS)
                            .background(liquidGlassCapsule)
                    }
                    .disabled(controller.isBusy)
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 10)
        }
    }

    private var terminalFeed: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10 * uiS) {
                    ForEach(controller.entries) { entry in
                        glassCard(entry)
                            .id(entry.id)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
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
    private func glassCard(_ entry: TerminalEntry) -> some View {
        let isMono = (entry.kind == .output || entry.kind == .aiCommand || entry.kind == .userRaw || entry.kind == .handover)
        let lines = entry.body.split(separator: "\n", omittingEmptySubsequences: false)
        let isCollapsible = entry.kind == .output && !entry.isRunning && (lines.count > 7 || entry.body.count > 420)
        let isExpanded = expandedEntries.contains(entry.id)
        let displayedBody: String = {
            if isCollapsible && !isExpanded {
                return lines.prefix(5).joined(separator: "\n") + "\n…"
            }
            return entry.body
        }()

        VStack(alignment: .leading, spacing: 6 * uiS) {
            HStack(spacing: 8) {
                Text(entry.title)
                    .font(.system(size: 12 * txtS, weight: .semibold, design: entry.kind == .output ? .monospaced : .rounded))
                    .foregroundStyle(entry.kind == .error ? Color.red.opacity(0.9) : .white.opacity(0.65))
                    .lineLimit(1)

                if let badge = entry.badge {
                    Text(badge)
                        .font(.system(size: 10 * txtS, weight: .medium, design: .monospaced))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color.white.opacity(0.08))
                        .foregroundStyle(.white.opacity(0.75))
                        .clipShape(Capsule())
                }

                Spacer()

                if entry.isRunning {
                    ProgressView().scaleEffect(0.7)
                } else if !entry.body.isEmpty {
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        UIPasteboard.general.string = entry.body
                    } label: {
                        Image(systemName: "doc.on.doc")
                            .font(.system(size: 11 * uiS))
                            .foregroundStyle(.white.opacity(0.4))
                    }
                }
            }

            if !displayedBody.isEmpty {
                Text(displayedBody)
                    .font(.system(size: (isMono ? 12.5 : 14.5) * txtS, design: isMono ? .monospaced : .rounded))
                    .foregroundStyle(entry.kind == .error ? Color.red.opacity(0.92) : .white.opacity(0.92))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            if isCollapsible {
                Button {
                    withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                        if isExpanded {
                            expandedEntries.remove(entry.id)
                        } else {
                            expandedEntries.insert(entry.id)
                        }
                    }
                } label: {
                    Text(isExpanded ? "Collapse" : "Show all \(lines.count) lines")
                        .font(.system(size: 11 * txtS, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white.opacity(0.75))
                        .padding(.horizontal, 10 * uiS)
                        .padding(.vertical, 4 * uiS)
                        .background(Capsule().fill(Color.white.opacity(0.10)))
                }
                .padding(.top, 2)
            }

            if entry.pendingCommand != nil {
                Button {
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    Task { await controller.approvePendingCommand(entryID: entry.id) }
                } label: {
                    Label("Run Command", systemImage: "play.fill")
                        .font(.system(size: 12 * txtS, weight: .semibold, design: .rounded))
                        .padding(.horizontal, 14 * uiS)
                        .padding(.vertical, 7 * uiS)
                        .background(Color.white)
                        .foregroundStyle(.black)
                        .clipShape(Capsule())
                }
                .padding(.top, 4)
            }

            if entry.kind == .offlineSuggestion, let orig = entry.originalPrompt {
                HStack(spacing: 8) {
                    Button {
                        controller.aiMode = .offlineOnly
                        Task { await controller.runOfflineAI(prompt: orig) }
                    } label: {
                        Text("Use Local AI")
                            .font(.system(size: 12 * txtS, weight: .semibold, design: .rounded))
                            .padding(.horizontal, 13 * uiS)
                            .padding(.vertical, 7 * uiS)
                            .background(Color.white)
                            .foregroundStyle(.black)
                            .clipShape(Capsule())
                    }
                    Button {
                        Task { await controller.refreshModels(silent: false) }
                    } label: {
                        Text("Refresh Models")
                            .font(.system(size: 12 * txtS, weight: .medium, design: .rounded))
                            .padding(.horizontal, 13 * uiS)
                            .padding(.vertical, 7 * uiS)
                            .background(Color.white.opacity(0.1))
                            .foregroundStyle(.white)
                            .clipShape(Capsule())
                    }
                }
                .padding(.top, 4)
            }
        }
        .padding(14 * uiS)
        .background(
            RoundedRectangle(cornerRadius: 18 * uiS, style: .continuous)
                .fill(entry.kind == .output ? AnyShapeStyle(Color.black.opacity(0.45)) : AnyShapeStyle(.ultraThinMaterial))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18 * uiS, style: .continuous)
                .stroke(
                    LinearGradient(
                        colors: [
                            entry.kind == .error ? Color.red.opacity(0.35) : Color.white.opacity(0.18),
                            Color.white.opacity(0.04)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 0.75
                )
        )
    }

    private var floatingGlassInputBar: some View {
        VStack(spacing: 6) {
            HStack {
                Text(modeSubtitle)
                    .font(.system(size: 11 * txtS, weight: .medium, design: .rounded))
                    .foregroundStyle(isRawMode ? Color.orange.opacity(0.9) : .white.opacity(0.55))
                    .lineLimit(1)
                Spacer()
                HStack(spacing: 12 * uiS) {
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        Task {
                            _ = await controller.copyFullDiagnosticsLog()
                            copiedLogsToast = true
                            try? await Task.sleep(nanoseconds: 2_000_000_000)
                            copiedLogsToast = false
                        }
                    } label: {
                        HStack(spacing: 4) {
                            if controller.isCopyingLogs {
                                ProgressView().scaleEffect(0.6).tint(.white)
                            } else {
                                Image(systemName: copiedLogsToast ? "checkmark" : "doc.on.clipboard")
                                    .font(.system(size: 10.5 * txtS, weight: .semibold))
                            }
                            Text(copiedLogsToast ? "Copied" : "Copy Logs")
                        }
                        .font(.system(size: 11 * txtS, weight: .medium, design: .rounded))
                        .foregroundStyle(copiedLogsToast ? Color.green : .white.opacity(0.55))
                    }
                    .disabled(controller.isCopyingLogs)

                    if !controller.entries.isEmpty {
                        Button("Clear") {
                            controller.clearTerminal()
                        }
                        .font(.system(size: 11 * txtS, weight: .medium, design: .rounded))
                        .foregroundStyle(.white.opacity(0.45))
                    }
                }
            }
            .padding(.horizontal, 20)

            HStack(spacing: 10 * uiS) {
                TextField(isRawMode ? "!pm list packages -3" : "Ask TVPilot or prefix ! for ADB…", text: $inputText, axis: .vertical)
                    .lineLimit(1...3)
                    .font(.system(size: 15 * txtS, design: isRawMode ? .monospaced : .rounded))
                    .foregroundStyle(.white)
                    .padding(.leading, 6)
                    .focused($inputFocused)
                    .submitLabel(.send)
                    .onSubmit { sendCurrent() }

                Button(action: sendCurrent) {
                    Image(systemName: isRawMode ? "terminal.fill" : "arrow.up")
                        .font(.system(size: 14 * uiS, weight: .bold))
                        .foregroundStyle(canSend ? .black : .white.opacity(0.35))
                        .frame(width: 32 * uiS, height: 32 * uiS)
                        .background(canSend ? Color.white : Color.white.opacity(0.1))
                        .clipShape(Circle())
                }
                .disabled(!canSend)
            }
            .padding(.horizontal, 12 * uiS)
            .padding(.vertical, 8 * uiS)
            .background(liquidGlassCapsule)
            .padding(.horizontal, 14)
            .padding(.bottom, 6)
        }
        .padding(.top, 6)
    }

    private var canSend: Bool {
        !inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !controller.isBusy
    }

    private var modeSubtitle: String {
        if isRawMode { return "Raw ADB Shell" }
        let modeName = controller.aiMode.displayLabel
        let autoTag = controller.handsFreeMode ? "Hands-Free" : "Preview"
        if controller.aiMode == .offlineOnly {
            return "\(modeName) · \(controller.downloader.activeOfflineModelID.isEmpty ? "Rule Engine" : controller.downloader.activeOfflineModelID) · \(autoTag)"
        }
        return "\(modeName) · \(controller.availableModels.first ?? "Auto") · \(autoTag)"
    }

    private var liquidGlassCapsule: some View {
        Capsule()
            .fill(.ultraThinMaterial)
            .overlay(
                Capsule()
                    .stroke(
                        LinearGradient(
                            colors: [Color.white.opacity(0.22), Color.white.opacity(0.05)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 0.75
                    )
            )
    }

    private var liquidGlassCircle: some View {
        Circle()
            .fill(.ultraThinMaterial)
            .overlay(
                Circle()
                    .stroke(
                        LinearGradient(
                            colors: [Color.white.opacity(0.22), Color.white.opacity(0.05)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 0.75
                    )
            )
    }

    private func sendCurrent() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        let text = inputText
        inputText = ""
        Task { await controller.submit(input: text) }
    }
}
