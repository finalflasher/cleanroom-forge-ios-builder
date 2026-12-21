import Foundation
import SwiftUI
import Photos
import PhotosUI
import ActivityKit
import UIKit

struct TransferableVideo: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { movie in
            SentTransferredFile(movie.url)
        } importing: { received in
            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("FluxaImports", isDirectory: true)
            try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            let ext = received.file.pathExtension.isEmpty ? "mov" : received.file.pathExtension
            let dest = tempDir.appendingPathComponent("import_\(UUID().uuidString.prefix(8)).\(ext)")
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.copyItem(at: received.file, to: dest)
            return Self(url: dest)
        }
    }
}

@MainActor
final class FluxaController: ObservableObject {
    @Published var selectedVideoURL: URL? = nil
    @Published var selectedVideoName: String = ""
    @Published var analysis: VideoAnalysisReport? = nil
    @Published var isAnalyzing: Bool = false
    @Published var settings = RenderSettings()

    @Published var previewBefore: UIImage? = nil
    @Published var previewAfter: UIImage? = nil
    @Published var isGeneratingPreview: Bool = false

    @Published var jobs: [RenderJob] = []
    @Published var isRendering: Bool = false
    @Published var appUpdate: AppUpdateInfo? = nil
    @Published var isCopyingLogs: Bool = false
    @Published var toastMessage: String? = nil

    @Published var uiScale: Double {
        didSet { UserDefaults.standard.set(uiScale, forKey: "fluxa.uiScale") }
    }
    @Published var textScale: Double {
        didSet { UserDefaults.standard.set(textScale, forKey: "fluxa.textScale") }
    }

    let downloader = ModelDownloader.shared
    private let lifecycleGate = RenderLifecycleGate()
    private var bgTaskID: UIBackgroundTaskIdentifier = .invalid
    private var activeRenderTask: Task<Void, Never>? = nil
    private var renderActivity: Activity<FluxaActivityAttributes>? = nil

    init() {
        let savedUI = UserDefaults.standard.double(forKey: "fluxa.uiScale")
        self.uiScale = (savedUI >= 0.80 && savedUI <= 1.25) ? savedUI : 1.0
        let savedTxt = UserDefaults.standard.double(forKey: "fluxa.textScale")
        self.textScale = (savedTxt >= 0.80 && savedTxt <= 1.35) ? savedTxt : 1.0

        setupLifecycleObservers()
        cleanupStaleLiveActivities()

        Task {
            async let modelCheck: Void = self.downloader.refreshCatalog()
            async let appCheck = ModelDiscoveryService.checkAppUpdate()
            _ = await modelCheck
            self.appUpdate = await appCheck
        }
    }

    private func setupLifecycleObservers() {
        NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self = self else { return }
                self.lifecycleGate.setBackgrounded(true)
                if self.isRendering && self.bgTaskID == .invalid {
                    self.bgTaskID = UIApplication.shared.beginBackgroundTask(withName: "FluxaSegmentFlush") { [weak self] in
                        Task { @MainActor in
                            self?.endBackgroundFlushTask()
                        }
                    }
                    DiagnosticsLogger.shared.log("APP", "Entered background during render — flushing segment cleanly")
                }
            }
        }

        NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self = self else { return }
                self.endBackgroundFlushTask()
                if self.lifecycleGate.isBackgrounded {
                    DiagnosticsLogger.shared.log("APP", "Returned to foreground — resuming render if paused")
                    self.lifecycleGate.setBackgrounded(false)
                }
            }
        }
    }

    private func endBackgroundFlushTask() {
        if bgTaskID != .invalid {
            UIApplication.shared.endBackgroundTask(bgTaskID)
            bgTaskID = .invalid
        }
    }

    func loadPickedVideo(_ item: PhotosPickerItem) async {
        isAnalyzing = true
        previewBefore = nil
        previewAfter = nil
        analysis = nil
        defer { isAnalyzing = false }

        do {
            guard let loaded = try await item.loadTransferable(type: TransferableVideo.self) else {
                showToast("Could not load selected video.")
                return
            }
            selectedVideoURL = loaded.url
            selectedVideoName = loaded.url.lastPathComponent

            let report = try await VideoAnalyzer.analyze(url: loaded.url, downloadedIDs: downloader.downloadedIDs)
            analysis = report

            var next = settings
            next.scale = report.recommendedScale
            next.upscalerModelID = "auto"
            next.preDownscale = .auto
            next.targetFPS = report.recommendedTargetFPS
            next.interpEngineID = "auto"
            next.denoiseStrength = report.recommendedDenoise
            next.preserveHDR = report.isHDR10Bit
            next.trimStartSec = 0
            next.trimEndSec = report.durationSec
            settings = next

            await refreshFramePreview()
        } catch {
            DiagnosticsLogger.shared.log("LOAD", "Video load/analyze failed: \(error.localizedDescription)")
            showToast("Analyze failed: \(error.localizedDescription)")
        }
    }

    func resolvedUpscalerSpec() -> FluxaModelSpec? {
        let targetID: String
        if settings.upscalerModelID == "auto" {
            targetID = analysis?.recommendedUpscalerID ?? "realesrgan-x4-full"
        } else {
            targetID = settings.upscalerModelID
        }
        if targetID == "metalfx" { return nil }
        guard let spec = downloader.catalog.first(where: { $0.id == targetID }),
              downloader.downloadedIDs.contains(spec.id) else {
            if settings.upscalerModelID == "auto",
               let anySpec = downloader.catalog.first(where: { $0.kind == .upscaler && downloader.downloadedIDs.contains($0.id) }) {
                return anySpec
            }
            return nil
        }
        return spec
    }

    func resolvedRIFESpec() -> FluxaModelSpec? {
        if settings.interpEngineID == "off" || settings.interpEngineID == "apple_optical_flow" {
            return nil
        }
        guard let spec = downloader.catalog.first(where: { $0.kind == .interpolator && downloader.downloadedIDs.contains($0.id) }) else {
            return nil
        }
        return spec
    }

    func resolvedFaceRestorerSpec() -> FluxaModelSpec? {
        guard settings.faceProtection else { return nil }
        return downloader.catalog.first(where: { $0.kind == .faceRestorer && downloader.downloadedIDs.contains($0.id) })
    }

    func refreshFramePreview() async {
        guard let url = selectedVideoURL else { return }
        isGeneratingPreview = true
        defer { isGeneratingPreview = false }
        let sampleSec = max(settings.trimStartSec, min((settings.trimStartSec + max(settings.trimEndSec, analysis?.durationSec ?? 1)) * 0.5, (analysis?.durationSec ?? 1) * 0.5))
        let upscalerURL = resolvedUpscalerSpec().map { downloader.compiledModelURL(for: $0) }
        let faceURL = resolvedFaceRestorerSpec().map { downloader.compiledModelURL(for: $0) }
        if let pair = try? await VideoRenderEngine.generatePreviewPair(
            url: url,
            atSeconds: sampleSec,
            settings: settings,
            analysis: analysis,
            upscalerURL: upscalerURL,
            faceRestorerURL: faceURL
        ) {
            previewBefore = pair.before
            previewAfter = pair.after
        }
    }

    func enqueueCurrentVideo() {
        guard let url = selectedVideoURL else { return }
        let job = RenderJob(
            sourceURL: url,
            sourceName: selectedVideoName.isEmpty ? url.lastPathComponent : selectedVideoName,
            settings: settings
        )
        jobs.insert(job, at: 0)
        showToast("Added to Render Queue")
        processNextJobIfIdle()
    }

    func cancelJob(_ jobID: UUID) {
        if let idx = jobs.firstIndex(where: { $0.id == jobID }) {
            if jobs[idx].status == .rendering || jobs[idx].status == .cooling || jobs[idx].status == .paused {
                activeRenderTask?.cancel()
                activeRenderTask = nil
                isRendering = false
                UIApplication.shared.isIdleTimerDisabled = false
                endBackgroundFlushTask()
                endRenderLiveActivity(statusText: "Cancelled")
            }
            jobs[idx].status = .cancelled
            jobs[idx].statusMessage = "Cancelled by user"
        }
        processNextJobIfIdle()
    }

    func saveJobToPhotos(_ jobID: UUID) async {
        guard let idx = jobs.firstIndex(where: { $0.id == jobID }),
              let outURL = jobs[idx].outputURL else { return }
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            showToast("Allow Photos access in iOS Settings to save.")
            return
        }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: outURL)
            }
            jobs[idx].savedToPhotos = true
            showToast("Saved to Photos!")
        } catch {
            showToast("Save failed: \(error.localizedDescription)")
        }
    }

    func copyFullDiagnosticsLog() async -> Int {
        isCopyingLogs = true
        defer { isCopyingLogs = false }
        let report = await DiagnosticsLogger.shared.buildFullReport(controller: self)
        UIPasteboard.general.string = report
        showToast("Diagnostics copied")
        return report.count
    }

    func showToast(_ message: String) {
        toastMessage = message
        Task {
            try? await Task.sleep(nanoseconds: 2_400_000_000)
            if self.toastMessage == message {
                self.toastMessage = nil
            }
        }
    }

    // MARK: - Queue Runner & Render Live Activity

    private func processNextJobIfIdle() {
        guard !isRendering else { return }
        guard let idx = jobs.lastIndex(where: { $0.status == .queued }) else { return }

        let jobID = jobs[idx].id
        let job = jobs[idx]
        isRendering = true
        UIApplication.shared.isIdleTimerDisabled = true
        jobs[idx].status = .rendering
        jobs[idx].statusMessage = "Initializing Neural Engine…"

        let upscalerSpec = resolvedUpscalerSpec()
        let upscalerURL = upscalerSpec.map { downloader.compiledModelURL(for: $0) }
        let upscalerName = upscalerSpec?.name ?? "Apple MetalFX + CAS"
        let rifeURL = resolvedRIFESpec().map { downloader.compiledModelURL(for: $0) }
        let faceRestorerURL = resolvedFaceRestorerSpec().map { downloader.compiledModelURL(for: $0) }
        let currentAnalysis = analysis
        let gate = lifecycleGate
        startRenderLiveActivity(job: job)

        activeRenderTask = Task { [weak self] in
            guard let self = self else { return }
            do {
                let outputURL = try await VideoRenderEngine.renderVideo(
                    sourceURL: job.sourceURL,
                    settings: job.settings,
                    analysis: currentAnalysis,
                    upscalerURL: upscalerURL,
                    upscalerName: upscalerName,
                    rifeURL: rifeURL,
                    faceRestorerURL: faceRestorerURL,
                    lifecycleGate: gate,
                    onProgress: { update in
                        Task { @MainActor [weak self] in
                            guard let self = self, let i = self.jobs.firstIndex(where: { $0.id == jobID }) else { return }
                            self.jobs[i].progress = update.progress
                            self.jobs[i].currentFPS = update.fps
                            self.jobs[i].etaLabel = update.etaLabel
                            self.jobs[i].statusMessage = update.statusMessage
                            if update.isPaused {
                                self.jobs[i].status = .paused
                                self.endBackgroundFlushTask()
                            } else {
                                self.jobs[i].status = update.isCooling ? .cooling : .rendering
                            }
                            self.updateRenderLiveActivity(update: update)
                        }
                    }
                )
                await MainActor.run {
                    if let i = self.jobs.firstIndex(where: { $0.id == jobID }) {
                        self.jobs[i].outputURL = outputURL
                        self.jobs[i].progress = 1.0
                        self.jobs[i].status = .completed
                    }
                    self.isRendering = false
                    UIApplication.shared.isIdleTimerDisabled = false
                    self.endBackgroundFlushTask()
                    self.endRenderLiveActivity(statusText: "Export Ready")
                    self.showToast("Video Enhanced! Tap Compare or Save.")
                    self.processNextJobIfIdle()
                }
            } catch {
                if Task.isCancelled { return }
                await MainActor.run {
                    if let i = self.jobs.firstIndex(where: { $0.id == jobID }) {
                        self.jobs[i].status = .failed
                        self.jobs[i].errorMessage = error.localizedDescription
                        self.jobs[i].statusMessage = error.localizedDescription
                    }
                    self.isRendering = false
                    UIApplication.shared.isIdleTimerDisabled = false
                    self.endBackgroundFlushTask()
                    self.endRenderLiveActivity(statusText: "Failed")
                    DiagnosticsLogger.shared.log("RENDER", "Failed: \(error.localizedDescription)")
                    self.processNextJobIfIdle()
                }
            }
        }
    }

    private func cleanupStaleLiveActivities() {
        let stale = Activity<FluxaActivityAttributes>.activities
        guard !stale.isEmpty else { return }
        for act in stale {
            Task { await act.end(nil, dismissalPolicy: .immediate) }
        }
    }

    private func startRenderLiveActivity(job: RenderJob) {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        let attrs = FluxaActivityAttributes(jobID: job.id.uuidString, title: job.sourceName, isRender: true)
        let state = FluxaActivityAttributes.ContentState(
            progress: 0.01,
            speedLabel: "Starting…",
            etaLabel: "",
            statusText: "Enhancing",
            detailLabel: "\(job.settings.scale.label)"
        )
        renderActivity = try? Activity<FluxaActivityAttributes>.request(
            attributes: attrs,
            content: .init(state: state, staleDate: nil),
            pushType: nil
        )
    }

    private func updateRenderLiveActivity(update: RenderProgressUpdate) {
        guard let act = renderActivity else { return }
        let statusStr: String
        if update.isPaused {
            statusStr = "Paused · Open Fluxa"
        } else if update.isCooling {
            statusStr = "Thermal Guard"
        } else {
            statusStr = "Rendering"
        }
        let state = FluxaActivityAttributes.ContentState(
            progress: update.progress,
            speedLabel: update.isPaused ? "Paused" : (update.isCooling ? "Cooling" : String(format: "%.1f fps", update.fps)),
            etaLabel: update.etaLabel,
            statusText: statusStr,
            detailLabel: update.statusMessage
        )
        Task { await act.update(.init(state: state, staleDate: nil)) }
    }

    private func endRenderLiveActivity(statusText: String) {
        guard let act = renderActivity else { return }
        renderActivity = nil
        let finalState = FluxaActivityAttributes.ContentState(
            progress: 1.0,
            speedLabel: "Done",
            etaLabel: "",
            statusText: statusText,
            detailLabel: "Fluxa AI"
        )
        let policy: ActivityUIDismissalPolicy = (statusText == "Cancelled" || statusText == "Failed") ? .immediate : .after(.now + 4)
        Task { await act.end(.init(state: finalState, staleDate: nil), dismissalPolicy: policy) }
    }
}
