import SwiftUI

struct ModelsView: View {
    @ObservedObject var controller: FluxaController
    @ObservedObject var downloader: ModelDownloader
    @State private var selectedKind: FluxaModelKind = .upscaler

    private var uiS: CGFloat { CGFloat(controller.uiScale) }
    private var txtS: CGFloat { CGFloat(controller.textScale) }

    private var visibleModels: [FluxaModelSpec] {
        downloader.catalog.filter { $0.kind == selectedKind }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 14 * uiS) {
                // Header card with live HF refresh & update status
                VStack(alignment: .leading, spacing: 10 * uiS) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("On-Device Core ML Models")
                                .font(.system(size: 16 * txtS, weight: .semibold, design: .rounded))
                                .foregroundStyle(.white)
                            Text(downloader.lastRefreshStatus)
                                .font(.system(size: 11.5 * txtS, design: .rounded))
                                .foregroundStyle(.white.opacity(0.6))
                        }
                        Spacer()
                        Button {
                            Task { await downloader.refreshCatalog() }
                        } label: {
                            HStack(spacing: 5) {
                                if downloader.isRefreshing {
                                    ProgressView().scaleEffect(0.7).tint(.black)
                                } else {
                                    Image(systemName: "arrow.clockwise")
                                        .font(.system(size: 12 * uiS, weight: .semibold))
                                }
                                Text("Refresh")
                                    .font(.system(size: 12 * txtS, weight: .semibold, design: .rounded))
                            }
                            .foregroundStyle(.black)
                            .padding(.horizontal, 12 * uiS)
                            .padding(.vertical, 7 * uiS)
                            .background(Capsule().fill(Color.white))
                        }
                        .disabled(downloader.isRefreshing)
                    }

                    // Upscaler vs Interpolator pill toggle
                    HStack(spacing: 6 * uiS) {
                        ForEach(FluxaModelKind.allCases) { kind in
                            let active = selectedKind == kind
                            Button {
                                withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                                    selectedKind = kind
                                }
                            } label: {
                                Text(kind == .upscaler ? "AI Upscalers" : "Frame Interpolators")
                                    .font(.system(size: 12.5 * txtS, weight: active ? .semibold : .medium, design: .rounded))
                                    .foregroundStyle(active ? .black : .white.opacity(0.8))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 8 * uiS)
                                    .background(Capsule().fill(active ? Color.white : Color.clear))
                            }
                        }
                    }
                    .padding(4 * uiS)
                    .background(Capsule().fill(Color.black.opacity(0.28)))
                    .overlay(Capsule().stroke(Color.white.opacity(0.12), lineWidth: 0.75))
                }
                .padding(14 * uiS)
                .background(RoundedRectangle(cornerRadius: 20 * uiS, style: .continuous).fill(.ultraThinMaterial))
                .overlay(RoundedRectangle(cornerRadius: 20 * uiS, style: .continuous).stroke(Color.white.opacity(0.16), lineWidth: 0.75))

                // Built-in zero-download engine card
                HStack(spacing: 12 * uiS) {
                    Image(systemName: selectedKind == .upscaler ? "bolt.fill" : "waveform.path.ecg")
                        .font(.system(size: 18 * uiS, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 38 * uiS, height: 38 * uiS)
                        .background(Circle().fill(Color.white.opacity(0.12)))

                    VStack(alignment: .leading, spacing: 2) {
                        Text(selectedKind == .upscaler ? "Apple MetalFX + CAS (Built-in)" : "Apple Optical Flow GPU (Built-in)")
                            .font(.system(size: 14 * txtS, weight: .semibold, design: .rounded))
                            .foregroundStyle(.white)
                        Text(selectedKind == .upscaler ? "Zero download · Instant GPU upscaling & sharpening" : "Zero download · Hardware motion-compensated 60/120fps")
                            .font(.system(size: 11.5 * txtS, design: .rounded))
                            .foregroundStyle(.white.opacity(0.6))
                    }
                    Spacer()
                    Text("Ready")
                        .font(.system(size: 11 * txtS, weight: .semibold, design: .rounded))
                        .foregroundStyle(.green)
                }
                .padding(14 * uiS)
                .background(RoundedRectangle(cornerRadius: 18 * uiS, style: .continuous).fill(.ultraThinMaterial))
                .overlay(RoundedRectangle(cornerRadius: 18 * uiS, style: .continuous).stroke(Color.white.opacity(0.14), lineWidth: 0.75))

                // Downloadable Core ML models list
                ForEach(visibleModels) { spec in
                    modelCard(spec)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
    }

    @ViewBuilder
    private func modelCard(_ spec: FluxaModelSpec) -> some View {
        let isDownloaded = downloader.downloadedIDs.contains(spec.id)
        let hasUpdate = downloader.updateAvailableIDs.contains(spec.id)
        let dlState = downloader.states[spec.id]

        VStack(alignment: .leading, spacing: 9 * uiS) {
            HStack(alignment: .top, spacing: 10 * uiS) {
                VStack(alignment: .leading, spacing: 4 * uiS) {
                    HStack(spacing: 6) {
                        Text(spec.name)
                            .font(.system(size: 14.5 * txtS, weight: .semibold, design: .rounded))
                            .foregroundStyle(.white)
                        if hasUpdate {
                            Text("Update")
                                .font(.system(size: 9.5 * txtS, weight: .bold, design: .rounded))
                                .foregroundStyle(.black)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(Color.orange))
                        }
                    }

                    Text("\(spec.subtitle) · \(spec.sizeLabel)")
                        .font(.system(size: 11.5 * txtS, design: .rounded))
                        .foregroundStyle(.white.opacity(0.6))

                    HStack(spacing: 5) {
                        ForEach(spec.recommendedFor, id: \.self) { prof in
                            Text(prof.rawValue)
                                .font(.system(size: 9.5 * txtS, weight: .medium, design: .rounded))
                                .foregroundStyle(.white.opacity(0.75))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2.5)
                                .background(Capsule().fill(Color.white.opacity(0.09)))
                        }
                    }
                }

                Spacer()

                if let st = dlState, st.isDownloading {
                    Button("Cancel") {
                        downloader.cancelDownload(spec.id)
                    }
                    .font(.system(size: 12 * txtS, weight: .semibold, design: .rounded))
                    .foregroundStyle(.red.opacity(0.9))
                } else if isDownloaded {
                    HStack(spacing: 10 * uiS) {
                        if hasUpdate {
                            Button("Update") {
                                downloader.startDownload(spec)
                            }
                            .font(.system(size: 11.5 * txtS, weight: .semibold, design: .rounded))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 10 * uiS)
                            .padding(.vertical, 5 * uiS)
                            .background(Capsule().fill(Color.white))
                        } else {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 18 * uiS))
                                .foregroundStyle(.green)
                        }
                        Button(role: .destructive) {
                            downloader.deleteModel(spec)
                        } label: {
                            Image(systemName: "trash")
                                .font(.system(size: 13 * uiS))
                                .foregroundStyle(.red.opacity(0.85))
                        }
                    }
                } else {
                    Button {
                        downloader.startDownload(spec)
                    } label: {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.system(size: 24 * uiS))
                            .foregroundStyle(.white)
                    }
                }
            }

            if let st = dlState, st.isDownloading {
                ProgressView(value: st.progress)
                    .tint(.white)
                HStack {
                    Text(st.isCompiling ? "Compiling for Apple Neural Engine…" : st.speedLabel)
                        .font(.system(size: 10.5 * txtS, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.65))
                    Spacer()
                    Text("\(Int(st.progress * 100))%")
                        .font(.system(size: 10.5 * txtS, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.65))
                }
            } else if let err = dlState?.error {
                Text(err)
                    .font(.system(size: 11 * txtS, design: .rounded))
                    .foregroundStyle(.red.opacity(0.9))
            }
        }
        .padding(14 * uiS)
        .background(RoundedRectangle(cornerRadius: 18 * uiS, style: .continuous).fill(.ultraThinMaterial))
        .overlay(
            RoundedRectangle(cornerRadius: 18 * uiS, style: .continuous)
                .stroke(hasUpdate ? Color.orange.opacity(0.45) : Color.white.opacity(0.14), lineWidth: 0.75)
        )
    }
}
