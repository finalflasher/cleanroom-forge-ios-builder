import Foundation

actor MetadataClient {
    private static let wikiUA = "KinoIOS/1.0 (iOS; https://github.com/finalflasher/cleanroom-forge-ios-builder)"
    private static let stopWords: Set<String> = ["the", "a", "an", "of", "and", "in", "on", "to", "for", "part", "vol", "chapter"]
    private static let validImdbQids: Set<String> = ["movie", "feature", "tvseries", "tvminiseries", "tvmovie", "tvspecial", "short"]
    private static let wikiFilmSignals = [
        "film", "movie", "television series", "tv series", "web series", "miniseries",
        "animated", "anime", "sitcom", "documentary", "motion picture", "drama series",
        "directed by", "starring", "box office", "streaming series"
    ]

    private let session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 10
        cfg.timeoutIntervalForResource = 15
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
                if let tmdb = await fetchFromTmdb(query: alias, rawFilename: rawFilename, year: year, isSeries: isSeries, apiKey: tmdbApiKey) {
                    return tmdb
                }
            }
        }

        // 2. Primary Zero-Key Poster + Cast: IMDb Suggestion API
        var imdbMeta: EnrichedMeta? = nil
        for alias in aliases {
            if let hit = await fetchFromImdb(query: alias, rawFilename: rawFilename, year: year, isSeries: isSeries), !hit.posterUrl.isEmpty {
                imdbMeta = hit
                break
            }
        }

        // 3. Online Categorization + Plot Overview + Wikidata QID: Wikipedia Action Search
        var wikiInfo: WikiInfo? = nil
        for alias in aliases {
            if let hit = await fetchFromWikipedia(query: alias, year: year, isSeries: isSeries) {
                wikiInfo = hit
                break
            }
        }

        // 3b. Wikidata -> IMDb P345 Bridge
        if (imdbMeta == nil || imdbMeta?.posterUrl.isEmpty == true), let qId = wikiInfo?.wikibaseId, !qId.isEmpty {
            if let imdbId = await fetchImdbIdFromWikidata(qId: qId),
               let bridged = await fetchFromImdbById(imdbId: imdbId, query: queryName, rawFilename: rawFilename, year: year, isSeries: isSeries),
               !bridged.posterUrl.isEmpty {
                imdbMeta = bridged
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

        // 4. Series Backup: TVMaze
        if isSeries {
            for alias in aliases {
                if var tv = await fetchFromTvMaze(query: alias, year: year) {
                    if tv.overview.isEmpty { tv.overview = wikiInfo?.overview ?? "" }
                    tv.category = MovieCategorizer.catWebSeries
                    return tv
                }
            }
        }

        // 5. Wikipedia verified poster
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

        // 6. Backup: Apple iTunes (IN then US)
        if let primary = aliases.first {
            var itunes = await fetchFromItunes(query: primary, year: year, country: "IN")
            if itunes == nil {
                itunes = await fetchFromItunes(query: primary, year: year, country: "US")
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

    private func fetchFromImdb(query: String, rawFilename: String?, year: String, isSeries: Bool) async -> EnrichedMeta? {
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
            var bestScore = 62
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
                guard base >= 62 else { continue }
                var score = base - idx * 2
                if isSeries && ["tvseries", "tvminiseries"].contains(qid) { score += 20 }
                else if !isSeries && ["movie", "feature"].contains(qid) { score += 15 }
                if score > bestScore {
                    bestScore = score
                    bestObj = item
                }
            }

            if let best = bestObj {
                let rawImg = (best["i"] as? [String: Any])?["imageUrl"] as? String ?? ""
                let itemYr = (best["y"] as? Int).flatMap { $0 > 1900 ? String($0) : nil } ?? year
                let cast = best["s"] as? String ?? ""
                let qid = best["qid"] as? String ?? ""
                let cat = MovieCategorizer.inferFromMetadata(title: query, rawFilename: rawFilename, overview: "", genres: "", cast: cast, qid: qid, isSeriesHint: isSeries)
                return EnrichedMeta(
                    posterUrl: resizeImdbImage(rawImg, width: 480),
                    backdropUrl: resizeImdbImage(rawImg, width: 1080),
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
        let queries = year.isEmpty ? ["\(query) \(typeHint)"] : ["\(query) \(year) \(typeHint)", "\(query) \(typeHint)"]
        for sq in queries {
            guard let encoded = sq.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) else { continue }
            let urlStr = "https://en.wikipedia.org/w/api.php?action=query&format=json&generator=search&gsrsearch=\(encoded)&gsrlimit=4&prop=pageimages|extracts|description|pageprops&piprop=thumbnail|original&pilicense=any&pithumbsize=500&ppprop=wikibase_item&exintro=1&explaintext=1&exchars=420"
            guard let json = await httpGetJson(urlStr, userAgent: Self.wikiUA),
                  let pages = (json["query"] as? [String: Any])?["pages"] as? [String: [String: Any]] else { continue }

            var best: WikiInfo? = nil
            var bestScore = 62
            for (_, page) in pages {
                let rawTitle = page["title"] as? String ?? ""
                if rawTitle.localizedCaseInsensitiveContains("disambiguation") { continue }
                let desc = page["description"] as? String ?? ""
                let extract = (page["extract"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let checkText = "\(desc.lowercased()) \(extract.prefix(280).lowercased())"
                guard Self.wikiFilmSignals.contains(where: { checkText.contains($0) }) else { continue }

                let cleanTitle = rawTitle.replacingOccurrences(of: "\\s*\\([^)]*\\)\\s*$", with: "", options: .regularExpression).trimmingCharacters(in: .whitespaces)
                let wikiYrStr = MovieTitleFormatter.extractYear("\(rawTitle) \(desc) \(extract.prefix(140))")
                let score = matchTitleAndYear(targetTitle: query, candidateTitle: cleanTitle, targetYear: year, candidateYear: Int(wikiYrStr) ?? 0)
                guard score >= 62 else { continue }

                let thumb = (page["thumbnail"] as? [String: Any])?["source"] as? String ?? ""
                let orig = (page["original"] as? [String: Any])?["source"] as? String ?? ""
                let hasPoster = thumb.hasPrefix("http") || orig.hasPrefix("http")
                let finalScore = score + (hasPoster ? 10 : 0) - ((page["index"] as? Int ?? 1) * 2)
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

    private func fetchImdbIdFromWikidata(qId: String) async -> String? {
        guard qId.hasPrefix("Q") else { return nil }
        let urlStr = "https://www.wikidata.org/w/api.php?action=wbgetentities&ids=\(qId)&props=claims&format=json"
        guard let json = await httpGetJson(urlStr, userAgent: Self.wikiUA),
              let entities = json["entities"] as? [String: Any],
              let entity = entities[qId] as? [String: Any],
              let claims = entity["claims"] as? [String: Any],
              let p345 = claims["P345"] as? [[String: Any]] else { return nil }
        for item in p345 {
            if let mainsnak = item["mainsnak"] as? [String: Any],
               let dv = mainsnak["datavalue"] as? [String: Any],
               let val = dv["value"] as? String, val.hasPrefix("tt") {
                return val
            }
        }
        return nil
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
                posterUrl: resizeImdbImage(rawImg, width: 480),
                backdropUrl: resizeImdbImage(rawImg, width: 1080),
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
        guard matchTitleAndYear(targetTitle: query, candidateTitle: name, targetYear: year, candidateYear: 0) >= 58 else { return nil }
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

    private func fetchFromItunes(query: String, year: String, country: String) async -> EnrichedMeta? {
        guard let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) else { return nil }
        let urlStr = "https://itunes.apple.com/search?term=\(encoded)&country=\(country)&media=movie&limit=5"
        guard let json = await httpGetJson(urlStr),
              let results = json["results"] as? [[String: Any]] else { return nil }
        for item in results {
            let name = item["trackName"] as? String ?? ""
            let release = item["releaseDate"] as? String ?? ""
            let itemYr = Int(release.prefix(4)) ?? 0
            guard matchTitleAndYear(targetTitle: query, candidateTitle: name, targetYear: year, candidateYear: itemYr) >= 65 else { continue }
            let art = (item["artworkUrl100"] as? String ?? "").replacingOccurrences(of: "100x100bb", with: "600x900bb")
            guard art.hasPrefix("http") else { continue }
            return EnrichedMeta(
                posterUrl: art,
                backdropUrl: art,
                year: itemYr > 1900 ? String(itemYr) : year,
                overview: item["longDescription"] as? String ?? "",
                genres: item["primaryGenreName"] as? String ?? ""
            )
        }
        return nil
    }

    // MARK: - Helpers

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
        let clean = queryName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !clean.isEmpty { list.append(clean) }
        let parts = clean.components(separatedBy: CharacterSet(charactersIn: ":")).flatMap { $0.components(separatedBy: " - ") }
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.count >= 2 }
        if parts.count >= 2 {
            if let last = parts.last, !list.contains(last) { list.append(last) }
            if let first = parts.first, !list.contains(first) { list.append(first) }
        }
        return Array(list.prefix(3))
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
            if cFirst == single && (yearBonus >= 18 || (hasSub && tYr == 0)) { return 78 + yearBonus }
            return -100
        }

        let overlap = Double(tTokens.intersection(cTokens).count)
        let recall = overlap / Double(tTokens.count)
        let precision = overlap / Double(cTokens.count)
        let f1 = (recall + precision) > 0 ? (2 * recall * precision) / (recall + precision) : 0

        if cNorm.hasPrefix(tNorm) && recall >= 0.99 { return 84 + yearBonus }
        if f1 >= 0.80 { return 90 + yearBonus }
        if f1 >= 0.65 { return 74 + yearBonus }
        if recall >= 0.75 && precision >= 0.45 && (yearBonus >= 15 || tYr == 0) { return 68 + yearBonus }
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
}
