import SwiftUI

struct StitchQueueSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var jobManager = StitchJobManager.shared
    @ObservedObject private var settings = AppSettings.shared

    private let warnAmber = Color(red: 1.0, green: 0.68, blue: 0.08)

    private var waitingItems: [StitchQueueSummary] {
        jobManager.queueStack.filter { !$0.isActive }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                settings.surfaceBackground.ignoresSafeArea()

                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        activeJobSection
                        waitingQueueSection
                        completedSection
                    }
                    .padding(16)
                }
            }
            .navigationTitle("Stitch Queue")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .fontWeight(.semibold)
                        .foregroundStyle(settings.accentColor)
                }
            }
        }
        .tint(settings.accentColor)
        .preferredColorScheme(.dark)
    }

    // MARK: - Active / Current Job Card
    @ViewBuilder
    private var activeJobSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("ACTIVE PROCESS")
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundStyle(settings.secondaryText)
                Spacer()
                if !jobManager.queueStack.isEmpty {
                    Text("\(jobManager.queueStack.count) IN QUEUE")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(settings.accentForeground)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(settings.accentColor, in: Capsule())
                }
            }
            .padding(.horizontal, 4)

            if let job = jobManager.currentJob, !job.isCompleted {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 10) {
                        if job.isPaused {
                            Image(systemName: "pause.circle.fill")
                                .font(.system(size: 20, weight: .bold))
                                .foregroundStyle(warnAmber)
                        } else {
                            ProgressView()
                                .tint(settings.accentColor)
                        }

                        VStack(alignment: .leading, spacing: 2) {
                            Text(job.isPaused ? "Paused on Lock Screen" : "Stitching PhotoSphere")
                                .font(.subheadline.weight(.bold))
                                .foregroundStyle(job.isPaused ? warnAmber : settings.primaryText)
                            Text("\(job.frameCount) frames · \(job.resolutionLabel)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(settings.secondaryText)
                        }

                        Spacer()

                        Text("\(Int(job.progress * 100))%")
                            .font(.system(size: 15, weight: .bold, design: .monospaced))
                            .foregroundStyle(job.isPaused ? warnAmber : settings.accentColor)
                    }

                    ProgressView(value: job.progress)
                        .progressViewStyle(.linear)
                        .tint(job.isPaused ? warnAmber : settings.accentColor)

                    Text(job.stageText)
                        .font(.caption)
                        .foregroundStyle(settings.secondaryText)

                    HStack(spacing: 10) {
                        if job.isPaused {
                            Button {
                                jobManager.forceResumeNow()
                            } label: {
                                Label("Resume Now", systemImage: "play.fill")
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(settings.accentForeground)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 9)
                                    .background(settings.accentColor, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }

                        Button {
                            jobManager.removeQueuedItem(id: job.id)
                        } label: {
                            Label("Skip / Cancel", systemImage: "xmark.circle")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.red)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 9)
                                .background(Color.red.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(14)
                .background(settings.cardBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(settings.tonalBorder, lineWidth: 0.9))
            } else {
                HStack(spacing: 10) {
                    Image(systemName: "checkmark.seal.fill")
                        .font(.system(size: 18))
                        .foregroundStyle(settings.accentColor)
                    Text("No active stitching job right now")
                        .font(.subheadline)
                        .foregroundStyle(settings.secondaryText)
                    Spacer()
                    if !jobManager.queueStack.isEmpty {
                        Button("Resume Queue") {
                            jobManager.forceResumeNow()
                        }
                        .font(.caption.weight(.bold))
                        .foregroundStyle(settings.accentForeground)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(settings.accentColor, in: Capsule())
                    }
                }
                .padding(14)
                .background(settings.cardBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(settings.tonalBorder, lineWidth: 0.8))
            }
        }
    }

    // MARK: - Waiting Sequential FIFO Queue Stack
    private var waitingQueueSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("UP NEXT (SEQUENTIAL FIFO STACK)")
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundStyle(settings.secondaryText)
                .padding(.horizontal, 4)

            if waitingItems.isEmpty {
                Text("No waiting sequences. New captures will automatically queue here one by one.")
                    .font(.caption)
                    .foregroundStyle(settings.secondaryText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                    .background(settings.cardBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(settings.tonalBorder, lineWidth: 0.8))
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(waitingItems.enumerated()), id: \.element.id) { idx, item in
                        HStack(spacing: 12) {
                            Text("#\(idx + 2)")
                                .font(.system(size: 12, weight: .heavy, design: .monospaced))
                                .foregroundStyle(settings.accentForeground)
                                .frame(width: 30, height: 30)
                                .background(settings.accentColor.opacity(0.9), in: Circle())

                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(item.captureModeRaw) · \(item.resolutionRaw)")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(settings.primaryText)
                                Text("\(item.frameCount) frames · Queued \(item.createdAt.formatted(date: .omitted, time: .shortened))")
                                    .font(.caption)
                                    .foregroundStyle(settings.secondaryText)
                            }

                            Spacer()

                            Button {
                                jobManager.removeQueuedItem(id: item.id)
                            } label: {
                                Image(systemName: "trash")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(.red.opacity(0.9))
                                    .padding(8)
                                    .background(Color.red.opacity(0.12), in: Circle())
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(13)

                        if idx < waitingItems.count - 1 {
                            Divider().overlay(settings.dividerColor)
                        }
                    }
                }
                .background(settings.cardBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(settings.tonalBorder, lineWidth: 0.9))
            }
        }
    }

    // MARK: - Completed This Session
    @ViewBuilder
    private var completedSection: some View {
        if !jobManager.completedHistory.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("COMPLETED THIS SESSION")
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundStyle(settings.secondaryText)
                    .padding(.horizontal, 4)

                VStack(spacing: 0) {
                    ForEach(Array(jobManager.completedHistory.enumerated()), id: \.element.id) { idx, entry in
                        HStack(spacing: 12) {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 18))
                                .foregroundStyle(settings.accentColor)

                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(entry.resolutionLabel) · \(entry.frameCount) frames")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(settings.primaryText)
                                Text(entry.summary)
                                    .font(.caption)
                                    .foregroundStyle(settings.secondaryText)
                                    .lineLimit(1)
                            }

                            Spacer()

                            Button("View 360°") {
                                dismiss()
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                                    jobManager.openCompletedEntry(entry)
                                }
                            }
                            .font(.caption.weight(.bold))
                            .foregroundStyle(settings.accentForeground)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(settings.accentColor, in: Capsule())
                        }
                        .padding(13)

                        if idx < jobManager.completedHistory.count - 1 {
                            Divider().overlay(settings.dividerColor)
                        }
                    }
                }
                .background(settings.cardBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(settings.tonalBorder, lineWidth: 0.9))
            }
        }
    }
}
