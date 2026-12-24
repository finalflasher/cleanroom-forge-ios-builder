import Foundation
import ActivityKit

@MainActor
final class LiveActivityManager {
    static let shared = LiveActivityManager()

    private var activity: Activity<KinoNowPlayingAttributes>?
    private var lastUpdateAt: Date = .distantPast

    private init() {}

    func start(
        mediaKey: String,
        title: String,
        subtitle: String,
        qualityLabel: String,
        destinationName: String,
        isCasting: Bool,
        isPlaying: Bool,
        currentTime: Double,
        duration: Double
    ) {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        end()

        let attrs = KinoNowPlayingAttributes(mediaKey: mediaKey, title: title, subtitle: subtitle)
        let state = makeState(
            isPlaying: isPlaying,
            isCasting: isCasting,
            currentTime: currentTime,
            duration: duration,
            destinationName: destinationName,
            qualityLabel: qualityLabel
        )
        do {
            activity = try Activity.request(
                attributes: attrs,
                content: .init(state: state, staleDate: nil),
                pushType: nil
            )
            lastUpdateAt = Date()
        } catch {
            // Live Activities may be disabled in LiveContainer or system settings
        }
    }

    func update(
        isPlaying: Bool,
        isCasting: Bool,
        currentTime: Double,
        duration: Double,
        destinationName: String,
        qualityLabel: String,
        force: Bool = false
    ) {
        guard let activity else { return }
        if !force && Date().timeIntervalSince(lastUpdateAt) < 3.0 { return }
        lastUpdateAt = Date()
        let state = makeState(
            isPlaying: isPlaying,
            isCasting: isCasting,
            currentTime: currentTime,
            duration: duration,
            destinationName: destinationName,
            qualityLabel: qualityLabel
        )
        Task {
            await activity.update(ActivityContent(state: state, staleDate: nil))
        }
    }

    func end() {
        guard let existing = activity else { return }
        activity = nil
        Task {
            await existing.end(nil, dismissalPolicy: .immediate)
        }
    }

    private func makeState(
        isPlaying: Bool,
        isCasting: Bool,
        currentTime: Double,
        duration: Double,
        destinationName: String,
        qualityLabel: String
    ) -> KinoNowPlayingAttributes.ContentState {
        let prog = duration > 1 ? min(max(currentTime / duration, 0), 1) : 0
        let elapsed = MovieTitleFormatter.formatTimeSeconds(currentTime)
        let rem = duration > 1 ? "-\(MovieTitleFormatter.formatTimeSeconds(max(0, duration - currentTime)))" : "--:--"
        return KinoNowPlayingAttributes.ContentState(
            isPlaying: isPlaying,
            isCasting: isCasting,
            progress: prog,
            elapsedLabel: elapsed,
            remainingLabel: rem,
            destinationName: destinationName.isEmpty ? "iPhone" : destinationName,
            qualityLabel: qualityLabel.isEmpty ? "HD" : qualityLabel
        )
    }
}
