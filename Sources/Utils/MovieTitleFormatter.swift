import Foundation

enum MovieTitleFormatter {
    private static let videoExtRegex = try! NSRegularExpression(pattern: "\\.(mkv|mp4|mov|avi|webm|m4v|ts|flv|wmv)$", options: [.caseInsensitive])
    private static let bracketYearRegex = try! NSRegularExpression(pattern: "\\((19\\d{2}|20\\d{2})\\)")
    private static let anyYearRegex = try! NSRegularExpression(pattern: "(?:^|[\\s.\\-_(\\[])(19\\d{2}|20\\d{2})(?=$|[\\s.\\-_\\])])")
    private static let seasonEpRegex = try! NSRegularExpression(pattern: "S(\\d{1,2})[\\s._-]*E(\\d{1,3})", options: [.caseInsensitive])
    private static let altSeasonEpRegex = try! NSRegularExpression(pattern: "\\b(\\d{1,2})x(\\d{2})\\b", options: [.caseInsensitive])
    private static let wordSeasonEpRegex = try! NSRegularExpression(pattern: "(?:Season|Vol(?:ume)?)[\\s._-]*(\\d{1,2})[\\s._,-]*(?:Ep(?:isode)?|E)[\\s._-]*(\\d{1,3})\\b", options: [.caseInsensitive])
    private static let seasonOnlyRegex = try! NSRegularExpression(pattern: "(?:^|[\\s._\\-(\\[])(?:Season|Vol(?:ume)?)[\\s._-]*(\\d{1,2})(?=$|[\\s._\\-)\\]])", options: [.caseInsensitive])
    private static let epOnlyRegex = try! NSRegularExpression(pattern: "(?:^|[\\s._\\-(\\[])(?:Ep(?:isode)?)[\\s._-]*(\\d{1,3})(?=$|[\\s._\\-)\\]])", options: [.caseInsensitive])
    private static let releaseTagRegex = try! NSRegularExpression(
        pattern: "(?:^|[\\s.\\-_\\[(])(2160p|1080p|720p|480p|4K|UHD|Blu[\\s.\\-_]?Ray|BDRip|BRRip|WEB[\\s.\\-_]?DL|WEB[\\s.\\-_]?Rip|WEB|HDRip|DVDRip|REMUX|HDR10Plus|HDR10\\+|HDR10|HDR|DoVi|DV|x265|x264|H\\.?265|H\\.?264|HEVC|AVC|10bit|8bit|TrueHD|Atmos|DDP\\d?\\.?\\d?|DD\\+?5\\.?1|DTS-?HD|DTS|AAC\\d?\\.?\\d?|FLAC|Multi[\\s.\\-_]?Audio|Dual[\\s.\\-_]?Audio|Hindi|English|Tamil|Telugu|Japanese|Korean|E[\\s.\\-_]?Subs?|Subbed|Dubbed|IMAX|PROPER|REPACK|EXTENDED|UNRATED|DIRECTORS[\\s.]CUT|NF|AMZN|DSNP|ATVP|HC|CAMRip|HDTC|HDTS|HMAX|JC|ZEE5|VOOT|SONYLIV)(?=$|[\\s.\\-_\\])])",
        options: [.caseInsensitive]
    )
    private static let standaloneYearRegex = try! NSRegularExpression(pattern: "(?<=\\s)(19\\d{2}|20\\d{2})(?=\\s|$)")
    private static let squareBracketRegex = try! NSRegularExpression(pattern: "\\[[^\\]]*\\]")
    private static let parenTagRegex = try! NSRegularExpression(pattern: "\\((?:[^\\d)][^)]*)\\)")
    private static let multiSpaceRegex = try! NSRegularExpression(pattern: "\\s+")
    private static let wordHyphenWordRegex = try! NSRegularExpression(pattern: "(?<=[A-Za-z0-9])-(?=[A-Z])")
    private static let camelCaseRegex = try! NSRegularExpression(pattern: "(?<=[a-z])(?=[A-Z])|(?<=[A-Z])(?=[A-Z][a-z])")

    static func replaceRegex(_ regex: NSRegularExpression, in text: String, with template: String) -> String {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: template)
    }

    static func firstMatch(_ regex: NSRegularExpression, in text: String) -> NSTextCheckingResult? {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.firstMatch(in: text, range: range)
    }

    static func allMatches(_ regex: NSRegularExpression, in text: String) -> [NSTextCheckingResult] {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.matches(in: text, range: range)
    }

    static func group(_ match: NSTextCheckingResult, at index: Int, in text: String) -> String? {
        guard index < match.numberOfRanges else { return nil }
        let r = match.range(at: index)
        guard r.location != NSNotFound, let swiftRange = Range(r, in: text) else { return nil }
        return String(text[swiftRange])
    }

    static func formatDisplayTitle(_ rawFilename: String) -> String {
        let noExt = replaceRegex(videoExtRegex, in: rawFilename.trimmingCharacters(in: .whitespacesAndNewlines), with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if noExt.isEmpty { return rawFilename }

        var cleaned = noExt.replacingOccurrences(of: "_", with: " ")
        if !cleaned.contains(" ") || cleaned.filter({ $0 == "." }).count >= 3 {
            cleaned = cleaned.replacingOccurrences(of: ".", with: " ")
        }
        // Clean hyphen-joined titles like "Avengers-Doomsday" -> "Avengers: Doomsday" or spaces
        if !cleaned.contains(" ") && cleaned.contains("-") {
            cleaned = cleaned.replacingOccurrences(of: "-", with: " ")
        } else {
            cleaned = replaceRegex(wordHyphenWordRegex, in: cleaned, with: " ")
        }
        cleaned = replaceRegex(camelCaseRegex, in: cleaned, with: " ")
        cleaned = replaceRegex(squareBracketRegex, in: cleaned, with: " ")
        cleaned = replaceRegex(multiSpaceRegex, in: cleaned, with: " ").trimmingCharacters(in: .whitespacesAndNewlines)

        let se = parseSeasonEpisode(cleaned)
        if se.0 > 0 && se.1 > 0 {
            let match = firstMatch(seasonEpRegex, in: cleaned)
                ?? firstMatch(wordSeasonEpRegex, in: cleaned)
                ?? firstMatch(altSeasonEpRegex, in: cleaned)
                ?? firstMatch(seasonOnlyRegex, in: cleaned)
            if let m = match, let r = Range(m.range, in: cleaned), cleaned.distance(from: cleaned.startIndex, to: r.lowerBound) >= 2 {
                let showName = String(cleaned[..<r.lowerBound])
                    .trimmingCharacters(in: CharacterSet(charactersIn: "- :").union(.whitespaces))
                return String(format: "%@ S%02dE%02d", showName, se.0, se.1)
            }
        }

        if let parenYear = firstMatch(bracketYearRegex, in: cleaned),
           let r = Range(parenYear.range, in: cleaned),
           cleaned.distance(from: cleaned.startIndex, to: r.lowerBound) >= 2 {
            let upToYear = String(cleaned[..<r.upperBound]).trimmingCharacters(in: CharacterSet(charactersIn: "- [(").union(.whitespaces))
            if upToYear.count >= 2 { return upToYear }
        }

        var cutText = cleaned
        if let tag = firstMatch(releaseTagRegex, in: cleaned),
           let r = Range(tag.range, in: cleaned),
           cleaned.distance(from: cleaned.startIndex, to: r.lowerBound) >= 2 {
            cutText = String(cleaned[..<r.lowerBound]).trimmingCharacters(in: .whitespaces)
        }

        let yearMatches = allMatches(standaloneYearRegex, in: cutText)
        if let lastYear = yearMatches.last,
           let r = Range(lastYear.range, in: cutText),
           cutText.distance(from: cutText.startIndex, to: r.lowerBound) >= 2,
           let yearStr = group(lastYear, at: 1, in: cutText) {
            let beforeYear = String(cutText[..<r.lowerBound])
                .trimmingCharacters(in: CharacterSet(charactersIn: "- ").union(.whitespaces))
            if !beforeYear.isEmpty {
                return "\(beforeYear) (\(yearStr))"
            }
        }

        cutText = cutText.trimmingCharacters(in: CharacterSet(charactersIn: "- [(").union(.whitespaces))
        return cutText.isEmpty ? noExt : cutText
    }

    static func searchQueryName(_ displayTitle: String) -> String {
        var q = replaceRegex(videoExtRegex, in: displayTitle, with: "")
        q = q.replacingOccurrences(of: "_", with: " ")
        q = replaceRegex(wordHyphenWordRegex, in: q, with: " ")
        q = replaceRegex(camelCaseRegex, in: q, with: " ")
        q = replaceRegex(squareBracketRegex, in: q, with: " ")
        q = replaceRegex(bracketYearRegex, in: q, with: " ")
        q = replaceRegex(seasonEpRegex, in: q, with: " ")
        q = replaceRegex(wordSeasonEpRegex, in: q, with: " ")
        q = replaceRegex(altSeasonEpRegex, in: q, with: " ")
        q = replaceRegex(seasonOnlyRegex, in: q, with: " ")
        q = replaceRegex(epOnlyRegex, in: q, with: " ")
        q = replaceRegex(parenTagRegex, in: q, with: " ")
        if let tag = firstMatch(releaseTagRegex, in: q),
           let r = Range(tag.range, in: q),
           q.distance(from: q.startIndex, to: r.lowerBound) >= 2 {
            q = String(q[..<r.lowerBound])
        }
        q = replaceRegex(standaloneYearRegex, in: q, with: " ")
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: " :'&!-"))
        q = q.unicodeScalars.map { allowed.contains($0) ? Character($0) : " " }.reduce(into: "") { $0.append($1) }
        q = replaceRegex(multiSpaceRegex, in: q, with: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: "- :").union(.whitespaces))
        return q
    }

    /// Cleans the tail after SxxExx in an episode filename, stripping release/codec/rip/sub tags even at index 0.
    static func cleanEpisodeSubtitle(_ rawTail: String) -> String {
        var t = replaceRegex(videoExtRegex, in: rawTail, with: "")
        t = t.replacingOccurrences(of: "_", with: " ")
        t = t.replacingOccurrences(of: ".", with: " ")
        t = replaceRegex(squareBracketRegex, in: t, with: " ")
        t = replaceRegex(parenTagRegex, in: t, with: " ")
        t = replaceRegex(bracketYearRegex, in: t, with: " ")
        t = replaceRegex(multiSpaceRegex, in: t, with: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: " -_:•|").union(.whitespaces))
        if let tag = firstMatch(releaseTagRegex, in: t),
           let r = Range(tag.range, in: t) {
            t = String(t[..<r.lowerBound])
        }
        t = replaceRegex(standaloneYearRegex, in: t, with: " ")
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: " :'&!-"))
        t = t.unicodeScalars.map { allowed.contains($0) ? Character($0) : " " }.reduce(into: "") { $0.append($1) }
        t = replaceRegex(multiSpaceRegex, in: t, with: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: " -_:•|").union(.whitespaces))
        // Reject junk fragments like single letters, pure numbers, or leftover codec tokens
        if t.count < 2 { return "" }
        if t.range(of: "^[0-9\\s]+$", options: .regularExpression) != nil { return "" }
        return t
    }

    static func extractYear(_ text: String) -> String {
        let matches = allMatches(anyYearRegex, in: text)
        guard !matches.isEmpty else { return "" }
        let candidate = matches.last(where: { $0.range.location >= 2 }) ?? matches.last!
        return group(candidate, at: 1, in: text) ?? ""
    }

    static func parseSeasonEpisode(_ text: String) -> (Int, Int) {
        if let m = firstMatch(seasonEpRegex, in: text),
           let s = Int(group(m, at: 1, in: text) ?? ""),
           let e = Int(group(m, at: 2, in: text) ?? ""), s > 0, e > 0 {
            return (s, e)
        }
        if let m = firstMatch(wordSeasonEpRegex, in: text),
           let s = Int(group(m, at: 1, in: text) ?? ""),
           let e = Int(group(m, at: 2, in: text) ?? ""), s > 0, e > 0 {
            return (s, e)
        }
        if let m = firstMatch(altSeasonEpRegex, in: text),
           let s = Int(group(m, at: 1, in: text) ?? ""),
           let e = Int(group(m, at: 2, in: text) ?? ""), s > 0, e > 0 {
            return (s, e)
        }
        let sOnly = firstMatch(seasonOnlyRegex, in: text).flatMap { Int(group($0, at: 1, in: text) ?? "") } ?? 0
        let eOnly = firstMatch(epOnlyRegex, in: text).flatMap { Int(group($0, at: 1, in: text) ?? "") } ?? 0
        if sOnly > 0 && eOnly > 0 { return (sOnly, eOnly) }
        if sOnly > 0 { return (sOnly, 0) }
        return (0, 0)
    }

    static func extractTechTags(_ rawFilename: String?) -> [String] {
        guard let rawFilename, !rawFilename.isEmpty else { return [] }
        let upper = rawFilename.uppercased()
        var tags: [String] = []

        if upper.contains("REMUX") { tags.append("REMUX") }
        else if upper.contains("BLURAY") || upper.contains("BLU-RAY") { tags.append("BluRay") }
        else if upper.contains("WEB-DL") || upper.contains("WEBRIP") { tags.append("WEB-DL") }

        let hasDv = upper.range(of: "(^|[^A-Z0-9])(DV|DOVI|DOLBY[.\\s_-]?VISION)([^A-Z0-9]|$)", options: .regularExpression) != nil
        let hasHdr = upper.contains("HDR10+") || upper.contains("HDR10PLUS") || upper.contains("HDR")
        if hasDv && hasHdr { tags.append("DV/HDR") }
        else if hasDv { tags.append("Dolby Vision") }
        else if upper.contains("HDR10+") || upper.contains("HDR10PLUS") { tags.append("HDR10+") }
        else if hasHdr { tags.append("HDR") }

        if upper.contains("ATMOS") { tags.append("Atmos") }
        else if upper.contains("TRUEHD") { tags.append("TrueHD") }
        else if upper.contains("DTS") { tags.append("DTS") }

        if upper.contains("MULTI") { tags.append("Multi Audio") }
        else if upper.contains("DUAL") { tags.append("Dual Audio") }

        return Array(tags.prefix(3))
    }

    static func formatDurationMs(_ ms: Int64) -> String {
        guard ms > 0 else { return "" }
        let totalSec = ms / 1000
        let hrs = totalSec / 3600
        let mins = (totalSec % 3600) / 60
        return hrs > 0 ? "\(hrs)h \(mins)m" : "\(mins)m"
    }

    static func formatTimeSeconds(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "0:00" }
        let total = Int(seconds)
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%d:%02d", m, s)
    }

    static func formatSize(_ bytes: Int64) -> String {
        guard bytes > 0 else { return "" }
        let gb = Double(bytes) / (1024.0 * 1024.0 * 1024.0)
        if gb >= 1.0 {
            return String(format: "%.1f GB", gb)
        }
        let mb = Double(bytes) / (1024.0 * 1024.0)
        return String(format: "%.0f MB", mb)
    }

    static func extractAudioLanguages(rawFilename: String?, fallbackLanguage: String? = nil, category: String = "") -> [String] {
        var found: [String] = []
        let source = rawFilename ?? ""
        if !source.isEmpty {
            let patterns: [(String, String)] = [
                ("Hindi", "(?:^|[^a-zA-Z])(hindi|hin)(?=$|[^a-zA-Z])"),
                ("English", "(?:^|[^a-zA-Z])(english|eng)(?=$|[^a-zA-Z])"),
                ("Tamil", "(?:^|[^a-zA-Z])(tamil|tam)(?=$|[^a-zA-Z])"),
                ("Telugu", "(?:^|[^a-zA-Z])(telugu|tel)(?=$|[^a-zA-Z])"),
                ("Malayalam", "(?:^|[^a-zA-Z])(malayalam|mal)(?=$|[^a-zA-Z])"),
                ("Kannada", "(?:^|[^a-zA-Z])(kannada|kan)(?=$|[^a-zA-Z])"),
                ("Japanese", "(?:^|[^a-zA-Z])(japanese|jap|jpn)(?=$|[^a-zA-Z])"),
                ("Korean", "(?:^|[^a-zA-Z])(korean|kor)(?=$|[^a-zA-Z])"),
                ("Spanish", "(?:^|[^a-zA-Z])(spanish|spa)(?=$|[^a-zA-Z])"),
                ("French", "(?:^|[^a-zA-Z])(french|fra|fre)(?=$|[^a-zA-Z])"),
                ("German", "(?:^|[^a-zA-Z])(german|ger|deu)(?=$|[^a-zA-Z])"),
                ("Italian", "(?:^|[^a-zA-Z])(italian|ita)(?=$|[^a-zA-Z])"),
                ("Punjabi", "(?:^|[^a-zA-Z])(punjabi|pan)(?=$|[^a-zA-Z])"),
                ("Marathi", "(?:^|[^a-zA-Z])(marathi|mar)(?=$|[^a-zA-Z])"),
                ("Bengali", "(?:^|[^a-zA-Z])(bengali|ben)(?=$|[^a-zA-Z])"),
                ("Chinese", "(?:^|[^a-zA-Z])(chinese|mandarin|cantonese|chi)(?=$|[^a-zA-Z])"),
                ("Russian", "(?:^|[^a-zA-Z])(russian|rus)(?=$|[^a-zA-Z])")
            ]
            for (label, pat) in patterns {
                if source.range(of: pat, options: [.regularExpression, .caseInsensitive]) != nil {
                    found.append(label)
                }
            }
            let lower = source.lowercased()
            if lower.contains("dual") && found.count < 2 {
                if found.contains("Hindi") && !found.contains("English") {
                    found.append("English")
                } else if found.contains("English") && !found.contains("Hindi") {
                    found.insert("Hindi", at: 0)
                } else if found.isEmpty {
                    found.append("Dual Audio")
                }
            } else if lower.contains("multi") && found.isEmpty {
                found.append("Multi Audio")
            }
        }

        if found.isEmpty, let fb = fallbackLanguage?.trimmingCharacters(in: .whitespacesAndNewlines), !fb.isEmpty {
            let parts = fb.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            found.append(contentsOf: parts)
        }

        if found.isEmpty {
            switch category.lowercased() {
            case "bollywood": found = ["Hindi"]
            case "hollywood": found = ["English"]
            default: break
            }
        }
        return found
    }

    static func versionBaseLabel(for movie: MovieItem) -> String {
        let upper = (movie.rawFilename ?? "").uppercased()
        var parts: [String] = []

        if movie.width >= 3000 || movie.height >= 1600 || upper.contains("2160P") || upper.contains("4K") || upper.contains("UHD") {
            parts.append("4K")
        } else if movie.width >= 1800 || movie.height >= 900 || upper.contains("1080P") {
            parts.append("1080p")
        } else if movie.width >= 1200 || movie.height >= 680 || upper.contains("720P") {
            parts.append("720p")
        } else if movie.albumId == KinoSettings.albumId4KVault {
            parts.append("4K")
        } else {
            parts.append("HD")
        }

        let hasDv = upper.range(of: "(^|[^A-Z0-9])(DV|DOVI|DOLBY[.\\s_-]?VISION)([^A-Z0-9]|$)", options: .regularExpression) != nil
        let hasHdr10Plus = upper.contains("HDR10+") || upper.contains("HDR10PLUS")
        let hasHdr = upper.contains("HDR")
        if hasDv {
            parts.append("Dolby Vision")
        } else if hasHdr10Plus {
            parts.append("HDR10+")
        } else if hasHdr {
            parts.append("HDR")
        }

        if upper.contains("IMAX") {
            parts.append("IMAX")
        } else if upper.contains("DIRECTOR") && upper.contains("CUT") {
            parts.append("Director's Cut")
        } else if upper.contains("EXTENDED") {
            parts.append("Extended")
        }

        return parts.joined(separator: " ")
    }
}
