import SwiftUI

struct StitchQueueSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var jobManager = StitchJobManager.shared
    @ObservedObject private var settings = AppSettings.shared

    private let warnAmber = Color(red: 1.0, green: 0.68, blue: 0.08)
    private var tScale: CGFloat { CGFloat(max(0.8, min(1.4, settings.uiTextScale))) }
    private var uScale: CGFloat { CGFloat(max(0.8, min(1.3, settings.uiScale))) }

    private var waitingItems: [StitchQueueSummary] {
        jobManager.queueStack.filter { !$0.isActive }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.opacity(0.50).ignoresSafeArea()

                ScrollView {
                    VStack(alignment: .leading, spacing: 20 * uScale) {
                        activeJobSection
                        waitingQueueSection
                        completedSection
                    }
                    .padding(16 * uScale)
                }
            }
            .navigationTitle("Stitch Queue")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.ultraThinMaterial, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Text("Stitch Queue")
                        .font(.system(size: 16.5 * tScale, weight: .semibold, design: settings.fontStyle.design))
                        .foregroundStyle(settings.primaryText)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .font(.system(size: 13.5 * tScale, weight: .semibold))
                        .foregroundStyle(settings.accentColor)
                }
            }
        }
        .tint(settings.accentColor)
        .preferredColorScheme(settings.preferredColorScheme)
        .fontDesign(settings.fontStyle.design)
    }

    // MARK: - Active / Current Job Card
    @ViewBuilder
    private var activeJobSection: some View {
        VStack(alignment: .leading, spacing: 8 * uScale) {
            HStack {
                Text("Active Process")
                    .font(.system(size: 12 * tScale, weight: .semibold))
                    .foregroundStyle(settings.secondaryText)
                Spacer()
                if !jobManager.queueStack.isEmpty {
                    Text("\(jobManager.queueStack.count) in queue")
                        .font(.system(size: 11 * tScale, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(settings.accentForeground)
                        .padding(.horizontal, 9 * uScale)
                        .padding(.vertical, 3 * uScale)
                        .background(settings.accentColor, in: Capsule())
                }
            }
            .padding(.horizontal, 4)

            if let job = jobManager.currentJob, !job.isCompleted {
                VStack(alignment: .leading, spacing: 12 * uScale) {
                    HStack(spacing: 10 * uScale) {
                        if job.isPaused {
                            Image(systemName: "pause.circle.fill")
                                .font(.system(size: 18 * uScale, weight: .semibold))
                                .foregroundStyle(warnAmber)
                        } else {
                            ProgressView()
                                .tint(settings.accentColor)
                        }

                        VStack(alignment: .leading, spacing: 2) {
                            Text(job.isPaused ? "Paused" : "Stitching PhotoSphere")
                                .font(.system(size: 13.5 * tScale, weight: .semibold))
                                .foregroundStyle(job.isPaused ? warnAmber : settings.primaryText)
                            Text("\(job.frameCount) frames · \(job.resolutionLabel)")
                                .font(.system(size: 11.5 * tScale, weight: .medium))
                                .monospacedDigit()
                                .foregroundStyle(settings.secondaryText)
                        }

                        Spacer()

                        Text("\(Int(job.progress * 100))%")
                            .font(.system(size: 14 * tScale, weight: .bold))
                            .monospacedDigit()
                            .foregroundStyle(job.isPaused ? warnAmber : settings.accentColor)
                    }

                    ProgressView(value: job.progress)
                        .progressViewStyle(.linear)
                        .tint(job.isPaused ? warnAmber : settings.accentColor)

                    Text(job.stageText)
                        .font(.system(size: 11.5 * tScale, weight: .medium))
                        .foregroundStyle(settings.secondaryText)

                    HStack(spacing: 10 * uScale) {
                        if job.isPaused {
                            Button {
                                jobManager.forceResumeNow()
                            } label: {
                                Label("Resume", systemImage: "play.fill")
                                    .font(.system(size: 12 * tScale, weight: .semibold))
                                    .foregroundStyle(settings.accentForeground)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 9 * uScale)
                                    .background(settings.accentColor, in: RoundedRectangle(cornerRadius: 11 * uScale, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }

                        Button {
                            jobManager.removeQueuedItem(id: job.id)
                        } label: {
                            Label("Cancel", systemImage: "xmark.circle")
                                .font(.system(size: 12 * tScale, weight: .semibold))
                                .foregroundStyle(.red)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 9 * uScale)
                                .background(Color.red.opacity(0.12), in: RoundedRectangle(cornerRadius: 11 * uScale, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(14 * uScale)
                .smokedGlassBackground(RoundedRectangle(cornerRadius: 18 * uScale, style: .continuous), darkness: 0.44)
                .overlay(RoundedRectangle(cornerRadius: 18 * uScale, style: .continuous).stroke(Color.white.opacity(0.14), lineWidth: 0.5))
            } else {
                HStack(spacing: 10 * uScale) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 17 * uScale))
                        .foregroundStyle(settings.accentColor)
                    Text("No active process")
                        .font(.system(size: 13 * tScale, weight: .medium))
                        .foregroundStyle(settings.secondaryText)
                    Spacer()
                    if !jobManager.queueStack.isEmpty {
                        Button("Resume") {
                            jobManager.forceResumeNow()
                        }
                        .font(.system(size: 11.5 * tScale, weight: .semibold))
                        .foregroundStyle(settings.accentForeground)
                        .padding(.horizontal, 11 * uScale)
                        .padding(.vertical, 6 * uScale)
                        .background(settings.accentColor, in: Capsule())
                    }
                }
                .padding(14 * uScale)
                .smokedGlassBackground(RoundedRectangle(cornerRadius: 18 * uScale, style: .continuous), darkness: 0.44)
                .overlay(RoundedRectangle(cornerRadius: 18 * uScale, style: .continuous).stroke(Color.white.opacity(0.14), lineWidth: 0.5))
            }
        }
    }

    // MARK: - Waiting Sequential Queue
    private var waitingQueueSection: some View {
        VStack(alignment: .leading, spacing: 8 * uScale) {
            Text("Up Next")
                .font(.system(size: 12 * tScale, weight: .semibold))
                .foregroundStyle(settings.secondaryText)
                .padding(.horizontal, 4)

            if waitingItems.isEmpty {
                Text("New captures queue here automatically.")
                    .font(.system(size: 12 * tScale, weight: .regular))
                    .foregroundStyle(settings.secondaryText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14 * uScale)
                    .smokedGlassBackground(RoundedRectangle(cornerRadius: 18 * uScale, style: .continuous), darkness: 0.44)
                    .overlay(RoundedRectangle(cornerRadius: 18 * uScale, style: .continuous).stroke(Color.white.opacity(0.14), lineWidth: 0.5))
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(waitingItems.enumerated()), id: \.element.id) { idx, item in
                        HStack(spacing: 12 * uScale) {
                            Text("#\(idx + 2)")
                                .font(.system(size: 11.5 * tScale, weight: .bold))
                                .monospacedDigit()
                                .foregroundStyle(settings.accentForeground)
                                .frame(width: 28 * uScale, height: 28 * uScale)
                                .background(settings.accentColor.opacity(0.9), in: Circle())

                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(item.captureModeRaw) · \(item.resolutionRaw)")
                                    .font(.system(size: 13.5 * tScale, weight: .semibold))
                                    .foregroundStyle(settings.primaryText)
                                Text("\(item.frameCount) frames · \(item.createdAt.formatted(date: .omitted, time: .shortened))")
                                    .font(.system(size: 11.5 * tScale, weight: .regular))
                                    .monospacedDigit()
                                    .foregroundStyle(settings.secondaryText)
                            }

                            Spacer()

                            Button {
                                jobManager.removeQueuedItem(id: item.id)
                            } label: {
                                Image(systemName: "trash")
                                    .font(.system(size: 12.5 * tScale, weight: .semibold))
                                    .foregroundStyle(.red.opacity(0.9))
                                    .padding(8 * uScale)
                                    .background(Color.red.opacity(0.12), in: Circle())
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(13 * uScale)

                        if idx < waitingItems.count - 1 {
                            Divider().overlay(settings.dividerColor)
                        }
                    }
                }
                .smokedGlassBackground(RoundedRectangle(cornerRadius: 18 * uScale, style: .continuous), darkness: 0.44)
                .overlay(RoundedRectangle(cornerRadius: 18 * uScale, style: .continuous).stroke(Color.white.opacity(0.14), lineWidth: 0.5))
            }
        }
    }

    // MARK: - Completed This Session
    @ViewBuilder
    private var completedSection: some View {
        if !jobManager.completedHistory.isEmpty {
            VStack(alignment: .leading, spacing: 8 * uScale) {
                Text("Completed")
                    .font(.system(size: 12 * tScale, weight: .semibold))
                    .foregroundStyle(settings.secondaryText)
                    .padding(.horizontal, 4)

                VStack(spacing: 0) {
                    ForEach(Array(jobManager.completedHistory.enumerated()), id: \.element.id) { idx, entry in
                        HStack(spacing: 12 * uScale) {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 17 * uScale))
                                .foregroundStyle(settings.accentColor)

                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(entry.resolutionLabel) · \(entry.frameCount) frames")
                                    .font(.system(size: 13.5 * tScale, weight: .semibold))
                                    .foregroundStyle(settings.primaryText)
                                Text(entry.summary)
                                    .font(.system(size: 11.5 * tScale, weight: .regular))
                                    .foregroundStyle(settings.secondaryText)
                                    .lineLimit(1)
                            }

                            Spacer()

                            Button("View") {
                                dismiss()
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                                    jobManager.openCompletedEntry(entry)
                                }
                            }
                            .font(.system(size: 11.5 * tScale, weight: .semibold))
                            .foregroundStyle(settings.accentForeground)
                            .padding(.horizontal, 11 * uScale)
                            .padding(.vertical, 6 * uScale)
                            .background(settings.accentColor, in: Capsule())
                        }
                        .padding(13 * uScale)

                        if idx < jobManager.completedHistory.count - 1 {
                            Divider().overlay(settings.dividerColor)
                        }
                    }
                }
                .smokedGlassBackground(RoundedRectangle(cornerRadius: 18 * uScale, style: .continuous), darkness: 0.44)
                .overlay(RoundedRectangle(cornerRadius: 18 * uScale, style: .continuous).stroke(Color.white.opacity(0.14), lineWidth: 0.5))
            }
        }
    }
}
