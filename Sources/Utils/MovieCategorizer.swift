import Foundation

enum MovieCategorizer {
    static let catAll = "All"
    static let catBollywood = "Bollywood"
    static let catHollywood = "Hollywood"
    static let catWebSeries = "Web Series"
    static let catSouth = "South"
    static let catAnimation = "Animation"
    static let catWatchlist = "Watchlist"

    static let subCategories = [catBollywood, catHollywood, catWebSeries, catSouth, catAnimation]

    private static let seriesRegex = try! NSRegularExpression(
        pattern: "(?:\\bS\\d{1,2}E\\d{1,3}\\b|\\bSeason\\s*\\d+|\\bComplete\\s+Series\\b|\\bWeb\\s*Series\\b|\\bMiniseries\\b|\\bTV\\s*Series\\b|\\bEpisodes?\\b)",
        options: [.caseInsensitive]
    )

    private static let matureKeywords = [
        "18+", "xxx", "erotic", "nsfw", "uncensored adult", "softcore", "hardcore",
        "porn", "hentai", "jav ", "onlyfans", "brazzers", "ullu", "altbalaji", "kooku"
    ]

    private static let wikiSeriesSignals = [
        "television series", "tv series", "web series", "streaming series", "miniseries",
        "mini-series", "sitcom", "drama series", "crime series", "thriller series",
        "comedy series", "anthology series", "docuseries"
    ]

    private static let wikiAnimationSignals = [
        "animated film", "animated movie", "computer-animated", "animated comedy",
        "animated adventure", "animated fantasy", "animated action", "animated musical",
        "animated feature", "anime film", "stop-motion animated", "3d animated",
        "pixar", "dreamworks animation", "illumination", "studio ghibli", "walt disney animation"
    ]

    private static let wikiSouthSignals = [
        "tamil-language", "telugu-language", "malayalam-language", "kannada-language",
        "tamil film", "telugu film", "malayalam film", "kannada film",
        "indian tamil", "indian telugu", "indian malayalam", "indian kannada",
        "tollywood", "kollywood", "mollywood", "sandalwood"
    ]

    private static let wikiBollywoodSignals = [
        "hindi-language", "indian hindi", "bollywood", "hindi film", "hindi action",
        "hindi drama", "hindi comedy", "hindi thriller", "hindi horror", "hindi romantic",
        "hindi crime", "marathi-language", "punjabi-language"
    ]

    private static let wikiHollywoodSignals = [
        "american ", "british ", "united states", "english-language", "canadian ",
        "australian ", "new zealand ", "french-language", "korean-language", "south korean",
        "japanese-language", "spanish-language", "german-language",
        "hong kong", "cantonese", "mandarin", "chinese-language", "taiwanese"
    ]

    private static let internationalHollywoodFallback = [
        "batman", "superman", "justice league", "avengers", "spider-man", "spiderman",
        "iron man", "thor ", "deadpool", "wolverine", "joker", "aquaman", "wonder woman",
        "shaolin soccer", "kung fu hustle", "stephen chow", "jackie chan", "bruce lee",
        "ip man", "godzilla", "jurassic", "transformers", "fast & furious", "mission: impossible",
        "james bond", "harry potter", "lord of the rings", "star wars", "avatar", "inception",
        "interstellar", "oppenheimer", "dune", "john wick", "matrix", "terminator", "predator",
        "zack snyder", "christopher nolan", "steven spielberg", "james cameron", "dc comics", "marvel"
    ]

    private static let southFallback = [
        "tamil", "telugu", "malayalam", "kannada", "enthiran", "baahubali", "bahubali",
        "rrr", "kgf", "k.g.f", "pushpa", "salaar", "kalki", "jailer", "vikram",
        "kantara", "drishyam", "rajinikanth", "prabhas", "allu arjun", "ram charan",
        "jr ntr", "mahesh babu", "yash", "vijay sethupathi", "dhanush", "mohanlal",
        "fahadh faasil", "rajamouli", "prashanth neel", "lokesh kanagaraj", "atlee"
    ]

    private static let bollywoodFallback = [
        "bollywood", "shah rukh khan", "salman khan", "aamir khan", "akshay kumar",
        "hrithik roshan", "ranbir kapoor", "ranveer singh", "vicky kaushal", "kartik aaryan",
        "ajay devgn", "sanjay dutt", "shahid kapoor", "saif ali khan", "bobby deol",
        "sunny deol", "amitabh bachchan", "deepika padukone", "alia bhatt", "kareena kapoor",
        "shraddha kapoor", "kriti sanon", "anurag kashyap", "rajkumar hirani", "rohit shetty",
        "sanjay leela bhansali", "pathaan", "jawan", "dunki", "stree", "chhaava", "sikandar",
        "singham", "bhool bhulaiyaa", "brahmastra", "dangal", "3 idiots", "lagaan", "sholay",
        "tumbbad", "12th fail", "andhadhun", "bandar", "dhurandhar", "munjya", "shaitaan",
        "ramayana", "ramayan", "mahabharata", "mahabharat", "hanuman", "adipurush", "kill"
    ]

    private static let animationFallback = [
        "animation", "animated", "anime", "minions", "despicable me", "kung fu panda",
        "shrek", "toy story", "frozen", "inside out", "moana", "zootopia", "coco",
        "spider-verse", "spiderverse", "incredibles", "wild robot", "bad guys", "ice age"
    ]

    static func inferFromMetadata(
        title: String,
        rawFilename: String?,
        overview: String,
        genres: String,
        cast: String,
        qid: String = "",
        originalLanguage: String = "",
        isSeriesHint: Bool = false
    ) -> String {
        let onlineText = [overview, genres, cast].joined(separator: " ").lowercased()
        let titleAndFile = [title, rawFilename ?? ""].joined(separator: " ").lowercased()
        let qidLower = qid.lowercased()
        let langLower = originalLanguage.lowercased()

        if isSeriesHint ||
            ["tvseries", "tvminiseries", "tvepisode"].contains(qidLower) ||
            wikiSeriesSignals.contains(where: { onlineText.contains($0) }) ||
            MovieTitleFormatter.firstMatch(seriesRegex, in: title) != nil ||
            MovieTitleFormatter.firstMatch(seriesRegex, in: rawFilename ?? "") != nil {
            return catWebSeries
        }

        if genres.localizedCaseInsensitiveContains("animation") ||
            genres.localizedCaseInsensitiveContains("anime") ||
            wikiAnimationSignals.contains(where: { onlineText.contains($0) }) ||
            animationFallback.contains(where: { titleAndFile.contains($0) }) {
            return catAnimation
        }

        if ["ta", "te", "ml", "kn"].contains(langLower) ||
            wikiSouthSignals.contains(where: { onlineText.contains($0) }) {
            return catSouth
        }

        if langLower == "hi" || wikiBollywoodSignals.contains(where: { onlineText.contains($0) }) {
            return catBollywood
        }

        if langLower == "en" || wikiHollywoodSignals.contains(where: { onlineText.contains($0) }) {
            return catHollywood
        }

        let fnLowerEarly = (rawFilename ?? "").lowercased()
        let fnIsMultiOrEngDub = fnLowerEarly.contains("english") || fnLowerEarly.contains("eng") ||
            fnLowerEarly.contains("dual") || fnLowerEarly.contains("multi")
        let southSearchText = fnIsMultiOrEngDub ? "\(title.lowercased()) \(onlineText)" : "\(titleAndFile) \(onlineText)"
        let shortBoundaryTokens: Set<String> = ["rrr", "kgf", "yash"]
        let matchesSouth = southFallback.contains { token in
            if shortBoundaryTokens.contains(token) {
                return southSearchText.range(of: "(?:^|[^a-z0-9])\(token)(?=$|[^a-z0-9])", options: .regularExpression) != nil
            }
            return southSearchText.contains(token)
        }
        if matchesSouth { return catSouth }
        let allCombined = "\(titleAndFile) \(onlineText)"
        if internationalHollywoodFallback.contains(where: { allCombined.contains($0) }) { return catHollywood }
        let shortBollyBoundary: Set<String> = ["kill"]
        let matchesBolly = bollywoodFallback.contains { token in
            if shortBollyBoundary.contains(token) {
                return allCombined.range(of: "(?:^|[^a-z0-9])\(token)(?=$|[^a-z0-9])", options: .regularExpression) != nil
            }
            return allCombined.contains(token)
        }
        if matchesBolly { return catBollywood }

        let fnLower = (rawFilename ?? "").lowercased()
        let hasHindi = fnLower.contains("hindi")
        let hasEngOrDual = fnLower.contains("english") || fnLower.contains("eng") ||
            fnLower.contains("dual") || fnLower.contains("multi") ||
            fnLower.contains("dubbed") || fnLower.contains("dub")
        if hasHindi && !hasEngOrDual { return catBollywood }

        return catHollywood
    }

    static func categoryFor(_ movie: MovieItem) -> String {
        if movie.seasonNum > 0 || movie.episodeNum > 0 { return catWebSeries }
        if subCategories.contains(movie.meta.category) {
            if movie.meta.category == catSouth {
                let fnLower = (movie.rawFilename ?? "").lowercased()
                let onlineLower = "\(movie.meta.overview) \(movie.meta.genres) \(movie.meta.cast)".lowercased()
                let isMultiEng = fnLower.contains("english") || fnLower.contains("eng") || fnLower.contains("multi") || fnLower.contains("dual")
                let confirmedSouth = wikiSouthSignals.contains(where: { onlineLower.contains($0) })
                if isMultiEng && !confirmedSouth {
                    return inferFromMetadata(
                        title: movie.title,
                        rawFilename: movie.rawFilename,
                        overview: movie.meta.overview,
                        genres: movie.meta.genres,
                        cast: movie.meta.cast,
                        isSeriesHint: movie.seasonNum > 0
                    )
                }
            }
            if movie.meta.category == catBollywood {
                let allLower = "\(movie.title) \(movie.rawFilename ?? "") \(movie.meta.overview) \(movie.meta.genres) \(movie.meta.cast)".lowercased()
                let isKnownIntl = internationalHollywoodFallback.contains(where: { allLower.contains($0) }) ||
                    wikiHollywoodSignals.contains(where: { allLower.contains($0) })
                let isConfirmedBolly = wikiBollywoodSignals.contains(where: { allLower.contains($0) })
                if isKnownIntl && !isConfirmedBolly {
                    return catHollywood
                }
            } else if movie.meta.category == catHollywood {
                let allLower = "\(movie.title) \(movie.rawFilename ?? "") \(movie.meta.overview) \(movie.meta.genres) \(movie.meta.cast)".lowercased()
                let isKnownIntl = internationalHollywoodFallback.contains(where: { allLower.contains($0) }) ||
                    wikiHollywoodSignals.contains(where: { allLower.contains($0) })
                if !isKnownIntl && (wikiBollywoodSignals.contains(where: { allLower.contains($0) }) ||
                    bollywoodFallback.contains(where: { $0 != "kill" && allLower.contains($0) })) {
                    return catBollywood
                }
            }
            return movie.meta.category
        }
        return inferFromMetadata(
            title: movie.title,
            rawFilename: movie.rawFilename,
            overview: movie.meta.overview,
            genres: movie.meta.genres,
            cast: movie.meta.cast,
            isSeriesHint: movie.seasonNum > 0
        )
    }

    static func isMatureContent(_ movie: MovieItem) -> Bool {
        if movie.meta.isMature { return true }
        let combined = "\(movie.title) \(movie.rawFilename ?? "") \(movie.meta.genres)".lowercased()
        return matureKeywords.contains(where: { combined.contains($0) })
    }
}
