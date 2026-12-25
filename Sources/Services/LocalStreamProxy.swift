import Foundation
import Network
import Darwin

/// Production-grade LAN HTTP/1.1 Range Proxy for Apple AirPlay 2, Chromecast & DLNA.
/// - Serves both offline/cached local files (via instant FileHandle 206 Range I/O)
///   and remote Google Photos streams (via high-throughput URLSessionDataDelegate chunk streaming).
/// - Normalizes Content-Type to video/mp4 and strictly satisfies AirPlay 2's bytes=0-1 probe & parallel Range requests.
final class LocalStreamProxy: NSObject {
    static let shared = LocalStreamProxy()

    private var listener: NWListener?
    private let queue = DispatchQueue(label: "com.finalflasher.kino.proxy", qos: .userInitiated)
    private var activeStream: ResolvedStream?
    private(set) var port: UInt16 = 0
    private var streamNonce: Int = 0

    private lazy var upstreamSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 25
        cfg.timeoutIntervalForResource = 60 * 60 * 4
        cfg.httpShouldSetCookies = false
        cfg.httpMaximumConnectionsPerHost = 8
        let opQueue = OperationQueue()
        opQueue.maxConcurrentOperationCount = 8
        opQueue.qualityOfService = .userInitiated
        return URLSession(configuration: cfg, delegate: self, delegateQueue: opQueue)
    }()

    private final class ProxyTaskContext {
        let conn: NWConnection
        let requestedRange: String?
        let fallbackLength: Int64
        var headersSent = false
        var isCancelled = false

        init(conn: NWConnection, requestedRange: String?, fallbackLength: Int64) {
            self.conn = conn
            self.requestedRange = requestedRange
            self.fallbackLength = fallbackLength
        }
    }

    private let tasksLock = NSLock()
    private var activeTasks: [Int: ProxyTaskContext] = [:]

    private override init() {
        super.init()
    }

    func start(for stream: ResolvedStream) -> URL? {
        activeStream = stream
        streamNonce += 1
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
        return URL(string: "http://\(ip):\(port)/cinemon_\(streamNonce).mp4")
    }

    func stop() {
        tasksLock.lock()
        let contexts = Array(activeTasks.values)
        activeTasks.removeAll()
        tasksLock.unlock()
        for ctx in contexts {
            ctx.isCancelled = true
            ctx.conn.cancel()
        }
        upstreamSession.getAllTasks { tasks in
            tasks.forEach { $0.cancel() }
        }
        listener?.cancel()
        listener = nil
        port = 0
        activeStream = nil
    }

    private func handleConnection(_ conn: NWConnection) {
        conn.start(queue: queue)
        receiveHTTPRequest(on: conn, accumulated: Data())
    }

    private func receiveHTTPRequest(on conn: NWConnection, accumulated: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, isComplete, error in
            guard let self else { conn.cancel(); return }
            if error != nil {
                conn.cancel()
                return
            }
            var buf = accumulated
            if let data { buf.append(data) }

            let headerEnd = Data("\r\n\r\n".utf8)
            if buf.range(of: headerEnd) == nil && !isComplete && buf.count < 32768 {
                self.receiveHTTPRequest(on: conn, accumulated: buf)
                return
            }

            guard let reqText = String(data: buf, encoding: .utf8),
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
                    break
                }
            }

            if stream.isOfflineLocal && stream.url.isFileURL {
                self.serveLocalFile(conn: conn, method: method, rangeHeader: rangeHeader, fileURL: stream.url)
            } else {
                self.startRemoteProxy(conn: conn, method: method, rangeHeader: rangeHeader, stream: stream)
            }
        }
    }

    // MARK: - Instant LAN File Serving (Cached / Offline Videos for AirPlay 2 & Chromecast)

    private func serveLocalFile(conn: NWConnection, method: String, rangeHeader: String?, fileURL: URL) {
        DispatchQueue.global(qos: .userInitiated).async {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
                  let fileSize = (attrs[.size] as? NSNumber)?.int64Value,
                  fileSize > 0 else {
                self.sendAndClose(conn: conn, data: Data("HTTP/1.1 404 Not Found\r\nConnection: close\r\n\r\n".utf8))
                return
            }

            let (start, end, isPartial) = Self.parseRange(rangeHeader, totalSize: fileSize)
            let length = max(0, end - start + 1)

            var h = isPartial ? "HTTP/1.1 206 Partial Content\r\n" : "HTTP/1.1 200 OK\r\n"
            h += "Content-Type: video/mp4\r\n"
            h += "Accept-Ranges: bytes\r\n"
            h += "Access-Control-Allow-Origin: *\r\n"
            if isPartial {
                h += "Content-Range: bytes \(start)-\(end)/\(fileSize)\r\n"
            }
            h += "Content-Length: \(length)\r\n"
            h += "Connection: close\r\n\r\n"

            if method == "HEAD" {
                self.sendAndClose(conn: conn, data: Data(h.utf8))
                return
            }

            guard let handle = try? FileHandle(forReadingFrom: fileURL) else {
                conn.cancel()
                return
            }
            defer { try? handle.close() }

            guard self.sendSync(conn: conn, data: Data(h.utf8)) else {
                conn.cancel()
                return
            }

            do {
                try handle.seek(toOffset: UInt64(start))
                var remaining = length
                let chunkSize = 262_144 // 256 KB chunks for instant LAN AirPlay streaming
                while remaining > 0 {
                    let toRead = Int(min(Int64(chunkSize), remaining))
                    guard let chunk = try handle.read(upToCount: toRead), !chunk.isEmpty else { break }
                    if !self.sendSync(conn: conn, data: chunk) {
                        conn.cancel()
                        return
                    }
                    remaining -= Int64(chunk.count)
                }
            } catch {}
            conn.cancel()
        }
    }

    // MARK: - High-Throughput Remote Proxy (Google Photos -> AirPlay 2 / Chromecast)

    private func startRemoteProxy(conn: NWConnection, method: String, rangeHeader: String?, stream: ResolvedStream) {
        var req = URLRequest(url: stream.url)
        req.httpMethod = method == "HEAD" ? "HEAD" : "GET"
        for (k, v) in stream.headers {
            req.setValue(v, forHTTPHeaderField: k)
        }
        if let rangeHeader {
            req.setValue(rangeHeader, forHTTPHeaderField: "Range")
        }

        let task = upstreamSession.dataTask(with: req)
        let ctx = ProxyTaskContext(conn: conn, requestedRange: rangeHeader, fallbackLength: stream.contentLength)
        tasksLock.lock()
        activeTasks[task.taskIdentifier] = ctx
        tasksLock.unlock()

        conn.stateUpdateHandler = { [weak self, weak task] state in
            if case .cancelled = state {
                ctx.isCancelled = true
                task?.cancel()
                if let tid = task?.taskIdentifier {
                    self?.removeTask(tid)
                }
            } else if case .failed = state {
                ctx.isCancelled = true
                task?.cancel()
                if let tid = task?.taskIdentifier {
                    self?.removeTask(tid)
                }
            }
        }
        task.resume()
    }

    private func removeTask(_ id: Int) {
        tasksLock.lock()
        activeTasks.removeValue(forKey: id)
        tasksLock.unlock()
    }

    private func normalizedContentType(from http: HTTPURLResponse) -> String {
        let raw = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
        if raw.contains("mpegurl") || raw.contains("m3u8") { return raw }
        if raw.contains("video/mp4") || raw.contains("video/quicktime") { return raw }
        // AirPlay 2 strictly requires video/mp4 (rejects application/octet-stream from Google Photos =dv)
        return "video/mp4"
    }

    private func buildResponseHeaders(http: HTTPURLResponse, fallbackLength: Int64) -> String {
        let status = http.statusCode
        let statusText = status == 206 ? "Partial Content" : "OK"
        var h = "HTTP/1.1 \(status) \(statusText)\r\n"
        h += "Content-Type: \(normalizedContentType(from: http))\r\n"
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

    private static func parseRange(_ header: String?, totalSize: Int64) -> (Int64, Int64, Bool) {
        guard let header, header.lowercased().hasPrefix("bytes=") else {
            return (0, totalSize - 1, false)
        }
        let spec = header.dropFirst(6).split(separator: ",").first.map(String.init) ?? ""
        let parts = spec.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return (0, totalSize - 1, false) }
        let sStr = parts[0].trimmingCharacters(in: .whitespaces)
        let eStr = parts[1].trimmingCharacters(in: .whitespaces)
        if sStr.isEmpty, let suffix = Int64(eStr) {
            let start = max(0, totalSize - suffix)
            return (start, totalSize - 1, true)
        }
        let start = min(max(Int64(sStr) ?? 0, 0), totalSize - 1)
        let end = eStr.isEmpty ? (totalSize - 1) : min(max(Int64(eStr) ?? (totalSize - 1), start), totalSize - 1)
        return (start, end, true)
    }

    private func sendSync(conn: NWConnection, data: Data) -> Bool {
        let sema = DispatchSemaphore(value: 0)
        var ok = false
        conn.send(content: data, completion: .contentProcessed { err in
            ok = (err == nil)
            sema.signal()
        })
        _ = sema.wait(timeout: .now() + 15)
        return ok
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

extension LocalStreamProxy: URLSessionDataDelegate {
    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        tasksLock.lock()
        let ctx = activeTasks[dataTask.taskIdentifier]
        tasksLock.unlock()

        guard let ctx, !ctx.isCancelled, let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            return
        }

        let headerStr = buildResponseHeaders(http: http, fallbackLength: ctx.fallbackLength)
        ctx.headersSent = true
        if !sendSync(conn: ctx.conn, data: Data(headerStr.utf8)) {
            ctx.isCancelled = true
            ctx.conn.cancel()
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        tasksLock.lock()
        let ctx = activeTasks[dataTask.taskIdentifier]
        tasksLock.unlock()

        guard let ctx, !ctx.isCancelled else {
            dataTask.cancel()
            return
        }
        if !sendSync(conn: ctx.conn, data: data) {
            ctx.isCancelled = true
            ctx.conn.cancel()
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        tasksLock.lock()
        let ctx = activeTasks.removeValue(forKey: task.taskIdentifier)
        tasksLock.unlock()

        ctx?.conn.cancel()
    }
}
