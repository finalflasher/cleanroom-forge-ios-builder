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

    private var allAvailableVersions: [MovieItem] {
        var raw = [currentMovie]
        for alt in alternateVersions where !raw.contains(where: { $0.mediaKey == alt.mediaKey }) {
            raw.append(alt)
        }
        // Prioritize Main Library over Archives, then deduplicate identical (quality, languages) copies
        let sorted = raw.sorted { lhs, rhs in
            if lhs.mediaKey == currentMovie.mediaKey { return true }
            if rhs.mediaKey == currentMovie.mediaKey { return false }
            let lMain = lhs.albumId == KinoSettings.albumIdMain
            let rMain = rhs.albumId == KinoSettings.albumIdMain
            if lMain != rMain { return lMain }
            return lhs.fileSizeBytes > rhs.fileSizeBytes
        }
        var seenKeys = Set<String>()
        var unique: [MovieItem] = []
        for item in sorted {
            let base = MovieTitleFormatter.versionBaseLabel(for: item).lowercased()
            let langs = versionLanguagesLabel(for: item).lowercased()
            let dedupKey = "\(base)|\(langs)"
            if seenKeys.insert(dedupKey).inserted {
                unique.append(item)
            }
        }
        return unique
    }

    private func versionQualityLabel(for item: MovieItem, among list: [MovieItem]) -> String {
        MovieTitleFormatter.versionBaseLabel(for: item)
    }

    private func versionLanguagesLabel(for item: MovieItem) -> String {
        let langs = MovieTitleFormatter.extractAudioLanguages(
            rawFilename: item.rawFilename,
            fallbackLanguage: item.meta.languages,
            category: item.category
        )
        return langs.joined(separator: ", ")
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

        let allowArchives = settings.showArchivesTab || currentMovie.albumId == KinoSettings.albumId4KVault
        let scored: [(MovieItem, Int)] = repo.allVisibleMovies.compactMap { candidate in
            guard candidate.mediaKey != currentMovie.mediaKey else { return nil }
            guard candidate.seasonNum == 0 else { return nil }
            if !allowArchives && candidate.albumId == KinoSettings.albumId4KVault { return nil }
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
        ZStack(alignment: .top) {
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

                                // Apple TV+ Tall Full-Bleed Centered Hero Header (poster fitted cleanly below Dynamic Island bottom so zero heads cut off)
                                ZStack(alignment: .bottom) {
                                    KinoCachedImage(
                                        urlString: currentMovie.displayPosterUrl,
                                        fallbackUrlString: currentMovie.displayBackdropUrl
                                    )
                                    .frame(width: pageWidth, height: 436, alignment: .top)
                                    .clipped()
                                    .mask(
                                        LinearGradient(
                                            stops: [
                                                .init(color: .clear, location: 0.0),
                                                .init(color: .white.opacity(0.42), location: 0.04),
                                                .init(color: .white.opacity(0.88), location: 0.085),
                                                .init(color: .white, location: 0.105),
                                                .init(color: .white, location: 1.0)
                                            ],
                                            startPoint: .top,
                                            endPoint: .bottom
                                        )
                                    )
                                    .padding(.top, 14)

                                    LinearGradient(
                                        stops: [
                                            .init(color: .clear, location: 0.0),
                                            .init(color: .clear, location: 0.45),
                                            .init(color: Color(red: 0.03, green: 0.035, blue: 0.05).opacity(0.70), location: 0.76),
                                            .init(color: Color(red: 0.03, green: 0.035, blue: 0.05), location: 1.0)
                                        ],
                                        startPoint: .top,
                                        endPoint: .bottom
                                    )
                                    .frame(width: pageWidth, height: 450)

                                    VStack(spacing: 8) {
                                        if downloads.isDownloaded(currentMovie.mediaKey) {
                                            Label("Offline Ready", systemImage: "arrow.down.circle.fill")
                                                .font(.system(size: 10.5, weight: .bold, design: .rounded))
                                                .foregroundStyle(.white.opacity(0.9))
                                                .padding(.horizontal, 10)
                                                .padding(.vertical, 4)
                                                .frostedCapsule(strokeOpacity: 0.14)
                                        }

                                        Text(currentMovie.title)
                                            .font(.system(size: 28, weight: .bold, design: .rounded))
                                            .foregroundStyle(.white)
                                            .multilineTextAlignment(.center)
                                            .lineLimit(3)
                                            .fixedSize(horizontal: false, vertical: true)

                                        // Clean Apple TV+ Centered Metadata Row: Category · Year · Duration · ★ Rating
                                        HStack(spacing: 6) {
                                            let headerMeta = ([currentMovie.category] + metadataParts).filter { !$0.isEmpty }
                                            if !headerMeta.isEmpty {
                                                Text(headerMeta.joined(separator: " · "))
                                                    .lineLimit(1)
                                            }
                                            if currentMovie.meta.rating > 0.1 {
                                                Text("·")
                                                HStack(spacing: 3) {
                                                    Image(systemName: "star.fill")
                                                        .font(.system(size: 10.5))
                                                        .foregroundStyle(.white.opacity(0.85))
                                                    Text(String(format: "%.1f", currentMovie.meta.rating))
                                                        .foregroundStyle(.white.opacity(0.90))
                                                }
                                            }
                                        }
                                        .font(.system(size: 13.5, weight: .medium, design: .rounded))
                                        .foregroundStyle(.white.opacity(0.72))
                                    }
                                    .frame(width: pageWidth - 40, alignment: .center)
                                    .padding(.horizontal, 20)
                                    .padding(.bottom, 16)
                                }
                                .frame(width: pageWidth, height: 450)

                                // Apple TV+ Solid White Primary Play Pill + Frosted Secondary Actions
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
                                            .foregroundStyle(.black)
                                            .frame(maxWidth: .infinity)
                                            .frame(height: 50)
                                            .background(Color.white, in: Capsule())
                                            .shadow(color: .black.opacity(0.32), radius: 12, y: 4)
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

                                        offlineDownloadButton
                                    }

                                    // Clean Available Versions Switcher with per-version quality + exact audio languages
                                    let versions = allAvailableVersions
                                    if !versions.isEmpty {
                                        VStack(alignment: .leading, spacing: 8) {
                                            Text("AVAILABLE VERSIONS")
                                                .font(.caption2.weight(.bold))
                                                .tracking(0.8)
                                                .foregroundStyle(.white.opacity(0.45))
                                                .padding(.top, 4)

                                            ScrollView(.horizontal, showsIndicators: false) {
                                                HStack(spacing: 9) {
                                                    ForEach(versions) { ver in
                                                        let langText = versionLanguagesLabel(for: ver)
                                                        Button {
                                                            launchPlayback(ver)
                                                        } label: {
                                                            VStack(alignment: .leading, spacing: 3) {
                                                                HStack(spacing: 6) {
                                                                    Image(systemName: "play.fill")
                                                                        .font(.system(size: 9.5, weight: .bold))
                                                                    Text(versionQualityLabel(for: ver, among: versions))
                                                                        .font(.caption.weight(.bold))
                                                                        .lineLimit(1)
                                                                }
                                                                .foregroundStyle(.white)

                                                                if !langText.isEmpty {
                                                                    Text(langText)
                                                                        .font(.system(size: 11, weight: .medium, design: .rounded))
                                                                        .foregroundStyle(.white.opacity(0.68))
                                                                        .lineLimit(1)
                                                                }
                                                            }
                                                            .padding(.horizontal, 14)
                                                            .padding(.vertical, 9)
                                                            .frostedSurface(cornerRadius: 14, strokeOpacity: 0.14)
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

                                // Clean Apple TV+ Borderless Editorial Info (no redundant Audio box)
                                VStack(alignment: .leading, spacing: 16) {
                                    if !currentMovie.meta.overview.isEmpty || !currentMovie.meta.genres.isEmpty || !currentMovie.meta.cast.isEmpty {
                                        VStack(alignment: .leading, spacing: 12) {
                                            Rectangle()
                                                .fill(Color.white.opacity(0.08))
                                                .frame(height: 0.5)

                                            if !currentMovie.meta.overview.isEmpty {
                                                Text(currentMovie.meta.overview)
                                                    .font(.subheadline)
                                                    .foregroundStyle(.white.opacity(0.84))
                                                    .lineSpacing(4)
                                            }

                                            if !currentMovie.meta.genres.isEmpty {
                                                HStack(alignment: .top, spacing: 8) {
                                                    Text("Genres")
                                                        .foregroundStyle(.white.opacity(0.45))
                                                    Text(currentMovie.meta.genres)
                                                        .foregroundStyle(.white.opacity(0.84))
                                                }
                                                .font(.footnote)
                                            }

                                            if !currentMovie.meta.cast.isEmpty {
                                                HStack(alignment: .top, spacing: 8) {
                                                    Text("Starring")
                                                        .foregroundStyle(.white.opacity(0.45))
                                                    Text(currentMovie.meta.cast)
                                                        .foregroundStyle(.white.opacity(0.84))
                                                }
                                                .font(.footnote)
                                            }
                                        }
                                        .frame(maxWidth: .infinity, alignment: .leading)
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

        KinoExtendedTopPosterBlur(
            posterUrl: currentMovie.displayPosterUrl,
            fallbackUrl: currentMovie.displayBackdropUrl
        )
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
