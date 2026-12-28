import Foundation
import Combine

@MainActor
final class KinoRepository: ObservableObject {
    static let shared = KinoRepository()

    private var suppressRebuild = false

    @Published var mainMovies: [MovieItem] = [] {
        didSet { if !suppressRebuild { rebuildCatalogCaches() } }
    }
    @Published var vault4KMovies: [MovieItem] = [] {
        didSet { if !suppressRebuild { rebuildCatalogCaches() } }
    }
    @Published var isLoadingMain = false
    @Published var isLoadingVault = false
    @Published var statusMessage: String = ""
    @Published var errorMessage: String? = nil

    // Pre-computed cached catalog views so SwiftUI never recomputes regex grouping during scrolling or tab swipes!
    @Published private(set) var visibleMainMovies: [MovieItem] = []
    @Published private(set) var visibleVaultMovies: [MovieItem] = []
    @Published private(set) var allVisibleMovies: [MovieItem] = []
    @Published private(set) var groupedMainCatalog: [CatalogEntry] = []
    @Published private(set) var groupedVaultCatalog: [CatalogEntry] = []
    @Published private(set) var groupedAllCatalog: [CatalogEntry] = []
    @Published private(set) var heroEntries: [CatalogEntry] = []
    @Published private(set) var franchises: [FranchiseGroup] = []
    private var categoryCache: [String: [CatalogEntry]] = [:]

    private let photosClient = GooglePhotosClient()
    private let metadataClient = MetadataClient()
    private var metaCache: [String: EnrichedMeta] = [:]
    private var enrichTask: Task<Void, Never>?
    private var inFlightPriorityKeys: Set<String> = []
    private var restrictCancellable: AnyCancellable?

    private var cacheDir: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
    }
    private var mainCacheURL: URL { cacheDir.appendingPathComponent("kino_main_library_v1.json") }
    private var vaultCacheURL: URL { cacheDir.appendingPathComponent("kino_vault_4k_v1.json") }
    private var metaCacheURL: URL { cacheDir.appendingPathComponent("kino_enriched_meta_v2.json") }

    private init() {
        loadCachesFromDisk()
        restrictCancellable = KinoSettings.shared.$restrict18Plus
            .dropFirst()
            .sink { [weak self] _ in
                self?.rebuildCatalogCaches()
            }
    }

    private func rebuildCatalogCaches() {
        let restrict = KinoSettings.shared.restrict18Plus
        let visMain = mainMovies.filter { !restrict || !MovieCategorizer.isMatureContent($0) }
        let visVault = vault4KMovies.filter { !restrict || !MovieCategorizer.isMatureContent($0) }
        let visAll = visMain + visVault

        let gMain = SeriesGrouper.groupCatalog(visMain)
        let gVault = SeriesGrouper.groupCatalog(visVault)
        let gAll = SeriesGrouper.groupCatalog(visAll)

        visibleMainMovies = visMain
        visibleVaultMovies = visVault
        allVisibleMovies = visAll
        groupedMainCatalog = gMain
        groupedVaultCatalog = gVault
        groupedAllCatalog = gAll

        let withPosters = gMain.filter { !$0.representative.meta.posterUrl.isEmpty }
        let heroSrc = withPosters.count >= 5 ? withPosters : gMain
        heroEntries = Array(heroSrc.prefix(7))

        franchises = FranchiseAndVersionGrouper.detectFranchises(from: visAll)

        var catMap: [String: [CatalogEntry]] = [:]
        catMap[MovieCategorizer.catAll] = gMain
        catMap[MovieCategorizer.catWebSeries] = gMain.filter { $0.isSeries }
        for cat in MovieCategorizer.subCategories where cat != MovieCategorizer.catWebSeries {
            catMap[cat] = gMain.filter { !$0.isSeries && $0.category == cat }
        }
        categoryCache = catMap
    }

    var continueWatchingMovies: [MovieItem] {
        let progress = KinoSettings.shared.progressMap
        let active = allVisibleMovies.filter { m in
            guard let p = progress[m.mediaKey] else { return false }
            return p.positionSec >= 20 && !p.isFinished
        }
        return active.sorted { a, b in
            (progress[a.mediaKey]?.updatedAt ?? .distantPast) > (progress[b.mediaKey]?.updatedAt ?? .distantPast)
        }
    }

    var recentlyWatchedMovies: [MovieItem] {
        let progress = KinoSettings.shared.progressMap
        let finished = allVisibleMovies.filter { m in
            guard let p = progress[m.mediaKey] else { return false }
            return p.isFinished
        }
        return finished.sorted { a, b in
            (progress[a.mediaKey]?.updatedAt ?? .distantPast) > (progress[b.mediaKey]?.updatedAt ?? .distantPast)
        }
    }

    var watchedCount: Int {
        recentlyWatchedMovies.count
    }

    var downloadedMovies: [MovieItem] {
        let dl = OfflineDownloadManager.shared.downloads
        return allVisibleMovies.filter { dl[$0.mediaKey] != nil }
    }

    func entries(forCategory category: String) -> [CatalogEntry] {
        if category == MovieCategorizer.catWatchlist {
            return groupedAllCatalog.filter { entry in
                switch entry {
                case .movie(let m):
                    return KinoSettings.shared.isInWatchlist(m.mediaKey)
                case .series(let s):
                    return s.allEpisodesSorted.contains(where: { KinoSettings.shared.isInWatchlist($0.mediaKey) })
                }
            }
        }
        if category == "Downloads" {
            return downloadedMovies.map { .movie($0) }
        }
        return categoryCache[category] ?? []
    }

    func seriesGroup(containing movie: MovieItem) -> SeriesGroup? {
        for entry in groupedAllCatalog {
            if case .series(let group) = entry {
                if group.allEpisodesSorted.contains(where: { $0.id == movie.id || $0.mediaKey == movie.mediaKey }) {
                    return group
                }
            }
        }
        return nil
    }

    func nextEpisode(after movie: MovieItem) -> MovieItem? {
        guard let group = seriesGroup(containing: movie) else { return nil }
        let sorted = group.allEpisodesSorted
        if let idx = sorted.firstIndex(where: { $0.id == movie.id || $0.mediaKey == movie.mediaKey }),
           idx + 1 < sorted.count {
            return sorted[idx + 1]
        }
        return nil
    }

    func alternateVersions(for movie: MovieItem) -> [MovieItem] {
        FranchiseAndVersionGrouper.alternateVersions(for: movie, in: allVisibleMovies)
    }

    /// On-demand priority fetch when a visible card on Home or 4K Vault still has no poster.
    func prioritizePosterEnrichment(for movie: MovieItem) {
        guard movie.meta.posterUrl.isEmpty,
              !movie.title.hasPrefix("Movie #"),
              !movie.title.hasPrefix("Video #"),
              !inFlightPriorityKeys.contains(movie.mediaKey) else { return }

        inFlightPriorityKeys.insert(movie.mediaKey)
        let tmdbKey = KinoSettings.shared.tmdbApiKey
        let client = metadataClient

        Task.detached(priority: .utility) { [weak self] in
            let meta = await client.fetchMetadata(
                displayTitle: movie.title,
                rawFilename: movie.rawFilename,
                tmdbApiKey: tmdbKey
            )
            await MainActor.run {
                guard let self else { return }
                self.inFlightPriorityKeys.remove(movie.mediaKey)
                if let meta, !meta.posterUrl.isEmpty {
                    self.commitMetadataBatch([(movie.mediaKey, meta)])
                }
            }
        }
    }

    /// 1-Tap "Refresh Poster" context menu action — clears cached poster & re-fetches fresh artwork.
    func forceRefreshPoster(for movie: MovieItem) {
        let oldPoster = movie.meta.posterUrl
        let oldBackdrop = movie.meta.backdropUrl
        if !oldPoster.isEmpty { KinoImageMemoryCache.shared.remove(for: oldPoster) }
        if !oldBackdrop.isEmpty { KinoImageMemoryCache.shared.remove(for: oldBackdrop) }
        metaCache.removeValue(forKey: movie.mediaKey)
        inFlightPriorityKeys.insert(movie.mediaKey)

        let tmdbKey = KinoSettings.shared.tmdbApiKey
        let client = metadataClient
        Task.detached(priority: .userInitiated) { [weak self] in
            let meta = await client.fetchMetadata(
                displayTitle: movie.title,
                rawFilename: movie.rawFilename,
                tmdbApiKey: tmdbKey
            )
            await MainActor.run {
                guard let self else { return }
                self.inFlightPriorityKeys.remove(movie.mediaKey)
                if let meta {
                    self.commitMetadataBatch([(movie.mediaKey, meta)])
                }
            }
        }
    }

    func refreshAll(force: Bool = false) async {
        async let mainTask: Void = refreshMainLibrary(force: force)
        async let vaultTask: Void = refreshVault4K(force: force)
        _ = await (mainTask, vaultTask)
        startBackgroundMetadataEnrichment()
    }

    /// Full pull-to-refresh database sync: re-fetches both Google Photos albums in parallel,
    /// re-applies latest categorizer rules in a single batched rebuild, and resumes metadata enrichment.
    @discardableResult
    func pullToRefreshDatabase() async -> Int {
        isLoadingMain = false
        isLoadingVault = false
        async let mainTask: Void = refreshMainLibrary(force: true)
        async let vaultTask: Void = refreshVault4K(force: true)
        _ = await (mainTask, vaultTask)

        // Clear empty-poster cache entries & re-format CamelCase titles + re-apply latest categorizer rules
        metaCache = metaCache.filter { !$0.value.posterUrl.isEmpty }
        var updatedMain = mainMovies
        for idx in updatedMain.indices {
            if let raw = updatedMain[idx].rawFilename, !raw.isEmpty {
                updatedMain[idx].title = MovieTitleFormatter.formatDisplayTitle(raw)
            } else {
                updatedMain[idx].title = MovieTitleFormatter.formatDisplayTitle(updatedMain[idx].title)
            }
            updatedMain[idx].meta.category = MovieCategorizer.categoryFor(updatedMain[idx])
        }

        var updatedVault = vault4KMovies
        for idx in updatedVault.indices {
            if let raw = updatedVault[idx].rawFilename, !raw.isEmpty {
                updatedVault[idx].title = MovieTitleFormatter.formatDisplayTitle(raw)
            } else {
                updatedVault[idx].title = MovieTitleFormatter.formatDisplayTitle(updatedVault[idx].title)
            }
            updatedVault[idx].meta.category = MovieCategorizer.categoryFor(updatedVault[idx])
        }

        suppressRebuild = true
        mainMovies = updatedMain
        vault4KMovies = updatedVault
        suppressRebuild = false
        rebuildCatalogCaches()

        saveMoviesInBackground(mainMovies, to: mainCacheURL)
        saveMoviesInBackground(vault4KMovies, to: vaultCacheURL)
        startBackgroundMetadataEnrichment()
        return mainMovies.count + vault4KMovies.count
    }

    func refreshMainLibrary(force: Bool = false) async {
        if isLoadingMain { return }
        if !force && !mainMovies.isEmpty { return }
        isLoadingMain = true
        errorMessage = nil
        statusMessage = "Syncing Kino library…"

        let albumUrl = KinoSettings.shared.mainAlbumUrl
        let cookie = KinoSettings.shared.cookieHeader

        do {
            let result = try await photosClient.fetchAlbumMovies(
                albumUrl: albumUrl,
                cookie: cookie,
                albumId: KinoSettings.albumIdMain
            )
            var merged = applyCachedMeta(to: result.movies, existing: mainMovies)
            mainMovies = merged
            saveMoviesInBackground(merged, to: mainCacheURL)
            statusMessage = "Loaded \(merged.count) titles"
            isLoadingMain = false

            Task.detached(priority: .utility) { [weak self] in
                guard let self else { return }
                let missingNames = merged.filter { $0.rawFilename == nil || $0.title.hasPrefix("Movie #") }
                if !missingNames.isEmpty {
                    let resolvedNames = await self.photosClient.fetchFilenamesBatch(
                        albumUrl: albumUrl,
                        albumId: KinoSettings.albumIdMain,
                        movies: missingNames,
                        cookie: cookie
                    )
                    if !resolvedNames.isEmpty {
                        await MainActor.run {
                            for idx in merged.indices {
                                let key = merged[idx].mediaKey
                                if let info = resolvedNames[key] {
                                    merged[idx].rawFilename = info.rawFilename
                                    merged[idx].title = MovieTitleFormatter.formatDisplayTitle(info.rawFilename)
                                    if info.sizeBytes > 0 { merged[idx].fileSizeBytes = info.sizeBytes }
                                    if let dl = info.downloadUrl { merged[idx].cachedDownloadUrl = dl }
                                    let se = MovieTitleFormatter.parseSeasonEpisode(info.rawFilename)
                                    merged[idx].seasonNum = se.0
                                    merged[idx].episodeNum = se.1
                                }
                            }
                            merged = self.applyCachedMeta(to: merged, existing: self.mainMovies)
                            self.mainMovies = merged
                            self.saveMoviesInBackground(merged, to: self.mainCacheURL)
                        }
                    }
                }
                await MainActor.run {
                    self.startBackgroundMetadataEnrichment()
                }
            }
        } catch {
            isLoadingMain = false
            errorMessage = error.localizedDescription
            statusMessage = ""
        }
    }

    func refreshVault4K(force: Bool = false) async {
        if isLoadingVault { return }
        if !force && !vault4KMovies.isEmpty { return }
        isLoadingVault = true

        let albumUrl = KinoSettings.shared.vault4KAlbumUrl
        let cookie = KinoSettings.shared.cookieHeader

        do {
            let result = try await photosClient.fetchAlbumMovies(
                albumUrl: albumUrl,
                cookie: cookie,
                albumId: KinoSettings.albumId4KVault
            )
            var merged = applyCachedMeta(to: result.movies, existing: vault4KMovies)
            vault4KMovies = merged
            saveMoviesInBackground(merged, to: vaultCacheURL)
            isLoadingVault = false

            Task.detached(priority: .utility) { [weak self] in
                guard let self else { return }
                let missingNames = merged.filter { $0.rawFilename == nil || $0.title.hasPrefix("Movie #") }
                if !missingNames.isEmpty {
                    let resolvedNames = await self.photosClient.fetchFilenamesBatch(
                        albumUrl: albumUrl,
                        albumId: KinoSettings.albumId4KVault,
                        movies: missingNames,
                        cookie: cookie
                    )
                    if !resolvedNames.isEmpty {
                        await MainActor.run {
                            for idx in merged.indices {
                                let key = merged[idx].mediaKey
                                if let info = resolvedNames[key] {
                                    merged[idx].rawFilename = info.rawFilename
                                    merged[idx].title = MovieTitleFormatter.formatDisplayTitle(info.rawFilename)
                                    if info.sizeBytes > 0 { merged[idx].fileSizeBytes = info.sizeBytes }
                                    if let dl = info.downloadUrl { merged[idx].cachedDownloadUrl = dl }
                                    let se = MovieTitleFormatter.parseSeasonEpisode(info.rawFilename)
                                    merged[idx].seasonNum = se.0
                                    merged[idx].episodeNum = se.1
                                }
                            }
                            merged = self.applyCachedMeta(to: merged, existing: self.vault4KMovies)
                            self.vault4KMovies = merged
                            self.saveMoviesInBackground(merged, to: self.vaultCacheURL)
                        }
                    }
                }
                await MainActor.run {
                    self.startBackgroundMetadataEnrichment()
                }
            }
        } catch {
            isLoadingVault = false
        }
    }

    func resolveStream(for movie: MovieItem, qualityOverride: StreamQualityPreference? = nil) async throws -> ResolvedStream {
        let albumUrl = movie.albumId == KinoSettings.albumId4KVault
            ? KinoSettings.shared.vault4KAlbumUrl
            : KinoSettings.shared.mainAlbumUrl
        let pref = qualityOverride ?? (movie.albumId == KinoSettings.albumId4KVault ? .smartAuto4K : KinoSettings.shared.preferredQuality)
        return try await photosClient.resolvePlayableStream(
            albumUrl: albumUrl,
            movie: movie,
            cookie: KinoSettings.shared.cookieHeader,
            preference: pref
        )
    }

    func clearCacheAndReload() async {
        try? FileManager.default.removeItem(at: mainCacheURL)
        try? FileManager.default.removeItem(at: vaultCacheURL)
        try? FileManager.default.removeItem(at: metaCacheURL)
        metaCache = [:]
        mainMovies = []
        vault4KMovies = []
        await refreshAll(force: true)
    }

    /// Strict LOWEST priority (.background QoS) interleaved Main + 4K Vault poster enrichment
    /// using 3 concurrent background workers + batched commits so 120fps scrolling never hitches.
    private func startBackgroundMetadataEnrichment() {
        enrichTask?.cancel()
        let tmdbKey = KinoSettings.shared.tmdbApiKey

        let needMain = mainMovies.filter { m in
            guard !m.title.hasPrefix("Movie #") && !m.title.hasPrefix("Video #") else { return false }
            guard let cached = metaCache[m.mediaKey] else { return true }
            return cached.posterUrl.isEmpty
        }
        let needVault = vault4KMovies.filter { m in
            guard !m.title.hasPrefix("Movie #") && !m.title.hasPrefix("Video #") else { return false }
            guard let cached = metaCache[m.mediaKey] else { return true }
            return cached.posterUrl.isEmpty
        }

        // Interleave 4K Vault with Main Library so 4K posters populate immediately!
        var interleaved: [MovieItem] = []
        let maxCount = max(needMain.count, needVault.count)
        for i in 0..<maxCount {
            if i < needVault.count { interleaved.append(needVault[i]) }
            if i < needMain.count { interleaved.append(needMain[i]) }
        }
        guard !interleaved.isEmpty else { return }

        let client = metadataClient
        enrichTask = Task.detached(priority: .background) { [weak self] in
            // Gentle startup delay so initial UI & tab interactions stay 100% butter-smooth
            try? await Task.sleep(nanoseconds: 1_000_000_000)

            let chunkSize = 6
            var idx = 0
            while idx < interleaved.count {
                if Task.isCancelled { break }

                // Pause poster fetching while user is watching full-screen video
                while await MainActor.run(body: { PlaybackEngine.shared.isPresented }) {
                    if Task.isCancelled { return }
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                }

                let end = min(idx + chunkSize, interleaved.count)
                let slice = Array(interleaved[idx..<end])
                idx = end

                // Fetch up to 3 posters concurrently at .background priority
                var batch: [(String, EnrichedMeta)] = []
                await withTaskGroup(of: (String, EnrichedMeta?).self) { group in
                    var active = 0
                    var nextIndex = 0

                    while nextIndex < slice.count || active > 0 {
                        while active < 3 && nextIndex < slice.count {
                            let movie = slice[nextIndex]
                            nextIndex += 1
                            active += 1
                            group.addTask(priority: .background) {
                                let meta = await client.fetchMetadata(
                                    displayTitle: movie.title,
                                    rawFilename: movie.rawFilename,
                                    tmdbApiKey: tmdbKey
                                )
                                return (movie.mediaKey, meta)
                            }
                        }
                        if let (key, meta) = await group.next() {
                            active -= 1
                            if let meta, !meta.posterUrl.isEmpty {
                                batch.append((key, meta))
                            }
                        }
                    }
                }

                if !batch.isEmpty && !Task.isCancelled {
                    await self?.commitMetadataBatch(batch)
                }

                // Yield politely to UI thread
                try? await Task.sleep(nanoseconds: 150_000_000)
            }
        }
    }

    private func commitMetadataBatch(_ batch: [(String, EnrichedMeta)]) {
        var mainCopy = mainMovies
        var vaultCopy = vault4KMovies
        var mainIndexByKey: [String: Int] = [:]
        mainIndexByKey.reserveCapacity(mainCopy.count)
        for (idx, item) in mainCopy.enumerated() {
            mainIndexByKey[item.mediaKey] = idx
        }
        var vaultIndexByKey: [String: Int] = [:]
        vaultIndexByKey.reserveCapacity(vaultCopy.count)
        for (idx, item) in vaultCopy.enumerated() {
            vaultIndexByKey[item.mediaKey] = idx
        }

        var mainChanged = false
        var vaultChanged = false
        for (mediaKey, meta) in batch {
            metaCache[mediaKey] = meta
            if let idx = mainIndexByKey[mediaKey] {
                mainCopy[idx].meta = meta
                mainChanged = true
            }
            if let idx = vaultIndexByKey[mediaKey] {
                vaultCopy[idx].meta = meta
                vaultChanged = true
            }
        }

        if mainChanged || vaultChanged {
            suppressRebuild = true
            if mainChanged { mainMovies = mainCopy }
            if vaultChanged { vault4KMovies = vaultCopy }
            suppressRebuild = false
            rebuildCatalogCaches()

            saveMetaCacheInBackground()
            if mainChanged { saveMoviesInBackground(mainCopy, to: mainCacheURL) }
            if vaultChanged { saveMoviesInBackground(vaultCopy, to: vaultCacheURL) }
        }
    }

    private func applyCachedMeta(to items: [MovieItem], existing: [MovieItem]) -> [MovieItem] {
        let existingByKey = Dictionary(existing.map { ($0.mediaKey, $0) }, uniquingKeysWith: { _, latest in latest })
        return items.map { item in
            var copy = item
            if let old = existingByKey[item.mediaKey] {
                if copy.rawFilename == nil, let oldFn = old.rawFilename {
                    copy.rawFilename = oldFn
                    copy.title = MovieTitleFormatter.formatDisplayTitle(oldFn)
                    copy.seasonNum = old.seasonNum
                    copy.episodeNum = old.episodeNum
                }
                if copy.fileSizeBytes == 0 { copy.fileSizeBytes = old.fileSizeBytes }
                if copy.meta.posterUrl.isEmpty { copy.meta = old.meta }
            }
            if let cached = metaCache[item.mediaKey] {
                copy.meta = cached
            }
            if let raw = copy.rawFilename, !raw.isEmpty {
                copy.title = MovieTitleFormatter.formatDisplayTitle(raw)
            } else if !copy.title.isEmpty {
                copy.title = MovieTitleFormatter.formatDisplayTitle(copy.title)
            }
            return copy
        }
    }

    private func loadCachesFromDisk() {
        suppressRebuild = true
        if let data = try? Data(contentsOf: metaCacheURL),
           let decoded = try? JSONDecoder().decode([String: EnrichedMeta].self, from: data) {
            metaCache = decoded
        }
        if let data = try? Data(contentsOf: mainCacheURL),
           let decoded = try? JSONDecoder().decode([MovieItem].self, from: data) {
            mainMovies = applyCachedMeta(to: decoded, existing: [])
        }
        if let data = try? Data(contentsOf: vaultCacheURL),
           let decoded = try? JSONDecoder().decode([MovieItem].self, from: data) {
            vault4KMovies = applyCachedMeta(to: decoded, existing: [])
        }
        suppressRebuild = false
        rebuildCatalogCaches()
    }

    private func saveMoviesInBackground(_ movies: [MovieItem], to url: URL) {
        Task.detached(priority: .background) {
            if let data = try? JSONEncoder().encode(movies) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    private func saveMetaCacheInBackground() {
        let snapshot = metaCache
        let url = metaCacheURL
        Task.detached(priority: .background) {
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }
}
