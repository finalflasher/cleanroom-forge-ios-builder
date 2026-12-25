import Foundation

struct SeasonGroup: Identifiable, Hashable {
    var id: Int { seasonNumber }
    let seasonNumber: Int
    let episodes: [MovieItem]

    var title: String {
        seasonNumber > 0 ? "Season \(seasonNumber)" : "Specials"
    }

    var episodeCountLabel: String {
        episodes.count == 1 ? "1 Episode" : "\(episodes.count) Episodes"
    }
}

struct SeriesGroup: Identifiable, Hashable {
    var id: String { showKey }
    let showKey: String
    let showTitle: String
    let representative: MovieItem
    let seasons: [SeasonGroup]

    var totalEpisodes: Int {
        seasons.reduce(0) { $0 + $1.episodes.count }
    }

    var badgeText: String {
        if seasons.count > 1 {
            return "\(seasons.count) Seasons • \(totalEpisodes) Eps"
        }
        return totalEpisodes == 1 ? "1 Ep" : "\(totalEpisodes) Eps"
    }

    var shortBadgeText: String {
        if seasons.count > 1 {
            return "\(seasons.count)S · \(totalEpisodes)E"
        }
        return "\(totalEpisodes) Eps"
    }

    var allEpisodesSorted: [MovieItem] {
        seasons.flatMap { $0.episodes }
    }
}

enum CatalogEntry: Identifiable, Hashable {
    case movie(MovieItem)
    case series(SeriesGroup)

    var id: String {
        switch self {
        case .movie(let m): return "m_\(m.id)"
        case .series(let s): return "s_\(s.id)"
        }
    }

    var representative: MovieItem {
        switch self {
        case .movie(let m): return m
        case .series(let s): return s.representative
        }
    }

    var displayTitle: String {
        switch self {
        case .movie(let m): return m.title
        case .series(let s): return s.showTitle
        }
    }

    var category: String {
        switch self {
        case .movie(let m): return m.category
        case .series: return MovieCategorizer.catWebSeries
        }
    }

    var isSeries: Bool {
        if case .series = self { return true }
        return false
    }
}

enum SeriesGrouper {
    /// Clubs episodes of the same series into a single nested Series -> Seasons -> Episodes entry,
    /// while preserving original recency order and keeping standalone movies untouched.
    static func groupCatalog(_ items: [MovieItem]) -> [CatalogEntry] {
        var seriesBuckets: [String: [MovieItem]] = [:]
        var seriesTitles: [String: String] = [:]
        var orderedTokens: [(isSeries: Bool, key: String, movie: MovieItem?)] = []
        var emittedSeriesKeys = Set<String>()

        for item in items {
            let parsedSE = effectiveSeasonEpisode(for: item)
            let isEp = parsedSE.season > 0 || parsedSE.episode > 0 || item.category == MovieCategorizer.catWebSeries
            if isEp {
                let rawShow = extractShowName(for: item)
                let key = normalizeKey(rawShow)
                if !key.isEmpty {
                    seriesBuckets[key, default: []].append(item)
                    if seriesTitles[key] == nil || rawShow.count < (seriesTitles[key]?.count ?? 999) {
                        seriesTitles[key] = rawShow
                    }
                    if emittedSeriesKeys.insert(key).inserted {
                        orderedTokens.append((true, key, nil))
                    }
                    continue
                }
            }
            orderedTokens.append((false, item.id, item))
        }

        var entries: [CatalogEntry] = []
        for token in orderedTokens {
            if token.isSeries {
                guard let eps = seriesBuckets[token.key], !eps.isEmpty else { continue }
                let showTitle = seriesTitles[token.key] ?? eps[0].title
                // Pick best representative (prefer one with enriched poster & overview)
                let rep = eps.first(where: { !$0.meta.posterUrl.isEmpty && !$0.meta.overview.isEmpty })
                    ?? eps.first(where: { !$0.meta.posterUrl.isEmpty })
                    ?? eps[0]

                // Group episodes by Season -> sorted by Episode number
                var bySeason: [Int: [MovieItem]] = [:]
                for ep in eps {
                    let se = effectiveSeasonEpisode(for: ep)
                    let sNum = se.season > 0 ? se.season : 1
                    bySeason[sNum, default: []].append(ep)
                }
                let seasons: [SeasonGroup] = bySeason.keys.sorted().map { sNum in
                    let sortedEps = (bySeason[sNum] ?? []).sorted { a, b in
                        let ea = effectiveSeasonEpisode(for: a).episode
                        let eb = effectiveSeasonEpisode(for: b).episode
                        if ea != eb { return ea < eb }
                        return a.title.localizedCaseInsensitiveCompare(b.title) == .orderedAscending
                    }
                    return SeasonGroup(seasonNumber: sNum, episodes: sortedEps)
                }

                let group = SeriesGroup(
                    showKey: token.key,
                    showTitle: showTitle,
                    representative: rep,
                    seasons: seasons
                )
                entries.append(.series(group))
            } else if let m = token.movie {
                entries.append(.movie(m))
            }
        }
        return entries
    }

    static func effectiveSeasonEpisode(for item: MovieItem) -> (season: Int, episode: Int) {
        if item.seasonNum > 0 || item.episodeNum > 0 {
            return (item.seasonNum, item.episodeNum)
        }
        let fromFile = MovieTitleFormatter.parseSeasonEpisode(item.rawFilename ?? item.title)
        if fromFile.0 > 0 || fromFile.1 > 0 {
            return (fromFile.0, fromFile.1)
        }
        return (0, 0)
    }

    static func extractShowName(for item: MovieItem) -> String {
        let base = MovieTitleFormatter.searchQueryName(item.title)
        if !base.isEmpty && !base.hasPrefix("Movie #") {
            return base
        }
        if let raw = item.rawFilename {
            let fromRaw = MovieTitleFormatter.searchQueryName(raw)
            if !fromRaw.isEmpty { return fromRaw }
        }
        return item.title
    }

    static func cleanEpisodeDisplayTitle(for ep: MovieItem, showTitle: String, fetchedTitle: String? = nil) -> String {
        let se = effectiveSeasonEpisode(for: ep)
        let prefix = se.episode > 0 ? String(format: "E%02d", se.episode) : "Episode"

        if let real = fetchedTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !real.isEmpty {
            return "\(prefix) · \(real)"
        }

        // Try extracting clean episode subtitle after SxxExx in rawFilename
        let source = (ep.rawFilename ?? ep.title)
            .replacingOccurrences(of: "_", with: " ")
        if let regex = try? NSRegularExpression(pattern: "(?:S\\d{1,2}[\\s._-]*E\\d{1,3}|\\d{1,2}x\\d{2}|Episode[\\s._-]*\\d{1,3})", options: [.caseInsensitive]),
           let match = MovieTitleFormatter.firstMatch(regex, in: source),
           let range = Range(match.range, in: source),
           range.upperBound < source.endIndex {
            let tail = MovieTitleFormatter.cleanEpisodeSubtitle(String(source[range.upperBound...]))
            if tail.count >= 2 && tail.lowercased() != showTitle.lowercased() {
                return "\(prefix) · \(tail)"
            }
        }
        return se.episode > 0 ? "Episode \(se.episode)" : MovieTitleFormatter.formatDisplayTitle(ep.title)
    }

    private static func normalizeKey(_ text: String) -> String {
        text.lowercased()
            .replacingOccurrences(of: "&", with: "and")
            .replacingOccurrences(of: "[^a-z0-9]", with: "", options: .regularExpression)
    }
}
