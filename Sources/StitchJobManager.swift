import Foundation
import SwiftUI
import ActivityKit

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

/// Manages non-blocking background stitching + real iOS Dynamic Island Live Activity!
@MainActor
final class StitchJobManager: ObservableObject {
    static let shared = StitchJobManager()

    @Published var currentJob: StitchJob?
    @Published var completedResultToOpen: StitchedResult?

    private var liveActivity: Activity<StitchActivityAttributes>?
    private var lastLiveActivityUpdate = Date.distantPast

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
        onComplete: ((StitchedResult) -> Void)? = nil
    ) {
        let resLabel = "\(resolution.width)×\(resolution.height)"
        let initialStage = saveRaw ? "Saving raw EDR frames…" : "Starting OpenCV AutoStitch…"
        let job = StitchJob(
            frameCount: shots.count,
            resolutionLabel: resLabel,
            progress: 0.02,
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

        Task {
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
                saveToPhotos: true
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
        guard AppSettings.shared.dynamicIslandEnabled else { return }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }

        // Clean up any stale prior activity first
        if let existing = liveActivity {
            Task {
                await existing.end(nil, dismissalPolicy: .immediate)
            }
            liveActivity = nil
        }

        let attrs = StitchActivityAttributes(
            frameCount: frameCount,
            resolutionLabel: resolutionLabel,
            accentHex: AppSettings.shared.accentHex
        )
        let state = StitchActivityAttributes.ContentState(
            progress: 0.02,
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
        } catch {
            liveActivity = nil
        }
    }

    private func updateDynamicIsland(progress: Double, stageText: String, isCompleted: Bool, hasError: Bool) {
        guard let act = liveActivity else { return }
        let now = Date()
        guard now.timeIntervalSince(lastLiveActivityUpdate) >= 0.35 || progress >= 0.99 else { return }
        lastLiveActivityUpdate = now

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
        let dismissAfter = Date().addingTimeInterval(5.0)
        await act.end(.init(state: finalState, staleDate: nil), dismissalPolicy: .after(dismissAfter))
        liveActivity = nil
    }
}
