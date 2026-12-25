import SwiftUI

struct CastSheetView: View {
    @ObservedObject var castManager = CastManager.shared
    @ObservedObject var playback = PlaybackEngine.shared
    var movieToCast: MovieItem? = nil
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ZStack {
                KinoAmbientBackdrop(accent: Color(red: 0.12, green: 0.22, blue: 0.34))

                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 18) {
                        // Lock-Screen / Screen-Off Assurance Panel
                        HStack(spacing: 12) {
                            Image(systemName: "lock.shield.fill")
                                .font(.title3)
                                .foregroundStyle(.green)
                                .frame(width: 34, height: 34)
                                .background(Color.green.opacity(0.16), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                            VStack(alignment: .leading, spacing: 3) {
                                Text("Lock-Screen & Screen-Off Ready")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.white)
                                Text("Movies keep playing on your TV or external display even when you lock your iPhone.")
                                    .font(.caption)
                                    .foregroundStyle(.white.opacity(0.62))
                            }
                        }
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .frostedSurface(cornerRadius: 18, strokeOpacity: 0.09)

                        // Active Cast Session
                        if let active = castManager.activeCastDevice {
                            frostedSection("ACTIVE CAST") {
                                HStack(spacing: 12) {
                                    Image(systemName: "tv.fill")
                                        .font(.title3)
                                        .foregroundStyle(.green)
                                        .frame(width: 34, height: 34)
                                        .background(Color.green.opacity(0.16), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(active.name)
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(.white)
                                        Text(castManager.castStatusText.isEmpty ? active.kind.rawValue : castManager.castStatusText)
                                            .font(.caption)
                                            .foregroundStyle(.white.opacity(0.6))
                                    }
                                    Spacer()
                                    Button("Disconnect") {
                                        playback.stopCastingAndResumeLocal()
                                    }
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.red)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                                    .background(Color.red.opacity(0.14), in: Capsule())
                                }
                                .padding(14)
                            }
                        }

                        // Apple AirPlay 2 & External Display
                        frostedSection("APPLE AIRPLAY & EXTERNAL DISPLAY") {
                            HStack(spacing: 12) {
                                Image(systemName: "airplayvideo")
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .frame(width: 32, height: 32)
                                    .background(Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 9, style: .continuous))

                                VStack(alignment: .leading, spacing: 2) {
                                    Text("AirPlay 2 (Apple TV & Smart TVs)")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.white)
                                    Text(castManager.isAirPlayActive ? "Connected to \(castManager.airPlayDeviceName)" : "Tap AirPlay icon to choose display")
                                        .font(.caption)
                                        .foregroundStyle(castManager.isAirPlayActive ? .green : .white.opacity(0.55))
                                }
                                Spacer()
                                AirPlayPickerView(tintColor: .white, activeTintColor: .systemBlue)
                                    .frame(width: 36, height: 36)
                            }
                            .padding(14)

                            Rectangle()
                                .fill(Color.white.opacity(0.07))
                                .frame(height: 0.5)
                                .padding(.leading, 58)

                            HStack(spacing: 12) {
                                Image(systemName: "display")
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(castManager.isExternalDisplayConnected ? .green : .white.opacity(0.75))
                                    .frame(width: 32, height: 32)
                                    .background(Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 9, style: .continuous))

                                VStack(alignment: .leading, spacing: 2) {
                                    Text("USB-C / HDMI External Display")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.white)
                                    Text(castManager.isExternalDisplayConnected ? "Connected · Full-screen cinema active" : "Plug in adapter to auto-route video")
                                        .font(.caption)
                                        .foregroundStyle(castManager.isExternalDisplayConnected ? .green : .white.opacity(0.55))
                                }
                                Spacer()
                            }
                            .padding(14)
                        }

                        // Chromecast / Android TV / DLNA
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text("CHROMECAST, ANDROID TV & DLNA")
                                    .font(.caption2.weight(.semibold))
                                    .tracking(0.9)
                                    .foregroundStyle(.white.opacity(0.45))
                                    .padding(.leading, 8)
                                Spacer()
                                Button(castManager.isScanning ? "Scanning…" : "Rescan") {
                                    castManager.startDiscovery()
                                }
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white.opacity(0.8))
                                .padding(.trailing, 8)
                                .disabled(castManager.isScanning)
                            }

                            VStack(spacing: 0) {
                                if castManager.discoveredDevices.isEmpty {
                                    HStack(spacing: 10) {
                                        if castManager.isScanning {
                                            ProgressView().tint(.white)
                                        } else {
                                            Image(systemName: "wifi")
                                                .foregroundStyle(.white.opacity(0.5))
                                        }
                                        Text(castManager.isScanning ? "Scanning Wi-Fi for TVs & Cast devices…" : "No Chromecast or DLNA TVs found on this Wi-Fi.")
                                            .font(.caption)
                                            .foregroundStyle(.white.opacity(0.6))
                                        Spacer()
                                    }
                                    .padding(16)
                                } else {
                                    ForEach(Array(castManager.discoveredDevices.enumerated()), id: \.element.id) { idx, device in
                                        Button {
                                            startCast(to: device)
                                        } label: {
                                            HStack(spacing: 12) {
                                                Image(systemName: device.kind == .chromecast ? "tv.badge.wifi" : "tv")
                                                    .font(.system(size: 15, weight: .semibold))
                                                    .foregroundStyle(.white)
                                                    .frame(width: 32, height: 32)
                                                    .background(Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 9, style: .continuous))

                                                VStack(alignment: .leading, spacing: 2) {
                                                    Text(device.name)
                                                        .font(.subheadline.weight(.semibold))
                                                        .foregroundStyle(.white)
                                                        .lineLimit(1)
                                                    Text(cleanSubtitle(for: device))
                                                        .font(.caption)
                                                        .foregroundStyle(.white.opacity(0.55))
                                                        .lineLimit(1)
                                                }
                                                Spacer()
                                                if castManager.activeCastDevice?.id == device.id {
                                                    Image(systemName: "checkmark.circle.fill")
                                                        .foregroundStyle(.green)
                                                } else {
                                                    Image(systemName: "chevron.right")
                                                        .font(.caption.weight(.semibold))
                                                        .foregroundStyle(.white.opacity(0.35))
                                                }
                                            }
                                            .padding(14)
                                            .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)

                                        if idx < castManager.discoveredDevices.count - 1 {
                                            Rectangle()
                                                .fill(Color.white.opacity(0.07))
                                                .frame(height: 0.5)
                                                .padding(.leading, 58)
                                        }
                                    }
                                }
                            }
                            .frostedSurface(cornerRadius: 18, strokeOpacity: 0.09)
                        }
                    }
                    .padding(16)
                }
            }
            .navigationTitle("Cast to TV or Display")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                }
            }
        }
        .preferredColorScheme(.dark)
        .fontDesign(.rounded)
        .onAppear {
            castManager.refreshAirPlayAndExternalStatus()
            castManager.startDiscovery()
        }
    }

    private func frostedSection<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.caption2.weight(.semibold))
                .tracking(0.9)
                .foregroundStyle(.white.opacity(0.45))
                .padding(.leading, 8)

            VStack(spacing: 0) {
                content()
            }
            .frostedSurface(cornerRadius: 18, strokeOpacity: 0.09)
        }
    }

    private func cleanSubtitle(for device: DiscoveredCastDevice) -> String {
        let isIPv4 = !device.host.contains(":") && device.host.split(separator: ".").count == 4
        if isIPv4 {
            return "\(device.kind.rawValue) · \(device.modelName) · \(device.host)"
        }
        return "\(device.kind.rawValue) · \(device.modelName)"
    }

    private func startCast(to device: DiscoveredCastDevice) {
        if let movie = movieToCast {
            castManager.activeCastDevice = device
            dismiss()
            playback.play(movie: movie)
        } else if playback.currentStream != nil {
            playback.switchToCastDevice(device)
            dismiss()
        } else {
            castManager.activeCastDevice = device
            dismiss()
        }
    }
}
