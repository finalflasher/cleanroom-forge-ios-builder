import SwiftUI
import WidgetKit
import ActivityKit

@main
struct KinoWidgetBundle: WidgetBundle {
    var body: some Widget {
        KinoNowPlayingLiveActivity()
    }
}

struct KinoNowPlayingLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: KinoNowPlayingAttributes.self) { context in
            lockScreenFrostedBanner(context: context)
                .fontDesign(.rounded)
                .widgetURL(URL(string: "kino://player"))
                .activityBackgroundTint(Color.black.opacity(0.32))
                .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    HStack(spacing: 8) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(context.state.isCasting ? Color.green.opacity(0.20) : Color.white.opacity(0.12))
                                .frame(width: 30, height: 30)
                            Image(systemName: context.state.isCasting ? "tv.fill" : "play.tv.fill")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(context.state.isCasting ? .green : .white)
                        }
                        VStack(alignment: .leading, spacing: 1) {
                            Text(context.attributes.title)
                                .font(.system(size: 13, weight: .bold, design: .rounded))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            Text(context.state.isCasting ? "Casting · \(context.state.destinationName)" : context.attributes.subtitle)
                                .font(.system(size: 10.5, weight: .medium, design: .rounded))
                                .foregroundStyle(context.state.isCasting ? .green : .white.opacity(0.66))
                                .lineLimit(1)
                        }
                    }
                    .padding(.leading, 4)
                }

                DynamicIslandExpandedRegion(.trailing) {
                    HStack(spacing: 5) {
                        Text(context.state.qualityLabel)
                            .font(.system(size: 9.5, weight: .bold, design: .rounded))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(.white.opacity(0.14), in: Capsule())

                        Image(systemName: context.state.isPlaying ? "waveform" : "pause.fill")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(context.state.isPlaying ? (context.state.isCasting ? .green : .white) : .white.opacity(0.55))
                    }
                    .padding(.trailing, 4)
                }

                DynamicIslandExpandedRegion(.bottom) {
                    VStack(spacing: 6) {
                        ProgressView(value: min(1.0, max(0.0, context.state.progress)))
                            .tint(context.state.isCasting ? .green : .white)

                        HStack {
                            Text(context.state.elapsedLabel)
                                .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(.white.opacity(0.76))
                            Spacer()
                            HStack(spacing: 4) {
                                Image(systemName: "lock.shield.fill")
                                    .font(.system(size: 9))
                                    .foregroundStyle(.green)
                                Text(context.state.isPlaying ? "Playing" : "Paused")
                                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                                    .foregroundStyle(.white.opacity(0.7))
                            }
                            Spacer()
                            Text(context.state.remainingLabel)
                                .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(.white.opacity(0.76))
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.top, 2)
                }
            } compactLeading: {
                Image(systemName: context.state.isCasting ? "tv.fill" : "play.tv.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(context.state.isCasting ? .green : .white)
            } compactTrailing: {
                Text(context.state.isPlaying ? context.state.remainingLabel : "Paused")
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(context.state.isCasting ? .green : .white)
            } minimal: {
                Gauge(value: min(1.0, max(0.0, context.state.progress))) {
                    Image(systemName: context.state.isCasting ? "tv.fill" : "play.fill")
                        .font(.system(size: 8))
                }
                .gaugeStyle(.accessoryCircularCapacity)
                .tint(context.state.isCasting ? .green : .white)
            }
            .keylineTint(context.state.isCasting ? Color.green.opacity(0.45) : Color.white.opacity(0.25))
            .widgetURL(URL(string: "kino://player"))
        }
    }

    @ViewBuilder
    private func lockScreenFrostedBanner(context: ActivityViewContext<KinoNowPlayingAttributes>) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(context.state.isCasting ? Color.green.opacity(0.20) : Color.white.opacity(0.12))
                        .frame(width: 38, height: 38)
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.5)
                        )
                    Image(systemName: context.state.isCasting ? "tv.fill" : "play.tv.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(context.state.isCasting ? AnyShapeStyle(.green) : AnyShapeStyle(.white))
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(context.attributes.title)
                        .font(.system(size: 15, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                        .lineLimit(1)

                    Text(context.state.isCasting ? "Casting to \(context.state.destinationName)" : "Cinemon · \(context.attributes.subtitle)")
                        .font(.system(size: 11.5, weight: .medium, design: .rounded))
                        .foregroundStyle(context.state.isCasting ? AnyShapeStyle(.green) : AnyShapeStyle(.white.opacity(0.68)))
                        .lineLimit(1)
                }

                Spacer()

                VStack(alignment: .trailing, spacing: 3) {
                    Text(context.state.qualityLabel)
                        .font(.system(size: 10, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(Color.white.opacity(0.12), in: Capsule())

                    Text(context.state.isPlaying ? "PLAYING" : "PAUSED")
                        .font(.system(size: 9, weight: .bold, design: .rounded))
                        .foregroundStyle(context.state.isPlaying ? AnyShapeStyle(.green) : AnyShapeStyle(.white.opacity(0.6)))
                }
            }

            ProgressView(value: min(1.0, max(0.0, context.state.progress)))
                .tint(context.state.isCasting ? .green : .white)

            HStack {
                Text(context.state.elapsedLabel)
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.7))
                Spacer()
                Label("Screen-Off Active", systemImage: "lock.shield.fill")
                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white.opacity(0.65))
                Spacer()
                Text(context.state.remainingLabel)
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.7))
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }
}
