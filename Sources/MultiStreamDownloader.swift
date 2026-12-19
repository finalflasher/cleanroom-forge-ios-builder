import Foundation

struct ModelDownloadState: Equatable {
    var progress: Double = 0.0
    var bytesDownloaded: Int64 = 0
    var totalBytes: Int64 = 0
    var speedBytesPerSec: Double = 0.0
    var activeStreams: Int = 0
    var isDownloading: Bool = false
    var isMerging: Bool = false
    var error: String? = nil

    var speedLabel: String {
        guard speedBytesPerSec > 1024 else { return "Starting…" }
        let mbps = speedBytesPerSec / (1024.0 * 1024.0)
        return String(format: "%.1f MB/s", mbps)
    }

    var etaLabel: String {
        guard speedBytesPerSec > 1024, totalBytes > bytesDownloaded else { return "" }
        let rem = Double(totalBytes - bytesDownloaded) / speedBytesPerSec
        if rem < 60 { return String(format: "%.0fs left", rem) }
        return String(format: "%.0fm %.0fs left", rem / 60, rem.truncatingRemainder(dividingBy: 60))
    }
}

private final class AtomicProgressCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var total: Int64 = 0

    func add(_ delta: Int64) -> Int64 {
        lock.lock()
        total += delta
        let val = total
        lock.unlock()
        return val
    }

    func value() -> Int64 {
        lock.lock()
        let val = total
        lock.unlock()
        return val
    }
}

@MainActor
final class MultiStreamDownloader: ObservableObject {
    @Published var states: [String: ModelDownloadState] = [:]
    @Published var downloadedIDs: Set<String> = []
    @Published var activeOfflineModelID: String {
        didSet { UserDefaults.standard.set(activeOfflineModelID, forKey: "tvpilot.activeOfflineModelID") }
    }

    private var tasks: [String: Task<Void, Never>] = [:]
    private let streamCount = 8

    init() {
        self.activeOfflineModelID = UserDefaults.standard.string(forKey: "tvpilot.activeOfflineModelID") ?? ""
        refreshDownloadedSet()
    }

    nonisolated static var modelsDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let dir = docs.appendingPathComponent("OfflineModels", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func fileURL(for spec: OfflineModelSpec) -> URL {
        Self.modelsDirectory.appendingPathComponent(spec.filename)
    }

    func refreshDownloadedSet() {
        var ids = Set<String>()
        for spec in OfflineModelCatalog.all {
            let url = fileURL(for: spec)
            if FileManager.default.fileExists(atPath: url.path) {
                ids.insert(spec.id)
            }
        }
        downloadedIDs = ids
        if activeOfflineModelID.isEmpty || !ids.contains(activeOfflineModelID) {
            activeOfflineModelID = ids.first ?? ""
        }
    }

    func deleteModel(_ spec: OfflineModelSpec) {
        cancelDownload(spec.id)
        try? FileManager.default.removeItem(at: fileURL(for: spec))
        states.removeValue(forKey: spec.id)
        refreshDownloadedSet()
    }

    func cancelDownload(_ id: String) {
        tasks[id]?.cancel()
        tasks.removeValue(forKey: id)
        if var st = states[id] {
            st.isDownloading = false
            st.isMerging = false
            st.activeStreams = 0
            states[id] = st
        }
    }

    func startDownload(_ spec: OfflineModelSpec) {
        guard tasks[spec.id] == nil else { return }
        guard let url = URL(string: spec.urlString) else { return }

        var initial = ModelDownloadState()
        initial.isDownloading = true
        initial.totalBytes = spec.sizeBytes
        initial.activeStreams = streamCount
        states[spec.id] = initial

        let destURL = fileURL(for: spec)
        let streams = streamCount

        let task = Task {
            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("dl_\(spec.id)_\(UUID().uuidString)", isDirectory: true)
            try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }

            do {
                let config = URLSessionConfiguration.ephemeral
                config.httpMaximumConnectionsPerHost = 12
                config.timeoutIntervalForRequest = 30
                config.timeoutIntervalForResource = 3600
                let session = URLSession(configuration: config)
                defer { session.invalidateAndCancel() }

                // 1. Probe Content-Length & Accept-Ranges
                var headReq = URLRequest(url: url)
                headReq.httpMethod = "HEAD"
                let (_, headResp) = try await session.data(for: headReq)
                guard let http = headResp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                    throw NSError(domain: "Downloader", code: 1, userInfo: [NSLocalizedDescriptionKey: "Server rejected download request"])
                }
                let contentLength = http.expectedContentLength > 0 ? http.expectedContentLength : spec.sizeBytes
                let supportsRanges = (http.value(forHTTPHeaderField: "Accept-Ranges")?.lowercased().contains("bytes") ?? false) && contentLength > 4 * 1024 * 1024
                let effectiveStreams = supportsRanges ? streams : 1

                self.states[spec.id]?.totalBytes = contentLength
                self.states[spec.id]?.activeStreams = effectiveStreams

                let counter = AtomicProgressCounter()
                let startTime = Date()

                // Periodic UI speed/progress ticker (smooth 4Hz updates)
                let ticker = Task {
                    while !Task.isCancelled {
                        try? await Task.sleep(nanoseconds: 250_000_000)
                        let done = counter.value()
                        let elapsed = max(0.25, Date().timeIntervalSince(startTime))
                        let speed = Double(done) / elapsed
                        self.states[spec.id]?.bytesDownloaded = done
                        self.states[spec.id]?.speedBytesPerSec = speed
                        self.states[spec.id]?.progress = contentLength > 0 ? min(0.98, Double(done) / Double(contentLength)) : 0
                    }
                }
                defer { ticker.cancel() }

                // 2. Parallel Multi-Stream Range Download
                let chunkSize = contentLength / Int64(effectiveStreams)
                let partURLs = (0..<effectiveStreams).map { tempDir.appendingPathComponent("part_\($0).bin") }

                try await withThrowingTaskGroup(of: Void.self) { group in
                    for i in 0..<effectiveStreams {
                        let rangeStart = Int64(i) * chunkSize
                        let rangeEnd = (i == effectiveStreams - 1) ? (contentLength - 1) : ((Int64(i + 1) * chunkSize) - 1)
                        let partURL = partURLs[i]

                        group.addTask {
                            var req = URLRequest(url: url)
                            if effectiveStreams > 1 {
                                req.setValue("bytes=\(rangeStart)-\(rangeEnd)", forHTTPHeaderField: "Range")
                            }
                            let (bytes, resp) = try await session.bytes(for: req)
                            guard let h = resp as? HTTPURLResponse, (200...299).contains(h.statusCode) else {
                                throw NSError(domain: "Downloader", code: 2, userInfo: [NSLocalizedDescriptionKey: "Stream \(i + 1) failed"])
                            }
                            FileManager.default.createFile(atPath: partURL.path, contents: nil)
                            let fh = try FileHandle(forWritingTo: partURL)
                            defer { try? fh.close() }

                            var buffer = Data()
                            buffer.reserveCapacity(262_144)
                            for try await byte in bytes {
                                try Task.checkCancellation()
                                buffer.append(byte)
                                if buffer.count >= 262_144 {
                                    try fh.write(contentsOf: buffer)
                                    _ = counter.add(Int64(buffer.count))
                                    buffer.removeAll(keepingCapacity: true)
                                }
                            }
                            if !buffer.isEmpty {
                                try fh.write(contentsOf: buffer)
                                _ = counter.add(Int64(buffer.count))
                            }
                        }
                    }
                    try await group.waitForAll()
                }

                ticker.cancel()
                self.states[spec.id]?.isMerging = true
                self.states[spec.id]?.progress = 0.99

                // 3. Stream-assemble segments into final model file
                try await Task.detached(priority: .userInitiated) {
                    if FileManager.default.fileExists(atPath: destURL.path) {
                        try FileManager.default.removeItem(at: destURL)
                    }
                    FileManager.default.createFile(atPath: destURL.path, contents: nil)
                    let outFH = try FileHandle(forWritingTo: destURL)
                    defer { try? outFH.close() }

                    for partURL in partURLs {
                        let inFH = try FileHandle(forReadingFrom: partURL)
                        defer { try? inFH.close() }
                        while true {
                            let chunk = try inFH.read(upToCount: 2 * 1024 * 1024) ?? Data()
                            if chunk.isEmpty { break }
                            try outFH.write(contentsOf: chunk)
                        }
                    }
                }.value

                self.states[spec.id]?.progress = 1.0
                self.states[spec.id]?.isDownloading = false
                self.states[spec.id]?.isMerging = false
                self.states[spec.id]?.activeStreams = 0
                self.tasks.removeValue(forKey: spec.id)
                self.refreshDownloadedSet()
                if self.activeOfflineModelID.isEmpty {
                    self.activeOfflineModelID = spec.id
                }
            } catch is CancellationError {
                self.states.removeValue(forKey: spec.id)
                self.tasks.removeValue(forKey: spec.id)
            } catch {
                self.states[spec.id]?.isDownloading = false
                self.states[spec.id]?.isMerging = false
                self.states[spec.id]?.activeStreams = 0
                self.states[spec.id]?.error = error.localizedDescription
                self.tasks.removeValue(forKey: spec.id)
            }
        }
        tasks[spec.id] = task
    }
}
