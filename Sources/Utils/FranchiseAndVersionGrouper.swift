import Foundation

struct FranchiseGroup: Identifiable, Hashable {
    var id: String { name.lowercased() }
    let name: String
    let movies: [MovieItem]

    var representative: MovieItem {
        movies.first(where: { !$0.meta.backdropUrl.isEmpty })
            ?? movies.first(where: { !$0.meta.posterUrl.isEmpty })
            ?? movies[0]
    }
}

enum FranchiseAndVersionGrouper {
    private static let knownFranchiseKeywords: [(name: String, keywords: [String])] = [
        ("Avengers & MCU", ["avengers", "iron man", "thor", "captain america", "spider-man", "spider man", "doctor strange", "guardians of the galaxy", "black panther", "deadpool", "ant-man", "shang-chi"]),
        ("Batman & DC", ["batman", "dark knight", "joker", "superman", "justice league", "aquaman", "wonder woman", "the flash"]),
        ("Harry Potter", ["harry potter", "fantastic beasts"]),
        ("John Wick", ["john wick", "ballerina"]),
        ("Mission: Impossible", ["mission impossible", "mission: impossible"]),
        ("Fast & Furious", ["fast & furious", "fast and furious", "fast x", "furious 7", "hobbs & shaw", "2 fast 2 furious"]),
        ("Dune", ["dune"]),
        ("Avatar", ["avatar"]),
        ("Jurassic World", ["jurassic park", "jurassic world"]),
        ("KGF & Salaar", ["kgf", "k.g.f", "salaar"]),
        ("Baahubali", ["baahubali", "bahubali"]),
        ("Pushpa", ["pushpa"]),
        ("Dhurandhar", ["dhurandhar"]),
        ("Matrix", ["the matrix", "matrix reloaded", "matrix revolutions", "matrix resurrections"]),
        ("Lord of the Rings", ["lord of the rings", "the hobbit"]),
        ("Star Wars", ["star wars", "rogue one"]),
        ("Toy Story", ["toy story"]),
        ("Kung Fu Panda", ["kung fu panda"]),
        ("Despicable Me", ["despicable me", "minions"]),
        ("Conjuring Universe", ["conjuring", "annabelle", "the nun"]),
        ("Tiger / YRF Spy", ["ek tha tiger", "tiger zinda", "tiger 3", "pathaan", "war 2", "war (2019)"])
    ]

    /// Detects movie franchises with at least 2 movies (using TMDB collectionName first, then known franchise matchers).
    static func detectFranchises(from movies: [MovieItem]) -> [FranchiseGroup] {
        let standaloneMovies = movies.filter { !$0.isSeries }
        var buckets: [String: [MovieItem]] = [:]
        var seenPerBucket: [String: Set<String>] = [:]

        for m in standaloneMovies {
            var franchiseName: String? = nil
            let col = m.meta.collectionName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !col.isEmpty {
                franchiseName = col.replacingOccurrences(of: " Collection", with: "")
            } else {
                let lower = m.title.lowercased()
                for entry in knownFranchiseKeywords {
                    if entry.keywords.contains(where: { lower.contains($0) }) {
                        franchiseName = entry.name
                        break
                    }
                }
            }

            guard let fName = franchiseName else { continue }
            let dedupKey = normalizedTitleKey(m.title)
            if seenPerBucket[fName, default: []].insert(dedupKey).inserted {
                buckets[fName, default: []].append(m)
            }
        }

        return buckets
            .filter { $0.value.count >= 2 }
            .map { name, items in
                let sorted = items.sorted { a, b in
                    if !a.meta.year.isEmpty && !b.meta.year.isEmpty && a.meta.year != b.meta.year {
                        return a.meta.year < b.meta.year
                    }
                    return a.title.localizedCaseInsensitiveCompare(b.title) == .orderedAscending
                }
                return FranchiseGroup(name: name, movies: sorted)
            }
            .sorted { $0.movies.count > $1.movies.count }
    }

    /// Finds alternate quality versions of the same movie across Main Library & 4K Vault (e.g., 1080p vs 4K).
    static func alternateVersions(for movie: MovieItem, in allMovies: [MovieItem]) -> [MovieItem] {
        guard !movie.isSeries else { return [] }
        let targetKey = normalizedTitleKey(movie.title)
        guard targetKey.count >= 3 else { return [] }
        let matches = allMovies.filter { other in
            other.id != movie.id && !other.isSeries && normalizedTitleKey(other.title) == targetKey
        }
        return matches
    }

    static func normalizedTitleKey(_ title: String) -> String {
        let base = MovieTitleFormatter.searchQueryName(title)
            .lowercased()
            .replacingOccurrences(of: "[^a-z0-9]", with: "", options: .regularExpression)
        return base
    }
}
