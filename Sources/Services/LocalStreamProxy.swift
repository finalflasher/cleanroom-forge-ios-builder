import Foundation
import Network
import Darwin

final class LocalStreamProxy {
    static let shared = LocalStreamProxy()

    private var listener: NWListener?
    private let queue = DispatchQueue(label: "com.finalflasher.kino.proxy", qos: .userInitiated)
    private var activeStream: ResolvedStream?
    private(set) var port: UInt16 = 0

    private let upstreamSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 25
        cfg.timeoutIntervalForResource = 60 * 60 * 4
        cfg.httpShouldSetCookies = false
        return URLSession(configuration: cfg)
    }()

    private init() {}

    func start(for stream: ResolvedStream) -> URL? {
        activeStream = stream
        if listener == nil || port == 0 {
            do {
                let params = NWParameters.tcp
                params.allowLocalEndpointReuse = true
                let newListener = try NWListener(using: params, on: .any)
                let sema = DispatchSemaphore(value: 0)
                newListener.stateUpdateHandler = { [weak self] state in
                    if case .ready = state {
                        self?.port = newListener.port?.rawValue ?? 0
                        sema.signal()
                    } else if case .failed = state {
                        sema.signal()
                    }
                }
                newListener.newConnectionHandler = { [weak self] conn in
                    self?.handleConnection(conn)
                }
                newListener.start(queue: queue)
                _ = sema.wait(timeout: .now() + 2.0)
                listener = newListener
            } catch {
                return nil
            }
        }
        guard port > 0, let ip = Self.wifiIPv4Address() else { return nil }
        return URL(string: "http://\(ip):\(port)/kino_stream.mp4")
    }

    func stop() {
        listener?.cancel()
        listener = nil
        port = 0
        activeStream = nil
    }

    private func handleConnection(_ conn: NWConnection) {
        conn.start(queue: queue)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, _, error in
            guard let self, let data, error == nil,
                  let reqText = String(data: data, encoding: .utf8),
                  let stream = self.activeStream else {
                conn.cancel()
                return
            }

            let lines = reqText.components(separatedBy: "\r\n")
            let firstLine = lines.first ?? "GET / HTTP/1.1"
            let parts = firstLine.components(separatedBy: " ")
            let method = parts.first?.uppercased() ?? "GET"

            var rangeHeader: String? = nil
            for line in lines.dropFirst() {
                if line.lowercased().hasPrefix("range:") {
                    rangeHeader = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
                }
            }

            Task {
                await self.proxyToUpstream(conn: conn, method: method, rangeHeader: rangeHeader, stream: stream)
            }
        }
    }

    private func proxyToUpstream(conn: NWConnection, method: String, rangeHeader: String?, stream: ResolvedStream) async {
        var req = URLRequest(url: stream.url)
        req.httpMethod = method == "HEAD" ? "HEAD" : "GET"
        for (k, v) in stream.headers {
            req.setValue(v, forHTTPHeaderField: k)
        }
        if let rangeHeader {
            req.setValue(rangeHeader, forHTTPHeaderField: "Range")
        }

        do {
            if method == "HEAD" {
                let (_, resp) = try await upstreamSession.data(for: req)
                guard let http = resp as? HTTPURLResponse else { conn.cancel(); return }
                let headerStr = buildResponseHeaders(http: http, fallbackLength: stream.contentLength)
                sendAndClose(conn: conn, data: Data(headerStr.utf8))
                return
            }

            let (bytes, resp) = try await upstreamSession.bytes(for: req)
            guard let http = resp as? HTTPURLResponse else { conn.cancel(); return }
            let headerStr = buildResponseHeaders(http: http, fallbackLength: stream.contentLength)
            guard await sendAsync(conn: conn, data: Data(headerStr.utf8)) else {
                conn.cancel()
                return
            }

            var buffer = Data()
            buffer.reserveCapacity(65536)
            for try await byte in bytes {
                buffer.append(byte)
                if buffer.count >= 65536 {
                    let chunk = buffer
                    buffer.removeAll(keepingCapacity: true)
                    if !(await sendAsync(conn: conn, data: chunk)) {
                        conn.cancel()
                        return
                    }
                }
            }
            if !buffer.isEmpty {
                _ = await sendAsync(conn: conn, data: buffer)
            }
            conn.cancel()
        } catch {
            conn.cancel()
        }
    }

    private func buildResponseHeaders(http: HTTPURLResponse, fallbackLength: Int64) -> String {
        let status = http.statusCode
        let statusText = status == 206 ? "Partial Content" : "OK"
        var h = "HTTP/1.1 \(status) \(statusText)\r\n"
        h += "Content-Type: \(http.value(forHTTPHeaderField: "Content-Type") ?? "video/mp4")\r\n"
        h += "Accept-Ranges: bytes\r\n"
        h += "Access-Control-Allow-Origin: *\r\n"
        if let cr = http.value(forHTTPHeaderField: "Content-Range") {
            h += "Content-Range: \(cr)\r\n"
        }
        if let cl = http.value(forHTTPHeaderField: "Content-Length") {
            h += "Content-Length: \(cl)\r\n"
        } else if fallbackLength > 0 && status == 200 {
            h += "Content-Length: \(fallbackLength)\r\n"
        }
        h += "Connection: close\r\n\r\n"
        return h
    }

    private func sendAsync(conn: NWConnection, data: Data) async -> Bool {
        await withCheckedContinuation { cont in
            conn.send(content: data, completion: .contentProcessed { err in
                cont.resume(returning: err == nil)
            })
        }
    }

    private func sendAndClose(conn: NWConnection, data: Data) {
        conn.send(content: data, completion: .contentProcessed { _ in
            conn.cancel()
        })
    }

    static func wifiIPv4Address() -> String? {
        var address: String?
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }

        var ptr: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = ptr {
            let interface = current.pointee
            let addrFamily = interface.ifa_addr.pointee.sa_family
            if addrFamily == UInt8(AF_INET) {
                let name = String(cString: interface.ifa_name)
                if name == "en0" || name == "en1" {
                    var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    getnameinfo(
                        interface.ifa_addr,
                        socklen_t(interface.ifa_addr.pointee.sa_len),
                        &hostname,
                        socklen_t(hostname.count),
                        nil,
                        0,
                        NI_NUMERICHOST
                    )
                    address = String(cString: hostname)
                    if name == "en0" { break }
                }
            }
            ptr = interface.ifa_next
        }
        return address
    }
}
