import Foundation
import Combine

enum OfflineAIModel: String, CaseIterable, Identifiable {
    case superpointLightGlue = "superpoint_lightglue_pipeline.ort.onnx"
    case diskLightGlue = "disk_lightglue_pipeline.ort.onnx"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .superpointLightGlue: return "SuperPoint + LightGlue"
        case .diskLightGlue: return "DISK + LightGlue (RGB)"
        }
    }

    var sizeLabel: String {
        switch self {
        case .superpointLightGlue: return "50.9 MB"
        case .diskLightGlue: return "50.2 MB"
        }
    }

    var channels: Int32 {
        switch self {
        case .superpointLightGlue: return 1
        case .diskLightGlue: return 3
        }
    }

    var downloadURL: URL {
        switch self {
        case .superpointLightGlue:
            return URL(string: "https://github.com/fabio-sim/LightGlue-ONNX/releases/download/v2.0/superpoint_lightglue_pipeline.ort.onnx")!
        case .diskLightGlue:
            return URL(string: "https://github.com/fabio-sim/LightGlue-ONNX/releases/download/v2.0/disk_lightglue_pipeline.ort.onnx")!
        }
    }

    var localURL: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("AIModels", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent(rawValue)
    }

    var isDownloaded: Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: localURL.path),
              let size = attrs[.size] as? Int64 else { return false }
        return size > 15_000_000 // Must be > 15 MB to ensure complete non-corrupted download
    }
}

final class AIModelManager: NSObject, ObservableObject, URLSessionDownloadDelegate {
    static let shared = AIModelManager()

    @Published var downloadProgress: [OfflineAIModel: Double] = [:]
    @Published var activeDownloads: Set<OfflineAIModel> = []
    @Published var lastError: String?
    @Published var revision: Int = 0

    private var session: URLSession!
    private var taskToModel: [Int: OfflineAIModel] = [:]
    private var activeTasks: [OfflineAIModel: URLSessionDownloadTask] = [:]

    private override init() {
        super.init()
        let config = URLSessionConfiguration.default
        config.waitsForConnectivity = true
        config.timeoutIntervalForResource = 600
        session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }

    func isInstalled(_ model: OfflineAIModel) -> Bool {
        model.isDownloaded
    }

    func startDownload(_ model: OfflineAIModel) {
        guard !activeDownloads.contains(model) else { return }
        DispatchQueue.main.async {
            self.lastError = nil
            self.activeDownloads.insert(model)
            self.downloadProgress[model] = 0.01
        }
        let task = session.downloadTask(with: model.downloadURL)
        taskToModel[task.taskIdentifier] = model
        activeTasks[model] = task
        task.resume()
    }

    func cancelDownload(_ model: OfflineAIModel) {
        activeTasks[model]?.cancel()
        activeTasks.removeValue(forKey: model)
        DispatchQueue.main.async {
            self.activeDownloads.remove(model)
            self.downloadProgress.removeValue(forKey: model)
        }
    }

    func deleteModel(_ model: OfflineAIModel) {
        try? FileManager.default.removeItem(at: model.localURL)
        DispatchQueue.main.async {
            self.revision += 1
        }
    }

    // MARK: - URLSessionDownloadDelegate
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard let model = taskToModel[downloadTask.taskIdentifier] else { return }
        let expected = totalBytesExpectedToWrite > 0 ? Double(totalBytesExpectedToWrite) : 51_000_000.0
        let pct = min(0.99, max(0.01, Double(totalBytesWritten) / expected))
        DispatchQueue.main.async {
            self.downloadProgress[model] = pct
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let model = taskToModel[downloadTask.taskIdentifier] else { return }
        let dest = model.localURL
        do {
            if FileManager.default.fileExists(atPath: dest.path) {
                try FileManager.default.removeItem(at: dest)
            }
            try FileManager.default.moveItem(at: location, to: dest)
            DispatchQueue.main.async {
                self.activeDownloads.remove(model)
                self.downloadProgress.removeValue(forKey: model)
                self.revision += 1
            }
        } catch {
            DispatchQueue.main.async {
                self.activeDownloads.remove(model)
                self.downloadProgress.removeValue(forKey: model)
                self.lastError = "Failed to save \(model.displayName): \(error.localizedDescription)"
            }
        }
        taskToModel.removeValue(forKey: downloadTask.taskIdentifier)
        activeTasks.removeValue(forKey: model)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let err = error, let model = taskToModel[task.taskIdentifier] else { return }
        taskToModel.removeValue(forKey: task.taskIdentifier)
        activeTasks.removeValue(forKey: model)
        DispatchQueue.main.async {
            self.activeDownloads.remove(model)
            self.downloadProgress.removeValue(forKey: model)
            if (err as NSError).code != NSURLErrorCancelled {
                self.lastError = "\(model.displayName) download failed: \(err.localizedDescription)"
            }
        }
    }
}
