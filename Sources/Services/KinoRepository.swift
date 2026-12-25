import Foundation
import Combine

@MainActor
final class KinoRepository: ObservableObject {
    static let shared = KinoRepository()

    @Published var mainMovies: [MovieItem] = []
    @Published var vault4KMovies: [MovieItem] = []
    @Published var isLoadingMain = false
    @Published var isLoadingVault = false
    @Published var statusMessage: String = ""
    @Published var errorMessage: String? = nil

    private let photosClient = GooglePhotosClient()
    private let metadataClient = MetadataClient()
    private var metaCache: [String: EnrichedMeta] = [:]
    private var enrichTask: Task<Void, Never>?

    private var cacheDir: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
    }
    private var mainCacheURL: URL { cacheDir.appendingPathComponent("kino_main_library_v1.json") }
    private var vaultCacheURL: URL { cacheDir.appendingPathComponent("kino_vault_4k_v1.json") }
    private var metaCacheURL: URL { cacheDir.appendingPathComponent("kino_enriched_meta_v2.json") }

    private init() {
        loadCachesFromDisk()
    }

    var visibleMainMovies: [MovieItem] {
        let restrict = KinoSettings.shared.restrict18Plus
        return mainMovies.filter { !restrict || !MovieCategorizer.isMatureContent($0) }
    }

    var visibleVaultMovies: [MovieItem] {
        let restrict = KinoSettings.shared.restrict18Plus
        return vault4KMovies.filter { !restrict || !MovieCategorizer.isMatureContent($0) }
    }

    var allVisibleMovies: [MovieItem] {
        visibleMainMovies + visibleVaultMovies
    }

    var groupedMainCatalog: [CatalogEntry] {
        SeriesGrouper.groupCatalog(visibleMainMovies)
    }

    var groupedVaultCatalog: [CatalogEntry] {
        SeriesGrouper.groupCatalog(visibleVaultMovies)
    }

    var groupedAllCatalog: [CatalogEntry] {
        SeriesGrouper.groupCatalog(allVisibleMovies)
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

    var heroEntries: [CatalogEntry] {
        let all = groupedMainCatalog
        let withPosters = all.filter { !$0.representative.meta.posterUrl.isEmpty }
        let source = withPosters.count >= 5 ? withPosters : all
        return Array(source.prefix(7))
    }

    func entries(forCategory category: String) -> [CatalogEntry] {
        if category == MovieCategorizer.catAll { return groupedMainCatalog }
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
        if category == MovieCategorizer.catWebSeries {
            return groupedMainCatalog.filter { $0.isSeries }
        }
        return groupedMainCatalog.filter { !$0.isSeries && $0.category == category }
    }

    func refreshAll(force: Bool = false) async {
        await refreshMainLibrary(force: force)
        await refreshVault4K(force: force)
        // Always check for missing posters on launch
        startBackgroundMetadataEnrichment()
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
            saveMovies(merged, to: mainCacheURL)
            statusMessage = "Loaded \(merged.count) titles"
            isLoadingMain = false

            Task {
                let missingNames = merged.filter { $0.rawFilename == nil || $0.title.hasPrefix("Movie #") }
                if !missingNames.isEmpty {
                    let resolvedNames = await photosClient.fetchFilenamesBatch(
                        albumUrl: albumUrl,
                        albumId: KinoSettings.albumIdMain,
                        movies: missingNames,
                        cookie: cookie
                    )
                    if !resolvedNames.isEmpty {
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
                        merged = applyCachedMeta(to: merged, existing: mainMovies)
                        mainMovies = merged
                        saveMovies(merged, to: mainCacheURL)
                    }
                }
                startBackgroundMetadataEnrichment()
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
            saveMovies(merged, to: vaultCacheURL)
            isLoadingVault = false

            Task {
                let missingNames = merged.filter { $0.rawFilename == nil || $0.title.hasPrefix("Movie #") }
                if !missingNames.isEmpty {
                    let resolvedNames = await photosClient.fetchFilenamesBatch(
                        albumUrl: albumUrl,
                        albumId: KinoSettings.albumId4KVault,
                        movies: missingNames,
                        cookie: cookie
                    )
                    if !resolvedNames.isEmpty {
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
                        merged = applyCachedMeta(to: merged, existing: vault4KMovies)
                        vault4KMovies = merged
                        saveMovies(merged, to: vaultCacheURL)
                    }
                }
                startBackgroundMetadataEnrichment()
            }
        } catch {
            isLoadingVault = false
        }
    }

    func resolveStream(for movie: MovieItem, qualityOverride: StreamQualityPreference? = nil) async throws -> ResolvedStream {
        let albumUrl = movie.albumId == KinoSettings.albumId4KVault
            ? KinoSettings.shared.vault4KAlbumUrl
            : KinoSettings.shared.mainAlbumUrl
        let pref = qualityOverride ?? (movie.albumId == KinoSettings.albumId4KVault ? .original4K : KinoSettings.shared.preferredQuality)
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

    private func startBackgroundMetadataEnrichment() {
        enrichTask?.cancel()
        enrichTask = Task {
            let tmdbKey = KinoSettings.shared.tmdbApiKey
            // Re-enrich any movie missing cache OR missing a real posterUrl
            let targets = (mainMovies + vault4KMovies).filter { m in
                guard !m.title.hasPrefix("Movie #") else { return false }
                guard let cached = metaCache[m.mediaKey] else { return true }
                return cached.posterUrl.isEmpty
            }
            guard !targets.isEmpty else { return }

            var updatedCount = 0
            for movie in targets {
                if Task.isCancelled { break }
                if let meta = await metadataClient.fetchMetadata(
                    displayTitle: movie.title,
                    rawFilename: movie.rawFilename,
                    tmdbApiKey: tmdbKey
                ) {
                    metaCache[movie.mediaKey] = meta
                    applyMetaToLists(mediaKey: movie.mediaKey, meta: meta)
                    updatedCount += 1
                    if updatedCount % 4 == 0 {
                        saveMetaCache()
                        saveMovies(mainMovies, to: mainCacheURL)
                        saveMovies(vault4KMovies, to: vaultCacheURL)
                    }
                }
            }
            if updatedCount > 0 {
                saveMetaCache()
                saveMovies(mainMovies, to: mainCacheURL)
                saveMovies(vault4KMovies, to: vaultCacheURL)
            }
        }
    }

    private func applyMetaToLists(mediaKey: String, meta: EnrichedMeta) {
        if let idx = mainMovies.firstIndex(where: { $0.mediaKey == mediaKey }) {
            mainMovies[idx].meta = meta
        }
        if let idx = vault4KMovies.firstIndex(where: { $0.mediaKey == mediaKey }) {
            vault4KMovies[idx].meta = meta
        }
    }

    private func applyCachedMeta(to items: [MovieItem], existing: [MovieItem]) -> [MovieItem] {
        let existingByKey = Dictionary(uniqueKeysWithValues: existing.map { ($0.mediaKey, $0) })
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
            return copy
        }
    }

    private func loadCachesFromDisk() {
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
    }

    private func saveMovies(_ movies: [MovieItem], to url: URL) {
        if let data = try? JSONEncoder().encode(movies) {
            try? data.write(to: url, options: .atomic)
        }
    }

    private func saveMetaCache() {
        if let data = try? JSONEncoder().encode(metaCache) {
            try? data.write(to: metaCacheURL, options: .atomic)
        }
    }
}
