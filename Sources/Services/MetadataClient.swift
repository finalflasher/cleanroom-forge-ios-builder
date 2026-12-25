import Foundation

struct EpisodeMeta: Equatable, Sendable {
    let title: String
    let thumbnailUrl: String
    let overview: String
}

actor MetadataClient {
    static let shared = MetadataClient()
    private var episodeCache: [String: [String: EpisodeMeta]] = [:]
    private static let wikiUA = "KinoIOS/1.4 (iOS; https://github.com/finalflasher/cleanroom-forge-ios-builder)"
    private static let stopWords: Set<String> = ["the", "a", "an", "of", "and", "in", "on", "to", "for", "part", "vol", "chapter"]
    private static let validImdbQids: Set<String> = ["movie", "feature", "tvseries", "tvminiseries", "tvmovie", "tvspecial", "short", "video"]
    private static let wikiFilmSignals = [
        "film", "movie", "television series", "tv series", "web series", "miniseries",
        "animated", "anime", "sitcom", "documentary", "motion picture", "drama series",
        "directed by", "starring", "box office", "streaming series", "hindi", "bollywood", "upcoming"
    ]

    private let session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 10
        cfg.timeoutIntervalForResource = 16
        return URLSession(configuration: cfg)
    }()

    private struct WikiInfo {
        var posterUrl = ""
        var backdropUrl = ""
        var description = ""
        var overview = ""
        var year = ""
        var wikibaseId = ""
        var genresHint = ""
    }

    func fetchMetadata(displayTitle: String, rawFilename: String?, tmdbApiKey: String) async -> EnrichedMeta? {
        let queryName = MovieTitleFormatter.searchQueryName(displayTitle)
        guard queryName.count >= 2, !queryName.hasPrefix("Movie #"), !queryName.hasPrefix("Video #") else { return nil }

        let year = MovieTitleFormatter.extractYear(rawFilename ?? displayTitle)
        let isSeries = MovieTitleFormatter.parseSeasonEpisode(rawFilename ?? displayTitle).0 > 0
        let aliases = buildSearchAliases(queryName)

        // 1. Optional TMDB (if user supplied API key)
        if !tmdbApiKey.isEmpty {
            for alias in aliases {
                if let tmdb = await fetchFromTmdb(query: alias, rawFilename: rawFilename, year: year, isSeries: isSeries, apiKey: tmdbApiKey),
                   !tmdb.posterUrl.isEmpty {
                    return tmdb
                }
            }
        }

        // 2. Primary Zero-Key High-Res Poster + Backdrop + Overview: Cinemeta (Stremio) + Metahub
        for alias in aliases {
            if let cm = await fetchFromCinemeta(query: alias, rawFilename: rawFilename, year: year, isSeries: isSeries),
               !cm.posterUrl.isEmpty {
                return cm
            }
        }

        // 3. Secondary Zero-Key Poster + Cast: IMDb Suggestion API across smart aliases
        var imdbMeta: EnrichedMeta? = nil
        for alias in aliases {
            if let hit = await fetchFromImdb(query: alias, rawFilename: rawFilename, year: year, isSeries: isSeries), !hit.posterUrl.isEmpty {
                imdbMeta = hit
                break
            }
        }

        // 4. Wikipedia Action Search (Overview + Infobox Poster + Wikidata QID)
        var wikiInfo: WikiInfo? = nil
        for alias in aliases {
            if let hit = await fetchFromWikipedia(query: alias, year: year, isSeries: isSeries) {
                wikiInfo = hit
                break
            }
        }

        // 4b. Wikidata Direct Search (finds upcoming/Indian films even when Wikipedia article is short)
        var resolvedQId = wikiInfo?.wikibaseId ?? ""
        if resolvedQId.isEmpty && (imdbMeta == nil || imdbMeta?.posterUrl.isEmpty == true) {
            for alias in aliases.prefix(3) {
                if let qId = await searchWikidataEntity(query: alias, year: year, isSeries: isSeries) {
                    resolvedQId = qId
                    break
                }
            }
        }

        // 4c. Wikidata -> IMDb P345 Bridge (IMDb + Metahub) + Wikimedia P18 Image Fallback
        if (imdbMeta == nil || imdbMeta?.posterUrl.isEmpty == true), !resolvedQId.isEmpty {
            let (imdbId, commonsImage) = await fetchWikidataClaims(qId: resolvedQId)
            if let imdbId {
                if let bridged = await fetchFromImdbById(imdbId: imdbId, query: queryName, rawFilename: rawFilename, year: year, isSeries: isSeries),
                   !bridged.posterUrl.isEmpty {
                    imdbMeta = bridged
                } else {
                    // Metahub direct poster & backdrop from verified IMDb ID
                    let cat = MovieCategorizer.inferFromMetadata(
                        title: queryName,
                        rawFilename: rawFilename,
                        overview: "\(wikiInfo?.description ?? "") \(wikiInfo?.overview ?? "")",
                        genres: wikiInfo?.genresHint ?? "",
                        cast: "",
                        isSeriesHint: isSeries
                    )
                    imdbMeta = EnrichedMeta(
                        posterUrl: "https://images.metahub.space/poster/medium/\(imdbId)/img",
                        backdropUrl: "https://images.metahub.space/background/medium/\(imdbId)/img",
                        year: wikiInfo?.year.isEmpty == false ? wikiInfo!.year : year,
                        overview: wikiInfo?.overview ?? "",
                        genres: wikiInfo?.genresHint ?? "",
                        category: cat
                    )
                }
            } else if let commonsImage, !commonsImage.isEmpty {
                if wikiInfo == nil {
                    wikiInfo = WikiInfo(posterUrl: commonsImage, backdropUrl: commonsImage, year: year, wikibaseId: resolvedQId)
                } else if wikiInfo?.posterUrl.isEmpty == true {
                    wikiInfo?.posterUrl = commonsImage
                    wikiInfo?.backdropUrl = commonsImage
                }
            }
        }

        if var imdb = imdbMeta {
            let mergedOverview = (wikiInfo?.overview.isEmpty == false ? wikiInfo!.overview : imdb.overview)
            let wikiDesc = wikiInfo?.description ?? ""
            imdb.overview = mergedOverview
            imdb.posterUrl = imdb.posterUrl.isEmpty ? (wikiInfo?.posterUrl ?? "") : imdb.posterUrl
            imdb.backdropUrl = imdb.backdropUrl.isEmpty ? (wikiInfo?.backdropUrl.isEmpty == false ? wikiInfo!.backdropUrl : imdb.posterUrl) : imdb.backdropUrl
            imdb.genres = imdb.genres.isEmpty ? (wikiInfo?.genresHint ?? "") : imdb.genres
            imdb.year = imdb.year.isEmpty ? (wikiInfo?.year.isEmpty == false ? wikiInfo!.year : year) : imdb.year
            imdb.category = MovieCategorizer.inferFromMetadata(
                title: queryName,
                rawFilename: rawFilename,
                overview: "\(wikiDesc) \(mergedOverview)".trimmingCharacters(in: .whitespaces),
                genres: imdb.genres,
                cast: imdb.cast,
                qid: imdb.category == MovieCategorizer.catWebSeries ? "tvSeries" : "",
                isSeriesHint: isSeries
            )
            return imdb
        }

        // 5. Series Backup: TVMaze
        if isSeries {
            for alias in aliases {
                if var tv = await fetchFromTvMaze(query: alias, year: year), !tv.posterUrl.isEmpty {
                    if tv.overview.isEmpty { tv.overview = wikiInfo?.overview ?? "" }
                    tv.category = MovieCategorizer.catWebSeries
                    return tv
                }
            }
        }

        // 6. Wikipedia / Wikimedia Verified Poster
        if let w = wikiInfo, !w.posterUrl.isEmpty {
            let cat = MovieCategorizer.inferFromMetadata(
                title: queryName,
                rawFilename: rawFilename,
                overview: "\(w.description) \(w.overview)",
                genres: w.genresHint,
                cast: "",
                isSeriesHint: isSeries
            )
            return EnrichedMeta(
                posterUrl: w.posterUrl,
                backdropUrl: w.backdropUrl.isEmpty ? w.posterUrl : w.backdropUrl,
                year: w.year.isEmpty ? year : w.year,
                overview: w.overview,
                genres: w.genresHint,
                category: cat
            )
        }

        // 7. Apple iTunes Movies & TV (India IN -> US) across all aliases
        for alias in aliases {
            var itunes = await fetchFromItunes(query: alias, year: year, country: "IN", media: isSeries ? "tvShow" : "movie")
            if itunes == nil {
                itunes = await fetchFromItunes(query: alias, year: year, country: "US", media: isSeries ? "tvShow" : "movie")
            }
            if var hit = itunes, !hit.posterUrl.isEmpty {
                let ov = wikiInfo?.overview.isEmpty == false ? wikiInfo!.overview : hit.overview
                hit.overview = ov
                hit.category = MovieCategorizer.inferFromMetadata(
                    title: queryName,
                    rawFilename: rawFilename,
                    overview: "\(wikiInfo?.description ?? "") \(ov)",
                    genres: hit.genres,
                    cast: hit.cast,
                    isSeriesHint: isSeries
                )
                return hit
            }
        }

        // 8. Anime / Animated Backup: Jikan (MyAnimeList)
        for alias in aliases.prefix(2) {
            if var mal = await fetchFromJikan(query: alias, year: year), !mal.posterUrl.isEmpty {
                if mal.overview.isEmpty { mal.overview = wikiInfo?.overview ?? "" }
                return mal
            }
        }

        // 9. Bollywood / Indian Soundtrack Poster Fallback (Apple iTunes IN Original Motion Picture Soundtrack)
        if !isSeries {
            for alias in aliases.prefix(3) {
                if let ostArt = await fetchBollywoodSoundtrackArt(query: alias, year: year) {
                    let cat = MovieCategorizer.inferFromMetadata(
                        title: queryName,
                        rawFilename: rawFilename,
                        overview: "\(wikiInfo?.description ?? "") \(wikiInfo?.overview ?? "")",
                        genres: wikiInfo?.genresHint ?? "",
                        cast: "",
                        isSeriesHint: false
                    )
                    return EnrichedMeta(
                        posterUrl: ostArt,
                        backdropUrl: ostArt,
                        year: wikiInfo?.year.isEmpty == false ? wikiInfo!.year : year,
                        overview: wikiInfo?.overview ?? "",
                        genres: wikiInfo?.genresHint ?? "",
                        category: cat
                    )
                }
            }
        }

        // 10. Relaxed IMDb pass (for brand-new upcoming titles with slightly different subtitle wording)
        for alias in aliases.prefix(3) {
            if let relaxed = await fetchFromImdb(query: alias, rawFilename: rawFilename, year: year, isSeries: isSeries, minThreshold: 50),
               !relaxed.posterUrl.isEmpty {
                var merged = relaxed
                if merged.overview.isEmpty { merged.overview = wikiInfo?.overview ?? "" }
                return merged
            }
        }

        // 11. YouTube Thumbnail Fallback (Blender Open Movies, YouTube short films & indie videos)
        if let yt = await fetchFromYouTube(query: queryName, rawFilename: rawFilename, year: year, isSeries: isSeries) {
            var merged = yt
            if merged.overview.isEmpty, let w = wikiInfo {
                merged.overview = w.overview
            }
            if merged.genres.isEmpty, let w = wikiInfo {
                merged.genres = w.genresHint
            }
            return merged
        }

        if let w = wikiInfo {
            let cat = MovieCategorizer.inferFromMetadata(
                title: queryName,
                rawFilename: rawFilename,
                overview: "\(w.description) \(w.overview)",
                genres: w.genresHint,
                cast: "",
                isSeriesHint: isSeries
            )
            return EnrichedMeta(
                year: w.year.isEmpty ? year : w.year,
                overview: w.overview,
                genres: w.genresHint,
                category: cat
            )
        }

        return nil
    }

    // MARK: - Providers

    /// Zero-key Cinemeta + Metahub lookup (returns crisp portrait poster, 16:9 backdrop, overview, rating, genres & cast)
    private func fetchFromCinemeta(query: String, rawFilename: String?, year: String, isSeries: Bool) async -> EnrichedMeta? {
        let type = isSeries ? "series" : "movie"
        guard let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else { return nil }
        let urlStr = "https://v3-cinemeta.strem.io/catalog/\(type)/top/search=\(encoded).json"
        guard let json = await httpGetJson(urlStr),
              let metas = json["metas"] as? [[String: Any]], !metas.isEmpty else { return nil }

        var bestObj: [String: Any]? = nil
        var bestScore = 62
        for (idx, item) in metas.prefix(10).enumerated() {
            let name = item["name"] as? String ?? ""
            let imdbId = item["imdb_id"] as? String ?? (item["id"] as? String ?? "")
            let poster = item["poster"] as? String ?? ""
            guard imdbId.hasPrefix("tt") || poster.hasPrefix("http") else { continue }

            let releaseInfo = item["releaseInfo"] as? String ?? (item["year"] as? String ?? "")
            let candYear = Int(MovieTitleFormatter.extractYear(releaseInfo)) ?? 0
            let base = matchTitleAndYear(targetTitle: query, candidateTitle: name, targetYear: year, candidateYear: candYear)
            guard base >= 62 else { continue }
            let score = base - idx * 2
            if score > bestScore {
                bestScore = score
                bestObj = item
            }
        }

        guard let best = bestObj else { return nil }
        let imdbId = best["imdb_id"] as? String ?? (best["id"] as? String ?? "")
        let rawPoster = best["poster"] as? String ?? ""
        let rawBg = best["background"] as? String ?? ""

        let posterUrl: String
        if rawPoster.hasPrefix("http") {
            posterUrl = rawPoster
        } else if imdbId.hasPrefix("tt") {
            posterUrl = "https://images.metahub.space/poster/medium/\(imdbId)/img"
        } else {
            return nil
        }

        let backdropUrl: String
        if rawBg.hasPrefix("http") {
            backdropUrl = rawBg
        } else if imdbId.hasPrefix("tt") {
            backdropUrl = "https://images.metahub.space/background/medium/\(imdbId)/img"
        } else {
            backdropUrl = posterUrl
        }

        let overview = best["description"] as? String ?? ""
        let releaseInfo = best["releaseInfo"] as? String ?? ""
        let resolvedYear = MovieTitleFormatter.extractYear(releaseInfo)
        let genresArr = best["genres"] as? [String] ?? []
        let genresStr = genresArr.prefix(3).joined(separator: ", ")
        let castArr = best["cast"] as? [String] ?? []
        let castStr = castArr.prefix(4).joined(separator: ", ")
        let rating = Double(best["imdbRating"] as? String ?? "") ?? 0.0

        let cat = MovieCategorizer.inferFromMetadata(
            title: best["name"] as? String ?? query,
            rawFilename: rawFilename,
            overview: overview,
            genres: genresStr,
            cast: castStr,
            qid: isSeries ? "tvSeries" : "movie",
            isSeriesHint: isSeries
        )

        return EnrichedMeta(
            posterUrl: posterUrl,
            backdropUrl: backdropUrl,
            rating: rating,
            year: resolvedYear.isEmpty ? year : resolvedYear,
            overview: overview,
            genres: genresStr,
            cast: castStr,
            category: cat
        )
    }

    private func fetchFromTmdb(query: String, rawFilename: String?, year: String, isSeries: Bool, apiKey: String) async -> EnrichedMeta? {
        let endpoint = isSeries ? "tv" : "movie"
        guard let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) else { return nil }
        let yearParam = year.isEmpty ? "" : (isSeries ? "&first_air_date_year=\(year)" : "&year=\(year)")
        let urlStr = "https://api.themoviedb.org/3/search/\(endpoint)?api_key=\(apiKey)&query=\(encoded)\(yearParam)"
        guard let json = await httpGetJson(urlStr),
              let results = json["results"] as? [[String: Any]],
              let first = results.first else { return nil }

        let posterPath = first["poster_path"] as? String ?? ""
        let backdropPath = first["backdrop_path"] as? String ?? ""
        let posterUrl = posterPath.hasPrefix("/") ? "https://image.tmdb.org/t/p/w500\(posterPath)" : ""
        let backdropUrl = backdropPath.hasPrefix("/") ? "https://image.tmdb.org/t/p/w1280\(backdropPath)" : ""
        let overview = first["overview"] as? String ?? ""
        let origLang = first["original_language"] as? String ?? ""
        let dateStr = (first[isSeries ? "first_air_date" : "release_date"] as? String) ?? ""
        let rating = first["vote_average"] as? Double ?? 0.0
        let tmdbId = first["id"] as? Int ?? 0
        let adult = first["adult"] as? Bool ?? false
        let title = (first[isSeries ? "name" : "title"] as? String) ?? query

        let cat = MovieCategorizer.inferFromMetadata(
            title: title,
            rawFilename: rawFilename,
            overview: overview,
            genres: "",
            cast: "",
            originalLanguage: origLang,
            isSeriesHint: isSeries
        )

        return EnrichedMeta(
            posterUrl: posterUrl,
            backdropUrl: backdropUrl.isEmpty ? posterUrl : backdropUrl,
            rating: rating,
            year: String(dateStr.prefix(4)),
            overview: overview,
            tmdbId: tmdbId,
            isMature: adult,
            category: cat
        )
    }

    private func fetchFromImdb(query: String, rawFilename: String?, year: String, isSeries: Bool, minThreshold: Int = 58) async -> EnrichedMeta? {
        let candidates = year.isEmpty ? [query] : ["\(query) \(year)", query]
        for q in candidates {
            let slug = q.lowercased()
                .replacingOccurrences(of: "[^a-z0-9\\s]", with: " ", options: .regularExpression)
                .replacingOccurrences(of: "\\s+", with: "_", options: .regularExpression)
                .trimmingCharacters(in: CharacterSet(charactersIn: "_"))
            guard !slug.isEmpty else { continue }
            let firstChar = slug.first(where: { $0.isLetter || $0.isNumber }) ?? "x"
            guard let encoded = slug.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else { continue }
            let urlStr = "https://v3.sg.media-imdb.com/suggestion/\(firstChar)/\(encoded).json"
            guard let json = await httpGetJson(urlStr),
                  let arr = json["d"] as? [[String: Any]] else { continue }

            var bestObj: [String: Any]? = nil
            var bestScore = minThreshold
            for (idx, item) in arr.enumerated() {
                let id = item["id"] as? String ?? ""
                guard id.hasPrefix("tt") else { continue }
                let img = (item["i"] as? [String: Any])?["imageUrl"] as? String ?? ""
                guard img.hasPrefix("http") else { continue }
                let qid = (item["qid"] as? String ?? "").lowercased()
                if !qid.isEmpty && !Self.validImdbQids.contains(qid) { continue }
                let title = item["l"] as? String ?? ""
                let itemYr = item["y"] as? Int ?? 0
                let base = matchTitleAndYear(targetTitle: query, candidateTitle: title, targetYear: year, candidateYear: itemYr)
                guard base >= minThreshold else { continue }
                var score = base - idx * 2
                if isSeries && ["tvseries", "tvminiseries"].contains(qid) { score += 20 }
                else if !isSeries && ["movie", "feature"].contains(qid) { score += 15 }
                if score > bestScore {
                    bestScore = score
                    bestObj = item
                }
            }

            if let best = bestObj {
                let imdbId = best["id"] as? String ?? ""
                let rawImg = (best["i"] as? [String: Any])?["imageUrl"] as? String ?? ""
                let itemYr = (best["y"] as? Int).flatMap { $0 > 1900 ? String($0) : nil } ?? year
                let cast = best["s"] as? String ?? ""
                let qid = best["qid"] as? String ?? ""
                let cat = MovieCategorizer.inferFromMetadata(title: query, rawFilename: rawFilename, overview: "", genres: "", cast: cast, qid: qid, isSeriesHint: isSeries)
                let metahubBg = imdbId.hasPrefix("tt") ? "https://images.metahub.space/background/medium/\(imdbId)/img" : resizeImdbImage(rawImg, width: 1080)
                return EnrichedMeta(
                    posterUrl: resizeImdbImage(rawImg, width: 540),
                    backdropUrl: metahubBg,
                    year: itemYr,
                    cast: cast,
                    category: cat
                )
            }
        }
        return nil
    }

    private func fetchFromWikipedia(query: String, year: String, isSeries: Bool) async -> WikiInfo? {
        let typeHint = isSeries ? "TV series" : "film"
        let queries = year.isEmpty
            ? ["\(query) \(typeHint)", "\(query) Hindi film", query]
            : ["\(query) \(year) \(typeHint)", "\(query) \(typeHint)", "\(query) \(year)"]
        for sq in queries {
            guard let encoded = sq.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) else { continue }
            let urlStr = "https://en.wikipedia.org/w/api.php?action=query&format=json&generator=search&gsrsearch=\(encoded)&gsrlimit=5&prop=pageimages|extracts|description|pageprops&piprop=thumbnail|original&pilicense=any&pithumbsize=600&ppprop=wikibase_item&exintro=1&explaintext=1&exchars=420"
            guard let json = await httpGetJson(urlStr, userAgent: Self.wikiUA),
                  let pages = (json["query"] as? [String: Any])?["pages"] as? [String: [String: Any]] else { continue }

            var best: WikiInfo? = nil
            var bestScore = 58
            for (_, page) in pages {
                let rawTitle = page["title"] as? String ?? ""
                if rawTitle.localizedCaseInsensitiveContains("disambiguation") { continue }
                let desc = page["description"] as? String ?? ""
                let extract = (page["extract"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let checkText = "\(desc.lowercased()) \(extract.prefix(320).lowercased())"
                guard Self.wikiFilmSignals.contains(where: { checkText.contains($0) }) else { continue }

                let cleanTitle = rawTitle.replacingOccurrences(of: "\\s*\\([^)]*\\)\\s*$", with: "", options: .regularExpression).trimmingCharacters(in: .whitespaces)
                let wikiYrStr = MovieTitleFormatter.extractYear("\(rawTitle) \(desc) \(extract.prefix(160))")
                let score = matchTitleAndYear(targetTitle: query, candidateTitle: cleanTitle, targetYear: year, candidateYear: Int(wikiYrStr) ?? 0)
                guard score >= 58 else { continue }

                let rawThumb = (page["thumbnail"] as? [String: Any])?["source"] as? String ?? ""
                let rawOrig = (page["original"] as? [String: Any])?["source"] as? String ?? ""
                let thumb = isValidPosterUrl(rawThumb) ? rawThumb : ""
                let orig = isValidPosterUrl(rawOrig) ? rawOrig : ""
                let hasPoster = !thumb.isEmpty || !orig.isEmpty
                let finalScore = score + (hasPoster ? 14 : 0) - ((page["index"] as? Int ?? 1) * 2)
                if finalScore > bestScore {
                    bestScore = finalScore
                    let qId = (page["pageprops"] as? [String: Any])?["wikibase_item"] as? String ?? ""
                    best = WikiInfo(
                        posterUrl: thumb.isEmpty ? orig : thumb,
                        backdropUrl: orig.isEmpty ? thumb : orig,
                        description: desc,
                        overview: extract,
                        year: wikiYrStr,
                        wikibaseId: qId,
                        genresHint: inferGenresFromWikiText("\(desc) \(extract)")
                    )
                }
            }
            if let best { return best }
        }
        return nil
    }

    private func searchWikidataEntity(query: String, year: String, isSeries: Bool) async -> String? {
        guard let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) else { return nil }
        let urlStr = "https://www.wikidata.org/w/api.php?action=wbsearchentities&search=\(encoded)&language=en&format=json&limit=6"
        guard let json = await httpGetJson(urlStr, userAgent: Self.wikiUA),
              let results = json["search"] as? [[String: Any]] else { return nil }
        for item in results {
            let desc = (item["description"] as? String ?? "").lowercased()
            let label = item["label"] as? String ?? ""
            guard Self.wikiFilmSignals.contains(where: { desc.contains($0) }) else { continue }
            let itemYr = Int(MovieTitleFormatter.extractYear(desc)) ?? 0
            if matchTitleAndYear(targetTitle: query, candidateTitle: label, targetYear: year, candidateYear: itemYr) >= 58,
               let qId = item["id"] as? String, qId.hasPrefix("Q") {
                return qId
            }
        }
        return nil
    }

    private func fetchWikidataClaims(qId: String) async -> (String?, String?) {
        guard qId.hasPrefix("Q") else { return (nil, nil) }
        let urlStr = "https://www.wikidata.org/w/api.php?action=wbgetentities&ids=\(qId)&props=claims&format=json"
        guard let json = await httpGetJson(urlStr, userAgent: Self.wikiUA),
              let entities = json["entities"] as? [String: Any],
              let entity = entities[qId] as? [String: Any],
              let claims = entity["claims"] as? [String: Any] else { return (nil, nil) }

        var imdbId: String? = nil
        if let p345 = claims["P345"] as? [[String: Any]] {
            for item in p345 {
                if let mainsnak = item["mainsnak"] as? [String: Any],
                   let dv = mainsnak["datavalue"] as? [String: Any],
                   let val = dv["value"] as? String, val.hasPrefix("tt") {
                    imdbId = val
                    break
                }
            }
        }

        var imageUrl: String? = nil
        if let p18 = claims["P18"] as? [[String: Any]] {
            for item in p18 {
                if let mainsnak = item["mainsnak"] as? [String: Any],
                   let dv = mainsnak["datavalue"] as? [String: Any],
                   let filename = dv["value"] as? String, !filename.isEmpty,
                   !filename.lowercased().hasSuffix(".svg") {
                    let underscored = filename.replacingOccurrences(of: " ", with: "_")
                    if let enc = underscored.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) {
                        imageUrl = "https://commons.wikimedia.org/wiki/Special:FilePath/\(enc)?width=600"
                        break
                    }
                }
            }
        }

        return (imdbId, imageUrl)
    }

    private func fetchFromImdbById(imdbId: String, query: String, rawFilename: String?, year: String, isSeries: Bool) async -> EnrichedMeta? {
        guard imdbId.hasPrefix("tt") else { return nil }
        let urlStr = "https://v3.sg.media-imdb.com/suggestion/t/\(imdbId.lowercased()).json"
        guard let json = await httpGetJson(urlStr),
              let arr = json["d"] as? [[String: Any]] else { return nil }
        for item in arr {
            guard (item["id"] as? String)?.lowercased() == imdbId.lowercased() else { continue }
            let rawImg = (item["i"] as? [String: Any])?["imageUrl"] as? String ?? ""
            guard rawImg.hasPrefix("http") else { continue }
            let itemYr = (item["y"] as? Int).flatMap { $0 > 1900 ? String($0) : nil } ?? year
            let cast = item["s"] as? String ?? ""
            let qid = item["qid"] as? String ?? ""
            let cat = MovieCategorizer.inferFromMetadata(title: query, rawFilename: rawFilename, overview: "", genres: "", cast: cast, qid: qid, isSeriesHint: isSeries)
            return EnrichedMeta(
                posterUrl: resizeImdbImage(rawImg, width: 540),
                backdropUrl: "https://images.metahub.space/background/medium/\(imdbId)/img",
                year: itemYr,
                cast: cast,
                category: cat
            )
        }
        return nil
    }

    private func fetchFromTvMaze(query: String, year: String) async -> EnrichedMeta? {
        guard let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) else { return nil }
        guard let json = await httpGetJson("https://api.tvmaze.com/singlesearch/shows?q=\(encoded)") else { return nil }
        let name = json["name"] as? String ?? ""
        guard matchTitleAndYear(targetTitle: query, candidateTitle: name, targetYear: year, candidateYear: 0) >= 56 else { return nil }
        let img = (json["image"] as? [String: Any])?["original"] as? String
            ?? (json["image"] as? [String: Any])?["medium"] as? String ?? ""
        let summary = (json["summary"] as? String ?? "").replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        let rating = (json["rating"] as? [String: Any])?["average"] as? Double ?? 0.0
        let premiered = json["premiered"] as? String ?? ""
        let genres = (json["genres"] as? [String] ?? []).prefix(3).joined(separator: ", ")
        return EnrichedMeta(
            posterUrl: img,
            backdropUrl: img,
            rating: rating,
            year: String(premiered.prefix(4)),
            overview: summary,
            genres: genres,
            category: MovieCategorizer.catWebSeries
        )
    }

    private func fetchFromItunes(query: String, year: String, country: String, media: String = "movie") async -> EnrichedMeta? {
        guard let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) else { return nil }
        let urlStr = "https://itunes.apple.com/search?term=\(encoded)&country=\(country)&media=\(media)&limit=6"
        guard let json = await httpGetJson(urlStr),
              let results = json["results"] as? [[String: Any]] else { return nil }
        for item in results {
            let name = (item["trackName"] as? String) ?? (item["collectionName"] as? String) ?? ""
            let release = item["releaseDate"] as? String ?? ""
            let itemYr = Int(release.prefix(4)) ?? 0
            guard matchTitleAndYear(targetTitle: query, candidateTitle: name, targetYear: year, candidateYear: itemYr) >= 60 else { continue }
            let rawArt = item["artworkUrl100"] as? String ?? ""
            let art = rawArt.replacingOccurrences(of: "100x100bb", with: "600x900bb")
            guard art.hasPrefix("http") else { continue }
            return EnrichedMeta(
                posterUrl: art,
                backdropUrl: rawArt.replacingOccurrences(of: "100x100bb", with: "1200x1200bb"),
                year: itemYr > 1900 ? String(itemYr) : year,
                overview: (item["longDescription"] as? String) ?? (item["shortDescription"] as? String) ?? "",
                genres: item["primaryGenreName"] as? String ?? ""
            )
        }
        return nil
    }

    private func fetchFromJikan(query: String, year: String) async -> EnrichedMeta? {
        guard let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) else { return nil }
        let urlStr = "https://api.jikan.moe/v4/anime?q=\(encoded)&limit=3"
        guard let json = await httpGetJson(urlStr),
              let list = json["data"] as? [[String: Any]] else { return nil }
        for item in list {
            let title = item["title"] as? String ?? ""
            let engTitle = item["title_english"] as? String ?? ""
            let itemYr = item["year"] as? Int ?? 0
            let s1 = matchTitleAndYear(targetTitle: query, candidateTitle: title, targetYear: year, candidateYear: itemYr)
            let s2 = engTitle.isEmpty ? -100 : matchTitleAndYear(targetTitle: query, candidateTitle: engTitle, targetYear: year, candidateYear: itemYr)
            guard max(s1, s2) >= 72 else { continue }
            let images = item["images"] as? [String: Any]
            let jpg = images?["jpg"] as? [String: Any]
            let poster = (jpg?["large_image_url"] as? String) ?? (jpg?["image_url"] as? String) ?? ""
            guard poster.hasPrefix("http") else { continue }
            let score = item["score"] as? Double ?? 0.0
            let synopsis = item["synopsis"] as? String ?? ""
            return EnrichedMeta(
                posterUrl: poster,
                backdropUrl: poster,
                rating: score,
                year: itemYr > 1900 ? String(itemYr) : year,
                overview: synopsis,
                genres: "Animation",
                category: MovieCategorizer.catAnimation
            )
        }
        return nil
    }

    private func fetchBollywoodSoundtrackArt(query: String, year: String) async -> String? {
        guard let encoded = "\(query) Original Motion Picture Soundtrack".addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) else { return nil }
        let urlStr = "https://itunes.apple.com/search?term=\(encoded)&country=IN&media=music&entity=album&limit=5"
        guard let json = await httpGetJson(urlStr),
              let results = json["results"] as? [[String: Any]] else { return nil }
        for item in results {
            let colName = item["collectionName"] as? String ?? ""
            let cleanCol = colName
                .replacingOccurrences(of: "\\([^)]*\\)", with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespaces)
            let release = item["releaseDate"] as? String ?? ""
            let itemYr = Int(release.prefix(4)) ?? 0
            guard matchTitleAndYear(targetTitle: query, candidateTitle: cleanCol, targetYear: year, candidateYear: itemYr) >= 62 else { continue }
            let rawArt = item["artworkUrl100"] as? String ?? ""
            let art = rawArt.replacingOccurrences(of: "100x100bb", with: "800x800bb")
            if art.hasPrefix("http") { return art }
        }
        return nil
    }

    // MARK: - Helpers

    private func isValidPosterUrl(_ url: String) -> Bool {
        guard url.hasPrefix("http") else { return false }
        let low = url.lowercased()
        if low.hasSuffix(".svg") || low.contains(".svg/") { return false }
        if low.contains("flag_of_") || low.contains("commons-logo") || low.contains("wikidata") || low.contains("ambox") { return false }
        return true
    }

    private func httpGetJson(_ urlStr: String, userAgent: String? = nil) async -> [String: Any]? {
        guard let url = URL(string: urlStr) else { return nil }
        var req = URLRequest(url: url)
        if let userAgent { req.setValue(userAgent, forHTTPHeaderField: "User-Agent") }
        guard let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return obj
    }

    private func resizeImdbImage(_ rawUrl: String, width: Int) -> String {
        if rawUrl.contains("._V1_.jpg") {
            return rawUrl.replacingOccurrences(of: "._V1_.jpg", with: "._V1_UX\(width)_.jpg")
        }
        if rawUrl.contains("._V1_.png") {
            return rawUrl.replacingOccurrences(of: "._V1_.png", with: "._V1_UX\(width)_.png")
        }
        return rawUrl
    }

    private func buildSearchAliases(_ queryName: String) -> [String] {
        var list: [String] = []
        func add(_ s: String) {
            let t = s.trimmingCharacters(in: CharacterSet(charactersIn: "- :").union(.whitespacesAndNewlines))
            if t.count >= 2 && !list.contains(where: { $0.caseInsensitiveCompare(t) == .orderedSame }) {
                list.append(t)
            }
        }

        let clean = queryName.trimmingCharacters(in: .whitespacesAndNewlines)
        add(clean)

        // Normalize " - " to ": " (e.g., "X-Men - Apocalypse" -> "X-Men: Apocalypse", "Taarzan - The Wonder Car" -> "Taarzan: The Wonder Car")
        if clean.contains(" - ") {
            add(clean.replacingOccurrences(of: " - ", with: ": "))
            add(clean.replacingOccurrences(of: " - ", with: " "))
        }

        // Strip trailing "- The Movie", ": The Movie", "The Movie" (e.g., "F1 - The Movie" -> "F1")
        let strippedMovie = clean.replacingOccurrences(
            of: "\\s*[-:]?\\s*the\\s+movie$",
            with: "",
            options: [.regularExpression, .caseInsensitive]
        )
        if strippedMovie != clean {
            add(strippedMovie)
        }

        if clean.contains("-") {
            add(clean.replacingOccurrences(of: "-", with: " "))
        }

        // Split on ":" or " - " (e.g., "MP3: Mera Pehla Pehla Pyaar" -> "Mera Pehla Pehla Pyaar")
        let parts = clean.components(separatedBy: CharacterSet(charactersIn: ":"))
            .flatMap { $0.components(separatedBy: " - ") }
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.count >= 2 }
        if parts.count >= 2 {
            if let last = parts.last, last.lowercased() != "the movie" { add(last) }
            if let first = parts.first { add(first) }
        }

        // Handle short alphanumeric prefix without colon (e.g., "Mp3 Mera Pehla Pehla Pyaar" -> "Mera Pehla Pehla Pyaar")
        let words = clean.split(separator: " ").map(String.init)
        if words.count >= 3, let first = words.first, first.count <= 4, first.rangeOfCharacter(from: .decimalDigits) != nil {
            add(words.dropFirst().joined(separator: " "))
        }

        // Handle long subtitle titles like "Dhurandhar The ..." -> try first strong word
        if words.count >= 2, let first = words.first, first.count >= 6 {
            add(first)
        }

        // Common Bollywood spelling variants (Pyaar <-> Pyar, Taarzan <-> Tarzan)
        if clean.localizedCaseInsensitiveContains("pyaar") {
            add(clean.replacingOccurrences(of: "Pyaar", with: "Pyar", options: .caseInsensitive))
        } else if clean.localizedCaseInsensitiveContains("pyar") {
            add(clean.replacingOccurrences(of: "Pyar", with: "Pyaar", options: .caseInsensitive))
        }
        if clean.localizedCaseInsensitiveContains("taarzan") {
            add(clean.replacingOccurrences(of: "Taarzan", with: "Tarzan", options: .caseInsensitive))
        }

        return Array(list.prefix(6))
    }

    private func matchTitleAndYear(targetTitle: String, candidateTitle: String, targetYear: String, candidateYear: Int) -> Int {
        let tNorm = normalizeTitle(targetTitle)
        let cNorm = normalizeTitle(candidateTitle)
        guard !tNorm.isEmpty && !cNorm.isEmpty else { return -100 }

        let tYr = Int(targetYear) ?? 0
        var yearBonus = 0
        if tYr >= 1950 && candidateYear >= 1950 {
            let diff = abs(tYr - candidateYear)
            if diff > 2 { return -100 }
            yearBonus = diff == 0 ? 35 : (diff == 1 ? 18 : 5)
        }

        if tNorm == cNorm { return 100 + yearBonus }

        let tTokens = significantTokens(targetTitle)
        let cTokens = significantTokens(candidateTitle)
        guard !tTokens.isEmpty && !cTokens.isEmpty else { return -100 }

        if tTokens.count == 1, let single = tTokens.first {
            if cTokens.count == 1 && cTokens.first == single { return 96 + yearBonus }
            let cFirst = candidateTitle.lowercased()
                .replacingOccurrences(of: "[^a-z0-9\\s]", with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespaces)
                .components(separatedBy: " ").first ?? ""
            let hasSub = candidateTitle.contains(":") || candidateTitle.contains("(") || candidateTitle.contains(" - ")
            if cFirst == single && (yearBonus >= 18 || (hasSub && tYr == 0) || single.count >= 7) { return 78 + yearBonus }
            return -100
        }

        let overlap = Double(tTokens.intersection(cTokens).count)
        let recall = overlap / Double(tTokens.count)
        let precision = overlap / Double(cTokens.count)
        let f1 = (recall + precision) > 0 ? (2 * recall * precision) / (recall + precision) : 0

        if cNorm.hasPrefix(tNorm) && recall >= 0.99 { return 84 + yearBonus }
        if tNorm.hasPrefix(cNorm) && precision >= 0.99 && cTokens.count >= 2 { return 78 + yearBonus }
        if f1 >= 0.80 { return 90 + yearBonus }
        if f1 >= 0.65 { return 74 + yearBonus }
        if recall >= 0.75 && precision >= 0.45 && (yearBonus >= 15 || tYr == 0) { return 68 + yearBonus }
        if recall >= 0.60 && precision >= 0.50 && yearBonus >= 18 { return 60 + yearBonus }
        return -100
    }

    private func significantTokens(_ s: String) -> Set<String> {
        let cleaned = s.lowercased()
            .replacingOccurrences(of: "&", with: " and ")
            .replacingOccurrences(of: "[^a-z0-9\\s]", with: " ", options: .regularExpression)
        let parts = cleaned.split(separator: " ").map(String.init)
            .filter { !$0.isEmpty && ($0.count > 1 || ($0.first?.isNumber ?? false)) && !Self.stopWords.contains($0) }
        return Set(parts)
    }

    private func normalizeTitle(_ s: String) -> String {
        s.lowercased()
            .replacingOccurrences(of: "&", with: "and")
            .replacingOccurrences(of: "[^a-z0-9]", with: "", options: .regularExpression)
    }

    private func inferGenresFromWikiText(_ text: String) -> String {
        let low = text.lowercased()
        let map: [(String, [String])] = [
            ("Crime", ["crime", "prison", "gangster", "mafia", "heist", "police"]),
            ("Thriller", ["thriller", "suspense", "mystery", "psychological"]),
            ("Action", ["action", "martial arts", "spy", "war film", "combat"]),
            ("Horror", ["horror", "supernatural", "ghost", "slasher", "zombie"]),
            ("Sci-Fi", ["science fiction", "sci-fi", "cyberpunk", "dystopian"]),
            ("Fantasy", ["fantasy", "magical", "mythological", "superhero"]),
            ("Comedy", ["comedy", "satire", "rom-com", "romantic comedy"]),
            ("Romance", ["romance", "romantic"]),
            ("Animation", ["animated", "animation", "anime"]),
            ("Drama", ["drama", "biographical", "biopic"])
        ]
        var found: [String] = []
        for (label, keys) in map {
            if keys.contains(where: { low.contains($0) }) {
                found.append(label)
                if found.count >= 3 { break }
            }
        }
        return found.joined(separator: ", ")
    }

    private func fetchFromYouTube(query: String, rawFilename: String?, year: String, isSeries: Bool) async -> EnrichedMeta? {
        let searchTerm = year.isEmpty ? query : "\(query) \(year)"
        guard let encoded = searchTerm.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "https://www.youtube.com/results?search_query=\(encoded)") else { return nil }

        var req = URLRequest(url: url)
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1", forHTTPHeaderField: "User-Agent")
        req.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")

        guard let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let html = String(data: data, encoding: .utf8) else { return nil }

        // Extract first YouTube videoId from ytInitialData JSON
        guard let regex = try? NSRegularExpression(pattern: "\"videoId\":\"([A-Za-z0-9_-]{11})\""),
              let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..<html.endIndex, in: html)),
              let range = Range(match.range(at: 1), in: html) else { return nil }

        let videoId = String(html[range])
        let hqThumb = "https://i.ytimg.com/vi/\(videoId)/hqdefault.jpg"
        let maxThumb = "https://i.ytimg.com/vi/\(videoId)/maxresdefault.jpg"
        let cat = MovieCategorizer.inferFromMetadata(
            title: query,
            rawFilename: rawFilename,
            overview: "",
            genres: "",
            cast: "",
            isSeriesHint: isSeries
        )
        return EnrichedMeta(
            posterUrl: hqThumb,
            backdropUrl: maxThumb,
            year: year,
            overview: "",
            genres: "",
            category: cat
        )
    }

    // MARK: - Series Episode Titles & Thumbnails (TVMaze primary -> Cinemeta fallback)

    func fetchSeriesEpisodes(showTitle: String, year: String = "") async -> [String: EpisodeMeta] {
        let query = MovieTitleFormatter.searchQueryName(showTitle)
        let cacheKey = "\(query.lowercased())_\(year)"
        if let cached = episodeCache[cacheKey] {
            return cached
        }
        guard query.count >= 2 else { return [:] }

        var result = await fetchEpisodesFromTvMaze(query: query)
        if result.isEmpty {
            result = await fetchEpisodesFromCinemeta(query: query)
        }
        if !result.isEmpty {
            episodeCache[cacheKey] = result
        }
        return result
    }

    private func fetchEpisodesFromTvMaze(query: String) async -> [String: EpisodeMeta] {
        guard let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "https://api.tvmaze.com/singlesearch/shows?q=\(encoded)&embed=episodes"),
              let (data, resp) = try? await session.data(for: URLRequest(url: url)),
              let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let embedded = json["_embedded"] as? [String: Any],
              let eps = embedded["episodes"] as? [[String: Any]] else {
            return [:]
        }

        var map: [String: EpisodeMeta] = [:]
        for ep in eps {
            guard let season = ep["season"] as? Int,
                  let number = ep["number"] as? Int,
                  season > 0, number > 0 else { continue }
            let rawName = (ep["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            var thumb = ""
            if let img = ep["image"] as? [String: Any] {
                thumb = (img["medium"] as? String) ?? (img["original"] as? String) ?? ""
                thumb = thumb.replacingOccurrences(of: "http://", with: "https://")
            }
            let summary = (ep["summary"] as? String ?? "")
                .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let key = "S\(season)E\(number)"
            map[key] = EpisodeMeta(title: rawName, thumbnailUrl: thumb, overview: summary)
        }
        return map
    }

    private func fetchEpisodesFromCinemeta(query: String) async -> [String: EpisodeMeta] {
        guard let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let searchUrl = URL(string: "https://v3-cinemeta.strem.io/catalog/series/top/search=\(encoded).json"),
              let (sData, sResp) = try? await session.data(for: URLRequest(url: searchUrl)),
              let sHttp = sResp as? HTTPURLResponse, (200...299).contains(sHttp.statusCode),
              let sJson = try? JSONSerialization.jsonObject(with: sData) as? [String: Any],
              let metas = sJson["metas"] as? [[String: Any]],
              let firstId = metas.first?["id"] as? String, !firstId.isEmpty,
              let metaUrl = URL(string: "https://v3-cinemeta.strem.io/meta/series/\(firstId).json"),
              let (mData, mResp) = try? await session.data(for: URLRequest(url: metaUrl)),
              let mHttp = mResp as? HTTPURLResponse, (200...299).contains(mHttp.statusCode),
              let mJson = try? JSONSerialization.jsonObject(with: mData) as? [String: Any],
              let meta = mJson["meta"] as? [String: Any],
              let videos = meta["videos"] as? [[String: Any]] else {
            return [:]
        }

        var map: [String: EpisodeMeta] = [:]
        for v in videos {
            guard let season = v["season"] as? Int,
                  let number = v["episode"] as? Int,
                  season > 0, number > 0 else { continue }
            let rawName = ((v["name"] as? String) ?? (v["title"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let thumb = ((v["thumbnail"] as? String) ?? "").replacingOccurrences(of: "http://", with: "https://")
            let overview = (v["overview"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let key = "S\(season)E\(number)"
            map[key] = EpisodeMeta(title: rawName, thumbnailUrl: thumb, overview: overview)
        }
        return map
    }
}
