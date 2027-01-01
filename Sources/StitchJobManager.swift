import Foundation
import Accelerate
import SwiftUI
import ActivityKit
import CoreLocation
import UIKit
import UserNotifications

struct StitchJob: Identifiable {
    let id: UUID
    let frameCount: Int
    let resolutionLabel: String
    var progress: Double = 0
    var stageText: String = "Preparing frames…"
    var isMinimized: Bool
    var isCompleted: Bool = false
    var isPaused: Bool = false
    var result: StitchedResult?
    var errorMessage: String?

    init(
        id: UUID = UUID(),
        frameCount: Int,
        resolutionLabel: String,
        progress: Double = 0,
        stageText: String = "Preparing frames…",
        isMinimized: Bool,
        isCompleted: Bool = false,
        isPaused: Bool = false
    ) {
        self.id = id
        self.frameCount = frameCount
        self.resolutionLabel = resolutionLabel
        self.progress = progress
        self.stageText = stageText
        self.isMinimized = isMinimized
        self.isCompleted = isCompleted
        self.isPaused = isPaused
    }
}

struct StitchQueueSummary: Identifiable, Equatable {
    let id: UUID
    let createdAt: Date
    let frameCount: Int
    let resolutionRaw: String
    let captureModeRaw: String
    let isActive: Bool
}

struct CompletedQueueEntry: Identifiable {
    let id = UUID()
    let completedAt: Date
    let frameCount: Int
    let resolutionLabel: String
    let summary: String
    let result: StitchedResult
}

/// Disk-persisted FIFO queue item so multiple sequences NEVER run concurrently and survive iOS lock-screen suspension!
private struct DiskQueuedStitchItem: Codable, Identifiable {
    let id: UUID
    let createdAt: Date
    let frameCount: Int
    let resolutionRaw: String
    let captureModeRaw: String
    let hdrModeRaw: String
    let saveRaw: Bool
    let startMinimized: Bool
    let latitude: Double?
    let longitude: Double?
    let altitude: Double?
    let frames: [RawFrameMeta]
}

/// Manages strictly sequential FIFO disk-backed stitching, live In-App Queue Stack, Lock Screen CPU fallback + Pause/Auto-Resume,
/// Batch Raw Re-Stitch Queue, and Apple Timer-style Dynamic Island!
@MainActor
final class StitchJobManager: ObservableObject {
    static let shared = StitchJobManager()

    @Published var currentJob: StitchJob?
    @Published var completedResultToOpen: StitchedResult?
    @Published var isLiveActivityActive: Bool = false
    @Published var liveActivityDiagnostic: String = ""
    @Published var batchRemainingCount: Int = 0
    @Published var queuedJobCount: Int = 0
    @Published var queueStack: [StitchQueueSummary] = []
    @Published var completedHistory: [CompletedQueueEntry] = []

    private var pendingQueue: [DiskQueuedStitchItem] = []
    private var cancelledJobIDs: Set<UUID> = []
    private var isWorkerRunning: Bool = false
    /// v15.7.4 capture priority: while a capture session is active the stitch
    /// queue defers (never runs alongside bracket capture — Jetsam 3.54GB).
    /// A stitch already running when capture starts is cancelled back into
    /// the disk queue and restarts from scratch after capture ends.
    private(set) var captureSessionActive: Bool = false
    private var deferredForCapture: Bool = false

    func setCaptureSessionActive(_ active: Bool) {
        guard captureSessionActive != active else { return }
        captureSessionActive = active
        if active {
            if isWorkerRunning {
                deferredForCapture = true
                SphereStitcher.requestCancel()
                currentJob?.isPaused = true
                currentJob?.stageText = "Queued · Capture pehle, stitch baad mein"
            }
        } else if !isWorkerRunning && !pendingQueue.isEmpty {
            processNextInQueue()
        }
    }
    private var isPausedForBackgroundExpiration: Bool = false
    private var activeBgTaskID: UIBackgroundTaskIdentifier = .invalid
    private var liveActivity: Activity<StitchActivityAttributes>?
    private var lastLiveActivityUpdate = Date.distantPast
    private var lastLiveStageText: String = ""

    private var queueRootURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("PendingStitchQueue", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private var queueManifestURL: URL {
        queueRootURL.appendingPathComponent("queue.json")
    }

    private init() {
        loadQueueFromDisk()
        syncPublishedQueueStack()
    }

    var areLiveActivitiesSupported: Bool {
        ActivityAuthorizationInfo().areActivitiesEnabled
    }

    // MARK: - App Lifecycle Hooks (Background / Lock Screen Pause & Auto-Resume)
    func handleAppDidEnterBackground() {
        HDRProcessor.setAppBackgrounded(true)
        if isWorkerRunning || !pendingQueue.isEmpty {
            ensureBackgroundTaskActive()
        }
    }

    func handleAppDidBecomeActive() {
        HDRProcessor.setAppBackgrounded(false)
        if isPausedForBackgroundExpiration {
            isPausedForBackgroundExpiration = false
            if currentJob?.isPaused == true {
                currentJob?.isPaused = false
                currentJob?.stageText = "Resuming stitching…"
                updateDynamicIsland(
                    progress: currentJob?.progress ?? 0.05,
                    stageText: "Resuming stitching…",
                    isCompleted: false,
                    hasError: false,
                    isPaused: false,
                    force: true
                )
            }
        }
        // Auto-resume any disk-persisted jobs that were paused or survived suspension!
        if !isWorkerRunning {
            loadQueueFromDisk()
            syncPublishedQueueStack()
            if !pendingQueue.isEmpty {
                processNextInQueue()
            }
        }
    }

    func forceResumeNow() {
        isPausedForBackgroundExpiration = false
        HDRProcessor.setAppBackgrounded(false)
        if currentJob?.isPaused == true {
            currentJob?.isPaused = false
            currentJob?.stageText = "Resuming stitching…"
        }
        if !isWorkerRunning {
            loadQueueFromDisk()
            syncPublishedQueueStack()
            if !pendingQueue.isEmpty {
                processNextInQueue()
            }
        }
    }

    func removeQueuedItem(id: UUID) {
        if let idx = pendingQueue.firstIndex(where: { $0.id == id }) {
            // If it's the currently active item at index 0, abort C++ stitch & delete from disk immediately!
            if idx == 0 && isWorkerRunning {
                cancelledJobIDs.insert(id)
                SphereStitcher.requestCancel()
                pendingQueue.remove(at: idx)
                saveQueueToDisk()
                Self.deleteQueueDiskFolder(jobID: id, rootDir: queueRootURL)
                syncPublishedQueueStack()
                if pendingQueue.isEmpty {
                    currentJob = nil
                    Task {
                        await self.endDynamicIsland(progress: 1.0, stageText: "Cancelled", isCompleted: true, hasError: false)
                    }
                } else {
                    currentJob?.stageText = "Cancelling…"
                }
                return
            }
            pendingQueue.remove(at: idx)
            saveQueueToDisk()
            Self.deleteQueueDiskFolder(jobID: id, rootDir: queueRootURL)
            syncPublishedQueueStack()
            if let cur = currentJob, !cur.isCompleted {
                updateDynamicIsland(
                    progress: cur.progress,
                    stageText: cur.stageText,
                    isCompleted: false,
                    hasError: false,
                    isPaused: cur.isPaused,
                    force: true
                )
            }
        }
    }

    func openCompletedEntry(_ entry: CompletedQueueEntry) {
        completedResultToOpen = entry.result
    }

    private func syncPublishedQueueStack() {
        let activeID = isWorkerRunning ? pendingQueue.first?.id : nil
        queueStack = pendingQueue.map { item in
            StitchQueueSummary(
                id: item.id,
                createdAt: item.createdAt,
                frameCount: item.frameCount,
                resolutionRaw: item.resolutionRaw,
                captureModeRaw: item.captureModeRaw,
                isActive: item.id == activeID
            )
        }
        queuedJobCount = max(0, pendingQueue.count - (isWorkerRunning ? 1 : 0))
    }

    // MARK: - Enqueue New Sequence (Always Disk-Backed & Strictly Sequential FIFO)
    func enqueue(
        shots: [CapturedShot],
        captureMode: CaptureMode,
        hdrMode: HDRMode,
        resolution: OutputResolution,
        saveRaw: Bool,
        startMinimized: Bool,
        location: CLLocation? = nil,
        onComplete: ((StitchedResult) -> Void)? = nil
    ) {
        guard !shots.isEmpty else { return }
        let jobID = UUID()
        let frameCount = shots.count
        let resLabel = "\(resolution.width)×\(resolution.height)"
        let rootDir = queueRootURL

        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }

        if !isWorkerRunning && currentJob == nil {
            currentJob = StitchJob(
                id: jobID,
                frameCount: frameCount,
                resolutionLabel: resLabel,
                progress: 0.02,
                stageText: "Buffering \(frameCount) frames to queue…",
                isMinimized: startMinimized
            )
            startDynamicIslandIfEnabled(
                frameCount: frameCount,
                resolutionLabel: resLabel,
                stageText: "Preparing \(frameCount) frames…"
            )
        }

        Task {
            // v15.7.1: raw-session save must FINISH before the worker reloads frames and
            // starts stitching. Previously it ran concurrently at utility priority, keeping
            // the original ~85MB/frame Float buffers alive through SIFT on top of the
            // reloaded copies + RGBA16 + OpenCV Mats — app killed at SIFT 20% (7 frames).
            let savedItem: DiskQueuedStitchItem? = await Task.detached(priority: .userInitiated) {
                let item = Self.writeShotsToQueueDisk(
                    jobID: jobID,
                    rootDir: rootDir,
                    shots: shots,
                    captureMode: captureMode,
                    hdrMode: hdrMode,
                    resolution: resolution,
                    saveRaw: false,
                    startMinimized: startMinimized,
                    location: location
                )
                if saveRaw {
                    RawSessionStore.saveSession(
                        shots: shots,
                        captureMode: captureMode,
                        hdrMode: hdrMode,
                        resolution: resolution
                    )
                }
                return item
            }.value

            guard let item = savedItem else {
                if self.currentJob?.id == jobID {
                    self.currentJob?.isCompleted = true
                    self.currentJob?.errorMessage = "Failed to buffer frames to disk."
                }
                return
            }

            self.pendingQueue.append(item)
            self.saveQueueToDisk()
            self.syncPublishedQueueStack()

            if self.isWorkerRunning {
                if let cur = self.currentJob {
                    self.updateDynamicIsland(
                        progress: cur.progress,
                        stageText: cur.stageText,
                        isCompleted: false,
                        hasError: false,
                        isPaused: cur.isPaused,
                        force: true
                    )
                }
            } else {
                self.processNextInQueue(firstJobOnComplete: onComplete)
            }
        }
    }

    // MARK: - Strict Sequential FIFO Worker Loop (1 Job at a Time -> Zero OOM Crashes!)
    private func processNextInQueue(firstJobOnComplete: ((StitchedResult) -> Void)? = nil) {
        guard !isWorkerRunning else { return }
        if captureSessionActive {
            // Capture first: leave jobs on disk, resume when session ends.
            syncPublishedQueueStack()
            return
        }
        guard !pendingQueue.isEmpty else {
            syncPublishedQueueStack()
            endBackgroundTaskIfNeeded()
            return
        }

        isWorkerRunning = true
        isPausedForBackgroundExpiration = false
        syncPublishedQueueStack()
        ensureBackgroundTaskActive()

        Task {
            var nextCallback = firstJobOnComplete

            while !self.pendingQueue.isEmpty {
                if self.captureSessionActive {
                    self.isWorkerRunning = false
                    self.syncPublishedQueueStack()
                    return
                }
                if self.isPausedForBackgroundExpiration {
                    self.isWorkerRunning = false
                    self.syncPublishedQueueStack()
                    return
                }

                let item = self.pendingQueue[0]
                let jobID = item.id

                if self.cancelledJobIDs.contains(jobID) {
                    self.cancelledJobIDs.remove(jobID)
                    self.pendingQueue.removeFirst()
                    self.saveQueueToDisk()
                    Self.deleteQueueDiskFolder(jobID: jobID, rootDir: self.queueRootURL)
                    self.syncPublishedQueueStack()
                    continue
                }

                let remainingAfterThis = max(0, self.pendingQueue.count - 1)
                self.syncPublishedQueueStack()

                // v15.6.1: cap output for partial captures — stitching 7/22 frames at 12K
                // wastes memory and can get the app killed (video: stuck 20%, exit to home).
                let requestedResolution = OutputResolution(rawValue: item.resolutionRaw) ?? .res8K
                let resolution: OutputResolution = {
                    if item.frameCount < 10, requestedResolution.width > 8192 { return .res8K }
                    if item.frameCount < 16, requestedResolution.width > 10240 { return .res10K }
                    return requestedResolution
                }()
                let resLabel = "\(resolution.width)×\(resolution.height)"
                let initialStage = remainingAfterThis > 0
                    ? "Starting Gyro AutoStitch (+\(remainingAfterThis) queued)…"
                    : "Starting Gyro AutoStitch…"

                if self.currentJob?.id != jobID {
                    self.currentJob = StitchJob(
                        id: jobID,
                        frameCount: item.frameCount,
                        resolutionLabel: resLabel,
                        progress: 0.04,
                        stageText: initialStage,
                        isMinimized: item.startMinimized || remainingAfterThis > 0
                    )
                } else {
                    self.currentJob?.progress = 0.04
                    self.currentJob?.stageText = initialStage
                    self.currentJob?.isPaused = false
                }

                if self.liveActivity == nil {
                    self.startDynamicIslandIfEnabled(
                        frameCount: item.frameCount,
                        resolutionLabel: resLabel,
                        stageText: initialStage
                    )
                } else {
                    self.updateDynamicIsland(
                        progress: 0.04,
                        stageText: initialStage,
                        isCompleted: false,
                        hasError: false,
                        isPaused: false,
                        force: true
                    )
                }

                // v15.6.1: heartbeat so long OpenCV stages never look frozen at e.g. 20%,
                // plus a watchdog: no stage progress for 90s -> cancel gracefully, keep queue.
                let ticker = Task { @MainActor in
                    var lastProgress = self.currentJob?.progress ?? 0
                    var lastChange = Date()
                    while !Task.isCancelled {
                        try? await Task.sleep(nanoseconds: 2_000_000_000)
                        guard self.currentJob?.id == jobID, self.currentJob?.isCompleted != true else { break }
                        let cur = self.currentJob?.progress ?? 0
                        if cur > lastProgress + 0.001 {
                            lastProgress = cur
                            lastChange = Date()
                        } else if Date().timeIntervalSince(lastChange) > 90 {
                            SphereStitcher.requestCancel()
                            self.currentJob?.stageText = "Stitch timed out · Saved frames kept, retry from queue"
                            break
                        } else if cur < 0.84 {
                            self.currentJob?.progress = min(0.84, cur + 0.004)
                        }
                    }
                }

                let rootDir = self.queueRootURL
                let shots: [CapturedShot] = await Task.detached(priority: .userInitiated) {
                    Self.readShotsFromQueueDisk(item: item, rootDir: rootDir)
                }.value

                let location: CLLocation? = {
                    if let lat = item.latitude, let lon = item.longitude {
                        return CLLocation(
                            coordinate: CLLocationCoordinate2D(latitude: lat, longitude: lon),
                            altitude: item.altitude ?? 0,
                            horizontalAccuracy: 10,
                            verticalAccuracy: 10,
                            timestamp: item.createdAt
                        )
                    }
                    return nil
                }()

                var res: StitchedResult? = nil
                var multiResults: [StitchedResult] = []
                let isMultiCompare = AppSettings.shared.debugMultiEngineCompare
                let enginesToRun: [StitchingEngine] = isMultiCompare ? [.huginLibpano, .aiGyroParallax] : [AppSettings.shared.engine]
                if !shots.isEmpty && !self.cancelledJobIDs.contains(jobID) {
                    let totalEng = enginesToRun.count
                    for (engIdx, eng) in enginesToRun.enumerated() {
                        if self.cancelledJobIDs.contains(jobID) || self.isPausedForBackgroundExpiration { break }
                        let runLabel: String? = (totalEng > 1) ? "[\(engIdx + 1)/\(totalEng)]" : nil
                        let engRes = await SphereStitcher.stitch(
                            shots: shots,
                            outputWidth: resolution.width,
                            outputHeight: resolution.height,
                            engine: eng,
                            saveToPhotos: true,
                            location: location,
                            appendToLog: engIdx > 0,
                            logRunLabel: runLabel,
                            releaseShotPixels: totalEng == 1
                        ) { pct, stage in
                            Task { @MainActor in
                                if self.currentJob?.id == jobID && !self.isPausedForBackgroundExpiration {
                                    let mappedPct = (totalEng > 1)
                                        ? (Double(engIdx) + pct) / Double(totalEng)
                                        : pct
                                    let mappedStage = (totalEng > 1)
                                        ? "[\(engIdx + 1)/\(totalEng) \(eng.shortTag)] \(stage)"
                                        : stage
                                    self.currentJob?.progress = max(self.currentJob?.progress ?? 0, mappedPct)
                                    self.currentJob?.stageText = mappedStage
                                    self.updateDynamicIsland(
                                        progress: self.currentJob?.progress ?? mappedPct,
                                        stageText: mappedStage,
                                        isCompleted: false,
                                        hasError: false,
                                        isPaused: false
                                    )
                                }
                            }
                        }
                        if let r = engRes {
                            multiResults.append(r)
                            if res == nil { res = r }
                        }
                    }
                }

                ticker.cancel()

                if self.isPausedForBackgroundExpiration && res == nil {
                    self.isWorkerRunning = false
                    self.syncPublishedQueueStack()
                    return
                }

                if self.deferredForCapture && res == nil {
                    // Capture took priority mid-stitch: frames stay in the disk
                    // queue untouched; stitch restarts after capture ends.
                    self.deferredForCapture = false
                    self.isWorkerRunning = false
                    self.currentJob?.isPaused = true
                    self.currentJob?.stageText = "Queued · Capture pehle, stitch baad mein"
                    self.syncPublishedQueueStack()
                    return
                }
                self.deferredForCapture = false

                let wasCancelled = self.cancelledJobIDs.remove(jobID) != nil
                if let idx = self.pendingQueue.firstIndex(where: { $0.id == jobID }) {
                    self.pendingQueue.remove(at: idx)
                    self.saveQueueToDisk()
                }
                Self.deleteQueueDiskFolder(jobID: jobID, rootDir: rootDir)

                let moreWaiting = !self.pendingQueue.isEmpty
                self.syncPublishedQueueStack()

                if wasCancelled {
                    if !moreWaiting {
                        self.currentJob = nil
                        await self.endDynamicIsland(progress: 1.0, stageText: "Cancelled", isCompleted: true, hasError: false)
                    }
                    continue
                }

                if let finished = res {
                    for mr in multiResults {
                        self.completedHistory.insert(
                            CompletedQueueEntry(
                                completedAt: Date(),
                                frameCount: item.frameCount,
                                resolutionLabel: resolution.rawValue,
                                summary: "[\(mr.engine.shortTag)] \(mr.diagnosticSummary)",
                                result: StitchedResult(
                                    sdrImage: mr.sdrImage,
                                    edrImage: mr.edrImage,
                                    hdrBuffer: nil,
                                    jpegDataWithGainMapAndGPano: Data(),
                                    savedItem: mr.savedItem,
                                    centerPitchRad: mr.centerPitchRad,
                                    bounds: mr.bounds,
                                    isPartialSphere: mr.isPartialSphere,
                                    isEDR: mr.isEDR,
                                    engine: mr.engine,
                                    elapsedSeconds: mr.elapsedSeconds,
                                    diagnosticSummary: mr.diagnosticSummary
                                )
                            ),
                            at: 0
                        )
                    }
                    if self.completedHistory.count > 6 {
                        self.completedHistory = Array(self.completedHistory.prefix(6))
                    }

                    nextCallback?(finished)
                    nextCallback = nil

                    if moreWaiting {
                        self.currentJob?.progress = 1.0
                        self.currentJob?.stageText = "Saved! Starting next queued sequence…"
                        self.updateDynamicIsland(
                            progress: 0.99,
                            stageText: "Saved! Next sequence starting…",
                            isCompleted: false,
                            hasError: false,
                            isPaused: false,
                            force: true
                        )
                        try? await Task.sleep(nanoseconds: 450_000_000)
                    } else {
                        let wasMinimized = self.currentJob?.isMinimized ?? true
                        self.currentJob?.progress = 1.0
                        self.currentJob?.isCompleted = true
                        self.currentJob?.isPaused = false
                        self.currentJob?.result = finished
                        self.currentJob?.stageText = finished.diagnosticSummary

                        await self.endDynamicIsland(
                            progress: 1.0,
                            stageText: "PhotoSphere Ready · \(String(format: "%.1fs", finished.elapsedSeconds))",
                            isCompleted: true,
                            hasError: false
                        )

                        if HDRProcessor.isAppBackgrounded {
                            self.postLocalNotification(
                                title: "PhotoSphere Ready!",
                                body: "Your 360° HDR PhotoSphere finished stitching and was saved to Photos."
                            )
                        }

                        if !wasMinimized {
                            self.currentJob = nil
                            self.completedResultToOpen = finished
                        } else {
                            let finishedID = jobID
                            Task { @MainActor [weak self] in
                                try? await Task.sleep(nanoseconds: 2_500_000_000)
                                if self?.currentJob?.id == finishedID && self?.currentJob?.isCompleted == true {
                                    self?.currentJob = nil
                                }
                            }
                        }
                    }
                } else {
                    let err = SphereStitcher.lastErrorMessage ?? "Stitching failed."
                    if moreWaiting {
                        self.currentJob?.stageText = "Skipped failed item · Starting next…"
                        try? await Task.sleep(nanoseconds: 450_000_000)
                    } else {
                        self.currentJob?.isCompleted = true
                        self.currentJob?.isPaused = false
                        self.currentJob?.errorMessage = err
                        self.currentJob?.stageText = err

                        await self.endDynamicIsland(
                            progress: self.currentJob?.progress ?? 0,
                            stageText: err,
                            isCompleted: true,
                            hasError: true
                        )
                    }
                }
            }

            self.isWorkerRunning = false
            self.syncPublishedQueueStack()
            self.endBackgroundTaskIfNeeded()
        }
    }

    // MARK: - Background Task Management & Clean Pause on Expiration
    private func ensureBackgroundTaskActive() {
        guard activeBgTaskID == .invalid else { return }
        activeBgTaskID = UIApplication.shared.beginBackgroundTask(withName: "SphereHDRSequentialStitch") { [weak self] in
            Task { @MainActor in
                self?.handleBackgroundTaskExpiring()
            }
        }
    }

    private func endBackgroundTaskIfNeeded() {
        if activeBgTaskID != .invalid {
            let idToEnd = activeBgTaskID
            activeBgTaskID = .invalid
            UIApplication.shared.endBackgroundTask(idToEnd)
        }
    }

    private func handleBackgroundTaskExpiring() {
        guard isWorkerRunning || !pendingQueue.isEmpty else {
            endBackgroundTaskIfNeeded()
            return
        }
        isPausedForBackgroundExpiration = true
        currentJob?.isPaused = true
        currentJob?.stageText = "Paused on Lock Screen · Open Orbis to Resume"

        updateDynamicIsland(
            progress: currentJob?.progress ?? 0.25,
            stageText: "Open Orbis to resume stitching",
            isCompleted: false,
            hasError: false,
            isPaused: true,
            force: true
        )

        postLocalNotification(
            title: "Orbis Stitching Paused",
            body: "iOS paused background processing while locked. Tap to open Orbis and auto-resume."
        )

        endBackgroundTaskIfNeeded()
    }

    private func postLocalNotification(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let req = UNNotificationRequest(
            identifier: "spherehdr.\(UUID().uuidString)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(req)
    }

    // MARK: - Batch Raw Re-Stitch Queue (Sequential)
    func enqueueBatch(
        sessions: [RawCaptureSession],
        resolution: OutputResolution,
        onEachComplete: (() -> Void)? = nil
    ) {
        guard !sessions.isEmpty else { return }
        let total = sessions.count
        let resLabel = "\(resolution.rawValue) Batch (\(total))"
        let job = StitchJob(
            frameCount: sessions.reduce(0) { $0 + $1.frames.count },
            resolutionLabel: resLabel,
            progress: 0.02,
            stageText: "Batch 1/\(total) · Loading raw frames…",
            isMinimized: true
        )
        let jobID = job.id
        currentJob = job
        batchRemainingCount = total
        ensureBackgroundTaskActive()

        startDynamicIslandIfEnabled(
            frameCount: total,
            resolutionLabel: resLabel,
            stageText: "Batch 1/\(total)…"
        )

        Task {
            defer {
                Task { @MainActor in self.endBackgroundTaskIfNeeded() }
            }
            var succeeded = 0
            var lastResult: StitchedResult?

            for (idx, session) in sessions.enumerated() {
                guard self.currentJob?.id == jobID else { break }
                self.batchRemainingCount = total - idx
                let basePct = Double(idx) / Double(total)
                let slice = 1.0 / Double(total)

                self.currentJob?.stageText = "Batch \(idx + 1)/\(total) · Loading \(session.frames.count) frames…"
                let shots = await Task.detached(priority: .userInitiated) {
                    RawSessionStore.loadShots(from: session)
                }.value

                if shots.isEmpty { continue }

                let res = await SphereStitcher.stitch(
                    shots: shots,
                    outputWidth: resolution.width,
                    outputHeight: resolution.height,
                    engine: .opencvAutoStitch,
                    saveToPhotos: true,
                    location: nil
                ) { pct, stage in
                    Task { @MainActor in
                        if self.currentJob?.id == jobID {
                            let overall = min(0.99, basePct + pct * slice)
                            let label = "Batch \(idx + 1)/\(total) · \(stage)"
                            self.currentJob?.progress = overall
                            self.currentJob?.stageText = label
                            self.updateDynamicIsland(progress: overall, stageText: label, isCompleted: false, hasError: false, isPaused: false)
                        }
                    }
                }

                if let r = res {
                    succeeded += 1
                    lastResult = r
                    onEachComplete?()
                }
            }

            self.batchRemainingCount = 0
            guard self.currentJob?.id == jobID else {
                await endDynamicIsland(progress: 1.0, stageText: "Batch Done", isCompleted: true, hasError: false)
                return
            }

            self.currentJob?.progress = 1.0
            self.currentJob?.isCompleted = true
            self.currentJob?.result = lastResult
            let summary = "Batch Complete · \(succeeded)/\(total) PhotoSpheres saved"
            self.currentJob?.stageText = summary

            await endDynamicIsland(
                progress: 1.0,
                stageText: summary,
                isCompleted: true,
                hasError: succeeded == 0
            )
        }
    }

    func runDynamicIslandTest() {
        startDynamicIslandIfEnabled(
            frameCount: 12,
            resolutionLabel: "8K Test",
            stageText: "Swipe Home to see Dynamic Island…"
        )
        guard liveActivity != nil else { return }

        Task {
            let steps: [(Double, String)] = [
                (0.25, "Testing Dynamic Island (25%)…"),
                (0.55, "Testing Dynamic Island (55%)…"),
                (0.85, "Testing Dynamic Island (85%)…")
            ]
            for (pct, text) in steps {
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                if self.currentJob != nil { return }
                self.updateDynamicIsland(progress: pct, stageText: text, isCompleted: false, hasError: false, isPaused: false)
            }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if self.currentJob != nil { return }
            await self.endDynamicIsland(progress: 1.0, stageText: "Dynamic Island Works!", isCompleted: true, hasError: false)
        }
    }

    func minimizeCurrentJob() {
        currentJob?.isMinimized = true
    }

    func openCompletedJob() {
        if let res = currentJob?.result {
            completedResultToOpen = res
            currentJob = nil
        }
    }

    func dismissCurrentJob() {
        currentJob = nil
    }

    // MARK: - Disk Queue Persistence Helpers
    private func saveQueueToDisk() {
        if let data = try? JSONEncoder().encode(pendingQueue) {
            try? data.write(to: queueManifestURL, options: .atomic)
        }
    }

    private func loadQueueFromDisk() {
        guard let data = try? Data(contentsOf: queueManifestURL),
              let items = try? JSONDecoder().decode([DiskQueuedStitchItem].self, from: data) else {
            return
        }
        let fm = FileManager.default
        let valid = items.filter { fm.fileExists(atPath: queueRootURL.appendingPathComponent($0.id.uuidString).path) }
        pendingQueue = valid
        if valid.count != items.count {
            saveQueueToDisk()
        }
    }

    nonisolated private static func writeShotsToQueueDisk(
        jobID: UUID,
        rootDir: URL,
        shots: [CapturedShot],
        captureMode: CaptureMode,
        hdrMode: HDRMode,
        resolution: OutputResolution,
        saveRaw: Bool,
        startMinimized: Bool,
        location: CLLocation?
    ) -> DiskQueuedStitchItem? {
        let fm = FileManager.default
        let dir = rootDir.appendingPathComponent(jobID.uuidString, isDirectory: true)
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            return nil
        }

        // v14.1.0: Bounded 4-way parallel vImage SIMD Float32->Float16 + fast LZ4 disk buffering
        let lock = NSLock()
        let sem = DispatchSemaphore(value: 4)
        var metasByIdx = [RawFrameMeta?](repeating: nil, count: shots.count)

        DispatchQueue.concurrentPerform(iterations: shots.count) { idx in
            sem.wait()
            defer { sem.signal() }
            autoreleasepool {
                let shot = shots[idx]
                let fname = String(format: "qframe_%02d.edr16", idx)
                let fURL = dir.appendingPathComponent(fname)
                let w = shot.hdrBuffer.width
                let h = shot.hdrBuffer.height
                let rgb = shot.hdrBuffer.rgb
                let count = rgb.count
                var f16 = [UInt16](repeating: 0, count: count)

                if count == w * h * 3 && w > 0 && h > 0 {
                    rgb.withUnsafeBytes { srcRaw in
                        f16.withUnsafeMutableBytes { dstRaw in
                            guard let srcBase = srcRaw.baseAddress, let dstBase = dstRaw.baseAddress else { return }
                            var srcBuf = vImage_Buffer(
                                data: UnsafeMutableRawPointer(mutating: srcBase),
                                height: vImagePixelCount(h),
                                width: vImagePixelCount(w * 3),
                                rowBytes: w * 3 * MemoryLayout<Float>.size
                            )
                            var dstBuf = vImage_Buffer(
                                data: dstBase,
                                height: vImagePixelCount(h),
                                width: vImagePixelCount(w * 3),
                                rowBytes: w * 3 * MemoryLayout<UInt16>.size
                            )
                            vImageConvert_PlanarFtoPlanar16F(&srcBuf, &dstBuf, vImage_Flags(kvImageNoFlags))
                        }
                    }
                } else {
                    for i in 0..<count {
                        f16[i] = Float16(rgb[i]).bitPattern
                    }
                }

                let rawData = f16.withUnsafeBytes { Data($0) }
                let compressed: Data
                if let comp = try? (rawData as NSData).compressed(using: .lz4) as Data {
                    compressed = comp
                } else {
                    compressed = rawData
                }
                do {
                    try compressed.write(to: fURL, options: .atomic)
                } catch {
                    return
                }
                let meta = RawFrameMeta(
                    index: idx,
                    targetID: shot.targetID,
                    width: w,
                    height: h,
                    isEDR: shot.hdrBuffer.isEDR,
                    basis: shot.basis,
                    hFovRad: shot.hFovRad,
                    vFovRad: shot.vFovRad,
                    timestamp: shot.timestamp,
                    filename: fname
                )
                lock.lock()
                metasByIdx[idx] = meta
                lock.unlock()
            }
        }
        let metas = metasByIdx.compactMap { $0 }

        guard !metas.isEmpty else {
            try? fm.removeItem(at: dir)
            return nil
        }

        return DiskQueuedStitchItem(
            id: jobID,
            createdAt: Date(),
            frameCount: metas.count,
            resolutionRaw: resolution.rawValue,
            captureModeRaw: captureMode.rawValue,
            hdrModeRaw: hdrMode.rawValue,
            saveRaw: saveRaw,
            startMinimized: startMinimized,
            latitude: location?.coordinate.latitude,
            longitude: location?.coordinate.longitude,
            altitude: location?.altitude,
            frames: metas
        )
    }

    nonisolated private static func readShotsFromQueueDisk(item: DiskQueuedStitchItem, rootDir: URL) -> [CapturedShot] {
        let dir = rootDir.appendingPathComponent(item.id.uuidString, isDirectory: true)
        let sortedFrames = item.frames.sorted(by: { $0.index < $1.index })
        let lock = NSLock()
        let sem = DispatchSemaphore(value: 4)
        var outByIdx = [CapturedShot?](repeating: nil, count: sortedFrames.count)

        DispatchQueue.concurrentPerform(iterations: sortedFrames.count) { pos in
            sem.wait()
            defer { sem.signal() }
            autoreleasepool {
                let meta = sortedFrames[pos]
                let fURL = dir.appendingPathComponent(meta.filename)
                guard let diskData = try? Data(contentsOf: fURL) else { return }
                let expectedFloats = meta.width * meta.height * 3
                let expectedBytes = expectedFloats * MemoryLayout<UInt16>.size

                let rawData: Data
                if diskData.count == expectedBytes {
                    rawData = diskData
                } else if let decomp = try? (diskData as NSData).decompressed(using: .lz4) as Data,
                          decomp.count == expectedBytes {
                    rawData = decomp
                } else if let decomp = try? (diskData as NSData).decompressed(using: .lzfse) as Data,
                          decomp.count == expectedBytes {
                    rawData = decomp
                } else {
                    return
                }

                var rgb = [Float](repeating: 0, count: expectedFloats)
                if meta.width > 0 && meta.height > 0 {
                    rawData.withUnsafeBytes { srcRaw in
                        rgb.withUnsafeMutableBytes { dstRaw in
                            guard let srcBase = srcRaw.baseAddress, let dstBase = dstRaw.baseAddress else { return }
                            var srcBuf = vImage_Buffer(
                                data: UnsafeMutableRawPointer(mutating: srcBase),
                                height: vImagePixelCount(meta.height),
                                width: vImagePixelCount(meta.width * 3),
                                rowBytes: meta.width * 3 * MemoryLayout<UInt16>.size
                            )
                            var dstBuf = vImage_Buffer(
                                data: dstBase,
                                height: vImagePixelCount(meta.height),
                                width: vImagePixelCount(meta.width * 3),
                                rowBytes: meta.width * 3 * MemoryLayout<Float>.size
                            )
                            vImageConvert_Planar16FtoPlanarF(&srcBuf, &dstBuf, vImage_Flags(kvImageNoFlags))
                        }
                    }
                }
                let buf = HDRBuffer(width: meta.width, height: meta.height, rgb: rgb, isEDR: meta.isEDR)
                let shot = CapturedShot(
                    targetID: meta.targetID,
                    hdrBuffer: buf,
                    basis: meta.basis,
                    hFovRad: meta.hFovRad,
                    vFovRad: meta.vFovRad,
                    isHDR: meta.isEDR,
                    timestamp: meta.timestamp
                )
                lock.lock()
                outByIdx[pos] = shot
                lock.unlock()
            }
        }
        return outByIdx.compactMap { $0 }
    }

    nonisolated private static func deleteQueueDiskFolder(jobID: UUID, rootDir: URL) {
        let dir = rootDir.appendingPathComponent(jobID.uuidString, isDirectory: true)
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: - Dynamic Island Live Activity Lifecycle
    private func startDynamicIslandIfEnabled(frameCount: Int, resolutionLabel: String, stageText: String) {
        guard AppSettings.shared.dynamicIslandEnabled else {
            liveActivityDiagnostic = "Toggle is OFF"
            isLiveActivityActive = false
            return
        }

        let authInfo = ActivityAuthorizationInfo()
        guard authInfo.areActivitiesEnabled else {
            liveActivityDiagnostic = "iOS Live Activities disabled (enable in iOS Settings -> Orbis, or install standalone via SideStore)"
            isLiveActivityActive = false
            return
        }

        for existing in Activity<StitchActivityAttributes>.activities {
            Task {
                await existing.end(nil, dismissalPolicy: .immediate)
            }
        }
        liveActivity = nil

        let attrs = StitchActivityAttributes(
            frameCount: frameCount,
            resolutionLabel: resolutionLabel,
            accentHex: AppSettings.shared.accentHex
        )
        let state = StitchActivityAttributes.ContentState(
            progress: 0.03,
            stageText: stageText,
            isCompleted: false,
            hasError: false,
            isPaused: false,
            queuedCount: queuedJobCount
        )
        do {
            liveActivity = try Activity.request(
                attributes: attrs,
                content: .init(state: state, staleDate: nil),
                pushType: nil
            )
            lastLiveActivityUpdate = Date()
            lastLiveStageText = stageText
            isLiveActivityActive = true
            liveActivityDiagnostic = "Active (swipe Home / switch apps to view on Dynamic Island)"
        } catch {
            liveActivity = nil
            isLiveActivityActive = false
            liveActivityDiagnostic = "Failed: \(error.localizedDescription)"
        }
    }

    private func updateDynamicIsland(
        progress: Double,
        stageText: String,
        isCompleted: Bool,
        hasError: Bool,
        isPaused: Bool,
        force: Bool = false
    ) {
        guard let act = liveActivity else { return }
        let now = Date()
        let stageChanged = (stageText != lastLiveStageText)
        guard force || stageChanged || now.timeIntervalSince(lastLiveActivityUpdate) >= 0.25 || progress >= 0.99 else { return }
        lastLiveActivityUpdate = now
        lastLiveStageText = stageText

        let state = StitchActivityAttributes.ContentState(
            progress: progress,
            stageText: stageText,
            isCompleted: isCompleted,
            hasError: hasError,
            isPaused: isPaused,
            queuedCount: queuedJobCount
        )
        Task {
            await act.update(.init(state: state, staleDate: nil))
        }
    }

    private func endDynamicIsland(progress: Double, stageText: String, isCompleted: Bool, hasError: Bool) async {
        guard let act = liveActivity else { return }
        let finalState = StitchActivityAttributes.ContentState(
            progress: progress,
            stageText: stageText,
            isCompleted: isCompleted,
            hasError: hasError,
            isPaused: false,
            queuedCount: 0
        )
        let dismissAfter = Date().addingTimeInterval(8.0)
        await act.end(.init(state: finalState, staleDate: nil), dismissalPolicy: .after(dismissAfter))
        liveActivity = nil
        isLiveActivityActive = false
    }
}
