import Foundation
import Darwin

@MainActor
final class WiFiScanner: ObservableObject {
    @Published var discovered: [TVDevice] = []
    @Published var isScanning: Bool = false
    @Published var progress: Double = 0.0
    @Published var localIP: String = "Detecting..."
    @Published var statusText: String = "Tap Scan to find Android TVs on port 5555"

    private var scanTask: Task<Void, Never>?

    func startScan(port: Int = 5555) {
        scanTask?.cancel()
        discovered = []
        progress = 0.0
        isScanning = true

        guard let ip = Self.getLocalWiFiIPv4() else {
            localIP = "No Wi-Fi"
            statusText = "Connect iPhone to the same Wi-Fi as your TV"
            isScanning = false
            return
        }
        localIP = ip
        let parts = ip.split(separator: ".")
        guard parts.count == 4 else {
            statusText = "Unsupported IP: \(ip)"
            isScanning = false
            return
        }
        let prefix = "\(parts[0]).\(parts[1]).\(parts[2])"
        statusText = "Scanning \(prefix).1–254 on port \(port)…"

        scanTask = Task {
            let hosts = (1...254).map { "\(prefix).\($0)" }.filter { $0 != ip }
            let total = Double(hosts.count)
            var completed = 0.0
            var found: [TVDevice] = []

            await withTaskGroup(of: String?.self) { group in
                let maxConcurrent = 48
                var nextIdx = 0

                func addNext() {
                    guard nextIdx < hosts.count else { return }
                    let target = hosts[nextIdx]
                    nextIdx += 1
                    group.addTask {
                        let open = await Task.detached(priority: .userInitiated) {
                            Self.isTCPPortOpen(host: target, port: UInt16(port), timeoutMs: 320)
                        }.value
                        return open ? target : nil
                    }
                }

                for _ in 0..<min(maxConcurrent, hosts.count) { addNext() }

                for await result in group {
                    if Task.isCancelled { break }
                    completed += 1
                    self.progress = completed / total
                    if let hitIP = result {
                        let dev = TVDevice(host: hitIP, port: port, name: "Android TV (\(hitIP))")
                        found.append(dev)
                        self.discovered = found.sorted { $0.host.localizedStandardCompare($1.host) == .orderedAscending }
                    }
                    addNext()
                }
            }

            self.isScanning = false
            if found.isEmpty {
                self.statusText = "No port \(port) TVs found. Enable Network Debugging on TV or enter IP manually."
            } else {
                self.statusText = "Found \(found.count) ADB TV\(found.count == 1 ? "" : "s") on \(prefix).x"
            }
        }
    }

    func stopScan() {
        scanTask?.cancel()
        isScanning = false
    }

    private nonisolated static func getLocalWiFiIPv4() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }

        var fallback: String?
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let current = ptr {
            let flags = Int32(current.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0 && (flags & IFF_RUNNING) != 0 && (flags & IFF_LOOPBACK) == 0
            if isUp, let addr = current.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) {
                let name = String(cString: current.pointee.ifa_name)
                var hostBuf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &hostBuf, socklen_t(hostBuf.count), nil, 0, NI_NUMERICHOST) == 0 {
                    let ip = String(cString: hostBuf)
                    if name == "en0" { return ip }
                    if fallback == nil { fallback = ip }
                }
            }
            ptr = current.pointee.ifa_next
        }
        return fallback
    }

    private nonisolated static func isTCPPortOpen(host: String, port: UInt16, timeoutMs: Int32) -> Bool {
        let sock = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        if sock < 0 { return false }
        defer { Darwin.close(sock) }

        let flags = fcntl(sock, F_GETFL, 0)
        _ = fcntl(sock, F_SETFL, flags | O_NONBLOCK)

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, host, &addr.sin_addr) == 1 else { return false }

        let res = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if res == 0 { return true }
        if errno != EINPROGRESS { return false }

        var pfd = pollfd(fd: sock, events: Int16(POLLOUT), revents: 0)
        let pollRes = Darwin.poll(&pfd, 1, timeoutMs)
        if pollRes <= 0 { return false }

        var soError: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        if getsockopt(sock, SOL_SOCKET, SO_ERROR, &soError, &len) < 0 { return false }
        return soError == 0
    }
}
