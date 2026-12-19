import Foundation
import ActivityKit

struct DownloadActivityAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable {
        var progress: Double
        var speedLabel: String
        var etaLabel: String
        var activeStreams: Int
        var statusText: String
        var isCompleted: Bool
    }

    var modelID: String
    var modelName: String
    var totalSizeLabel: String
}
