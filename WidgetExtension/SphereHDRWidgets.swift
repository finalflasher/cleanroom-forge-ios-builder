import ActivityKit
import WidgetKit
import SwiftUI

private func colorFromHex(_ hex: String) -> Color {
    let cleaned = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
    guard cleaned.count == 6, let val = UInt64(cleaned, radix: 16) else {
        return Color(red: 1.0, green: 0.84, blue: 0.04)
    }
    let r = Double((val >> 16) & 0xFF) / 255.0
    let g = Double((val >> 8) & 0xFF) / 255.0
    let b = Double(val & 0xFF) / 255.0
    return Color(red: r, green: g, blue: b)
}

@main
struct SphereHDRWidgetBundle: WidgetBundle {
    var body: some Widget {
        SphereHDRLiveActivity()
        SphereHDRLockScreenWidget()
    }
}

// MARK: - iOS Lock Screen Quick-Launch Widgets (Circular, Rectangular, Inline)
struct SphereHDRWidgetEntry: TimelineEntry {
    let date: Date
}

struct SphereHDRWidgetProvider: TimelineProvider {
    func placeholder(in context: Context) -> SphereHDRWidgetEntry {
        SphereHDRWidgetEntry(date: Date())
    }

    func getSnapshot(in context: Context, completion: @escaping (SphereHDRWidgetEntry) -> Void) {
        completion(SphereHDRWidgetEntry(date: Date()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<SphereHDRWidgetEntry>) -> Void) {
        let entry = SphereHDRWidgetEntry(date: Date())
        completion(Timeline(entries: [entry], policy: .never))
    }
}

struct SphereHDRLockScreenWidgetView: View {
    @Environment(\.widgetFamily) private var family
    var entry: SphereHDRWidgetEntry

    var body: some View {
        Group {
            switch family {
            case .accessoryCircular:
                ZStack {
                    AccessoryWidgetBackground()
                    VStack(spacing: 1) {
                        Image(systemName: "camera.aperture")
                            .font(.system(size: 20, weight: .semibold))
                        HStack(spacing: 0) {
                            Text("°").opacity(0)
                            Text("360°")
                        }
                        .font(.system(size: 9, weight: .heavy, design: .monospaced))
                    }
                }
            case .accessoryRectangular:
                HStack(spacing: 10) {
                    ZStack {
                        Circle()
                            .fill(.white.opacity(0.16))
                            .frame(width: 34, height: 34)
                        Image(systemName: "camera.aperture")
                            .font(.system(size: 18, weight: .semibold))
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text("SphereHDR")
                            .font(.headline.weight(.bold))
                            .lineLimit(1)
                        Text("360° EDR Camera")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 4)
            case .accessoryInline:
                Label("SphereHDR 360°", systemImage: "camera.aperture")
            default:
                ZStack {
                    Color.black
                    VStack(spacing: 6) {
                        Image(systemName: "camera.aperture")
                            .font(.system(size: 28, weight: .semibold))
                            .foregroundStyle(Color(red: 1.0, green: 0.84, blue: 0.04))
                        Text("SphereHDR")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.white)
                    }
                }
            }
        }
        .containerBackground(.clear, for: .widget)
        .widgetURL(URL(string: "spherehdr://capture"))
    }
}

struct SphereHDRLockScreenWidget: Widget {
    let kind: String = "SphereHDRLockScreenWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: SphereHDRWidgetProvider()) { entry in
            SphereHDRLockScreenWidgetView(entry: entry)
        }
        .configurationDisplayName("SphereHDR Camera")
        .description("Quick-launch 360° EDR PhotoSphere camera right from your Lock Screen.")
        .supportedFamilies([.accessoryCircular, .accessoryRectangular, .accessoryInline])
    }
}

/// Properly inset Apple Timer-style circular progress ring for Dynamic Island (zero edge clipping).
private struct TimerStyleRing: View {
    let progress: Double
    let isCompleted: Bool
    let hasError: Bool
    let isPaused: Bool
    let accent: Color
    let size: CGFloat
    var strokeWidth: CGFloat = 2.0

    var body: some View {
        let clamped = max(0.04, min(1.0, progress))
        let ringColor: Color = hasError ? .red : (isPaused ? Color(red: 1.0, green: 0.68, blue: 0.08) : accent)
        let insetAmount = strokeWidth / 2.0 + 0.5

        ZStack {
            Circle()
                .inset(by: insetAmount)
                .stroke(ringColor.opacity(0.28), lineWidth: strokeWidth)

            Circle()
                .inset(by: insetAmount)
                .trim(from: 0, to: isCompleted ? 1.0 : clamped)
                .stroke(
                    ringColor,
                    style: StrokeStyle(lineWidth: strokeWidth, lineCap: .round)
                )
                .rotationEffect(.degrees(-90))

            if isCompleted {
                Image(systemName: hasError ? "exclamationmark" : "checkmark")
                    .font(.system(size: size * 0.40, weight: .black))
                    .foregroundStyle(ringColor)
            } else if isPaused {
                Image(systemName: "pause.fill")
                    .font(.system(size: size * 0.36, weight: .bold))
                    .foregroundStyle(ringColor)
            }
        }
        .frame(width: size, height: size)
    }
}

struct SphereHDRLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: StitchActivityAttributes.self) { context in
            let accent = colorFromHex(context.attributes.accentHex)
            let pct = Int(max(0, min(100, round(context.state.progress * 100))))
            let statusColor: Color = context.state.hasError
                ? .red
                : (context.state.isPaused ? Color(red: 1.0, green: 0.68, blue: 0.08) : accent)

            // Lock Screen Compact Banner
            HStack(spacing: 12) {
                Image(systemName: "camera.aperture")
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(statusColor)

                VStack(alignment: .leading, spacing: 2) {
                    let titleText: String = {
                        if context.state.isCompleted {
                            return context.state.hasError ? "SphereHDR Failed" : "PhotoSphere Ready"
                        }
                        if context.state.isPaused {
                            return "Stitching Paused · Tap to Resume"
                        }
                        if context.state.queuedCount > 0 {
                            return "SphereHDR Stitching (+\(context.state.queuedCount) queued)"
                        }
                        return "SphereHDR Stitching"
                    }()

                    Text(titleText)
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.white)
                    Text(context.state.stageText)
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.75))
                        .lineLimit(1)
                }

                Spacer()

                TimerStyleRing(
                    progress: context.state.progress,
                    isCompleted: context.state.isCompleted,
                    hasError: context.state.hasError,
                    isPaused: context.state.isPaused,
                    accent: accent,
                    size: 26,
                    strokeWidth: 2.4
                )

                Text(context.state.isCompleted ? (context.state.hasError ? "ERR" : "100%") : (context.state.isPaused ? "WAIT" : "\(pct)%"))
                    .font(.system(size: 13, weight: .bold, design: .monospaced))
                    .foregroundStyle(statusColor)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .activityBackgroundTint(Color.clear)
            .activitySystemActionForegroundColor(statusColor)
            .widgetURL(URL(string: "spherehdr://resume"))
        } dynamicIsland: { context in
            let accent = colorFromHex(context.attributes.accentHex)
            let pct = Int(max(0, min(100, round(context.state.progress * 100))))
            let statusColor: Color = context.state.hasError
                ? .red
                : (context.state.isPaused ? Color(red: 1.0, green: 0.68, blue: 0.08) : accent)

            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    HStack(spacing: 6) {
                        Image(systemName: "camera.aperture")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(statusColor)
                        Text("SphereHDR")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.white)
                    }
                    .padding(.leading, 4)
                }

                DynamicIslandExpandedRegion(.trailing) {
                    HStack(spacing: 6) {
                        Text(context.state.isCompleted ? (context.state.hasError ? "ERR" : "DONE") : (context.state.isPaused ? "PAUSED" : "\(pct)%"))
                            .font(.system(size: 12, weight: .bold, design: .monospaced))
                            .foregroundStyle(statusColor)
                        TimerStyleRing(
                            progress: context.state.progress,
                            isCompleted: context.state.isCompleted,
                            hasError: context.state.hasError,
                            isPaused: context.state.isPaused,
                            accent: accent,
                            size: 18,
                            strokeWidth: 2.0
                        )
                    }
                    .padding(.trailing, 4)
                }

                DynamicIslandExpandedRegion(.bottom) {
                    HStack {
                        Text(context.state.stageText)
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.82))
                            .lineLimit(1)
                        Spacer()
                        let queueSuffix = context.state.queuedCount > 0 ? " · +\(context.state.queuedCount)Q" : ""
                        Text("\(context.attributes.frameCount)f · \(context.attributes.resolutionLabel)\(queueSuffix)")
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.55))
                    }
                    .padding(.horizontal, 6)
                    .padding(.top, 2)
                }
            } compactLeading: {
                Image(systemName: "camera.aperture")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(statusColor)
                    .frame(width: 18, height: 18)
                    .padding(.leading, 1)
            } compactTrailing: {
                TimerStyleRing(
                    progress: context.state.progress,
                    isCompleted: context.state.isCompleted,
                    hasError: context.state.hasError,
                    isPaused: context.state.isPaused,
                    accent: accent,
                    size: 16,
                    strokeWidth: 2.0
                )
                .padding(.trailing, 1)
            } minimal: {
                TimerStyleRing(
                    progress: context.state.progress,
                    isCompleted: context.state.isCompleted,
                    hasError: context.state.hasError,
                    isPaused: context.state.isPaused,
                    accent: accent,
                    size: 15,
                    strokeWidth: 1.9
                )
            }
            .keylineTint(statusColor)
            .widgetURL(URL(string: "spherehdr://resume"))
        }
    }
}
