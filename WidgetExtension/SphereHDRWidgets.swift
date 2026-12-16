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
    }
}

struct SphereHDRLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: StitchActivityAttributes.self) { context in
            let accent = colorFromHex(context.attributes.accentHex)
            let pct = Int(max(0, min(100, round(context.state.progress * 100))))

            // Lock Screen & Notification Banner View
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: context.state.hasError ? "exclamationmark.triangle.fill" : (context.state.isCompleted ? "checkmark.circle.fill" : "globe.americas.fill"))
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(context.state.hasError ? .red : accent)

                    VStack(alignment: .leading, spacing: 1) {
                        Text(context.state.isCompleted ? (context.state.hasError ? "SphereHDR Failed" : "PhotoSphere Ready") : "SphereHDR Stitching")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.white)
                        Text("\(context.attributes.frameCount) frames · \(context.attributes.resolutionLabel)")
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.65))
                    }

                    Spacer()

                    Text(context.state.isCompleted ? (context.state.hasError ? "ERR" : "100%") : "\(pct)%")
                        .font(.system(size: 15, weight: .bold, design: .monospaced))
                        .foregroundStyle(context.state.hasError ? .red : accent)
                }

                ProgressView(value: max(0.0, min(1.0, context.state.progress)))
                    .progressViewStyle(.linear)
                    .tint(context.state.hasError ? .red : accent)

                Text(context.state.stageText)
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.75))
                    .lineLimit(1)
            }
            .padding(14)
            .activityBackgroundTint(Color(red: 0.06, green: 0.07, blue: 0.10))
            .activitySystemActionForegroundColor(accent)
        } dynamicIsland: { context in
            let accent = colorFromHex(context.attributes.accentHex)
            let pct = Int(max(0, min(100, round(context.state.progress * 100))))

            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    HStack(spacing: 6) {
                        Image(systemName: context.state.hasError ? "exclamationmark.triangle.fill" : (context.state.isCompleted ? "checkmark.circle.fill" : "globe.americas.fill"))
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(context.state.hasError ? .red : accent)
                        Text("SphereHDR")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.white)
                    }
                    .padding(.leading, 4)
                }

                DynamicIslandExpandedRegion(.trailing) {
                    Text(context.state.isCompleted ? (context.state.hasError ? "ERR" : "DONE") : "\(pct)%")
                        .font(.system(size: 14, weight: .bold, design: .monospaced))
                        .foregroundStyle(context.state.hasError ? .red : accent)
                        .padding(.trailing, 4)
                }

                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 6) {
                        ProgressView(value: max(0.0, min(1.0, context.state.progress)))
                            .progressViewStyle(.linear)
                            .tint(context.state.hasError ? .red : accent)

                        HStack {
                            Text(context.state.stageText)
                                .font(.caption2)
                                .foregroundStyle(.white.opacity(0.8))
                                .lineLimit(1)
                            Spacer()
                            Text("\(context.attributes.frameCount)f · \(context.attributes.resolutionLabel)")
                                .font(.system(size: 10, weight: .medium, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.55))
                        }
                    }
                    .padding(.horizontal, 4)
                    .padding(.top, 2)
                }
            } compactLeading: {
                Image(systemName: context.state.hasError ? "exclamationmark.triangle.fill" : (context.state.isCompleted ? "checkmark.circle.fill" : "globe.americas.fill"))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(context.state.hasError ? .red : accent)
            } compactTrailing: {
                Text(context.state.isCompleted ? (context.state.hasError ? "!" : "✓") : "\(pct)%")
                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                    .foregroundStyle(context.state.hasError ? .red : accent)
            } minimal: {
                if context.state.isCompleted {
                    Image(systemName: context.state.hasError ? "xmark" : "checkmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(context.state.hasError ? .red : accent)
                } else {
                    Gauge(value: max(0.02, min(1.0, context.state.progress))) {
                        EmptyView()
                    }
                    .gaugeStyle(.accessoryCircularCapacity)
                    .tint(accent)
                }
            }
            .keylineTint(accent)
        }
    }
}
