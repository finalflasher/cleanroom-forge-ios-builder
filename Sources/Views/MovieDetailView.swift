import SwiftUI

struct MovieDetailView: View {
    @State private var currentMovie: MovieItem
    @ObservedObject var settings = KinoSettings.shared
    @ObservedObject var repo = KinoRepository.shared
    @ObservedObject var playback = PlaybackEngine.shared
    @ObservedObject var downloads = OfflineDownloadManager.shared
    @Environment(\.dismiss) private var dismiss

    @State private var showCastSheet = false

    init(movie: MovieItem) {
        _currentMovie = State(initialValue: movie)
    }

    private var relatedEpisodes: [MovieItem] {
        guard currentMovie.seasonNum > 0 else { return [] }
        let showPrefix = MovieTitleFormatter.searchQueryName(currentMovie.title).lowercased()
        guard showPrefix.count >= 2 else { return [] }
        return repo.allVisibleMovies
            .filter { $0.seasonNum > 0 && MovieTitleFormatter.searchQueryName($0.title).lowercased() == showPrefix }
            .sorted { ($0.seasonNum, $0.episodeNum) < ($1.seasonNum, $1.episodeNum) }
    }

    private var alternateVersions: [MovieItem] {
        repo.alternateVersions(for: currentMovie)
    }

    private var detectedAudioLanguages: [String] {
        MovieTitleFormatter.extractAudioLanguages(
            rawFilename: currentMovie.rawFilename,
            fallbackLanguage: currentMovie.meta.languages,
            category: currentMovie.category
        )
    }

    private func versionChipLabel(for alt: MovieItem, among list: [MovieItem]) -> String {
        let base = MovieTitleFormatter.versionBaseLabel(for: alt)
        let sameBase = list.filter { MovieTitleFormatter.versionBaseLabel(for: $0) == base }
        if sameBase.count <= 1 {
            return base
        }
        var extras: [String] = []
        let altLangs = MovieTitleFormatter.extractAudioLanguages(rawFilename: alt.rawFilename)
        if !altLangs.isEmpty {
            let distinctLangs = Set(sameBase.map { MovieTitleFormatter.extractAudioLanguages(rawFilename: $0.rawFilename).joined(separator: ",") })
            if distinctLangs.count > 1 {
                extras.append(altLangs.prefix(2).joined(separator: ", "))
            }
        }
        if alt.fileSizeBytes > 0 {
            extras.append(MovieTitleFormatter.formatSize(alt.fileSizeBytes))
        }
        if extras.isEmpty {
            return base
        }
        return "\(base) · \(extras.joined(separator: " · "))"
    }

    private var progress: WatchProgress? {
        settings.progressMap[currentMovie.mediaKey]
    }

    private var hasActiveResume: Bool {
        guard let prog = progress else { return false }
        return prog.positionSec >= 20 && !prog.isFinished
    }

    private var resumeButtonLabel: String {
        guard let prog = progress, prog.positionSec >= 20, !prog.isFinished else {
            return downloads.isDownloaded(currentMovie.mediaKey) ? "Play Offline" : "Play"
        }
        let remainingSec = prog.durationSec - prog.positionSec
        if prog.durationSec > 60 && remainingSec > 30 {
            let minsLeft = max(1, Int(ceil(remainingSec / 60.0)))
            if minsLeft >= 60 {
                let hrs = minsLeft / 60
                let rem = minsLeft % 60
                return rem > 0 ? "Resume · \(hrs)h \(rem)m left" : "Resume · \(hrs)h left"
            }
            return "Resume · \(minsLeft)m left"
        }
        return "Resume · \(MovieTitleFormatter.formatTimeSeconds(prog.positionSec))"
    }

    private var bookmarks: [SceneBookmark] {
        settings.bookmarks(for: currentMovie.mediaKey)
    }

    private var moreLikeThisMovies: [MovieItem] {
        let baseGenres = Set(
            currentMovie.meta.genres
                .lowercased()
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        )
        let currentTitleKey = currentMovie.title.lowercased()
        var seenTitles = Set<String>([currentTitleKey])

        let scored: [(MovieItem, Int)] = repo.allVisibleMovies.compactMap { candidate in
            guard candidate.mediaKey != currentMovie.mediaKey else { return nil }
            guard candidate.seasonNum == 0 else { return nil }
            let tKey = candidate.title.lowercased()
            guard !seenTitles.contains(tKey) else { return nil }

            var score = 0
            if candidate.category == currentMovie.category { score += 3 }
            if !baseGenres.isEmpty {
                let candGenres = Set(
                    candidate.meta.genres
                        .lowercased()
                        .split(separator: ",")
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                )
                score += baseGenres.intersection(candGenres).count * 4
            }
            if candidate.is4K == currentMovie.is4K { score += 1 }
            guard score > 0 else { return nil }
            seenTitles.insert(tKey)
            return (candidate, score)
        }

        return scored
            .sorted { lhs, rhs in
                if lhs.1 != rhs.1 { return lhs.1 > rhs.1 }
                return lhs.0.meta.rating > rhs.0.meta.rating
            }
            .prefix(12)
            .map(\.0)
    }

    private var metadataParts: [String] {
        var parts: [String] = []
        if !currentMovie.meta.year.isEmpty {
            parts.append(currentMovie.meta.year)
        }
        if !currentMovie.formattedDuration.isEmpty {
            parts.append(currentMovie.formattedDuration)
        }
        if !currentMovie.meta.genres.isEmpty {
            let shortGenres = currentMovie.meta.genres
                .split(separator: ",")
                .prefix(2)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .joined(separator: ", ")
            if !shortGenres.isEmpty {
                parts.append(shortGenres)
            }
        }
        return parts
    }

    private func launchPlayback(_ target: MovieItem, forceStartPosition: Double? = nil) {
        // Present top-level KinoPlayerWindow first so the sheet dismisses invisibly underneath (Zero Home-screen flash)
        playback.play(movie: target, forceStartPosition: forceStartPosition)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.26) {
            dismiss()
        }
    }

    var body: some View {
        NavigationStack {
            GeometryReader { proxy in
                let pageWidth = max(proxy.size.width, 320)

                ZStack {
                    // Ambient blurred poster backdrop so matte frosted glass buttons refract real color
                    ZStack {
                        Color(red: 0.03, green: 0.035, blue: 0.05)
                        KinoCachedImage(
                            urlString: currentMovie.displayPosterUrl,
                            fallbackUrlString: currentMovie.displayBackdropUrl
                        )
                        .frame(width: pageWidth, height: proxy.size.height)
                        .clipped()
                        .blur(radius: 65)
                        .opacity(0.26)
                        Color.black.opacity(0.42)
                    }
                    .ignoresSafeArea()

                    ScrollViewReader { scrollProxy in
                        ScrollView(.vertical, showsIndicators: false) {
                            VStack(alignment: .leading, spacing: 0) {
                                Color.clear
                                    .frame(height: 0)
                                    .id("movieDetailTop")

                                // Strictly Width-Bounded Hero Header (zero horizontal overflow/clipping)
                                ZStack(alignment: .bottomLeading) {
                                    KinoCachedImage(
                                        urlString: currentMovie.displayBackdropUrl,
                                        fallbackUrlString: currentMovie.displayPosterUrl
                                    )
                                    .frame(width: pageWidth, height: 360)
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
                                    .frame(width: pageWidth, height: 360)

                                    VStack(alignment: .leading, spacing: 10) {
                                        // Clean Tech & Category Badges
                                        ScrollView(.horizontal, showsIndicators: false) {
                                            HStack(spacing: 6) {
                                                Text(currentMovie.category.uppercased())
                                                    .font(.system(size: 10, weight: .bold, design: .rounded))
                                                    .tracking(0.8)
                                                    .foregroundStyle(.white.opacity(0.88))
                                                    .padding(.horizontal, 9)
                                                    .padding(.vertical, 4)
                                                    .frostedCapsule(strokeOpacity: 0.14)


                                                if downloads.isDownloaded(currentMovie.mediaKey) {
                                                    Label("Offline", systemImage: "arrow.down.circle.fill")
                                                        .font(.system(size: 10, weight: .bold, design: .rounded))
                                                        .foregroundStyle(.cyan)
                                                        .padding(.horizontal, 8)
                                                        .padding(.vertical, 4)
                                                        .frostedCapsule(strokeOpacity: 0.14)
                                                }
                                            }
                                        }

                                        Text(currentMovie.title)
                                            .font(.system(size: 26, weight: .bold, design: .rounded))
                                            .foregroundStyle(.white)
                                            .lineLimit(3)
                                            .fixedSize(horizontal: false, vertical: true)

                                        // Clean Apple TV+ Metadata Row: Year · Duration · Genres · ★ Rating (no raw size/filename)
                                        HStack(spacing: 6) {
                                            if !metadataParts.isEmpty {
                                                Text(metadataParts.joined(separator: " · "))
                                                    .lineLimit(1)
                                            }
                                            if currentMovie.meta.rating > 0.1 {
                                                if !metadataParts.isEmpty {
                                                    Text("·")
                                                }
                                                HStack(spacing: 3) {
                                                    Image(systemName: "star.fill")
                                                        .font(.system(size: 11))
                                                        .foregroundStyle(.yellow)
                                                    Text(String(format: "%.1f", currentMovie.meta.rating))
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
                                .frame(width: pageWidth, height: 360)

                                // Pure Matte Frosted Glass Action Buttons
                                VStack(spacing: 10) {
                                    HStack(spacing: 10) {
                                        Button {
                                            launchPlayback(currentMovie)
                                        } label: {
                                            HStack(spacing: 8) {
                                                Image(systemName: "play.fill")
                                                    .font(.system(size: 15, weight: .bold))
                                                Text(resumeButtonLabel)
                                                    .font(.system(size: 16, weight: .bold, design: .rounded))
                                                    .lineLimit(1)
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

                                        if hasActiveResume {
                                            Button {
                                                launchPlayback(currentMovie, forceStartPosition: 0)
                                            } label: {
                                                Image(systemName: "arrow.counterclockwise")
                                                    .font(.system(size: 16, weight: .semibold))
                                                    .foregroundStyle(.white)
                                                    .frame(width: 50, height: 50)
                                                    .frostedCircle(strokeOpacity: 0.16)
                                            }
                                            .buttonStyle(.plain)
                                            .accessibilityLabel("Start Over")
                                        }
                                    }

                                    HStack(spacing: 10) {
                                        Button {
                                            showCastSheet = true
                                        } label: {
                                            Label("Cast", systemImage: "tv.badge.wifi")
                                                .font(.subheadline.weight(.semibold))
                                                .foregroundStyle(.white)
                                                .frame(maxWidth: .infinity)
                                                .frame(height: 44)
                                                .frostedCapsule(strokeOpacity: 0.13)
                                        }
                                        .buttonStyle(.plain)

                                        Button {
                                            settings.toggleWatchlist(currentMovie.mediaKey)
                                        } label: {
                                            let saved = settings.isInWatchlist(currentMovie.mediaKey)
                                            Label(saved ? "Saved" : "Watchlist", systemImage: saved ? "checkmark" : "plus")
                                                .font(.subheadline.weight(.semibold))
                                                .foregroundStyle(.white)
                                                .frame(maxWidth: .infinity)
                                                .frame(height: 44)
                                                .frostedCapsule(strokeOpacity: 0.13)
                                        }
                                        .buttonStyle(.plain)
                                    }

                                    HStack(spacing: 10) {
                                        offlineDownloadButton

                                        Button {
                                            settings.toggleWatched(currentMovie.mediaKey)
                                        } label: {
                                            let watched = settings.isWatched(currentMovie.mediaKey)
                                            Label(watched ? "Watched" : "Mark Watched", systemImage: watched ? "checkmark.circle.fill" : "checkmark.circle")
                                                .font(.subheadline.weight(.semibold))
                                                .foregroundStyle(watched ? .green : .white)
                                                .lineLimit(1)
                                                .minimumScaleFactor(0.85)
                                                .frame(maxWidth: .infinity)
                                                .frame(height: 44)
                                                .frostedCapsule(strokeOpacity: 0.13)
                                        }
                                        .buttonStyle(.plain)
                                    }

                                    // Clean Available Versions Switcher (Quality / HDR / Dolby Vision / Differentiators)
                                    if !alternateVersions.isEmpty {
                                        let alts = alternateVersions
                                        VStack(alignment: .leading, spacing: 8) {
                                            Text("AVAILABLE VERSIONS")
                                                .font(.caption2.weight(.bold))
                                                .tracking(0.8)
                                                .foregroundStyle(.white.opacity(0.45))
                                                .padding(.top, 4)

                                            ScrollView(.horizontal, showsIndicators: false) {
                                                HStack(spacing: 8) {
                                                    ForEach(alts) { alt in
                                                        Button {
                                                            launchPlayback(alt)
                                                        } label: {
                                                            HStack(spacing: 6) {
                                                                Image(systemName: "play.fill")
                                                                    .font(.system(size: 10, weight: .bold))
                                                                Text(versionChipLabel(for: alt, among: alts))
                                                                    .font(.caption.weight(.bold))
                                                                    .lineLimit(1)
                                                            }
                                                            .foregroundStyle(.white)
                                                            .padding(.horizontal, 14)
                                                            .padding(.vertical, 9)
                                                            .frostedCapsule(strokeOpacity: 0.14)
                                                        }
                                                        .buttonStyle(.plain)
                                                    }
                                                }
                                            }
                                        }
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    }
                                }
                                .padding(.horizontal, 20)
                                .padding(.top, 6)

                                // Overview, Genres, Cast & Scene Bookmarks
                                VStack(alignment: .leading, spacing: 16) {
                                    if !currentMovie.meta.overview.isEmpty || !currentMovie.meta.genres.isEmpty || !currentMovie.meta.cast.isEmpty || !detectedAudioLanguages.isEmpty {
                                        VStack(alignment: .leading, spacing: 11) {
                                            if !currentMovie.meta.overview.isEmpty {
                                                Text(currentMovie.meta.overview)
                                                    .font(.subheadline)
                                                    .foregroundStyle(.white.opacity(0.88))
                                                    .lineSpacing(4)
                                            }

                                            if !detectedAudioLanguages.isEmpty {
                                                HStack(alignment: .top, spacing: 8) {
                                                    Text("Audio")
                                                        .foregroundStyle(.white.opacity(0.48))
                                                    Text(detectedAudioLanguages.joined(separator: ", "))
                                                        .foregroundStyle(.white.opacity(0.88))
                                                }
                                                .font(.footnote)
                                            }

                                            if !currentMovie.meta.genres.isEmpty {
                                                HStack(alignment: .top, spacing: 8) {
                                                    Text("Genres")
                                                        .foregroundStyle(.white.opacity(0.48))
                                                    Text(currentMovie.meta.genres)
                                                        .foregroundStyle(.white.opacity(0.88))
                                                }
                                                .font(.footnote)
                                            }

                                            if !currentMovie.meta.cast.isEmpty {
                                                HStack(alignment: .top, spacing: 8) {
                                                    Text("Starring")
                                                        .foregroundStyle(.white.opacity(0.48))
                                                    Text(currentMovie.meta.cast)
                                                        .foregroundStyle(.white.opacity(0.88))
                                                }
                                                .font(.footnote)
                                            }
                                        }
                                        .padding(16)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .frostedSurface(cornerRadius: 18, strokeOpacity: 0.10)
                                    }

                                    if !bookmarks.isEmpty {
                                        VStack(alignment: .leading, spacing: 10) {
                                            Text("Scene Bookmarks")
                                                .font(.headline)
                                                .foregroundStyle(.white)

                                            ForEach(bookmarks) { bm in
                                                HStack {
                                                    Button {
                                                        launchPlayback(currentMovie, forceStartPosition: bm.positionSec)
                                                    } label: {
                                                        HStack(spacing: 10) {
                                                            Image(systemName: "bookmark.fill")
                                                                .foregroundStyle(.cyan)
                                                            Text(MovieTitleFormatter.formatTimeSeconds(bm.positionSec))
                                                                .font(.caption.monospacedDigit().bold())
                                                                .foregroundStyle(.cyan)
                                                            Text(bm.label)
                                                                .font(.subheadline.weight(.medium))
                                                                .foregroundStyle(.white)
                                                        }
                                                    }
                                                    Spacer()
                                                    Button {
                                                        settings.removeBookmark(mediaKey: currentMovie.mediaKey, id: bm.id)
                                                    } label: {
                                                        Image(systemName: "trash")
                                                            .font(.caption)
                                                            .foregroundStyle(.red.opacity(0.8))
                                                    }
                                                }
                                                .padding(12)
                                                .frostedSurface(cornerRadius: 14, strokeOpacity: 0.10)
                                            }
                                        }
                                    }

                                    if relatedEpisodes.count > 1 {
                                        VStack(alignment: .leading, spacing: 10) {
                                            Text("Episodes")
                                                .font(.title3.bold())
                                                .foregroundStyle(.white)
                                                .padding(.top, 4)

                                            ForEach(relatedEpisodes) { ep in
                                                Button {
                                                    launchPlayback(ep)
                                                } label: {
                                                    HStack(spacing: 12) {
                                                        KinoCachedImage(urlString: ep.thumbnailUrl)
                                                            .frame(width: 112, height: 64)
                                                            .clipped()
                                                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                                        VStack(alignment: .leading, spacing: 3) {
                                                            Text("S\(ep.seasonNum) · E\(ep.episodeNum)")
                                                                .font(.caption.weight(.bold))
                                                                .foregroundStyle(.white.opacity(0.55))
                                                            Text(ep.title)
                                                                .font(.subheadline.weight(.semibold))
                                                                .foregroundStyle(.white)
                                                                .lineLimit(1)
                                                            if !ep.formattedDuration.isEmpty {
                                                                Text(ep.formattedDuration)
                                                                    .font(.caption2)
                                                                    .foregroundStyle(.white.opacity(0.5))
                                                            }
                                                        }
                                                        Spacer()
                                                        Image(systemName: "play.circle.fill")
                                                            .font(.title2)
                                                            .foregroundStyle(.white.opacity(0.85))
                                                    }
                                                    .padding(10)
                                                    .frostedSurface(cornerRadius: 14, strokeOpacity: 0.10)
                                                }
                                                .buttonStyle(.plain)
                                            }
                                        }
                                    }
                                }
                                .padding(.horizontal, 20)
                                .padding(.top, 18)

                                // "More Like This" Horizontal Shelf
                                let similar = moreLikeThisMovies
                                if !similar.isEmpty {
                                    VStack(alignment: .leading, spacing: 12) {
                                        Text("More Like This")
                                            .font(.system(size: 18, weight: .bold, design: .rounded))
                                            .foregroundStyle(.white)
                                            .padding(.horizontal, 20)

                                        ScrollView(.horizontal, showsIndicators: false) {
                                            LazyHStack(spacing: 12) {
                                                ForEach(similar) { item in
                                                    Button {
                                                        withAnimation(.easeInOut(duration: 0.22)) {
                                                            currentMovie = item
                                                            scrollProxy.scrollTo("movieDetailTop", anchor: .top)
                                                        }
                                                    } label: {
                                                        PosterCardView(movie: item, width: 108)
                                                    }
                                                    .buttonStyle(.plain)
                                                }
                                            }
                                            .padding(.horizontal, 20)
                                        }
                                    }
                                    .padding(.top, 22)
                                }

                                Spacer(minLength: 36)
                            }
                            .frame(width: pageWidth, alignment: .leading)
                        }
                    }
                }
            }
            .ignoresSafeArea(edges: .top)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        dismiss()
                    } label: {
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
            CastSheetView(movieToCast: currentMovie)
                .fontDesign(.rounded)
        }
    }

    @ViewBuilder
    private var offlineDownloadButton: some View {
        if let prog = downloads.activeProgress[currentMovie.mediaKey] {
            Button {
                downloads.cancelDownload(mediaKey: currentMovie.mediaKey)
            } label: {
                HStack(spacing: 6) {
                    ProgressView().tint(.cyan).scaleEffect(0.75)
                    Text("\(Int(prog * 100))% · Cancel")
                        .lineLimit(1)
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.cyan)
                .frame(maxWidth: .infinity)
                .frame(height: 44)
                .frostedCapsule(strokeOpacity: 0.14)
            }
            .buttonStyle(.plain)
        } else if downloads.isDownloaded(currentMovie.mediaKey) {
            Button {
                downloads.deleteDownload(mediaKey: currentMovie.mediaKey)
            } label: {
                Label("Remove Offline", systemImage: "trash")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.red.opacity(0.9))
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .frame(maxWidth: .infinity)
                    .frame(height: 44)
                    .frostedCapsule(strokeOpacity: 0.13)
            }
            .buttonStyle(.plain)
        } else {
            Button {
                downloads.startDownload(movie: currentMovie)
            } label: {
                Label("Download", systemImage: "arrow.down.circle")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity)
                    .frame(height: 44)
                    .frostedCapsule(strokeOpacity: 0.13)
            }
            .buttonStyle(.plain)
        }
    }
}
