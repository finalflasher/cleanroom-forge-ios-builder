import SwiftUI
import UIKit

struct RemoteDeckView: View {
    @ObservedObject var controller: TVPilotController
    @State private var tvKeyboardText: String = ""
    @State private var screenshotImage: UIImage? = nil
    @State private var isCapturingScreen: Bool = false
    @State private var screenError: String? = nil

    private var uiS: CGFloat { CGFloat(controller.uiScale) }
    private var txtS: CGFloat { CGFloat(controller.textScale) }

    var body: some View {
        ScrollView {
            VStack(spacing: 16 * uiS) {
                healthStripCard
                dpadGlassCard
                mediaControlsCard
                keyboardInputCard
                screenshotCard
            }
            .padding(.horizontal, 16)
            .padding(.top, 6)
            .padding(.bottom, 18)
        }
        .onAppear {
            if controller.connectedDevice != nil && controller.tvHealth == nil {
                Task { await controller.refreshTVHealth() }
            }
        }
    }

    // MARK: - Live TV Health Strip

    private var healthStripCard: some View {
        VStack(alignment: .leading, spacing: 10 * uiS) {
            HStack {
                Label("TV Health", systemImage: "waveform.path.ecg")
                    .font(.system(size: 12 * txtS, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white.opacity(0.6))
                Spacer()
                Button {
                    haptic(.light)
                    Task { await controller.refreshTVHealth() }
                } label: {
                    if controller.isRefreshingHealth {
                        ProgressView().scaleEffect(0.7).tint(.white)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 12 * uiS, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.75))
                    }
                }
                .disabled(controller.connectedDevice == nil || controller.isRefreshingHealth)
            }

            if let h = controller.tvHealth {
                HStack(spacing: 10 * uiS) {
                    healthMetric(
                        label: "RAM Used",
                        value: h.ramTotalMB > 0 ? "\(h.ramUsedMB)/\(h.ramTotalMB) MB" : "—"
                    )
                    healthMetric(label: "Free Disk", value: h.storageFree)
                    healthMetric(label: "Anim Speed", value: h.animScale)
                }
            } else {
                Text(controller.connectedDevice == nil ? "Connect your Android TV to view live health." : "Tap refresh to read RAM, storage & speed.")
                    .font(.system(size: 12.5 * txtS, design: .rounded))
                    .foregroundStyle(.white.opacity(0.55))
            }
        }
        .padding(14 * uiS)
        .background(glassCardBg)
    }

    private func healthMetric(label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 3 * uiS) {
            Text(label)
                .font(.system(size: 10.5 * txtS, weight: .medium, design: .rounded))
                .foregroundStyle(.white.opacity(0.5))
            Text(value)
                .font(.system(size: 12.5 * txtS, weight: .semibold, design: .monospaced))
                .foregroundStyle(.white)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10 * uiS)
        .background(RoundedRectangle(cornerRadius: 12 * uiS, style: .continuous).fill(Color.black.opacity(0.28)))
        .overlay(RoundedRectangle(cornerRadius: 12 * uiS, style: .continuous).stroke(Color.white.opacity(0.10), lineWidth: 0.75))
    }

    // MARK: - Apple TV Style Circular Frosted D-Pad

    private var dpadGlassCard: some View {
        VStack(spacing: 16 * uiS) {
            ZStack {
                Circle()
                    .fill(.ultraThinMaterial)
                    .overlay(Circle().fill(Color.white.opacity(0.03)))
                    .overlay(
                        Circle().stroke(
                            LinearGradient(
                                colors: [Color.white.opacity(0.22), Color.white.opacity(0.05)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 0.9
                        )
                    )
                    .frame(width: 210 * uiS, height: 210 * uiS)

                // Up
                dpadButton(icon: "chevron.up", keycode: 19)
                    .offset(y: -74 * uiS)
                // Down
                dpadButton(icon: "chevron.down", keycode: 20)
                    .offset(y: 74 * uiS)
                // Left
                dpadButton(icon: "chevron.left", keycode: 21)
                    .offset(x: -74 * uiS)
                // Right
                dpadButton(icon: "chevron.right", keycode: 22)
                    .offset(x: 74 * uiS)

                // Center OK button
                Button {
                    haptic(.medium)
                    Task { await controller.sendKeyEvent(23) }
                } label: {
                    Text("OK")
                        .font(.system(size: 14 * txtS, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white)
                        .frame(width: 78 * uiS, height: 78 * uiS)
                        .background(
                            Circle()
                                .fill(Color.white.opacity(0.14))
                                .overlay(Circle().stroke(Color.white.opacity(0.24), lineWidth: 0.8))
                        )
                }
            }

            HStack(spacing: 10 * uiS) {
                pillAction(label: "Back", icon: "chevron.backward", keycode: 4)
                pillAction(label: "Home", icon: "house", keycode: 3)
                pillAction(label: "Menu", icon: "line.3.horizontal", keycode: 82)
                pillAction(label: "Power", icon: "power", keycode: 26, tint: .red.opacity(0.85))
            }
        }
        .padding(16 * uiS)
        .frame(maxWidth: .infinity)
        .background(glassCardBg)
    }

    private func dpadButton(icon: String, keycode: Int) -> some View {
        Button {
            haptic(.light)
            Task { await controller.sendKeyEvent(keycode) }
        } label: {
            Image(systemName: icon)
                .font(.system(size: 18 * uiS, weight: .semibold))
                .foregroundStyle(.white.opacity(0.9))
                .frame(width: 52 * uiS, height: 52 * uiS)
                .contentShape(Circle())
        }
    }

    private func pillAction(label: String, icon: String, keycode: Int, tint: Color = .white) -> some View {
        Button {
            haptic(.light)
            Task { await controller.sendKeyEvent(keycode) }
        } label: {
            VStack(spacing: 4 * uiS) {
                Image(systemName: icon)
                    .font(.system(size: 15 * uiS, weight: .medium))
                Text(label)
                    .font(.system(size: 10.5 * txtS, weight: .medium, design: .rounded))
            }
            .foregroundStyle(tint)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10 * uiS)
            .background(RoundedRectangle(cornerRadius: 14 * uiS, style: .continuous).fill(Color.white.opacity(0.08)))
            .overlay(RoundedRectangle(cornerRadius: 14 * uiS, style: .continuous).stroke(Color.white.opacity(0.14), lineWidth: 0.75))
        }
    }

    // MARK: - Volume & Playback Controls

    private var mediaControlsCard: some View {
        HStack(spacing: 10 * uiS) {
            pillAction(label: "Vol -", icon: "speaker.wave.1", keycode: 25)
            pillAction(label: "Mute", icon: "speaker.slash", keycode: 164)
            pillAction(label: "Vol +", icon: "speaker.wave.3", keycode: 24)
            pillAction(label: "Play", icon: "playpause", keycode: 85)
        }
        .padding(12 * uiS)
        .background(glassCardBg)
    }

    // MARK: - Direct iPhone Keyboard -> TV Text Input

    private var keyboardInputCard: some View {
        VStack(alignment: .leading, spacing: 10 * uiS) {
            Label("Type on TV", systemImage: "keyboard")
                .font(.system(size: 12 * txtS, weight: .semibold, design: .rounded))
                .foregroundStyle(.white.opacity(0.6))

            HStack(spacing: 8 * uiS) {
                TextField("Type into TV search bar…", text: $tvKeyboardText)
                    .font(.system(size: 14 * txtS, design: .rounded))
                    .foregroundStyle(.white)
                    .submitLabel(.send)
                    .onSubmit { sendTypedText() }
                    .padding(.horizontal, 12 * uiS)
                    .padding(.vertical, 9 * uiS)
                    .background(RoundedRectangle(cornerRadius: 12 * uiS, style: .continuous).fill(Color.black.opacity(0.28)))
                    .overlay(RoundedRectangle(cornerRadius: 12 * uiS, style: .continuous).stroke(Color.white.opacity(0.12), lineWidth: 0.75))

                Button(action: sendTypedText) {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 14 * uiS, weight: .bold))
                        .foregroundStyle(.black)
                        .frame(width: 36 * uiS, height: 36 * uiS)
                        .background(Circle().fill(Color.white))
                }
                .disabled(tvKeyboardText.isEmpty)
            }

            HStack(spacing: 8 * uiS) {
                Button {
                    haptic(.light)
                    Task { await controller.sendKeyEvent(67) }
                } label: {
                    Label("Backspace", systemImage: "delete.left")
                        .font(.system(size: 11.5 * txtS, weight: .medium, design: .rounded))
                        .foregroundStyle(.white.opacity(0.85))
                        .padding(.horizontal, 12 * uiS)
                        .padding(.vertical, 6 * uiS)
                        .background(Capsule().fill(Color.white.opacity(0.08)))
                }
                Button {
                    haptic(.light)
                    Task { await controller.sendKeyEvent(66) }
                } label: {
                    Label("Enter / Search", systemImage: "return")
                        .font(.system(size: 11.5 * txtS, weight: .medium, design: .rounded))
                        .foregroundStyle(.white.opacity(0.85))
                        .padding(.horizontal, 12 * uiS)
                        .padding(.vertical, 6 * uiS)
                        .background(Capsule().fill(Color.white.opacity(0.08)))
                }
            }
        }
        .padding(14 * uiS)
        .background(glassCardBg)
    }

    // MARK: - Live TV Screenshot Preview

    private var screenshotCard: some View {
        VStack(alignment: .leading, spacing: 10 * uiS) {
            HStack {
                Label("Live TV Snapshot", systemImage: "camera.viewfinder")
                    .font(.system(size: 12 * txtS, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white.opacity(0.6))
                Spacer()
                Button {
                    haptic(.medium)
                    captureScreen()
                } label: {
                    HStack(spacing: 6) {
                        if isCapturingScreen {
                            ProgressView().scaleEffect(0.7).tint(.black)
                        } else {
                            Image(systemName: "camera.fill")
                                .font(.system(size: 11 * uiS))
                        }
                        Text(isCapturingScreen ? "Capturing…" : "Capture")
                            .font(.system(size: 12 * txtS, weight: .semibold, design: .rounded))
                    }
                    .foregroundStyle(.black)
                    .padding(.horizontal, 12 * uiS)
                    .padding(.vertical, 6 * uiS)
                    .background(Capsule().fill(Color.white))
                }
                .disabled(isCapturingScreen || controller.connectedDevice == nil)
            }

            if let img = screenshotImage {
                Image(uiImage: img)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 12 * uiS, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12 * uiS, style: .continuous)
                            .stroke(Color.white.opacity(0.15), lineWidth: 0.75)
                    )
            } else if let err = screenError {
                Text(err)
                    .font(.system(size: 12 * txtS, design: .rounded))
                    .foregroundStyle(.red.opacity(0.9))
            } else {
                Text("Tap Capture to grab a live PNG frame from your TV screen over ADB.")
                    .font(.system(size: 12 * txtS, design: .rounded))
                    .foregroundStyle(.white.opacity(0.5))
            }
        }
        .padding(14 * uiS)
        .background(glassCardBg)
    }

    private func sendTypedText() {
        let text = tvKeyboardText
        guard !text.isEmpty else { return }
        haptic(.light)
        tvKeyboardText = ""
        Task { await controller.sendTVText(text) }
    }

    private func captureScreen() {
        isCapturingScreen = true
        screenError = nil
        Task {
            do {
                let img = try await controller.captureTVScreenshot()
                screenshotImage = img
            } catch {
                screenError = error.localizedDescription
            }
            isCapturingScreen = false
        }
    }

    private func haptic(_ style: UIImpactFeedbackGenerator.FeedbackStyle) {
        UIImpactFeedbackGenerator(style: style).impactOccurred()
    }

    private var glassCardBg: some View {
        RoundedRectangle(cornerRadius: 20 * uiS, style: .continuous)
            .fill(.ultraThinMaterial)
            .overlay(
                RoundedRectangle(cornerRadius: 20 * uiS, style: .continuous)
                    .stroke(
                        LinearGradient(
                            colors: [Color.white.opacity(0.18), Color.white.opacity(0.05)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 0.75
                    )
            )
    }
}
