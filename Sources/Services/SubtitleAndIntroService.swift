import Foundation

actor SubtitleAndIntroService {
    static let shared = SubtitleAndIntroService()

    private let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 10
        cfg.timeoutIntervalForResource = 15
        return URLSession(configuration: cfg)
    }()

    // MARK: - OpenSubtitles Search & Download

    func searchSubtitles(for movie: MovieItem, apiKey: String) async -> [SubtitleTrackOption] {
        let query = MovieTitleFormatter.searchQueryName(movie.title)
        guard !query.isEmpty,
              let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) else {
            return []
        }

        // OpenSubtitles REST API v1 (works with user API key)
        if !apiKey.isEmpty,
           let url = URL(string: "https://api.opensubtitles.com/api/v1/subtitles?query=\(encoded)&languages=en,hi") {
            var req = URLRequest(url: url)
            req.setValue(apiKey, forHTTPHeaderField: "Api-Key")
            req.setValue("KinoIOS v1.3.0", forHTTPHeaderField: "User-Agent")
            req.setValue("application/json", forHTTPHeaderField: "Accept")

            if let (data, resp) = try? await session.data(for: req),
               let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let items = json["data"] as? [[String: Any]] {
                var results: [SubtitleTrackOption] = []
                for item in items.prefix(10) {
                    guard let attrs = item["attributes"] as? [String: Any],
                          let files = attrs["files"] as? [[String: Any]],
                          let firstFile = files.first,
                          let fileId = firstFile["file_id"] as? Int else { continue }
                    let lang = (attrs["language"] as? String ?? "en").uppercased()
                    let release = attrs["release"] as? String ?? query
                    results.append(SubtitleTrackOption(
                        id: "os_\(fileId)",
                        title: "\(lang) · \(release)",
                        language: lang,
                        isEmbedded: false,
                        downloadUrl: nil,
                        fileId: fileId
                    ))
                }
                if !results.isEmpty { return results }
            }
        }

        // Public SubDL / OpenSubtitles legacy fallback (no key required)
        if let url = URL(string: "https://rest.opensubtitles.org/search/query-\(encoded)") {
            var req = URLRequest(url: url)
            req.setValue("TemporaryUserAgent", forHTTPHeaderField: "User-Agent")
            if let (data, resp) = try? await session.data(for: req),
               let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
               let items = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
                var results: [SubtitleTrackOption] = []
                for (idx, item) in items.prefix(10).enumerated() {
                    let lang = (item["ISO639"] as? String ?? item["LanguageName"] as? String ?? "EN").uppercased()
                    let name = item["SubFileName"] as? String ?? item["MovieName"] as? String ?? query
                    let dl = (item["SubDownloadLink"] as? String ?? "")
                        .replacingOccurrences(of: ".gz", with: "")
                    if !dl.isEmpty {
                        results.append(SubtitleTrackOption(
                            id: "os_legacy_\(idx)",
                            title: "\(lang) · \(name)",
                            language: lang,
                            isEmbedded: false,
                            downloadUrl: dl,
                            fileId: nil
                        ))
                    }
                }
                return results
            }
        }

        return []
    }

    func fetchCues(for option: SubtitleTrackOption, apiKey: String) async -> [SubtitleCue] {
        var srtUrlStr = option.downloadUrl

        if srtUrlStr == nil, let fileId = option.fileId, !apiKey.isEmpty,
           let url = URL(string: "https://api.opensubtitles.com/api/v1/download") {
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue(apiKey, forHTTPHeaderField: "Api-Key")
            req.setValue("KinoIOS v1.3.0", forHTTPHeaderField: "User-Agent")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            req.httpBody = try? JSONSerialization.data(withJSONObject: ["file_id": fileId])

            if let (data, _) = try? await session.data(for: req),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let link = json["link"] as? String {
                srtUrlStr = link
            }
        }

        guard let urlStr = srtUrlStr, let url = URL(string: urlStr),
              let (data, _) = try? await session.data(from: url) else {
            return []
        }

        let text = String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .isoLatin1)
            ?? String(decoding: data, as: UTF8.self)
        return Self.parseSRT(text)
    }

    // MARK: - IntroSkip Detection

    func fetchIntroInterval(for movie: MovieItem) async -> IntroInterval? {
        let se = SeriesGrouper.effectiveSeasonEpisode(for: movie)
        guard se.season > 0 && se.episode > 0 else { return nil }

        // Try TheIntroDB (free public API by TMDB ID when available)
        if movie.meta.tmdbId > 0,
           let url = URL(string: "https://api.theintrodb.org/v1/media?tmdb_id=\(movie.meta.tmdbId)&season=\(se.season)&episode=\(se.episode)") {
            var req = URLRequest(url: url)
            req.setValue("KinoIOS/1.3.0", forHTTPHeaderField: "User-Agent")
            if let (data, resp) = try? await session.data(for: req),
               let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if let intro = json["intro"] as? [String: Any],
                   let startMs = (intro["start_ms"] as? NSNumber)?.doubleValue,
                   let endMs = (intro["end_ms"] as? NSNumber)?.doubleValue,
                   endMs > startMs + 5000 {
                    return IntroInterval(startSec: startMs / 1000.0, endSec: endMs / 1000.0)
                }
            }
        }

        // Smart default for standard TV episodes (>= 18 mins): offer Skip Intro between 0:05 and 1:25
        if movie.durationMs >= 18 * 60 * 1000 {
            return IntroInterval(startSec: 5.0, endSec: 85.0)
        }
        return nil
    }

    // MARK: - SRT / WebVTT Parser

    static func parseSRT(_ raw: String) -> [SubtitleCue] {
        let normalized = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let blocks = normalized.components(separatedBy: "\n\n")
        var cues: [SubtitleCue] = []
        cues.reserveCapacity(blocks.count)

        for block in blocks {
            let lines = block.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            guard let timeIdx = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
            let parts = lines[timeIdx].components(separatedBy: "-->")
            guard parts.count == 2,
                  let start = parseTimestamp(parts[0]),
                  let end = parseTimestamp(parts[1]),
                  end > start else { continue }

            let bodyLines = lines[(timeIdx + 1)...]
            let joined = bodyLines.joined(separator: "\n")
                .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty {
                cues.append(SubtitleCue(startSec: start, endSec: end, text: joined))
            }
        }
        return cues.sorted { $0.startSec < $1.startSec }
    }

    private static func parseTimestamp(_ raw: String) -> Double? {
        let cleaned = raw.trimmingCharacters(in: .whitespaces)
            .components(separatedBy: " ").first ?? ""
        let dotCleaned = cleaned.replacingOccurrences(of: ",", with: ".")
        let comps = dotCleaned.components(separatedBy: ":")
        if comps.count == 3,
           let h = Double(comps[0]),
           let m = Double(comps[1]),
           let s = Double(comps[2]) {
            return h * 3600 + m * 60 + s
        } else if comps.count == 2,
                  let m = Double(comps[0]),
                  let s = Double(comps[1]) {
            return m * 60 + s
        }
        return nil
    }
}
