import SwiftUI

struct ScannerSheet: View {
    @ObservedObject var controller: TVPilotController
    @ObservedObject var scanner: WiFiScanner
    @Environment(\.dismiss) private var dismiss

    @State private var manualHost: String = ""
    @State private var manualPort: String = "5555"

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(scanner.statusText)
                                .font(.subheadline)
                                .foregroundStyle(.primary)
                            Text("iPhone IP: \(scanner.localIP)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(scanner.isScanning ? "Stop" : "Scan") {
                            if scanner.isScanning {
                                scanner.stopScan()
                            } else {
                                scanner.startScan(port: Int(manualPort) ?? 5555)
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.white)
                        .foregroundStyle(.black)
                    }
                    if scanner.isScanning {
                        ProgressView(value: scanner.progress)
                            .tint(.green)
                    }
                } header: {
                    Text("Wi-Fi Port 5555 Scanner")
                }

                if !scanner.discovered.isEmpty {
                    Section("Detected Android TVs") {
                        ForEach(scanner.discovered) { tv in
                            deviceRow(tv)
                        }
                    }
                }

                if !controller.recentDevices.isEmpty {
                    Section("Recent TVs") {
                        ForEach(controller.recentDevices) { tv in
                            deviceRow(tv)
                        }
                    }
                }

                Section("Manual Connect (IP:Port)") {
                    HStack {
                        TextField("192.168.1.10", text: $manualHost)
                            .keyboardType(.numbersAndPunctuation)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                        Text(":")
                            .foregroundStyle(.secondary)
                        TextField("5555", text: $manualPort)
                            .keyboardType(.numberPad)
                            .frame(width: 60)
                    }
                    Button {
                        let host = manualHost.trimmingCharacters(in: .whitespacesAndNewlines)
                        let port = Int(manualPort) ?? 5555
                        guard !host.isEmpty else { return }
                        let tv = TVDevice(host: host, port: port, name: "Android TV (\(host))")
                        dismiss()
                        Task { await controller.connect(to: tv) }
                    } label: {
                        Label("Connect Directly", systemImage: "bolt.horizontal.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .disabled(manualHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                if controller.connectedDevice != nil {
                    Section {
                        Button(role: .destructive) {
                            dismiss()
                            Task { await controller.disconnect() }
                        } label: {
                            Label("Disconnect Current TV", systemImage: "xmark.circle")
                        }
                    }
                }
            }
            .navigationTitle("Android TVs")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear {
                if scanner.discovered.isEmpty && !scanner.isScanning {
                    scanner.startScan(port: 5555)
                }
            }
        }
    }

    private func deviceRow(_ tv: TVDevice) -> some View {
        Button {
            dismiss()
            Task { await controller.connect(to: tv) }
        } label: {
            HStack {
                Image(systemName: "tv.fill")
                    .font(.title3)
                    .foregroundStyle(controller.connectedDevice?.id == tv.id ? .green : .white)
                VStack(alignment: .leading, spacing: 2) {
                    Text(tv.name)
                        .font(.headline)
                        .foregroundStyle(.primary)
                    Text("\(tv.host):\(String(tv.port))\(tv.androidVersion.map { " • \($0)" } ?? "")")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if controller.connectedDevice?.id == tv.id {
                    Text("Connected")
                        .font(.caption.bold())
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
