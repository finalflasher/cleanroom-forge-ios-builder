import SwiftUI

struct ModelsView: View {
    @ObservedObject var controller: FluxaController
    @ObservedObject var downloader: ModelDownloader
    @State private var selectedCategory: FluxaModelCategory? = nil // nil = All grouped

    private var uiS: CGFloat { CGFloat(controller.uiScale) }
    private var txtS: CGFloat { CGFloat(controller.textScale) }

    private var displayedCategories: [FluxaModelCategory] {
        if let cat = selectedCategory {
            return [cat]
        }
        return FluxaModelCategory.allCases.sorted { $0.sortOrder < $1.sortOrder }
    }

    private func models(for category: FluxaModelCategory) -> [FluxaModelSpec] {
        downloader.catalog
            .filter { $0.category == category }
            .sorted { lhs, rhs in
                if lhs.qualityScore != rhs.qualityScore {
                    return lhs.qualityScore > rhs.qualityScore
                }
                return lhs.downloads > rhs.downloads
            }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 14 * uiS) {
                headerCard
                builtInEnginesStrip
                ForEach(displayedCategories) { category in
                    let items = models(for: category)
                    if !items.isEmpty {
                        categorySection(category: category, items: items)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
    }

    // MARK: - Header & Category Pills

    @ViewBuilder
    private var headerCard: some View {
        VStack(alignment: .leading, spacing: 10 * uiS) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Offline AI Models")
                        .font(.system(size: 16 * txtS, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white)
                    Text(downloader.lastRefreshStatus)
                        .font(.system(size: 11.5 * txtS, design: .rounded))
                        .foregroundStyle(.white.opacity(0.6))
                }
                Spacer()
                refreshButton
            }
            categoryFilterStrip
        }
        .padding(14 * uiS)
        .background(RoundedRectangle(cornerRadius: 20 * uiS, style: .continuous).fill(.ultraThinMaterial))
        .overlay(RoundedRectangle(cornerRadius: 20 * uiS, style: .continuous).stroke(Color.white.opacity(0.16), lineWidth: 0.75))
    }

    @ViewBuilder
    private var refreshButton: some View {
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

    @ViewBuilder
    private var categoryFilterStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6 * uiS) {
                categoryChip(title: "All (Best First)", icon: "star.fill", isSelected: selectedCategory == nil) {
                    selectedCategory = nil
                }
                ForEach(FluxaModelCategory.allCases) { cat in
                    categoryChip(title: cat.rawValue, icon: cat.icon, isSelected: selectedCategory == cat) {
                        selectedCategory = cat
                    }
                }
            }
            .padding(.vertical, 2)
        }
    }

    @ViewBuilder
    private func categoryChip(title: String, icon: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button {
            withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                action()
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 10.5 * uiS, weight: .semibold))
                Text(title)
                    .font(.system(size: 11.5 * txtS, weight: isSelected ? .semibold : .medium, design: .rounded))
            }
            .foregroundStyle(isSelected ? .black : .white.opacity(0.8))
            .padding(.horizontal, 11 * uiS)
            .padding(.vertical, 7 * uiS)
            .background(Capsule().fill(isSelected ? Color.white : Color.white.opacity(0.10)))
            .overlay(Capsule().stroke(Color.white.opacity(isSelected ? 0 : 0.14), lineWidth: 0.75))
        }
    }

    // MARK: - Built-in Zero-Download Engines

    @ViewBuilder
    private var builtInEnginesStrip: some View {
        HStack(spacing: 10 * uiS) {
            Image(systemName: "checkmark.shield.fill")
                .font(.system(size: 16 * uiS, weight: .semibold))
                .foregroundStyle(.green)
            VStack(alignment: .leading, spacing: 2) {
                Text("Built-in Ready (Zero Download)")
                    .font(.system(size: 13 * txtS, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
                Text("Apple MetalFX Upscaler + Hardware GPU Optical Flow 60/120fps")
                    .font(.system(size: 11 * txtS, design: .rounded))
                    .foregroundStyle(.white.opacity(0.62))
            }
            Spacer()
        }
        .padding(12 * uiS)
        .background(RoundedRectangle(cornerRadius: 16 * uiS, style: .continuous).fill(.ultraThinMaterial))
        .overlay(RoundedRectangle(cornerRadius: 16 * uiS, style: .continuous).stroke(Color.white.opacity(0.13), lineWidth: 0.75))
    }

    // MARK: - Grouped Quality-Sorted Section

    @ViewBuilder
    private func categorySection(category: FluxaModelCategory, items: [FluxaModelSpec]) -> some View {
        VStack(alignment: .leading, spacing: 8 * uiS) {
            HStack(spacing: 8 * uiS) {
                Image(systemName: category.icon)
                    .font(.system(size: 13 * uiS, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 26 * uiS, height: 26 * uiS)
                    .background(Circle().fill(Color.white.opacity(0.12)))
                VStack(alignment: .leading, spacing: 1) {
                    Text(category.sectionTitle)
                        .font(.system(size: 14 * txtS, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white)
                    Text(category.guideSubtitle)
                        .font(.system(size: 11 * txtS, design: .rounded))
                        .foregroundStyle(.white.opacity(0.58))
                }
                Spacer()
            }
            .padding(.top, 4 * uiS)
            .padding(.horizontal, 2)

            ForEach(Array(items.enumerated()), id: \.element.id) { index, spec in
                modelCard(spec, rankInCategory: index + 1)
            }
        }
    }

    @ViewBuilder
    private func modelCard(_ spec: FluxaModelSpec, rankInCategory: Int) -> some View {
        let isDownloaded = downloader.downloadedIDs.contains(spec.id)
        let hasUpdate = downloader.updateAvailableIDs.contains(spec.id)
        let dlState = downloader.states[spec.id]

        VStack(alignment: .leading, spacing: 8 * uiS) {
            HStack(alignment: .top, spacing: 10 * uiS) {
                modelInfoColumn(spec: spec, rank: rankInCategory, hasUpdate: hasUpdate)
                Spacer()
                modelActionControl(spec: spec, isDownloaded: isDownloaded, hasUpdate: hasUpdate, dlState: dlState)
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
                .stroke(hasUpdate ? Color.orange.opacity(0.45) : (rankInCategory == 1 ? Color.white.opacity(0.26) : Color.white.opacity(0.13)), lineWidth: 0.75)
        )
    }

    @ViewBuilder
    private func modelInfoColumn(spec: FluxaModelSpec, rank: Int, hasUpdate: Bool) -> some View {
        VStack(alignment: .leading, spacing: 5 * uiS) {
            HStack(spacing: 6) {
                Text(rank == 1 ? "#1 Top Pick" : "#\(rank)")
                    .font(.system(size: 9.5 * txtS, weight: .bold, design: .rounded))
                    .foregroundStyle(rank == 1 ? .black : .white.opacity(0.85))
                    .padding(.horizontal, 6.5)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(rank == 1 ? Color.white : Color.white.opacity(0.14)))

                Text(spec.qualityTier.rawValue)
                    .font(.system(size: 9.5 * txtS, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white.opacity(0.85))
                    .padding(.horizontal, 6.5)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(tierTint(spec.qualityTier)))

                if hasUpdate {
                    Text("Update")
                        .font(.system(size: 9.5 * txtS, weight: .bold, design: .rounded))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.orange))
                }
            }

            Text(spec.name)
                .font(.system(size: 14.5 * txtS, weight: .semibold, design: .rounded))
                .foregroundStyle(.white)

            Text(spec.bestForHint)
                .font(.system(size: 11.5 * txtS, design: .rounded))
                .foregroundStyle(.white.opacity(0.75))
                .fixedSize(horizontal: false, vertical: true)

            Text("\(spec.sizeLabel) · \(spec.scaleFactor)x · Quality \(spec.qualityScore)/100")
                .font(.system(size: 10.5 * txtS, design: .monospaced))
                .foregroundStyle(.white.opacity(0.5))
        }
    }

    private func tierTint(_ tier: ModelQualityTier) -> Color {
        switch tier {
        case .ultra: return Color.purple.opacity(0.35)
        case .high: return Color.blue.opacity(0.32)
        case .balanced: return Color.teal.opacity(0.30)
        case .fast: return Color.green.opacity(0.28)
        }
    }

    @ViewBuilder
    private func modelActionControl(
        spec: FluxaModelSpec,
        isDownloaded: Bool,
        hasUpdate: Bool,
        dlState: ModelDownloadProgress?
    ) -> some View {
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
}
