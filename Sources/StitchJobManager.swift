import Foundation
import SwiftUI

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

/// Manages non-blocking / minimizable background stitching jobs so the camera stays immediately usable!
@MainActor
final class StitchJobManager: ObservableObject {
    static let shared = StitchJobManager()

    @Published var currentJob: StitchJob?
    @Published var completedResultToOpen: StitchedResult?

    private init() {}

    func enqueue(
        shots: [CapturedShot],
        captureMode: CaptureMode,
        hdrMode: HDRMode,
        resolution: OutputResolution,
        saveRaw: Bool,
        startMinimized: Bool,
        onComplete: ((StitchedResult) -> Void)? = nil
    ) {
        let job = StitchJob(
            frameCount: shots.count,
            resolutionLabel: "\(resolution.width)×\(resolution.height)",
            progress: 0.02,
            stageText: saveRaw ? "Saving raw EDR frames…" : "Starting OpenCV AutoStitch…",
            isMinimized: startMinimized
        )
        let jobID = job.id
        currentJob = job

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
                    }
                }
            }

            guard self.currentJob?.id == jobID else { return }

            if let res = res {
                let wasMinimized = self.currentJob?.isMinimized ?? true
                self.currentJob?.progress = 1.0
                self.currentJob?.isCompleted = true
                self.currentJob?.result = res
                self.currentJob?.stageText = res.diagnosticSummary
                onComplete?(res)

                // If user kept foreground modal open, auto-open viewer; if minimized, keep floating "Ready" pill!
                if !wasMinimized {
                    self.currentJob = nil
                    self.completedResultToOpen = res
                }
            } else {
                self.currentJob?.isCompleted = true
                self.currentJob?.errorMessage = SphereStitcher.lastErrorMessage ?? "Stitching failed."
                self.currentJob?.stageText = self.currentJob?.errorMessage ?? "Stitching failed."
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
}
