import Foundation
import Combine

struct OfflineDownloadRecord: Identifiable, Codable, Equatable {
    var id: String { mediaKey }
    let mediaKey: String
    let title: String
    let filename: String
    let fileSizeBytes: Int64
    let qualityLabel: String
    let downloadedAt: Date
}

@MainActor
final class OfflineDownloadManager: NSObject, ObservableObject {
    static let shared = OfflineDownloadManager()

    @Published var downloads: [String: OfflineDownloadRecord] = [:]
    @Published var activeProgress: [String: Double] = [:]
    @Published var errorByKey: [String: String] = [:]

    private var activeTasks: [String: URLSessionDownloadTask] = [:]
    private var taskKeyMap: [Int: String] = [:]
    private var pendingMeta: [String: (title: String, quality: String)] = [:]

    private lazy var session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 60 * 60 * 4
        return URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
    }()

    private var downloadsDir: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("KinoDownloads", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    private var manifestURL: URL {
        downloadsDir.appendingPathComponent("manifest_v1.json")
    }

    private override init() {
        super.init()
        loadManifest()
    }

    func localFileURL(for mediaKey: String) -> URL? {
        guard let rec = downloads[mediaKey] else { return nil }
        let url = downloadsDir.appendingPathComponent(rec.filename)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func isDownloaded(_ mediaKey: String) -> Bool {
        localFileURL(for: mediaKey) != nil
    }

    func isDownloading(_ mediaKey: String) -> Bool {
        activeProgress[mediaKey] != nil
    }

    var totalDownloadedBytes: Int64 {
        downloads.values.reduce(0) { $0 + $1.fileSizeBytes }
    }

    func startDownload(movie: MovieItem) {
        guard !isDownloaded(movie.mediaKey), !isDownloading(movie.mediaKey) else { return }
        activeProgress[movie.mediaKey] = 0.01
        errorByKey[movie.mediaKey] = nil
        pendingMeta[movie.mediaKey] = (movie.title, "1080p Offline")

        Task {
            do {
                let stream = try await KinoRepository.shared.resolveStream(for: movie, qualityOverride: .auto1080p)
                pendingMeta[movie.mediaKey] = (movie.title, stream.qualityLabel)
                var req = URLRequest(url: stream.url)
                for (k, v) in stream.headers {
                    req.setValue(v, forHTTPHeaderField: k)
                }
                let task = session.downloadTask(with: req)
                activeTasks[movie.mediaKey] = task
                taskKeyMap[task.taskIdentifier] = movie.mediaKey
                task.resume()
            } catch {
                activeProgress.removeValue(forKey: movie.mediaKey)
                errorByKey[movie.mediaKey] = error.localizedDescription
            }
        }
    }

    func cancelDownload(mediaKey: String) {
        if let task = activeTasks.removeValue(forKey: mediaKey) {
            taskKeyMap.removeValue(forKey: task.taskIdentifier)
            task.cancel()
        }
        activeProgress.removeValue(forKey: mediaKey)
        pendingMeta.removeValue(forKey: mediaKey)
    }

    func deleteDownload(mediaKey: String) {
        if let rec = downloads.removeValue(forKey: mediaKey) {
            let fileURL = downloadsDir.appendingPathComponent(rec.filename)
            try? FileManager.default.removeItem(at: fileURL)
            saveManifest()
        }
    }

    func deleteAllDownloads() {
        for key in Array(downloads.keys) {
            deleteDownload(mediaKey: key)
        }
    }

    private func loadManifest() {
        guard let data = try? Data(contentsOf: manifestURL),
              let decoded = try? JSONDecoder().decode([String: OfflineDownloadRecord].self, from: data) else {
            return
        }
        var valid: [String: OfflineDownloadRecord] = [:]
        for (k, rec) in decoded {
            let path = downloadsDir.appendingPathComponent(rec.filename).path
            if FileManager.default.fileExists(atPath: path) {
                valid[k] = rec
            }
        }
        downloads = valid
    }

    private func saveManifest() {
        if let data = try? JSONEncoder().encode(downloads) {
            try? data.write(to: manifestURL, options: .atomic)
        }
    }
}

extension OfflineDownloadManager: URLSessionDownloadDelegate {
    nonisolated func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let taskId = downloadTask.taskIdentifier
        let frac = totalBytesExpectedToWrite > 0
            ? min(max(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite), 0.01), 0.99)
            : 0.25
        Task { @MainActor in
            if let key = self.taskKeyMap[taskId] {
                self.activeProgress[key] = frac
            }
        }
    }

    nonisolated func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        let taskId = downloadTask.taskIdentifier
        // Move immediately off ephemeral temp location before returning!
        let tempCopy = FileManager.default.temporaryDirectory.appendingPathComponent("kino_dl_\(UUID().uuidString).mp4")
        try? FileManager.default.moveItem(at: location, to: tempCopy)

        Task { @MainActor in
            guard let key = self.taskKeyMap.removeValue(forKey: taskId) else {
                try? FileManager.default.removeItem(at: tempCopy)
                return
            }
            self.activeTasks.removeValue(forKey: key)
            self.activeProgress.removeValue(forKey: key)
            let meta = self.pendingMeta.removeValue(forKey: key)

            let safeName = "\(key.replacingOccurrences(of: "[^A-Za-z0-9_-]", with: "", options: .regularExpression)).mp4"
            let dest = self.downloadsDir.appendingPathComponent(safeName)
            try? FileManager.default.removeItem(at: dest)
            do {
                try FileManager.default.moveItem(at: tempCopy, to: dest)
                let attrs = try? FileManager.default.attributesOfItem(atPath: dest.path)
                let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
                let rec = OfflineDownloadRecord(
                    mediaKey: key,
                    title: meta?.title ?? "Downloaded Video",
                    filename: safeName,
                    fileSizeBytes: size,
                    qualityLabel: meta?.quality ?? "1080p Offline",
                    downloadedAt: Date()
                )
                self.downloads[key] = rec
                self.saveManifest()
            } catch {
                self.errorByKey[key] = error.localizedDescription
                try? FileManager.default.removeItem(at: tempCopy)
            }
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        let taskId = task.taskIdentifier
        Task { @MainActor in
            if let key = self.taskKeyMap.removeValue(forKey: taskId) {
                self.activeTasks.removeValue(forKey: key)
                self.activeProgress.removeValue(forKey: key)
                self.pendingMeta.removeValue(forKey: key)
                if (error as NSError).code != NSURLErrorCancelled {
                    self.errorByKey[key] = error.localizedDescription
                }
            }
        }
    }
}
