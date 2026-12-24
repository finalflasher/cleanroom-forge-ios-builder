import SwiftUI

struct CastSheetView: View {
    @ObservedObject var castManager = CastManager.shared
    @ObservedObject var playback = PlaybackEngine.shared
    var movieToCast: MovieItem? = nil
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                // Lock-Screen / Screen-Off Assurance Banner
                Section {
                    HStack(spacing: 12) {
                        Image(systemName: "lock.shield.fill")
                            .font(.title3)
                            .foregroundStyle(.green)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Lock-Screen & Screen-Off Ready")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                            Text("Movies keep playing on your TV or external display even when you lock your iPhone or turn off the screen.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                }

                // Active Cast Session
                if let active = castManager.activeCastDevice {
                    Section("Active Cast") {
                        HStack(spacing: 12) {
                            Image(systemName: "tv.fill")
                                .font(.title2)
                                .foregroundStyle(.blue)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(active.name)
                                    .font(.headline)
                                Text(castManager.castStatusText.isEmpty ? active.kind.rawValue : castManager.castStatusText)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Disconnect", role: .destructive) {
                                playback.stopCastingAndResumeLocal()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                }

                // Apple AirPlay 2 & External HDMI Display
                Section("Apple AirPlay & External Display") {
                    HStack {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("AirPlay 2 (Apple TV & AirPlay TVs)")
                                    .font(.subheadline.weight(.semibold))
                                Text(castManager.isAirPlayActive ? "Connected to \(castManager.airPlayDeviceName)" : "Tap AirPlay icon to pick your TV")
                                    .font(.caption)
                                    .foregroundStyle(castManager.isAirPlayActive ? .green : .secondary)
                            }
                        } icon: {
                            Image(systemName: "airplayvideo")
                                .foregroundStyle(.white)
                        }
                        Spacer()
                        AirPlayPickerView(tintColor: .white, activeTintColor: .systemBlue)
                            .frame(width: 36, height: 36)
                    }

                    HStack {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("USB-C / HDMI External Display")
                                    .font(.subheadline.weight(.semibold))
                                Text(castManager.isExternalDisplayConnected ? "Connected — Full-screen cinema active" : "Plug in USB-C/HDMI adapter to auto-route")
                                    .font(.caption)
                                    .foregroundStyle(castManager.isExternalDisplayConnected ? .green : .secondary)
                            }
                        } icon: {
                            Image(systemName: "display")
                                .foregroundStyle(castManager.isExternalDisplayConnected ? .green : .secondary)
                        }
                    }
                }

                // Chromecast / Android TV / DLNA Smart TVs
                Section {
                    if castManager.discoveredDevices.isEmpty {
                        HStack(spacing: 10) {
                            if castManager.isScanning {
                                ProgressView()
                            } else {
                                Image(systemName: "wifi")
                                    .foregroundStyle(.secondary)
                            }
                            Text(castManager.isScanning ? "Scanning Wi-Fi for Chromecast, Android TV & DLNA TVs…" : "No Chromecast or DLNA TVs found yet. Make sure iPhone and TV are on the same Wi-Fi.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 6)
                    } else {
                        ForEach(castManager.discoveredDevices) { device in
                            Button {
                                startCast(to: device)
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: device.kind == .chromecast ? "tv.badge.wifi" : "tv")
                                        .font(.title3)
                                        .foregroundStyle(.white)
                                        .frame(width: 32)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(device.name)
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(.white)
                                        Text("\(device.kind.rawValue) • \(device.modelName) (\(device.host))")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if castManager.activeCastDevice?.id == device.id {
                                        Image(systemName: "checkmark.circle.fill")
                                            .foregroundStyle(.green)
                                    } else {
                                        Image(systemName: "chevron.right")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                } header: {
                    HStack {
                        Text("Chromecast, Android TV & DLNA")
                        Spacer()
                        Button(castManager.isScanning ? "Scanning…" : "Rescan") {
                            castManager.startDiscovery()
                        }
                        .font(.caption.weight(.semibold))
                        .disabled(castManager.isScanning)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Cast to TV or Display")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
        }
        .preferredColorScheme(.dark)
        .onAppear {
            castManager.refreshAirPlayAndExternalStatus()
            castManager.startDiscovery()
        }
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
