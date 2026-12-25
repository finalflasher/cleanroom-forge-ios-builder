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
            ZStack {
                KinoAmbientBackdrop(accent: Color(red: 0.16, green: 0.16, blue: 0.28))

                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 0) {
                        ZStack(alignment: .bottomLeading) {
                            KinoCachedImage(urlString: series.representative.displayBackdropUrl)
                                .frame(height: 345)
                                .frame(maxWidth: .infinity)
                                .clipped()

                            LinearGradient(
                                stops: [
                                    .init(color: .black.opacity(0.2), location: 0.0),
                                    .init(color: Color(red: 0.03, green: 0.035, blue: 0.05).opacity(0.6), location: 0.58),
                                    .init(color: Color(red: 0.03, green: 0.035, blue: 0.05), location: 1.0)
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            )

                            VStack(alignment: .leading, spacing: 10) {
                                HStack(spacing: 6) {
                                    Text("WEB SERIES")
                                        .font(.system(size: 10, weight: .bold, design: .rounded))
                                        .tracking(0.9)
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3.5)
                                        .frostedCapsule(strokeOpacity: 0.12)

                                    Text(series.badgeText)
                                        .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                                        .foregroundStyle(.white.opacity(0.9))
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3.5)
                                        .frostedCapsule(strokeOpacity: 0.12)
                                }

                                Text(series.showTitle)
                                    .font(.system(size: 27, weight: .bold, design: .rounded))
                                    .foregroundStyle(.white)
                                    .lineLimit(2)

                                HStack(spacing: 7) {
                                    if !series.representative.meta.year.isEmpty {
                                        Text(series.representative.meta.year)
                                    }
                                    if !series.representative.meta.genres.isEmpty {
                                        Text("·")
                                        Text(series.representative.meta.genres)
                                    }
                                    if series.representative.meta.rating > 0.1 {
                                        Text("·")
                                        Label(String(format: "%.1f", series.representative.meta.rating), systemImage: "star.fill")
                                            .foregroundStyle(.yellow)
                                    }
                                }
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.white.opacity(0.72))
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
                                .background(.white, in: RoundedRectangle(cornerRadius: 15, style: .continuous))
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
                                        .frostedSurface(cornerRadius: 13, strokeOpacity: 0.10)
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
                                        .frostedSurface(cornerRadius: 13, strokeOpacity: 0.10)
                                }
                            }
                        }
                        .padding(.horizontal, 20)
                        .padding(.top, 4)

                        if !series.representative.meta.overview.isEmpty {
                            Text(series.representative.meta.overview)
                                .font(.subheadline)
                                .foregroundStyle(.white.opacity(0.82))
                                .lineSpacing(4)
                                .padding(16)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .frostedSurface(cornerRadius: 18, strokeOpacity: 0.08)
                                .padding(.horizontal, 20)
                                .padding(.top, 16)
                        }

                        // Nested Seasons -> Episodes
                        VStack(alignment: .leading, spacing: 14) {
                            HStack {
                                Text("Seasons")
                                    .font(.title3.bold())
                                    .foregroundStyle(.white)
                                Spacer()
                                Text(activeSeason.episodeCountLabel)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.white.opacity(0.5))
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
                                                    .foregroundStyle(active ? .black.opacity(0.65) : .white.opacity(0.58))
                                            }
                                            .padding(.horizontal, 16)
                                            .padding(.vertical, 10)
                                            .background {
                                                if active {
                                                    RoundedRectangle(cornerRadius: 14, style: .continuous).fill(.white)
                                                } else {
                                                    RoundedRectangle(cornerRadius: 14, style: .continuous).fill(.ultraThinMaterial)
                                                }
                                            }
                                            .overlay(
                                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                                    .strokeBorder(.white.opacity(active ? 0 : 0.10), lineWidth: 0.5)
                                            )
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                                .padding(.horizontal, 20)
                            }

                            LazyVStack(spacing: 11) {
                                ForEach(activeSeason.episodes) { ep in
                                    episodeRow(ep)
                                }
                            }
                            .padding(.horizontal, 20)
                            .padding(.bottom, 40)
                        }
                    }
                }
            }
            .ignoresSafeArea(edges: .top)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { dismiss() } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 30, height: 30)
                            .frostedCircle(strokeOpacity: 0.12)
                    }
                }
            }
            .toolbarBackground(.hidden, for: .navigationBar)
        }
        .preferredColorScheme(.dark)
        .fontDesign(.rounded)
        .sheet(isPresented: $showCastSheet) {
            CastSheetView(movieToCast: episodeForCast ?? resumeEpisode)
                .fontDesign(.rounded)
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
                        .frame(width: 124, height: 72)
                        .clipped()

                    if let prog, prog.fraction > 0.02 {
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Rectangle().fill(.black.opacity(0.45))
                                Rectangle().fill(.white)
                                    .frame(width: geo.size.width * prog.fraction)
                            }
                        }
                        .frame(height: 3)
                    }
                }
                .frame(width: 124, height: 72)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(.white.opacity(0.10), lineWidth: 0.5))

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
                            Text("· 4K")
                                .foregroundStyle(.white.opacity(0.85))
                        }
                        if prog?.isFinished == true {
                            Text("· Watched")
                                .foregroundStyle(.green)
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.54))
                }

                Spacer()

                Image(systemName: "play.circle.fill")
                    .font(.title2)
                    .foregroundStyle(.white.opacity(0.88))
            }
            .padding(10)
            .frostedSurface(cornerRadius: 15, strokeOpacity: 0.09)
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
