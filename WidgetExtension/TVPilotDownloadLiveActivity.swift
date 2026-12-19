import SwiftUI
import WidgetKit
import ActivityKit

@main
struct TVPilotWidgetBundle: WidgetBundle {
    var body: some Widget {
        TVPilotDownloadLiveActivity()
    }
}

struct TVPilotDownloadLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: DownloadActivityAttributes.self) { context in
            lockScreenBanner(context: context)
                .activityBackgroundTint(Color.clear)
                .activitySystemActionForegroundColor(.primary)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    HStack(spacing: 6) {
                        Image(systemName: context.state.isCompleted ? "checkmark.circle.fill" : "arrow.down.circle.fill")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(context.state.isCompleted ? .green : .white)
                        Text(context.attributes.modelName)
                            .font(.system(size: 13, weight: .semibold, design: .rounded))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                    }
                    .padding(.leading, 4)
                }

                DynamicIslandExpandedRegion(.trailing) {
                    Text(context.state.isCompleted ? "100%" : "\(Int((context.state.progress * 100).rounded()))%")
                        .font(.system(size: 14, weight: .bold, design: .monospaced))
                        .foregroundStyle(context.state.isCompleted ? .green : .white)
                        .padding(.trailing, 4)
                }

                DynamicIslandExpandedRegion(.bottom) {
                    VStack(spacing: 6) {
                        ProgressView(value: min(1.0, max(0.0, context.state.progress)))
                            .tint(context.state.isCompleted ? .green : .white)

                        HStack {
                            Text(context.state.isCompleted
                                 ? "Saved offline · \(context.attributes.totalSizeLabel)"
                                 : "\(context.state.activeStreams) streams · \(context.state.speedLabel)")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.75))
                                .lineLimit(1)
                            Spacer()
                            Text(context.state.isCompleted ? "Ready" : (context.state.etaLabel.isEmpty ? context.state.statusText : context.state.etaLabel))
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.65))
                                .lineLimit(1)
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.top, 2)
                }
            } compactLeading: {
                Image(systemName: context.state.isCompleted ? "checkmark.circle.fill" : "arrow.down.circle.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(context.state.isCompleted ? .green : .white)
            } compactTrailing: {
                Text(context.state.isCompleted ? "Done" : "\(Int((context.state.progress * 100).rounded()))%")
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundStyle(context.state.isCompleted ? .green : .white)
            } minimal: {
                if context.state.isCompleted {
                    Image(systemName: "checkmark")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.green)
                } else {
                    Gauge(value: min(1.0, max(0.0, context.state.progress))) {
                        EmptyView()
                    }
                    .gaugeStyle(.accessoryCircularCapacity)
                    .tint(.white)
                }
            }
            .keylineTint(Color.white.opacity(0.35))
        }
    }

    @ViewBuilder
    private func lockScreenBanner(context: ActivityViewContext<DownloadActivityAttributes>) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: context.state.isCompleted ? "checkmark.circle.fill" : "arrow.down.circle.fill")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(context.state.isCompleted ? AnyShapeStyle(.green) : AnyShapeStyle(.primary))

                VStack(alignment: .leading, spacing: 1) {
                    Text(context.attributes.modelName)
                        .font(.system(size: 14, weight: .semibold, design: .rounded))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text("TVPilot · \(context.state.statusText)")
                        .font(.system(size: 11, weight: .medium, design: .rounded))
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Text(context.state.isCompleted ? "100%" : "\(Int((context.state.progress * 100).rounded()))%")
                    .font(.system(size: 15, weight: .bold, design: .monospaced))
                    .foregroundStyle(context.state.isCompleted ? AnyShapeStyle(.green) : AnyShapeStyle(.primary))
            }

            ProgressView(value: min(1.0, max(0.0, context.state.progress)))
                .tint(context.state.isCompleted ? .green : .primary)

            HStack {
                Text(context.state.isCompleted
                     ? "Saved offline · \(context.attributes.totalSizeLabel)"
                     : "\(context.state.activeStreams) streams · \(context.state.speedLabel)")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(context.state.isCompleted ? "Ready" : (context.state.etaLabel.isEmpty ? context.attributes.totalSizeLabel : context.state.etaLabel))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }
}
