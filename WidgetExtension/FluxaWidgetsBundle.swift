import WidgetKit
import SwiftUI
import ActivityKit

@main
struct FluxaWidgetsBundle: WidgetBundle {
    var body: some Widget {
        FluxaLiveActivity()
    }
}

struct FluxaLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: FluxaActivityAttributes.self) { context in
            // Pure native iOS Liquid Glass Lock Screen Live Activity
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    Image(systemName: context.attributes.isRender ? "sparkles.tv.fill" : "arrow.down.circle.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(.primary)

                    VStack(alignment: .leading, spacing: 1) {
                        Text(context.attributes.title)
                            .font(.system(size: 14, weight: .semibold, design: .rounded))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Text("Fluxa · \(context.state.statusText)")
                            .font(.system(size: 11.5, weight: .medium, design: .rounded))
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    Text("\(Int((context.state.progress * 100).rounded()))%")
                        .font(.system(size: 15, weight: .bold, design: .monospaced))
                        .foregroundStyle(.primary)
                }

                ProgressView(value: min(max(context.state.progress, 0), 1))
                    .tint(.primary)

                HStack {
                    Text("\(context.state.detailLabel) · \(context.state.speedLabel)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    if !context.state.etaLabel.isEmpty {
                        Text(context.state.etaLabel)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 13)
            .activityBackgroundTint(Color.clear)
            .activitySystemActionForegroundColor(.primary)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    HStack(spacing: 6) {
                        Image(systemName: context.attributes.isRender ? "sparkles" : "arrow.down.circle.fill")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.white)
                        Text(context.attributes.title)
                            .font(.system(size: 13, weight: .semibold, design: .rounded))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                    }
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Text("\(Int((context.state.progress * 100).rounded()))%")
                        .font(.system(size: 13, weight: .bold, design: .monospaced))
                        .foregroundStyle(.white)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(spacing: 6) {
                        ProgressView(value: min(max(context.state.progress, 0), 1))
                            .tint(.white)
                        HStack {
                            Text("\(context.state.detailLabel) · \(context.state.speedLabel)")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.75))
                                .lineLimit(1)
                            Spacer()
                            Text(context.state.etaLabel.isEmpty ? context.state.statusText : context.state.etaLabel)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.75))
                        }
                    }
                    .padding(.top, 4)
                    .padding(.horizontal, 10)
                    .padding(.bottom, 6)
                }
            } compactLeading: {
                Image(systemName: context.attributes.isRender ? "sparkles" : "arrow.down.circle.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
            } compactTrailing: {
                Text("\(Int((context.state.progress * 100).rounded()))%")
                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white)
            } minimal: {
                Image(systemName: context.attributes.isRender ? "sparkles" : "arrow.down")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
            }
        }
    }
}
