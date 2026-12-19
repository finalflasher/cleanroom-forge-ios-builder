import Foundation
import UIKit
import ActivityKit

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

private struct ActiveDownloadJob: Codable {
    let modelID: String
    let modelName: String
    let filename: String
    let totalSizeLabel: String
    var totalBytes: Int64
    var streamCount: Int
    var completedParts: Set<Int>
    var startTime: Date
}

private final class BackgroundSessionProxy: NSObject, URLSessionDownloadDelegate {
    var onProgress: ((String, Int, Int64) -> Void)?
    var onPartCompleted: ((String, Int) -> Void)?
    var onTaskError: ((String, Int, Error) -> Void)?
    var onEventsFinished: (() -> Void)?

    private func parseTask(_ task: URLSessionTask) -> (String, Int)? {
        guard let desc = task.taskDescription else { return nil }
        let parts = desc.split(separator: "|")
        guard parts.count >= 2, let idx = Int(parts[1]) else { return nil }
        return (String(parts[0]), idx)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard let (modelID, partIdx) = parseTask(downloadTask) else { return }
        onProgress?(modelID, partIdx, totalBytesWritten)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        guard let (modelID, partIdx) = parseTask(downloadTask) else { return }

        if let http = downloadTask.response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            let err = NSError(
                domain: "MultiStreamDownloader",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "Stream \(partIdx + 1) HTTP \(http.statusCode)"]
            )
            onTaskError?(modelID, partIdx, err)
            return
        }

        // Must move temp file synchronously before returning from delegate callback
        let partURL = MultiStreamDownloader.partFileURL(modelID: modelID, partIndex: partIdx)
        do {
            let dir = partURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: partURL.path) {
                try FileManager.default.removeItem(at: partURL)
            }
            try FileManager.default.moveItem(at: location, to: partURL)
            onPartCompleted?(modelID, partIdx)
        } catch {
            onTaskError?(modelID, partIdx, error)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error = error else { return }
        if (error as NSError).code == NSURLErrorCancelled { return }
        guard let (modelID, partIdx) = parseTask(task) else { return }
        onTaskError?(modelID, partIdx, error)
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        onEventsFinished?()
    }
}

@MainActor
final class MultiStreamDownloader: ObservableObject {
    static let shared = MultiStreamDownloader()
    static let backgroundSessionID = "com.finalflasher.tvpilot.bgdownload"

    @Published var catalog: [OfflineModelSpec] = OfflineModelCatalog.builtIn
    @Published var isRefreshingCatalog: Bool = false
    @Published var catalogStatus: String = "Curated Standard & Uncensored · Tap Refresh for latest HF models"
    @Published var states: [String: ModelDownloadState] = [:]
    @Published var downloadedIDs: Set<String> = []
    @Published var activeOfflineModelID: String {
        didSet { UserDefaults.standard.set(activeOfflineModelID, forKey: "tvpilot.activeOfflineModelID") }
    }
    private let catalogKey = "tvpilot.offlineCatalogV2" 

    private let streamCount = 8
    private let proxy = BackgroundSessionProxy()
    private lazy var bgSession: URLSession = {
        let config = URLSessionConfiguration.background(withIdentifier: Self.backgroundSessionID)
        config.isDiscretionary = false
        config.sessionSendsLaunchEvents = true
        config.shouldUseExtendedBackgroundIdleMode = true
        config.httpMaximumConnectionsPerHost = 8
        config.allowsCellularAccess = true
        config.allowsExpensiveNetworkAccess = true
        config.allowsConstrainedNetworkAccess = true
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 7200
        return URLSession(configuration: config, delegate: proxy, delegateQueue: nil)
    }()

    private var jobs: [String: ActiveDownloadJob] = [:]
    private var partBytes: [String: [Int: Int64]] = [:]
    private var lastActivityUpdate: [String: Date] = [:]
    private var activities: [String: Activity<DownloadActivityAttributes>] = [:]
    private var backgroundCompletionHandler: (() -> Void)?
    private var mergeInFlight: Set<String> = []

    init() {
        self.activeOfflineModelID = UserDefaults.standard.string(forKey: "tvpilot.activeOfflineModelID") ?? ""
        loadSavedCatalog()
        configureProxy()
        loadPersistedJobs()
        refreshDownloadedSet()
        // Touch bgSession immediately so iOS reattaches any active background transfers
        _ = bgSession
        restoreRunningActivities()
        reconcilePendingJobs()
    }

    nonisolated static var modelsDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let dir = docs.appendingPathComponent("OfflineModels", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    nonisolated static func chunksDirectory(modelID: String) -> URL {
        let dir = modelsDirectory
            .appendingPathComponent("Chunks", isDirectory: true)
            .appendingPathComponent(modelID, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    nonisolated static func partFileURL(modelID: String, partIndex: Int) -> URL {
        chunksDirectory(modelID: modelID).appendingPathComponent("part_\(partIndex).bin")
    }

    private static var jobsFileURL: URL {
        modelsDirectory.appendingPathComponent(".active_jobs.json")
    }

    func fileURL(for spec: OfflineModelSpec) -> URL {
        Self.modelsDirectory.appendingPathComponent(spec.filename)
    }

    func activeTasksSnapshot() async -> [String] {
        await withCheckedContinuation { cont in
            bgSession.getAllTasks { tasks in
                let lines = tasks.map { t -> String in
                    let st: String
                    switch t.state {
                    case .running: st = "running"
                    case .suspended: st = "suspended"
                    case .canceling: st = "canceling"
                    case .completed: st = "completed"
                    @unknown default: st = "unknown"
                    }
                    return "task[\(t.taskDescription ?? "?")] state=\(st) rx=\(t.countOfBytesReceived)/\(t.countOfBytesExpectedToReceive)"
                }
                cont.resume(returning: lines.sorted())
            }
        }
    }

    func attachBackgroundCompletionHandler(identifier: String, completionHandler: @escaping () -> Void) {
        guard identifier == Self.backgroundSessionID else {
            completionHandler()
            return
        }
        backgroundCompletionHandler = completionHandler
        _ = bgSession
    }

    private func loadSavedCatalog() {
        var merged = OfflineModelCatalog.builtIn
        if let data = UserDefaults.standard.data(forKey: catalogKey),
           let saved = try? JSONDecoder().decode([OfflineModelSpec].self, from: data) {
            var seenFiles = Set(merged.map { $0.filename.lowercased() })
            for item in saved where !seenFiles.contains(item.filename.lowercased()) {
                seenFiles.insert(item.filename.lowercased())
                merged.append(item)
            }
        }
        self.catalog = merged
    }

    private func saveCatalog() {
        if let data = try? JSONEncoder().encode(catalog) {
            UserDefaults.standard.set(data, forKey: catalogKey)
        }
    }

    func refreshLatestCatalog() async {
        guard !isRefreshingCatalog else { return }
        isRefreshingCatalog = true
        catalogStatus = "Fetching latest iPhone-safe GGUFs from Hugging Face…"
        defer { isRefreshingCatalog = false }

        let live = await OfflineModelDiscoveryService.fetchLatestIPhoneModels()
        var merged: [OfflineModelSpec] = []
        var seenFiles = Set<String>()

        // Keep user's custom models first, then curated built-ins, then live HF discoveries
        for item in catalog where item.isCustom {
            if seenFiles.insert(item.filename.lowercased()).inserted {
                merged.append(item)
            }
        }
        for item in OfflineModelCatalog.builtIn {
            if seenFiles.insert(item.filename.lowercased()).inserted {
                merged.append(item)
            }
        }
        for item in live {
            if seenFiles.insert(item.filename.lowercased()).inserted {
                merged.append(item)
            }
        }

        catalog = merged
        saveCatalog()
        refreshDownloadedSet()
        let uncCount = merged.filter { $0.isUncensored }.count
        catalogStatus = "\(merged.count) iPhone-safe models (\(uncCount) uncensored) · Live HF synced"
    }

    func addCustomModel(input: String) async throws -> OfflineModelSpec {
        let spec = try await OfflineModelDiscoveryService.resolveCustomInput(input)
        catalog.removeAll { $0.filename.lowercased() == spec.filename.lowercased() }
        catalog.insert(spec, at: 0)
        saveCatalog()
        refreshDownloadedSet()
        startDownload(spec)
        return spec
    }

    func refreshDownloadedSet() {
        var ids = Set<String>()
        for spec in catalog {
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
        bgSession.getAllTasks { tasks in
            for task in tasks {
                if let desc = task.taskDescription, desc.hasPrefix("\(id)|") {
                    task.cancel()
                }
            }
        }
        jobs.removeValue(forKey: id)
        partBytes.removeValue(forKey: id)
        mergeInFlight.remove(id)
        persistJobs()
        try? FileManager.default.removeItem(at: Self.chunksDirectory(modelID: id))
        states.removeValue(forKey: id)
        endLiveActivity(modelID: id, finalState: nil, immediate: true)
    }

    func startDownload(_ spec: OfflineModelSpec) {
        guard jobs[spec.id] == nil else { return }
        guard let url = URL(string: spec.urlString) else { return }

        var initial = ModelDownloadState()
        initial.isDownloading = true
        initial.totalBytes = spec.sizeBytes
        initial.activeStreams = streamCount
        states[spec.id] = initial

        // Start Live Activity immediately in foreground for Dynamic Island & Lock Screen
        DiagnosticsLogger.shared.log("DL", "Start download \(spec.id) (\(spec.sizeLabel))")
        startLiveActivity(for: spec, activeStreams: streamCount)

        Task {
            do {
                let probeConfig = URLSessionConfiguration.ephemeral
                probeConfig.timeoutIntervalForRequest = 20
                let probeSession = URLSession(configuration: probeConfig)
                defer { probeSession.invalidateAndCancel() }

                var headReq = URLRequest(url: url)
                headReq.httpMethod = "HEAD"
                let (_, headResp) = try await probeSession.data(for: headReq)
                guard let http = headResp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                    throw NSError(domain: "MultiStreamDownloader", code: 1, userInfo: [NSLocalizedDescriptionKey: "Server rejected download request"])
                }

                let contentLength = http.expectedContentLength > 0 ? http.expectedContentLength : spec.sizeBytes
                let supportsRanges = (http.value(forHTTPHeaderField: "Accept-Ranges")?.lowercased().contains("bytes") ?? false) && contentLength > 4 * 1024 * 1024
                let effectiveStreams = supportsRanges ? streamCount : 1

                try? FileManager.default.removeItem(at: Self.chunksDirectory(modelID: spec.id))
                _ = Self.chunksDirectory(modelID: spec.id)

                let job = ActiveDownloadJob(
                    modelID: spec.id,
                    modelName: spec.name,
                    filename: spec.filename,
                    totalSizeLabel: spec.sizeLabel,
                    totalBytes: contentLength,
                    streamCount: effectiveStreams,
                    completedParts: [],
                    startTime: Date()
                )
                jobs[spec.id] = job
                partBytes[spec.id] = [:]
                persistJobs()

                states[spec.id]?.totalBytes = contentLength
                states[spec.id]?.activeStreams = effectiveStreams

                let chunkSize = contentLength / Int64(effectiveStreams)
                for i in 0..<effectiveStreams {
                    let rangeStart = Int64(i) * chunkSize
                    let rangeEnd = (i == effectiveStreams - 1) ? (contentLength - 1) : ((Int64(i + 1) * chunkSize) - 1)
                    var req = URLRequest(url: url)
                    if effectiveStreams > 1 {
                        req.setValue("bytes=\(rangeStart)-\(rangeEnd)", forHTTPHeaderField: "Range")
                    }
                    let task = bgSession.downloadTask(with: req)
                    task.taskDescription = "\(spec.id)|\(i)|\(effectiveStreams)"
                    task.priority = URLSessionTask.highPriority
                    task.resume()
                }
            } catch {
                states[spec.id]?.isDownloading = false
                states[spec.id]?.activeStreams = 0
                states[spec.id]?.error = error.localizedDescription
                endLiveActivity(modelID: spec.id, finalState: nil, immediate: true)
            }
        }
    }

    // MARK: - Proxy Wiring

    private func configureProxy() {
        proxy.onProgress = { [weak self] modelID, partIdx, bytesWritten in
            Task { @MainActor [weak self] in
                self?.handleProgress(modelID: modelID, partIdx: partIdx, bytesWritten: bytesWritten)
            }
        }
        proxy.onPartCompleted = { [weak self] modelID, partIdx in
            Task { @MainActor [weak self] in
                self?.handlePartCompleted(modelID: modelID, partIdx: partIdx)
            }
        }
        proxy.onTaskError = { [weak self] modelID, _, error in
            Task { @MainActor [weak self] in
                self?.handleError(modelID: modelID, error: error)
            }
        }
        proxy.onEventsFinished = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                if self.mergeInFlight.isEmpty {
                    let handler = self.backgroundCompletionHandler
                    self.backgroundCompletionHandler = nil
                    handler?()
                }
            }
        }
    }

    private func handleProgress(modelID: String, partIdx: Int, bytesWritten: Int64) {
        guard let job = jobs[modelID] else { return }
        var map = partBytes[modelID] ?? [:]
        map[partIdx] = bytesWritten
        partBytes[modelID] = map

        let totalDone = map.values.reduce(0, +)
        let elapsed = max(0.25, Date().timeIntervalSince(job.startTime))
        let speed = Double(totalDone) / elapsed
        let progress = job.totalBytes > 0 ? min(0.98, Double(totalDone) / Double(job.totalBytes)) : 0

        var st = states[modelID] ?? ModelDownloadState()
        st.isDownloading = true
        st.totalBytes = job.totalBytes
        st.bytesDownloaded = totalDone
        st.speedBytesPerSec = speed
        st.progress = progress
        st.activeStreams = max(1, job.streamCount - job.completedParts.count)
        states[modelID] = st

        updateLiveActivityThrottled(modelID: modelID, state: st, statusText: "Downloading")
    }

    private func handlePartCompleted(modelID: String, partIdx: Int) {
        guard var job = jobs[modelID] else { return }
        job.completedParts.insert(partIdx)
        DiagnosticsLogger.shared.log("DL", "Chunk \(partIdx + 1)/\(job.streamCount) complete for \(modelID)")
        jobs[modelID] = job
        persistJobs()

        if job.completedParts.count >= job.streamCount {
            finalizeModel(job: job)
        } else if var st = states[modelID] {
            st.activeStreams = max(1, job.streamCount - job.completedParts.count)
            states[modelID] = st
            updateLiveActivityThrottled(modelID: modelID, state: st, statusText: "Downloading", force: true)
        }
    }

    private func handleError(modelID: String, error: Error) {
        guard jobs[modelID] != nil else { return }
        bgSession.getAllTasks { tasks in
            for task in tasks {
                if let desc = task.taskDescription, desc.hasPrefix("\(modelID)|") {
                    task.cancel()
                }
            }
        }
        jobs.removeValue(forKey: modelID)
        partBytes.removeValue(forKey: modelID)
        persistJobs()
        try? FileManager.default.removeItem(at: Self.chunksDirectory(modelID: modelID))

        var st = states[modelID] ?? ModelDownloadState()
        st.isDownloading = false
        st.isMerging = false
        st.activeStreams = 0
        DiagnosticsLogger.shared.log("DL", "Error \(modelID): \(error.localizedDescription)")
        st.error = error.localizedDescription
        states[modelID] = st

        endLiveActivity(modelID: modelID, finalState: nil, immediate: true)
    }

    private func finalizeModel(job: ActiveDownloadJob) {
        guard !mergeInFlight.contains(job.modelID) else { return }
        mergeInFlight.insert(job.modelID)

        var st = states[job.modelID] ?? ModelDownloadState()
        st.isDownloading = true
        st.isMerging = true
        st.progress = 0.99
        states[job.modelID] = st
        updateLiveActivityThrottled(modelID: job.modelID, state: st, statusText: "Finalizing…", force: true)

        var bgTaskID: UIBackgroundTaskIdentifier = .invalid
        bgTaskID = UIApplication.shared.beginBackgroundTask(withName: "MergeOfflineModel") {
            if bgTaskID != .invalid {
                UIApplication.shared.endBackgroundTask(bgTaskID)
                bgTaskID = .invalid
            }
        }

        let destURL = Self.modelsDirectory.appendingPathComponent(job.filename)
        let partURLs = (0..<job.streamCount).map { Self.partFileURL(modelID: job.modelID, partIndex: $0) }
        let chunksDir = Self.chunksDirectory(modelID: job.modelID)

        Task.detached(priority: .userInitiated) {
            do {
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
                try? FileManager.default.removeItem(at: chunksDir)

                await MainActor.run {
                    self.mergeInFlight.remove(job.modelID)
                    self.jobs.removeValue(forKey: job.modelID)
                    self.partBytes.removeValue(forKey: job.modelID)
                    self.persistJobs()

                    var done = self.states[job.modelID] ?? ModelDownloadState()
                    done.progress = 1.0
                    done.isDownloading = false
                    done.isMerging = false
                    done.activeStreams = 0
                    done.error = nil
                    self.states[job.modelID] = done

                    DiagnosticsLogger.shared.log("DL", "Merged & saved \(job.filename) successfully")
                    self.refreshDownloadedSet()
                    if self.activeOfflineModelID.isEmpty {
                        self.activeOfflineModelID = job.modelID
                    }

                    let finalContent = DownloadActivityAttributes.ContentState(
                        progress: 1.0,
                        speedLabel: "Done",
                        etaLabel: "Ready",
                        activeStreams: 0,
                        statusText: "Downloaded",
                        isCompleted: true
                    )
                    self.endLiveActivity(modelID: job.modelID, finalState: finalContent, immediate: false)

                    if self.mergeInFlight.isEmpty, let handler = self.backgroundCompletionHandler {
                        self.backgroundCompletionHandler = nil
                        handler()
                    }
                    if bgTaskID != .invalid {
                        UIApplication.shared.endBackgroundTask(bgTaskID)
                        bgTaskID = .invalid
                    }
                }
            } catch {
                await MainActor.run {
                    self.mergeInFlight.remove(job.modelID)
                    self.handleError(modelID: job.modelID, error: error)
                    if bgTaskID != .invalid {
                        UIApplication.shared.endBackgroundTask(bgTaskID)
                        bgTaskID = .invalid
                    }
                }
            }
        }
    }

    // MARK: - Persistence & Reattach

    private func persistJobs() {
        if let data = try? JSONEncoder().encode(jobs) {
            try? data.write(to: Self.jobsFileURL, options: .atomic)
        }
    }

    private func loadPersistedJobs() {
        guard let data = try? Data(contentsOf: Self.jobsFileURL),
              let saved = try? JSONDecoder().decode([String: ActiveDownloadJob].self, from: data) else { return }
        jobs = saved
        for (id, job) in saved {
            var st = ModelDownloadState()
            st.isDownloading = true
            st.totalBytes = job.totalBytes
            st.activeStreams = max(1, job.streamCount - job.completedParts.count)
            states[id] = st
        }
    }

    private func reconcilePendingJobs() {
        for (_, job) in jobs {
            if job.completedParts.count >= job.streamCount {
                finalizeModel(job: job)
            }
        }
    }

    // MARK: - Dynamic Island & Lock Screen Live Activity

    private func restoreRunningActivities() {
        for act in Activity<DownloadActivityAttributes>.activities {
            activities[act.attributes.modelID] = act
        }
    }

    private func startLiveActivity(for spec: OfflineModelSpec, activeStreams: Int) {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        if let existing = activities[spec.id] {
            Task { await existing.end(nil, dismissalPolicy: .immediate) }
        }
        let attrs = DownloadActivityAttributes(
            modelID: spec.id,
            modelName: spec.name,
            totalSizeLabel: spec.sizeLabel
        )
        let state = DownloadActivityAttributes.ContentState(
            progress: 0.0,
            speedLabel: "Starting…",
            etaLabel: "",
            activeStreams: activeStreams,
            statusText: "Downloading",
            isCompleted: false
        )
        do {
            let activity = try Activity<DownloadActivityAttributes>.request(
                attributes: attrs,
                content: ActivityContent(state: state, staleDate: nil),
                pushType: nil
            )
            DiagnosticsLogger.shared.log("LA", "Started Live Activity for \(spec.id)")
            activities[spec.id] = activity
            lastActivityUpdate[spec.id] = Date()
        } catch {
            // Silently continue download even if Live Activity cannot start
        }
    }

    private func updateLiveActivityThrottled(
        modelID: String,
        state: ModelDownloadState,
        statusText: String,
        force: Bool = false
    ) {
        guard let activity = activities[modelID] else { return }
        let now = Date()
        if !force, let last = lastActivityUpdate[modelID], now.timeIntervalSince(last) < 0.85 {
            return
        }
        lastActivityUpdate[modelID] = now

        let contentState = DownloadActivityAttributes.ContentState(
            progress: state.progress,
            speedLabel: state.isMerging ? "Finalizing…" : state.speedLabel,
            etaLabel: state.isMerging ? "" : state.etaLabel,
            activeStreams: state.activeStreams,
            statusText: statusText,
            isCompleted: false
        )
        Task {
            await activity.update(ActivityContent(state: contentState, staleDate: nil))
        }
    }

    private func endLiveActivity(
        modelID: String,
        finalState: DownloadActivityAttributes.ContentState?,
        immediate: Bool
    ) {
        guard let activity = activities.removeValue(forKey: modelID) else { return }
        lastActivityUpdate.removeValue(forKey: modelID)
        Task {
            if let finalState = finalState, !immediate {
                await activity.end(
                    ActivityContent(state: finalState, staleDate: nil),
                    dismissalPolicy: .after(Date().addingTimeInterval(6))
                )
            } else {
                await activity.end(nil, dismissalPolicy: .immediate)
            }
        }
    }
}
