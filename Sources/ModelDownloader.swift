import Foundation
import CoreML
import ActivityKit

struct ModelDownloadProgress: Equatable {
    var progress: Double = 0
    var bytesDownloaded: Int64 = 0
    var totalBytes: Int64 = 0
    var speedLabel: String = "Starting…"
    var isDownloading: Bool = false
    var isCompiling: Bool = false
    var error: String? = nil
}

@MainActor
final class ModelDownloader: ObservableObject {
    static let shared = ModelDownloader()

    @Published var catalog: [FluxaModelSpec] = FluxaModelCatalog.builtIn
    @Published var downloadedIDs: Set<String> = []
    @Published var updateAvailableIDs: Set<String> = []
    @Published var states: [String: ModelDownloadProgress] = [:]
    @Published var isRefreshing: Bool = false
    @Published var lastRefreshStatus: String = "Checking latest Core ML models…"
    @Published var newModelsAvailableCount: Int = 0

    private let catalogKey = "fluxa.savedCatalogV3"
    private let installedSHAKey = "fluxa.installedRepoSHAsV1"
    private var installedSHAs: [String: String] = [:]
    private var latestSHAs: [String: String] = [:]
    private var activeTasks: [String: Task<Void, Never>] = [:]
    private var activities: [String: Activity<FluxaActivityAttributes>] = [:]

    private struct HFTreeEntry: Decodable {
        let type: String?
        let path: String
        let size: Int64?
        let lfs: HFLFS?
    }
    private struct HFLFS: Decodable { let size: Int64? }

    private init() {
        loadPersistedState()
        refreshDownloadedSet()
    }

    nonisolated static var modelsDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let dir = docs.appendingPathComponent("CoreMLModels", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func compiledModelURL(for spec: FluxaModelSpec) -> URL {
        Self.modelsDirectory
            .appendingPathComponent(spec.id, isDirectory: true)
            .appendingPathComponent("compiled.mlmodelc", isDirectory: true)
    }

    private func sortByQuality(_ items: [FluxaModelSpec]) -> [FluxaModelSpec] {
        items.sorted { lhs, rhs in
            if lhs.qualityScore != rhs.qualityScore {
                return lhs.qualityScore > rhs.qualityScore
            }
            if lhs.isBuiltIn != rhs.isBuiltIn {
                return lhs.isBuiltIn && !rhs.isBuiltIn
            }
            return lhs.downloads > rhs.downloads
        }
    }

    func refreshCatalog() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        lastRefreshStatus = "Checking Hugging Face for latest Core ML models…"
        defer { isRefreshing = false }

        let result = await ModelDiscoveryService.fetchLatestModels()
        latestSHAs = result.repoSHAs

        let previousIDs = Set(catalog.map { $0.id })
        func normKey(_ m: FluxaModelSpec) -> String {
            let cleaned = m.name.lowercased()
                .replacingOccurrences(of: "full", with: "")
                .replacingOccurrences(of: "optimized", with: "")
                .replacingOccurrences(of: "coreml", with: "")
                .replacingOccurrences(of: "-", with: "")
                .replacingOccurrences(of: "_", with: "")
                .replacingOccurrences(of: " ", with: "")
            return "\(m.kind.rawValue)|\(cleaned)"
        }
        var merged = FluxaModelCatalog.builtIn
        var seenIDs = Set(merged.map { $0.id })
        var seenNames = Set(merged.map { normKey($0) })
        for item in result.models {
            if seenIDs.insert(item.id).inserted && seenNames.insert(normKey(item)).inserted {
                merged.append(item)
            }
        }
        catalog = sortByQuality(merged)
        saveCatalog()
        refreshDownloadedSet()

        let newlyFound = merged.filter { !previousIDs.contains($0.id) }.count
        newModelsAvailableCount = newlyFound

        var updatable = Set<String>()
        for spec in catalog where downloadedIDs.contains(spec.id) {
            if let remoteSHA = latestSHAs[spec.repoID],
               let localSHA = installedSHAs[spec.id],
               !remoteSHA.isEmpty, !localSHA.isEmpty, remoteSHA != localSHA {
                updatable.insert(spec.id)
            }
        }
        updateAvailableIDs = updatable

        let timeStr = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .short)
        if !updatable.isEmpty {
            lastRefreshStatus = "\(updatable.count) model update(s) available · Synced \(timeStr)"
        } else if newlyFound > 0 {
            lastRefreshStatus = "\(newlyFound) new Core ML model(s) found · Synced \(timeStr)"
        } else {
            lastRefreshStatus = "\(catalog.count) models sorted by quality · \(timeStr)"
        }
    }

    func refreshDownloadedSet() {
        var ids = Set<String>()
        for spec in catalog {
            if FileManager.default.fileExists(atPath: compiledModelURL(for: spec).path) {
                ids.insert(spec.id)
            }
        }
        downloadedIDs = ids
    }

    func startDownload(_ spec: FluxaModelSpec) {
        activeTasks[spec.id]?.cancel()
        states[spec.id] = ModelDownloadProgress(
            progress: 0.02,
            bytesDownloaded: 0,
            totalBytes: spec.sizeBytes,
            speedLabel: "Connecting…",
            isDownloading: true
        )
        startLiveActivity(for: spec)

        let task = Task { [weak self] in
            guard let self = self else { return }
            do {
                try await self.downloadAndCompileBundle(spec)
                await MainActor.run {
                    if let sha = self.latestSHAs[spec.repoID], !sha.isEmpty {
                        self.installedSHAs[spec.id] = sha
                        UserDefaults.standard.set(self.installedSHAs, forKey: self.installedSHAKey)
                    }
                    self.updateAvailableIDs.remove(spec.id)
                    self.states.removeValue(forKey: spec.id)
                    self.refreshDownloadedSet()
                    self.endLiveActivity(for: spec.id, statusText: "Ready on Neural Engine")
                    DiagnosticsLogger.shared.log("MODELS", "Downloaded & compiled \(spec.name)")
                }
            } catch {
                if Task.isCancelled { return }
                await MainActor.run {
                    self.states[spec.id] = ModelDownloadProgress(
                        progress: 0,
                        bytesDownloaded: 0,
                        totalBytes: spec.sizeBytes,
                        speedLabel: "",
                        isDownloading: false,
                        isCompiling: false,
                        error: error.localizedDescription
                    )
                    self.endLiveActivity(for: spec.id, statusText: "Download failed")
                    DiagnosticsLogger.shared.log("MODELS", "Failed \(spec.name): \(error.localizedDescription)")
                }
            }
        }
        activeTasks[spec.id] = task
    }

    func cancelDownload(_ id: String) {
        activeTasks[id]?.cancel()
        activeTasks.removeValue(forKey: id)
        states.removeValue(forKey: id)
        endLiveActivity(for: id, statusText: "Cancelled")
    }

    func deleteModel(_ spec: FluxaModelSpec) {
        cancelDownload(spec.id)
        let folder = Self.modelsDirectory.appendingPathComponent(spec.id, isDirectory: true)
        try? FileManager.default.removeItem(at: folder)
        installedSHAs.removeValue(forKey: spec.id)
        UserDefaults.standard.set(installedSHAs, forKey: installedSHAKey)
        updateAvailableIDs.remove(spec.id)
        refreshDownloadedSet()
    }

    // MARK: - Bundle Download & Core ML Compilation

    private func downloadAndCompileBundle(_ spec: FluxaModelSpec) async throws {
        guard let encodedSub = spec.subpath.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let treeURL = URL(string: "https://huggingface.co/api/models/\(spec.repoID)/tree/main/\(encodedSub)?recursive=true") else {
            throw NSError(domain: "FluxaDL", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid model repository URL"])
        }

        let (treeData, treeResp) = try await URLSession.shared.data(from: treeURL)
        guard let http = treeResp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw NSError(domain: "FluxaDL", code: 2, userInfo: [NSLocalizedDescriptionKey: "Hugging Face tree lookup failed"])
        }
        let entries = try JSONDecoder().decode([HFTreeEntry].self, from: treeData)
        let files = entries.filter { $0.type == "file" }
        guard !files.isEmpty else {
            throw NSError(domain: "FluxaDL", code: 3, userInfo: [NSLocalizedDescriptionKey: "No model files found in bundle"])
        }

        let totalBytes = max(1, files.reduce(Int64(0)) { $0 + ($1.lfs?.size ?? $1.size ?? 0) })
        let stagingRoot = Self.modelsDirectory
            .appendingPathComponent(spec.id, isDirectory: true)
            .appendingPathComponent("staging", isDirectory: true)
        try? FileManager.default.removeItem(at: stagingRoot)
        try FileManager.default.createDirectory(at: stagingRoot, withIntermediateDirectories: true)

        let startTime = Date()
        var downloadedSoFar: Int64 = 0

        for file in files {
            try Task.checkCancellation()
            let relPath: String
            if file.path.hasPrefix(spec.subpath + "/") {
                relPath = String(file.path.dropFirst(spec.subpath.count + 1))
            } else {
                relPath = (file.path as NSString).lastPathComponent
            }

            guard let encodedPath = file.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
                  let fileURL = URL(string: "https://huggingface.co/\(spec.repoID)/resolve/main/\(encodedPath)") else {
                continue
            }

            let destURL = stagingRoot.appendingPathComponent(relPath)
            try FileManager.default.createDirectory(at: destURL.deletingLastPathComponent(), withIntermediateDirectories: true)

            let (tempURL, resp) = try await URLSession.shared.download(from: fileURL)
            guard let fHttp = resp as? HTTPURLResponse, (200...299).contains(fHttp.statusCode) else {
                throw NSError(domain: "FluxaDL", code: 4, userInfo: [NSLocalizedDescriptionKey: "HTTP error downloading \(relPath)"])
            }
            if FileManager.default.fileExists(atPath: destURL.path) {
                try FileManager.default.removeItem(at: destURL)
            }
            try FileManager.default.moveItem(at: tempURL, to: destURL)

            let fileSize = file.lfs?.size ?? file.size ?? 0
            downloadedSoFar += fileSize
            let elapsed = max(0.1, Date().timeIntervalSince(startTime))
            let mbps = (Double(downloadedSoFar) / (1024 * 1024)) / elapsed
            let pct = min(0.92, Double(downloadedSoFar) / Double(totalBytes))
            let speedStr = String(format: "%.1f MB/s", mbps)

            await MainActor.run {
                self.states[spec.id] = ModelDownloadProgress(
                    progress: pct,
                    bytesDownloaded: downloadedSoFar,
                    totalBytes: totalBytes,
                    speedLabel: speedStr,
                    isDownloading: true,
                    isCompiling: false
                )
                self.updateLiveActivity(
                    id: spec.id,
                    progress: pct,
                    speed: speedStr,
                    eta: "",
                    status: "Downloading",
                    detail: spec.sizeLabel
                )
            }
        }

        await MainActor.run {
            self.states[spec.id]?.isCompiling = true
            self.states[spec.id]?.progress = 0.95
            self.states[spec.id]?.speedLabel = "Optimizing for Neural Engine…"
            self.updateLiveActivity(
                id: spec.id,
                progress: 0.95,
                speed: "ANE",
                eta: "",
                status: "Compiling Core ML…",
                detail: spec.sizeLabel
            )
        }

        let finalCompiledURL = compiledModelURL(for: spec)
        if FileManager.default.fileExists(atPath: finalCompiledURL.path) {
            try FileManager.default.removeItem(at: finalCompiledURL)
        }

        if spec.isCompiledMLModelC {
            try FileManager.default.moveItem(at: stagingRoot, to: finalCompiledURL)
        } else {
            let pkgURL = Self.modelsDirectory
                .appendingPathComponent(spec.id, isDirectory: true)
                .appendingPathComponent(spec.bundleName, isDirectory: true)
            try? FileManager.default.removeItem(at: pkgURL)
            try FileManager.default.moveItem(at: stagingRoot, to: pkgURL)
            let compiledTemp = try await MLModel.compileModel(at: pkgURL)
            try FileManager.default.moveItem(at: compiledTemp, to: finalCompiledURL)
            try? FileManager.default.removeItem(at: pkgURL)
        }
    }

    // MARK: - Live Activities

    private func startLiveActivity(for spec: FluxaModelSpec) {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        let attrs = FluxaActivityAttributes(jobID: spec.id, title: spec.name, isRender: false)
        let state = FluxaActivityAttributes.ContentState(
            progress: 0.02,
            speedLabel: "Starting…",
            etaLabel: "",
            statusText: "Downloading",
            detailLabel: spec.sizeLabel
        )
        if let act = try? Activity<FluxaActivityAttributes>.request(
            attributes: attrs,
            content: .init(state: state, staleDate: nil),
            pushType: nil
        ) {
            activities[spec.id] = act
        }
    }

    private func updateLiveActivity(id: String, progress: Double, speed: String, eta: String, status: String, detail: String) {
        guard let act = activities[id] else { return }
        let state = FluxaActivityAttributes.ContentState(
            progress: progress,
            speedLabel: speed,
            etaLabel: eta,
            statusText: status,
            detailLabel: detail
        )
        Task { await act.update(.init(state: state, staleDate: nil)) }
    }

    private func endLiveActivity(for id: String, statusText: String) {
        guard let act = activities.removeValue(forKey: id) else { return }
        let finalState = FluxaActivityAttributes.ContentState(
            progress: 1.0,
            speedLabel: "Done",
            etaLabel: "",
            statusText: statusText,
            detailLabel: "Offline Core ML"
        )
        Task { await act.end(.init(state: finalState, staleDate: nil), dismissalPolicy: .after(.now + 4)) }
    }

    // MARK: - Persistence

    private func loadPersistedState() {
        if let shas = UserDefaults.standard.dictionary(forKey: installedSHAKey) as? [String: String] {
            installedSHAs = shas
        }
        var merged = FluxaModelCatalog.builtIn
        if let data = UserDefaults.standard.data(forKey: catalogKey),
           let saved = try? JSONDecoder().decode([FluxaModelSpec].self, from: data) {
            var seen = Set(merged.map { $0.id })
            for item in saved where seen.insert(item.id).inserted {
                merged.append(item)
            }
        }
        catalog = sortByQuality(merged)
    }

    private func saveCatalog() {
        if let data = try? JSONEncoder().encode(catalog) {
            UserDefaults.standard.set(data, forKey: catalogKey)
        }
    }
}
