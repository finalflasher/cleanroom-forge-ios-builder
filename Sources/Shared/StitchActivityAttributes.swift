import Foundation
import ActivityKit

struct StitchActivityAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable {
        var progress: Double
        var stageText: String
        var isCompleted: Bool
        var hasError: Bool
    }

    var frameCount: Int
    var resolutionLabel: String
    var accentHex: String
}
