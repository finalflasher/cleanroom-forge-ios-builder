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

    private func launchPlayback(_ target: MovieItem) {
        playback.play(movie: target)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.26) {
            dismiss()
        }
    }

    var body: some View {
        NavigationStack {
            GeometryReader { proxy in
                let pageWidth = max(proxy.size.width, 320)

                ZStack {
                    ZStack {
                        Color(red: 0.03, green: 0.035, blue: 0.05)
                        KinoCachedImage(
                            urlString: series.representative.displayPosterUrl,
                            fallbackUrlString: series.representative.displayBackdropUrl
                        )
                        .frame(width: pageWidth, height: proxy.size.height)
                        .clipped()
                        .blur(radius: 65)
                        .opacity(0.26)
                        Color.black.opacity(0.42)
                    }
                    .ignoresSafeArea()

                    ScrollView(.vertical, showsIndicators: false) {
                        VStack(alignment: .leading, spacing: 0) {
                            ZStack(alignment: .bottomLeading) {
                                KinoCachedImage(
                                    urlString: series.representative.displayBackdropUrl,
                                    fallbackUrlString: series.representative.displayPosterUrl
                                )
                                .frame(width: pageWidth, height: 345)
                                .clipped()

                                LinearGradient(
                                    stops: [
                                        .init(color: .black.opacity(0.18), location: 0.0),
                                        .init(color: Color(red: 0.03, green: 0.035, blue: 0.05).opacity(0.55), location: 0.56),
                                        .init(color: Color(red: 0.03, green: 0.035, blue: 0.05).opacity(0.96), location: 1.0)
                                    ],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                                .frame(width: pageWidth, height: 345)

                                VStack(alignment: .leading, spacing: 10) {
                                    HStack(spacing: 6) {
                                        Text("WEB SERIES")
                                            .font(.system(size: 10, weight: .bold, design: .rounded))
                                            .tracking(0.9)
                                            .foregroundStyle(.white)
                                            .padding(.horizontal, 9)
                                            .padding(.vertical, 4)
                                            .frostedCapsule(strokeOpacity: 0.14)

                                        Text(series.badgeText)
                                            .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                                            .foregroundStyle(.white.opacity(0.9))
                                            .padding(.horizontal, 9)
                                            .padding(.vertical, 4)
                                            .frostedCapsule(strokeOpacity: 0.14)
                                    }

                                    Text(series.showTitle)
                                        .font(.system(size: 26, weight: .bold, design: .rounded))
                                        .foregroundStyle(.white)
                                        .lineLimit(2)
                                        .fixedSize(horizontal: false, vertical: true)

                                    HStack(spacing: 6) {
                                        if !series.representative.meta.year.isEmpty {
                                            Text(series.representative.meta.year)
                                        }
                                        if !series.representative.meta.genres.isEmpty {
                                            if !series.representative.meta.year.isEmpty { Text("·") }
                                            Text(series.representative.meta.genres)
                                                .lineLimit(1)
                                        }
                                        if series.representative.meta.rating > 0.1 {
                                            Text("·")
                                            HStack(spacing: 3) {
                                                Image(systemName: "star.fill")
                                                    .font(.system(size: 11))
                                                    .foregroundStyle(.yellow)
                                                Text(String(format: "%.1f", series.representative.meta.rating))
                                                    .foregroundStyle(.white.opacity(0.92))
                                            }
                                        }
                                    }
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.white.opacity(0.75))
                                }
                                .frame(width: pageWidth - 40, alignment: .leading)
                                .padding(.horizontal, 20)
                                .padding(.bottom, 18)
                            }
                            .frame(width: pageWidth, height: 345)

                            // Pure Matte Frosted Glass Primary Actions
                            VStack(spacing: 10) {
                                let targetEp = resumeEpisode
                                let se = SeriesGrouper.effectiveSeasonEpisode(for: targetEp)
                                let epTag = se.season > 0 && se.episode > 0 ? String(format: "S%02d E%02d", se.season, se.episode) : "Episode 1"
                                let hasResume = (settings.progressMap[targetEp.mediaKey]?.positionSec ?? 0) >= 15 && !(settings.progressMap[targetEp.mediaKey]?.isFinished ?? false)

                                Button {
                                    launchPlayback(targetEp)
                                } label: {
                                    HStack(spacing: 8) {
                                        Image(systemName: "play.fill")
                                            .font(.system(size: 15, weight: .bold))
                                        Text(hasResume ? "Resume \(epTag)" : "Play \(epTag)")
                                            .font(.system(size: 16, weight: .bold, design: .rounded))
                                    }
                                    .foregroundStyle(.white)
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 50)
                                    .background(
                                        ZStack {
                                            Capsule().fill(.ultraThinMaterial)
                                            Capsule().fill(Color.white.opacity(0.18))
                                        }
                                    )
                                    .overlay(
                                        Capsule()
                                            .strokeBorder(Color.white.opacity(0.28), lineWidth: 0.75)
                                    )
                                }
                                .buttonStyle(.plain)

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
                                            .frostedCapsule(strokeOpacity: 0.13)
                                    }
                                    .buttonStyle(.plain)

                                    Button {
                                        settings.toggleWatchlist(series.representative.mediaKey)
                                    } label: {
                                        let saved = settings.isInWatchlist(series.representative.mediaKey)
                                        Label(saved ? "In Watchlist" : "Watchlist", systemImage: saved ? "checkmark" : "plus")
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(.white)
                                            .frame(maxWidth: .infinity)
                                            .frame(height: 44)
                                            .frostedCapsule(strokeOpacity: 0.13)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.horizontal, 20)
                            .padding(.top, 6)

                            let seriesLangs = MovieTitleFormatter.extractAudioLanguages(
                                rawFilename: series.allEpisodesSorted.first?.rawFilename ?? series.representative.rawFilename,
                                fallbackLanguage: series.representative.meta.languages,
                                category: series.representative.category
                            )
                            if !series.representative.meta.overview.isEmpty || !seriesLangs.isEmpty {
                                VStack(alignment: .leading, spacing: 10) {
                                    if !series.representative.meta.overview.isEmpty {
                                        Text(series.representative.meta.overview)
                                            .font(.subheadline)
                                            .foregroundStyle(.white.opacity(0.86))
                                            .lineSpacing(4)
                                    }
                                    if !seriesLangs.isEmpty {
                                        HStack(alignment: .top, spacing: 8) {
                                            Text("Audio")
                                                .foregroundStyle(.white.opacity(0.48))
                                            Text(seriesLangs.joined(separator: ", "))
                                                .foregroundStyle(.white.opacity(0.88))
                                        }
                                        .font(.footnote)
                                    }
                                }
                                .padding(16)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .frostedSurface(cornerRadius: 18, strokeOpacity: 0.10)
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
                                                        .foregroundStyle(.white)
                                                    Text(season.episodeCountLabel)
                                                        .font(.caption2.weight(.medium))
                                                        .foregroundStyle(.white.opacity(active ? 0.85 : 0.55))
                                                }
                                                .padding(.horizontal, 16)
                                                .padding(.vertical, 10)
                                                .background(
                                                    ZStack {
                                                        RoundedRectangle(cornerRadius: 14, style: .continuous).fill(.ultraThinMaterial)
                                                        RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.white.opacity(active ? 0.18 : 0.03))
                                                    }
                                                )
                                                .overlay(
                                                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                                                        .strokeBorder(.white.opacity(active ? 0.28 : 0.10), lineWidth: active ? 0.75 : 0.5)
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
                        .frame(width: pageWidth, alignment: .leading)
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
                            .frostedCircle(strokeOpacity: 0.14)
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
            launchPlayback(ep)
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
            .frostedSurface(cornerRadius: 15, strokeOpacity: 0.10)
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
