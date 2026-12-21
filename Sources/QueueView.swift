import SwiftUI

struct QueueView: View {
    @ObservedObject var controller: FluxaController
    @State private var compareJob: RenderJob? = nil

    private var uiS: CGFloat { CGFloat(controller.uiScale) }
    private var txtS: CGFloat { CGFloat(controller.textScale) }

    var body: some View {
        ScrollView {
            VStack(spacing: 12 * uiS) {
                if controller.jobs.isEmpty {
                    VStack(spacing: 10 * uiS) {
                        Image(systemName: "film.stack")
                            .font(.system(size: 32 * uiS))
                            .foregroundStyle(.white.opacity(0.45))
                        Text("No renders yet")
                            .font(.system(size: 15 * txtS, weight: .semibold, design: .rounded))
                            .foregroundStyle(.white.opacity(0.85))
                        Text("Pick a video in the Enhance tab and tap Enhance & Export to start rendering on-device.")
                            .font(.system(size: 12.5 * txtS, design: .rounded))
                            .foregroundStyle(.white.opacity(0.55))
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(28 * uiS)
                    .background(RoundedRectangle(cornerRadius: 20 * uiS, style: .continuous).fill(.ultraThinMaterial))
                    .overlay(RoundedRectangle(cornerRadius: 20 * uiS, style: .continuous).stroke(Color.white.opacity(0.14), lineWidth: 0.75))
                } else {
                    ForEach(controller.jobs) { job in
                        jobCard(job)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
        .sheet(item: $compareJob) { job in
            if let outURL = job.outputURL {
                SplitVideoCompareView(beforeURL: job.sourceURL, afterURL: outURL)
            }
        }
    }

    @ViewBuilder
    private func jobCard(_ job: RenderJob) -> some View {
        VStack(alignment: .leading, spacing: 10 * uiS) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(job.sourceName)
                        .font(.system(size: 14.5 * txtS, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text(job.statusMessage)
                        .font(.system(size: 11.5 * txtS, design: .rounded))
                        .foregroundStyle(job.status == .cooling ? .orange : .white.opacity(0.6))
                }
                Spacer()
                Text(job.status.rawValue)
                    .font(.system(size: 10.5 * txtS, weight: .semibold, design: .rounded))
                    .foregroundStyle(statusColor(job.status))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(statusColor(job.status).opacity(0.16)))
            }

            if job.status == .rendering || job.status == .cooling || job.status == .paused {
                ProgressView(value: job.progress)
                    .tint(job.status == .cooling ? .orange : .white)
                HStack {
                    Text(String(format: "%.1f fps · %d%%", job.currentFPS, Int(job.progress * 100)))
                        .font(.system(size: 11 * txtS, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.7))
                    Spacer()
                    Text(job.etaLabel)
                        .font(.system(size: 11 * txtS, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.7))
                    Button("Cancel") {
                        controller.cancelJob(job.id)
                    }
                    .font(.system(size: 11.5 * txtS, weight: .semibold, design: .rounded))
                    .foregroundStyle(.red.opacity(0.9))
                    .padding(.leading, 8)
                }
            }

            if job.status == .completed, let outURL = job.outputURL {
                HStack(spacing: 8 * uiS) {
                    Button {
                        compareJob = job
                    } label: {
                        Label("Compare", systemImage: "rectangle.split.2x1")
                            .font(.system(size: 12 * txtS, weight: .semibold, design: .rounded))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 12 * uiS)
                            .padding(.vertical, 7 * uiS)
                            .background(Capsule().fill(Color.white))
                    }

                    Button {
                        Task { await controller.saveJobToPhotos(job.id) }
                    } label: {
                        Label(job.savedToPhotos ? "Saved" : "Photos", systemImage: job.savedToPhotos ? "checkmark" : "square.and.arrow.down")
                            .font(.system(size: 12 * txtS, weight: .semibold, design: .rounded))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12 * uiS)
                            .padding(.vertical, 7 * uiS)
                            .background(Capsule().fill(Color.white.opacity(0.14)))
                    }

                    ShareLink(item: outURL) {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 13 * uiS, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 34 * uiS, height: 34 * uiS)
                            .background(Circle().fill(Color.white.opacity(0.14)))
                    }
                }
            }
        }
        .padding(14 * uiS)
        .background(RoundedRectangle(cornerRadius: 18 * uiS, style: .continuous).fill(.ultraThinMaterial))
        .overlay(RoundedRectangle(cornerRadius: 18 * uiS, style: .continuous).stroke(Color.white.opacity(0.14), lineWidth: 0.75))
    }

    private func statusColor(_ st: RenderJobStatus) -> Color {
        switch st {
        case .completed: return .green
        case .cooling: return .orange
        case .paused: return .yellow
        case .failed, .cancelled: return .red
        default: return .white
        }
    }
}
