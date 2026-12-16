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
                        Text("360°")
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

/// Ultra-compact Apple Timer-style circular progress ring for Dynamic Island trailing/minimal wings.
private struct TimerStyleRing: View {
    let progress: Double
    let isCompleted: Bool
    let hasError: Bool
    let accent: Color
    let size: CGFloat

    var body: some View {
        let clamped = max(0.03, min(1.0, progress))
        ZStack {
            Circle()
                .stroke((hasError ? Color.red : accent).opacity(0.28), lineWidth: 2.4)

            Circle()
                .trim(from: 0, to: isCompleted ? 1.0 : clamped)
                .stroke(
                    hasError ? Color.red : accent,
                    style: StrokeStyle(lineWidth: 2.4, lineCap: .round)
                )
                .rotationEffect(.degrees(-90))

            if isCompleted {
                Image(systemName: hasError ? "exclamationmark" : "checkmark")
                    .font(.system(size: size * 0.44, weight: .black))
                    .foregroundStyle(hasError ? .red : accent)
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

            // Lock Screen Compact Banner
            HStack(spacing: 12) {
                Image(systemName: "camera.aperture")
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(context.state.hasError ? .red : accent)

                VStack(alignment: .leading, spacing: 2) {
                    Text(context.state.isCompleted ? (context.state.hasError ? "SphereHDR Failed" : "PhotoSphere Ready") : "SphereHDR Stitching")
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
                    accent: accent,
                    size: 26
                )

                Text(context.state.isCompleted ? (context.state.hasError ? "ERR" : "100%") : "\(pct)%")
                    .font(.system(size: 13, weight: .bold, design: .monospaced))
                    .foregroundStyle(context.state.hasError ? .red : accent)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .activityBackgroundTint(Color(red: 0.05, green: 0.06, blue: 0.09))
            .activitySystemActionForegroundColor(accent)
        } dynamicIsland: { context in
            let accent = colorFromHex(context.attributes.accentHex)
            let pct = Int(max(0, min(100, round(context.state.progress * 100))))

            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    HStack(spacing: 6) {
                        Image(systemName: "camera.aperture")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(context.state.hasError ? .red : accent)
                        Text("SphereHDR")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.white)
                    }
                    .padding(.leading, 4)
                }

                DynamicIslandExpandedRegion(.trailing) {
                    HStack(spacing: 6) {
                        Text(context.state.isCompleted ? (context.state.hasError ? "ERR" : "DONE") : "\(pct)%")
                            .font(.system(size: 13, weight: .bold, design: .monospaced))
                            .foregroundStyle(context.state.hasError ? .red : accent)
                        TimerStyleRing(
                            progress: context.state.progress,
                            isCompleted: context.state.isCompleted,
                            hasError: context.state.hasError,
                            accent: accent,
                            size: 18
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
                        Text("\(context.attributes.frameCount)f · \(context.attributes.resolutionLabel)")
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.55))
                    }
                    .padding(.horizontal, 6)
                    .padding(.top, 2)
                }
            } compactLeading: {
                // Crisp camera aperture icon on Dynamic Island left wing
                Image(systemName: "camera.aperture")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(context.state.hasError ? .red : accent)
            } compactTrailing: {
                // Ultra-compact Apple Timer-style circular progress ring
                TimerStyleRing(
                    progress: context.state.progress,
                    isCompleted: context.state.isCompleted,
                    hasError: context.state.hasError,
                    accent: accent,
                    size: 16
                )
            } minimal: {
                TimerStyleRing(
                    progress: context.state.progress,
                    isCompleted: context.state.isCompleted,
                    hasError: context.state.hasError,
                    accent: accent,
                    size: 15
                )
            }
            .keylineTint(accent)
        }
    }
}
