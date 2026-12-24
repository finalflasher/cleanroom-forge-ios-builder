import SwiftUI

struct SeriesDetailView: View {
    let series: SeriesGroup
    @ObservedObject var settings = KinoSettings.shared
    @ObservedObject var playback = PlaybackEngine.shared
    @Environment(\.dismiss) private var dismiss

    @State private var selectedSeasonNumber: Int
    @State private var showCastSheet = false
    @State private var episodeForCast: MovieItem?

    init(series: SeriesGroup) {
        self.series = series
        _selectedSeasonNumber = State(initialValue: series.seasons.first?.seasonNumber ?? 1)
    }

    private var activeSeason: SeasonGroup {
        series.seasons.first(where: { $0.seasonNumber == selectedSeasonNumber }) ?? series.seasons[0]
    }

    private var resumeEpisode: MovieItem {
        let all = series.allEpisodesSorted
        if let recent = all
            .compactMap({ ep -> (MovieItem, Date)? in
                guard let p = settings.progressMap[ep.mediaKey], p.positionSec >= 15, !p.isFinished else { return nil }
                return (ep, p.updatedAt)
            })
            .sorted(by: { $0.1 > $1.1 })
            .first?.0 {
            return recent
        }
        return all.first ?? series.representative
    }

    var body: some View {
        NavigationStack {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    // Apple TV+ Series Hero Backdrop
                    ZStack(alignment: .bottomLeading) {
                        KinoCachedImage(urlString: series.representative.displayBackdropUrl)
                            .frame(height: 350)
                            .frame(maxWidth: .infinity)
                            .clipped()

                        LinearGradient(
                            stops: [
                                .init(color: .black.opacity(0.2), location: 0.0),
                                .init(color: .black.opacity(0.58), location: 0.55),
                                .init(color: .black, location: 1.0)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )

                        VStack(alignment: .leading, spacing: 10) {
                            HStack(spacing: 6) {
                                Text("WEB SERIES")
                                    .font(.system(size: 10, weight: .bold))
                                    .tracking(0.9)
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3.5)
                                    .background(.ultraThinMaterial, in: Capsule())

                                Text(series.badgeText)
                                    .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                                    .foregroundStyle(.white.opacity(0.92))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3.5)
                                    .background(.white.opacity(0.16), in: Capsule())
                            }

                            Text(series.showTitle)
                                .font(.system(size: 28, weight: .bold))
                                .foregroundStyle(.white)
                                .lineLimit(2)

                            HStack(spacing: 8) {
                                if !series.representative.meta.year.isEmpty {
                                    Text(series.representative.meta.year)
                                }
                                if !series.representative.meta.genres.isEmpty {
                                    Text("•")
                                    Text(series.representative.meta.genres)
                                }
                                if series.representative.meta.rating > 0.1 {
                                    Text("•")
                                    Label(String(format: "%.1f", series.representative.meta.rating), systemImage: "star.fill")
                                        .foregroundStyle(.yellow)
                                }
                            }
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.white.opacity(0.75))
                            .lineLimit(1)
                        }
                        .padding(.horizontal, 20)
                        .padding(.bottom, 18)
                    }

                    // Primary Actions
                    VStack(spacing: 12) {
                        let targetEp = resumeEpisode
                        let se = SeriesGrouper.effectiveSeasonEpisode(for: targetEp)
                        let epTag = se.season > 0 && se.episode > 0 ? String(format: "S%02d E%02d", se.season, se.episode) : "Episode 1"
                        let hasResume = (settings.progressMap[targetEp.mediaKey]?.positionSec ?? 0) >= 15 && !(settings.progressMap[targetEp.mediaKey]?.isFinished ?? false)

                        Button {
                            dismiss()
                            playback.play(movie: targetEp)
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "play.fill")
                                Text(hasResume ? "Resume \(epTag)" : "Play \(epTag)")
                            }
                            .font(.headline)
                            .foregroundStyle(.black)
                            .frame(maxWidth: .infinity)
                            .frame(height: 50)
                            .background(.white, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }

                        HStack(spacing: 10) {
                            Button {
                                episodeForCast = targetEp
                                showCastSheet = true
                            } label: {
                                Label("Cast to TV", systemImage: "tv.badge.wifi")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 44)
                                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.white.opacity(0.16), lineWidth: 0.6))
                            }

                            Button {
                                settings.toggleWatchlist(series.representative.mediaKey)
                            } label: {
                                let saved = settings.isInWatchlist(series.representative.mediaKey)
                                Label(saved ? "In Watchlist" : "Watchlist", systemImage: saved ? "checkmark" : "plus")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 44)
                                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.white.opacity(0.16), lineWidth: 0.6))
                            }
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 4)

                    if !series.representative.meta.overview.isEmpty {
                        Text(series.representative.meta.overview)
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.84))
                            .lineSpacing(4)
                            .padding(.horizontal, 20)
                            .padding(.top, 16)
                    }

                    // Nested Seasons Selector (Series -> Seasons -> Episodes)
                    VStack(alignment: .leading, spacing: 14) {
                        HStack {
                            Text("Seasons")
                                .font(.title3.bold())
                                .foregroundStyle(.white)
                            Spacer()
                            Text(activeSeason.episodeCountLabel)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white.opacity(0.55))
                        }
                        .padding(.horizontal, 20)
                        .padding(.top, 22)

                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 10) {
                                ForEach(series.seasons) { season in
                                    let active = season.seasonNumber == activeSeason.seasonNumber
                                    Button {
                                        withAnimation(.snappy(duration: 0.22)) {
                                            selectedSeasonNumber = season.seasonNumber
                                        }
                                    } label: {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(season.title)
                                                .font(.subheadline.weight(.bold))
                                                .foregroundStyle(active ? .black : .white)
                                            Text(season.episodeCountLabel)
                                                .font(.caption2.weight(.medium))
                                                .foregroundStyle(active ? .black.opacity(0.68) : .white.opacity(0.6))
                                        }
                                        .padding(.horizontal, 16)
                                        .padding(.vertical, 10)
                                        .background(
                                            active ? AnyShapeStyle(.white) : AnyShapeStyle(.ultraThinMaterial),
                                            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        )
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                                .strokeBorder(.white.opacity(active ? 0 : 0.16), lineWidth: 0.6)
                                        )
                                    }
                                }
                            }
                            .padding(.horizontal, 20)
                        }

                        // Episodes inside Selected Season
                        LazyVStack(spacing: 12) {
                            ForEach(activeSeason.episodes) { ep in
                                episodeRow(ep)
                            }
                        }
                        .padding(.horizontal, 20)
                        .padding(.bottom, 40)
                    }
                }
            }
            .background(Color.black.ignoresSafeArea())
            .ignoresSafeArea(edges: .top)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { dismiss() } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 30, height: 30)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showCastSheet) {
            CastSheetView(movieToCast: episodeForCast ?? resumeEpisode)
        }
    }

    private func episodeRow(_ ep: MovieItem) -> some View {
        let prog = settings.progressMap[ep.mediaKey]
        let cleanTitle = SeriesGrouper.cleanEpisodeDisplayTitle(for: ep, showTitle: series.showTitle)

        return Button {
            dismiss()
            playback.play(movie: ep)
        } label: {
            HStack(spacing: 12) {
                ZStack(alignment: .bottomLeading) {
                    KinoCachedImage(urlString: ep.thumbnailUrl)
                        .frame(width: 128, height: 74)
                        .clipped()

                    if let prog, prog.fraction > 0.02 {
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Rectangle().fill(.black.opacity(0.45))
                                Rectangle().fill(.white)
                                    .frame(width: geo.size.width * prog.fraction)
                            }
                        }
                        .frame(height: 3.5)
                    }
                }
                .frame(width: 128, height: 74)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(.white.opacity(0.14), lineWidth: 0.5))

                VStack(alignment: .leading, spacing: 4) {
                    Text(cleanTitle)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)

                    HStack(spacing: 6) {
                        if !ep.formattedDuration.isEmpty {
                            Text(ep.formattedDuration)
                        }
                        if ep.is4K {
                            Text("• 4K")
                                .foregroundStyle(.white.opacity(0.85))
                        }
                        if prog?.isFinished == true {
                            Text("• Watched")
                                .foregroundStyle(.green)
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.56))
                }

                Spacer()

                Image(systemName: "play.circle.fill")
                    .font(.title2)
                    .foregroundStyle(.white.opacity(0.9))
            }
            .padding(10)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(.white.opacity(0.12), lineWidth: 0.6))
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("Cast Episode to TV", systemImage: "tv.badge.wifi") {
                episodeForCast = ep
                showCastSheet = true
            }
        }
    }
}
