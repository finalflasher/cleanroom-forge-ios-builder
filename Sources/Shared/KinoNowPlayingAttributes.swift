import Foundation
import ActivityKit

struct KinoNowPlayingAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable {
        var isPlaying: Bool
        var isCasting: Bool
        var progress: Double
        var elapsedLabel: String
        var remainingLabel: String
        var destinationName: String
        var qualityLabel: String
    }

    var mediaKey: String
    var title: String
    var subtitle: String
}
