import SwiftUI

struct ScannerSheet: View {
    @ObservedObject var controller: TVPilotController
    @ObservedObject var scanner: WiFiScanner
    @Environment(\.dismiss) private var dismiss

    @State private var manualHost: String = ""
    @State private var manualPort: String = "5555"

    private var uiS: CGFloat { CGFloat(controller.uiScale) }
    private var txtS: CGFloat { CGFloat(controller.textScale) }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16 * uiS) {
                    scannerCard
                    if !scanner.discovered.isEmpty {
                        devicesCard(title: "DETECTED ANDROID TVS", devices: scanner.discovered)
                    }
                    if !controller.recentDevices.isEmpty {
                        devicesCard(title: "RECENT TVS", devices: controller.recentDevices)
                    }
                    manualConnectCard
                    if controller.connectedDevice != nil {
                        disconnectCard
                    }
                }
                .padding(.horizontal, 16 * uiS)
                .padding(.top, 8 * uiS)
                .padding(.bottom, 28 * uiS)
            }
            .scrollContentBackground(.hidden)
            .background(Color.clear)
            .navigationTitle("Android TVs")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.ultraThinMaterial, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        dismiss()
                    } label: {
                        Text("Done")
                            .font(.system(size: 14 * txtS, weight: .semibold, design: .rounded))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12 * uiS)
                            .padding(.vertical, 5 * uiS)
                            .background(Capsule().fill(.ultraThinMaterial))
                            .overlay(Capsule().stroke(Color.white.opacity(0.20), lineWidth: 0.75))
                    }
                }
            }
            .onAppear {
                if scanner.discovered.isEmpty && !scanner.isScanning {
                    scanner.startScan(port: 5555)
                }
            }
        }
        .preferredColorScheme(.dark)
        .presentationBackground(.ultraThinMaterial)
        .presentationCornerRadius(28)
        .presentationDragIndicator(.visible)
    }

    private var scannerCard: some View {
        glassSection(title: "WI-FI PORT 5555 SCANNER") {
            HStack(spacing: 10 * uiS) {
                VStack(alignment: .leading, spacing: 3 * uiS) {
                    Text(scanner.statusText)
                        .font(.system(size: 14 * txtS, weight: .medium, design: .rounded))
                        .foregroundStyle(.white)
                    Text("iPhone IP: \(scanner.localIP)")
                        .font(.system(size: 11.5 * txtS, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.55))
                }
                Spacer()
                Button(scanner.isScanning ? "Stop" : "Scan") {
                    if scanner.isScanning {
                        scanner.stopScan()
                    } else {
                        scanner.startScan(port: Int(manualPort) ?? 5555)
                    }
                }
                .font(.system(size: 13 * txtS, weight: .semibold, design: .rounded))
                .foregroundStyle(.black)
                .padding(.horizontal, 14 * uiS)
                .padding(.vertical, 7 * uiS)
                .background(Capsule().fill(Color.white))
            }
            if scanner.isScanning {
                ProgressView(value: scanner.progress)
                    .tint(.white)
            }
        }
    }

    private func devicesCard(title: String, devices: [TVDevice]) -> some View {
        glassSection(title: title) {
            ForEach(Array(devices.enumerated()), id: \.element.id) { idx, tv in
                if idx > 0 {
                    Rectangle().fill(Color.white.opacity(0.09)).frame(height: 0.6)
                }
                deviceRow(tv)
            }
        }
    }

    private var manualConnectCard: some View {
        glassSection(title: "MANUAL CONNECT (IP:PORT)") {
            HStack(spacing: 8 * uiS) {
                TextField("192.168.1.10", text: $manualHost)
                    .keyboardType(.numbersAndPunctuation)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .font(.system(size: 14 * txtS, design: .monospaced))
                    .foregroundStyle(.white)
                Text(":")
                    .foregroundStyle(.white.opacity(0.45))
                TextField("5555", text: $manualPort)
                    .keyboardType(.numberPad)
                    .font(.system(size: 14 * txtS, design: .monospaced))
                    .foregroundStyle(.white)
                    .frame(width: 60 * uiS)
            }
            .padding(.horizontal, 12 * uiS)
            .padding(.vertical, 10 * uiS)
            .background(RoundedRectangle(cornerRadius: 12 * uiS, style: .continuous).fill(Color.black.opacity(0.25)))
            .overlay(RoundedRectangle(cornerRadius: 12 * uiS, style: .continuous).stroke(Color.white.opacity(0.12), lineWidth: 0.75))

            Button {
                let host = manualHost.trimmingCharacters(in: .whitespacesAndNewlines)
                let port = Int(manualPort) ?? 5555
                guard !host.isEmpty else { return }
                let tv = TVDevice(host: host, port: port, name: "Android TV (\(host))")
                dismiss()
                Task { await controller.connect(to: tv) }
            } label: {
                Label("Connect Directly", systemImage: "bolt.horizontal.fill")
                    .font(.system(size: 13.5 * txtS, weight: .semibold, design: .rounded))
                    .foregroundStyle(.black)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10 * uiS)
                    .background(Capsule().fill(Color.white))
            }
            .disabled(manualHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .opacity(manualHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0.45 : 1.0)
        }
    }

    private var disconnectCard: some View {
        glassSection(title: "CONNECTION") {
            Button(role: .destructive) {
                dismiss()
                Task { await controller.disconnect() }
            } label: {
                Label("Disconnect Current TV", systemImage: "xmark.circle")
                    .font(.system(size: 13.5 * txtS, weight: .semibold, design: .rounded))
                    .foregroundStyle(.red.opacity(0.92))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func deviceRow(_ tv: TVDevice) -> some View {
        Button {
            dismiss()
            Task { await controller.connect(to: tv) }
        } label: {
            HStack(spacing: 10 * uiS) {
                Image(systemName: "tv.fill")
                    .font(.system(size: 18 * uiS))
                    .foregroundStyle(controller.connectedDevice?.id == tv.id ? .green : .white.opacity(0.9))
                VStack(alignment: .leading, spacing: 2 * uiS) {
                    Text(tv.name)
                        .font(.system(size: 14.5 * txtS, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white)
                    Text("\(tv.host):\(String(tv.port))\(tv.androidVersion.map { " • \($0)" } ?? "")")
                        .font(.system(size: 11.5 * txtS, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.55))
                }
                Spacer()
                if controller.connectedDevice?.id == tv.id {
                    Text("Connected")
                        .font(.system(size: 11.5 * txtS, weight: .semibold, design: .rounded))
                        .foregroundStyle(.green)
                } else {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12 * uiS, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.4))
                }
            }
            .padding(.vertical, 2 * uiS)
        }
    }

    @ViewBuilder
    private func glassSection<Content: View>(
        title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 7 * uiS) {
            Text(title)
                .font(.system(size: 11 * txtS, weight: .semibold, design: .rounded))
                .foregroundStyle(.white.opacity(0.52))
                .tracking(0.6)
                .padding(.horizontal, 6 * uiS)

            VStack(alignment: .leading, spacing: 11 * uiS) {
                content()
            }
            .padding(14 * uiS)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 20 * uiS, style: .continuous)
                    .fill(.ultraThinMaterial)
                    .overlay(
                        RoundedRectangle(cornerRadius: 20 * uiS, style: .continuous)
                            .fill(Color.white.opacity(0.03))
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 20 * uiS, style: .continuous)
                    .stroke(
                        LinearGradient(
                            colors: [Color.white.opacity(0.20), Color.white.opacity(0.05)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 0.75
                    )
            )
        }
    }
}
