import Foundation

enum OfflineModelDiscoveryService {
    private static let minSafeBytes: Int64 = 650 * 1024 * 1024        // 650 MB
    private static let maxSafeBytes: Int64 = 2_950 * 1024 * 1024      // 2.95 GB (iPhone Metal RAM safe)

    private struct HFModelSummary: Decodable {
        let id: String
        let downloads: Int?
        let likes: Int?
    }

    private struct HFTreeEntry: Decodable {
        let path: String
        let size: Int64?
        let lfs: HFLFS?
    }

    private struct HFLFS: Decodable {
        let size: Int64?
    }

    /// Queries Hugging Face live for top trending/latest iPhone-safe (1.5B–4B Q4_K_M) Standard & Uncensored GGUF models.
    static func fetchLatestIPhoneModels() async -> [OfflineModelSpec] {
        let queries: [(query: String, uncensored: Bool)] = [
            ("bartowski 3B GGUF", false),
            ("Qwen3 4B GGUF", false),
            ("gemma-3-4b GGUF", false),
            ("abliterated 3B GGUF", true),
            ("abliterated 4B GGUF", true),
            ("Dolphin3.0 3B GGUF", true),
            ("uncensored 3B GGUF", true)
        ]

        var candidateRepos: [(id: String, downloads: Int, uncensored: Bool)] = []
        var seenRepos = Set<String>()

        await withTaskGroup(of: [(String, Int, Bool)].self) { group in
            for item in queries {
                group.addTask {
                    let results = await searchRepos(query: item.query, limit: 6)
                    return results.map { ($0.id, $0.downloads ?? 0, item.uncensored || isUncensoredName($0.id)) }
                }
            }
            for await batch in group {
                for cand in batch {
                    let lower = cand.0.lowercased()
                    // Skip giant models by repo name before hitting /tree/main
                    if isLikelyTooLarge(lower) { continue }
                    if seenRepos.insert(cand.0).inserted {
                        candidateRepos.append(cand)
                    }
                }
            }
        }

        // Probe top 14 candidates in parallel for exact Q4_K_M file & byte size
        let topCandidates = candidateRepos
            .sorted { $0.downloads > $1.downloads }
            .prefix(14)

        var discovered: [OfflineModelSpec] = []
        await withTaskGroup(of: OfflineModelSpec?.self) { group in
            for cand in topCandidates {
                group.addTask {
                    await resolveRepoToSpec(repoID: cand.id, downloads: cand.downloads, uncensored: cand.uncensored)
                }
            }
            for await spec in group {
                if let s = spec {
                    discovered.append(s)
                }
            }
        }

        DiagnosticsLogger.shared.log("LLM", "HF live refresh found \(discovered.count) iPhone-safe GGUF models")
        return discovered.sorted { $0.downloads > $1.downloads }
    }

    /// Resolves either a direct `.gguf` URL or a Hugging Face repo ID / URL into an OfflineModelSpec.
    static func resolveCustomInput(_ rawInput: String) async throws -> OfflineModelSpec {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw NSError(domain: "HFDiscovery", code: 1, userInfo: [NSLocalizedDescriptionKey: "Paste a Hugging Face repo (e.g. bartowski/Dolphin3.0-Llama3.2-3B-GGUF) or direct .gguf URL."])
        }

        // Case 1: Direct .gguf URL
        if trimmed.lowercased().hasPrefix("http"), trimmed.lowercased().contains(".gguf") {
            guard let url = URL(string: trimmed) else {
                throw NSError(domain: "HFDiscovery", code: 2, userInfo: [NSLocalizedDescriptionKey: "Invalid GGUF URL."])
            }
            let filename = url.lastPathComponent
            var sizeBytes: Int64 = 2_000_000_000
            var headReq = URLRequest(url: url)
            headReq.httpMethod = "HEAD"
            headReq.timeoutInterval = 12
            if let (_, resp) = try? await URLSession.shared.data(for: headReq),
               let http = resp as? HTTPURLResponse,
               let clStr = http.value(forHTTPHeaderField: "Content-Length"),
               let cl = Int64(clStr), cl > 0 {
                sizeBytes = cl
            }
            let cleanID = "custom-" + sanitizeID(filename.replacingOccurrences(of: ".gguf", with: ""))
            let niceName = prettifyName(filename)
            return OfflineModelSpec(
                id: cleanID,
                name: niceName,
                subtitle: "Custom GGUF · Direct URL",
                filename: filename,
                sizeBytes: sizeBytes,
                urlString: trimmed,
                isUncensored: isUncensoredName(filename + " " + trimmed),
                downloads: 0,
                isCustom: true
            )
        }

        // Case 2: Hugging Face repo URL or owner/repo
        var repoID = trimmed
        if let range = repoID.range(of: "huggingface.co/") {
            repoID = String(repoID[range.upperBound...])
        }
        let comps = repoID.split(separator: "/").prefix(2)
        guard comps.count == 2 else {
            throw NSError(domain: "HFDiscovery", code: 3, userInfo: [NSLocalizedDescriptionKey: "Enter owner/repo (e.g. Qwen/Qwen3-4B-GGUF) or a direct .gguf link."])
        }
        let cleanRepo = "\(comps[0])/\(comps[1])"
        guard let spec = await resolveRepoToSpec(repoID: cleanRepo, downloads: 0, uncensored: isUncensoredName(cleanRepo), enforceSizeCap: false) else {
            throw NSError(domain: "HFDiscovery", code: 4, userInfo: [NSLocalizedDescriptionKey: "No .gguf file found in \(cleanRepo)."])
        }
        return OfflineModelSpec(
            id: "custom-" + spec.id,
            name: spec.name,
            subtitle: "Custom · \(cleanRepo)",
            filename: spec.filename,
            sizeBytes: spec.sizeBytes,
            urlString: spec.urlString,
            isUncensored: spec.isUncensored,
            downloads: 0,
            isCustom: true
        )
    }

    // MARK: - Internal Helpers

    private static func searchRepos(query: String, limit: Int) async -> [HFModelSummary] {
        guard let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "https://huggingface.co/api/models?search=\(encoded)&filter=gguf&sort=downloads&direction=-1&limit=\(limit)") else {
            return []
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 10
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let decoded = try? JSONDecoder().decode([HFModelSummary].self, from: data) else {
            return []
        }
        return decoded
    }

    private static func resolveRepoToSpec(
        repoID: String,
        downloads: Int,
        uncensored: Bool,
        enforceSizeCap: Bool = true
    ) async -> OfflineModelSpec? {
        guard let url = URL(string: "https://huggingface.co/api/models/\(repoID)/tree/main") else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 10
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let entries = try? JSONDecoder().decode([HFTreeEntry].self, from: data) else {
            return nil
        }

        let ggufs = entries.filter { $0.path.lowercased().hasSuffix(".gguf") && !$0.path.lowercased().contains("mmproj") }
        guard !ggufs.isEmpty else { return nil }

        // Prefer Q4_K_M, then Q4_K_S, then IQ4_XS, then any Q4
        let preferred = ggufs.first(where: { $0.path.lowercased().contains("q4_k_m") })
            ?? ggufs.first(where: { $0.path.lowercased().contains("q4_k_s") })
            ?? ggufs.first(where: { $0.path.lowercased().contains("iq4_xs") })
            ?? ggufs.first(where: { $0.path.lowercased().contains("q4") })
            ?? ggufs.first

        guard let file = preferred else { return nil }
        let bytes = file.lfs?.size ?? file.size ?? 0
        if enforceSizeCap && (bytes < minSafeBytes || bytes > maxSafeBytes) {
            return nil
        }

        let dlURL = "https://huggingface.co/\(repoID)/resolve/main/\(file.path)"
        let filename = (file.path as NSString).lastPathComponent
        let cleanID = sanitizeID(repoID)
        let repoShort = repoID.split(separator: "/").last.map(String.init) ?? repoID
        let pretty = prettifyName(repoShort)
        let dlLabel = downloads > 0 ? "\(formatDownloads(downloads)) DLs · " : ""
        let tag = uncensored ? "Uncensored · Q4_K_M" : "Live HF · Q4_K_M"

        return OfflineModelSpec(
            id: cleanID,
            name: pretty,
            subtitle: "\(dlLabel)\(tag)",
            filename: filename,
            sizeBytes: bytes > 0 ? bytes : 2_000_000_000,
            urlString: dlURL,
            isUncensored: uncensored,
            downloads: downloads,
            isCustom: false
        )
    }

    private static func isUncensoredName(_ s: String) -> Bool {
        let lower = s.lowercased()
        let markers = ["uncensored", "abliterated", "dolphin", "heretic", "josiefied", "darkchampion", "unfiltered"]
        return markers.contains(where: { lower.contains($0) })
    }

    private static func isLikelyTooLarge(_ lower: String) -> Bool {
        let bigMarkers = ["7b", "8b", "9b", "11b", "12b", "14b", "24b", "27b", "30b", "32b", "35b", "48b", "70b", "72b", "120b"]
        return bigMarkers.contains(where: { lower.contains($0) })
    }

    private static func sanitizeID(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        let cleaned = raw.lowercased().unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" }
        return String(cleaned).prefix(48).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }

    private static func prettifyName(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "-GGUF", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: ".gguf", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: "_Q4_K_M", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: "-Q4_K_M", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: ".Q4_K_M", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func formatDownloads(_ count: Int) -> String {
        if count >= 1_000_000 { return String(format: "%.1fM", Double(count) / 1_000_000.0) }
        if count >= 1_000 { return String(format: "%.1fK", Double(count) / 1_000.0) }
        return "\(count)"
    }
}
