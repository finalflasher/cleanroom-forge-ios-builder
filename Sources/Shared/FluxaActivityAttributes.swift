import Foundation
import ActivityKit

public struct FluxaActivityAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable {
        public var progress: Double
        public var speedLabel: String
        public var etaLabel: String
        public var statusText: String
        public var detailLabel: String

        public init(
            progress: Double,
            speedLabel: String,
            etaLabel: String,
            statusText: String,
            detailLabel: String
        ) {
            self.progress = progress
            self.speedLabel = speedLabel
            self.etaLabel = etaLabel
            self.statusText = statusText
            self.detailLabel = detailLabel
        }
    }

    public var jobID: String
    public var title: String
    public var isRender: Bool

    public init(jobID: String, title: String, isRender: Bool) {
        self.jobID = jobID
        self.title = title
        self.isRender = isRender
    }
}
