import Foundation
import SwiftUI
import ActivityKit
import CoreLocation
import UIKit

struct StitchJob: Identifiable {
    let id = UUID()
    let frameCount: Int
    let resolutionLabel: String
    var progress: Double = 0
    var stageText: String = "Preparing frames…"
    var isMinimized: Bool
    var isCompleted: Bool = false
    var result: StitchedResult?
    var errorMessage: String?
}

/// Manages non-blocking background stitching, Batch Raw Re-Stitch Queue & Apple Timer-style Dynamic Island!
@MainActor
final class StitchJobManager: ObservableObject {
    static let shared = StitchJobManager()

    @Published var currentJob: StitchJob?
    @Published var completedResultToOpen: StitchedResult?
    @Published var isLiveActivityActive: Bool = false
    @Published var liveActivityDiagnostic: String = ""
    @Published var batchRemainingCount: Int = 0

    private var liveActivity: Activity<StitchActivityAttributes>?
    private var lastLiveActivityUpdate = Date.distantPast
    private var lastLiveStageText: String = ""

    private init() {}

    var areLiveActivitiesSupported: Bool {
        ActivityAuthorizationInfo().areActivitiesEnabled
    }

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
        let resLabel = "\(resolution.width)×\(resolution.height)"
        let initialStage = saveRaw ? "Saving raw EDR frames…" : "Starting Gyro AutoStitch…"
        let job = StitchJob(
            frameCount: shots.count,
            resolutionLabel: resLabel,
            progress: 0.03,
            stageText: initialStage,
            isMinimized: startMinimized
        )
        let jobID = job.id
        currentJob = job

        startDynamicIslandIfEnabled(
            frameCount: shots.count,
            resolutionLabel: resLabel,
            stageText: initialStage
        )

        var jobBgID: UIBackgroundTaskIdentifier = .invalid
        jobBgID = UIApplication.shared.beginBackgroundTask(withName: "SphereHDRJobQueue") {
            if jobBgID != .invalid {
                UIApplication.shared.endBackgroundTask(jobBgID)
                jobBgID = .invalid
            }
        }

        // Smooth heartbeat ticker so Dynamic Island & Lock Screen visibly climb even during heavy C++ OpenCV steps
        let ticker = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                guard let cur = self.currentJob, cur.id == jobID, !cur.isCompleted else { break }
                if cur.progress < 0.84 {
                    let next = min(0.84, cur.progress + 0.025)
                    self.currentJob?.progress = next
                    self.updateDynamicIsland(progress: next, stageText: cur.stageText, isCompleted: false, hasError: false, force: true)
                }
            }
        }

        Task {
            defer {
                ticker.cancel()
                if jobBgID != .invalid {
                    let idEnd = jobBgID
                    Task { @MainActor in UIApplication.shared.endBackgroundTask(idEnd) }
                }
            }
            if saveRaw {
                await Task.detached(priority: .userInitiated) {
                    RawSessionStore.saveSession(
                        shots: shots,
                        captureMode: captureMode,
                        hdrMode: hdrMode,
                        resolution: resolution
                    )
                }.value
            }

            let res = await SphereStitcher.stitch(
                shots: shots,
                outputWidth: resolution.width,
                outputHeight: resolution.height,
                engine: .opencvAutoStitch,
                saveToPhotos: true,
                location: location
            ) { pct, stage in
                Task { @MainActor in
                    if self.currentJob?.id == jobID {
                        self.currentJob?.progress = pct
                        self.currentJob?.stageText = stage
                        self.updateDynamicIsland(progress: pct, stageText: stage, isCompleted: false, hasError: false)
                    }
                }
            }

            guard self.currentJob?.id == jobID else {
                await endDynamicIsland(progress: 1.0, stageText: "Done", isCompleted: true, hasError: false)
                return
            }

            if let res = res {
                let wasMinimized = self.currentJob?.isMinimized ?? true
                self.currentJob?.progress = 1.0
                self.currentJob?.isCompleted = true
                self.currentJob?.result = res
                self.currentJob?.stageText = res.diagnosticSummary
                onComplete?(res)

                await endDynamicIsland(
                    progress: 1.0,
                    stageText: "PhotoSphere Ready · \(String(format: "%.1fs", res.elapsedSeconds))",
                    isCompleted: true,
                    hasError: false
                )

                if !wasMinimized {
                    self.currentJob = nil
                    self.completedResultToOpen = res
                }
            } else {
                let err = SphereStitcher.lastErrorMessage ?? "Stitching failed."
                self.currentJob?.isCompleted = true
                self.currentJob?.errorMessage = err
                self.currentJob?.stageText = err

                await endDynamicIsland(
                    progress: self.currentJob?.progress ?? 0,
                    stageText: err,
                    isCompleted: true,
                    hasError: true
                )
            }
        }
    }

    /// Batch Raw Re-Stitch Queue: sequentially stitches multiple saved raw capture sessions in background!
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

        startDynamicIslandIfEnabled(
            frameCount: total,
            resolutionLabel: resLabel,
            stageText: "Batch 1/\(total)…"
        )

        Task {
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
                            self.updateDynamicIsland(progress: overall, stageText: label, isCompleted: false, hasError: false)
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
            resolutionLabel: "4K Test",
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
                self.updateDynamicIsland(progress: pct, stageText: text, isCompleted: false, hasError: false)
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

    // MARK: - Dynamic Island Live Activity Lifecycle
    private func startDynamicIslandIfEnabled(frameCount: Int, resolutionLabel: String, stageText: String) {
        guard AppSettings.shared.dynamicIslandEnabled else {
            liveActivityDiagnostic = "Toggle is OFF"
            isLiveActivityActive = false
            return
        }

        let authInfo = ActivityAuthorizationInfo()
        guard authInfo.areActivitiesEnabled else {
            liveActivityDiagnostic = "iOS Live Activities disabled (enable in iOS Settings -> SphereHDR, or install standalone via SideStore)"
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
            hasError: false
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

    private func updateDynamicIsland(progress: Double, stageText: String, isCompleted: Bool, hasError: Bool, force: Bool = false) {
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
            hasError: hasError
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
            hasError: hasError
        )
        let dismissAfter = Date().addingTimeInterval(8.0)
        await act.end(.init(state: finalState, staleDate: nil), dismissalPolicy: .after(dismissAfter))
        liveActivity = nil
        isLiveActivityActive = false
    }
}
