import Foundation

struct ModelDiscoveryResult {
    let models: [FluxaModelSpec]
    let repoSHAs: [String: String]
}

enum ModelDiscoveryService {
    private struct HFModelSummary: Decodable {
        let id: String
        let downloads: Int?
        let sha: String?
        let lastModified: String?
    }

    private struct HFTreeEntry: Decodable {
        let type: String?
        let path: String
        let size: Int64?
        let lfs: HFLFS?
    }

    private struct HFLFS: Decodable {
        let size: Int64?
    }

    private struct SideStoreManifest: Decodable {
        let apps: [SideStoreApp]
    }

    private struct SideStoreApp: Decodable {
        let bundleIdentifier: String
        let version: String?
        let versionDescription: String?
        let versions: [SideStoreVersion]?
    }

    private struct SideStoreVersion: Decodable {
        let version: String
        let buildVersion: String?
        let localizedDescription: String?
    }

    /// Queries Hugging Face live for latest Core ML upscalers & RIFE interpolators plus latest commit SHAs for update detection.
    static func fetchLatestModels() async -> ModelDiscoveryResult {
        let queries: [(q: String, kind: FluxaModelKind)] = [
            ("RealESRGAN coreml", .upscaler),
            ("esrgan coreml", .upscaler),
            ("upscale coreml", .upscaler),
            ("rife coreml", .interpolator)
        ]

        var candidateRepos: [(id: String, kind: FluxaModelKind, downloads: Int, sha: String)] = []
        var seen = Set<String>()
        var repoSHAs: [String: String] = [:]

        for b in FluxaModelCatalog.builtIn {
            if seen.insert(b.repoID).inserted {
                candidateRepos.append((b.repoID, b.kind, b.downloads, ""))
            }
        }

        await withTaskGroup(of: [(String, FluxaModelKind, Int, String)].self) { group in
            for item in queries {
                group.addTask {
                    let res = await searchRepos(query: item.q, limit: 6)
                    return res.map { ($0.id, item.kind, $0.downloads ?? 0, $0.sha ?? $0.lastModified ?? "") }
                }
            }
            for await batch in group {
                for cand in batch {
                    if !cand.3.isEmpty {
                        repoSHAs[cand.0] = cand.3
                    }
                    if seen.insert(cand.0).inserted {
                        candidateRepos.append(cand)
                    }
                }
            }
        }

        let topCandidates = candidateRepos.prefix(14)
        var discovered: [FluxaModelSpec] = []

        await withTaskGroup(of: (String, String?, FluxaModelSpec?).self) { group in
            for cand in topCandidates {
                group.addTask {
                    let sha = cand.sha.isEmpty ? await fetchRepoSHA(repoID: cand.id) : cand.sha
                    let spec = await resolveCoreMLRepo(repoID: cand.id, kind: cand.kind, downloads: cand.downloads, sha: sha ?? "")
                    return (cand.id, sha, spec)
                }
            }
            for await (repoID, sha, spec) in group {
                if let sha = sha, !sha.isEmpty { repoSHAs[repoID] = sha }
                if let s = spec { discovered.append(s) }
            }
        }

        let sorted = discovered.sorted { lhs, rhs in
            if lhs.qualityScore != rhs.qualityScore {
                return lhs.qualityScore > rhs.qualityScore
            }
            return lhs.downloads > rhs.downloads
        }

        DiagnosticsLogger.shared.log("MODELS", "Live HF refresh discovered \(sorted.count) Core ML models across \(repoSHAs.count) repos")
        return ModelDiscoveryResult(models: sorted, repoSHAs: repoSHAs)
    }

    /// Checks SideStore AltSource manifest for any newer Fluxa app build.
    static func checkAppUpdate() async -> AppUpdateInfo? {
        guard let url = URL(string: "https://raw.githubusercontent.com/finalflasher/cleanroom-forge-ios-builder/photosphere-hdr-pro/sidestore/apps.json") else {
            return nil
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 10
        req.cachePolicy = .reloadIgnoringLocalCacheData
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let manifest = try? JSONDecoder().decode(SideStoreManifest.self, from: data),
              let app = manifest.apps.first(where: { $0.bundleIdentifier == "com.finalflasher.fluxa" }) else {
            return nil
        }

        let currentBuild = Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1") ?? 1
        let latestVer = app.versions?.first?.version ?? app.version ?? "1.0.0"
        let latestBuildStr = app.versions?.first?.buildVersion ?? "1"
        let latestBuild = Int(latestBuildStr) ?? 1
        if latestBuild > currentBuild {
            return AppUpdateInfo(
                latestVersion: latestVer,
                latestBuild: latestBuildStr,
                notes: app.versions?.first?.localizedDescription ?? app.versionDescription ?? "New Fluxa update available on SideStore."
            )
        }
        return nil
    }

    // MARK: - Quality Scoring & Categorization

    private static func scoreAndCategorize(
        repoID: String,
        bundlePath: String,
        kind: FluxaModelKind,
        sizeBytes: Int64
    ) -> (score: Int, tier: ModelQualityTier, category: FluxaModelCategory, profiles: [VideoContentProfile], hint: String) {
        let lower = (repoID + " " + bundlePath).lowercased()
        let sizeMB = Double(sizeBytes) / (1024.0 * 1024.0)

        if kind == .interpolator || lower.contains("rife") || lower.contains("ifrnet") {
            let score = lower.contains("4.2") || lower.contains("v4") ? 94 : (sizeMB > 10 ? 90 : 86)
            return (
                score,
                score >= 90 ? .ultra : .high,
                .interpolation,
                [.liveAction, .anime2D, .compressed, .alreadySharp],
                "AI frame interpolation for smooth 60/120fps & slow-motion"
            )
        }

        // Category detection
        let category: FluxaModelCategory
        let profiles: [VideoContentProfile]
        let hint: String

        if lower.contains("nomos") || lower.contains("wdn") || lower.contains("denoise") || lower.contains("webphoto") || lower.contains("restore") || lower.contains("ultrasharp") {
            category = .restoration
            profiles = [.compressed]
            hint = "Restores compressed, grainy social media & downloaded videos"
        } else if lower.contains("anime") || lower.contains("2d") || lower.contains("toon") || lower.contains("general") || lower.contains("lite") || lower.contains("tiny") || lower.contains("fast") || sizeMB < 8.0 {
            category = .animeAndFast
            profiles = lower.contains("anime") ? [.anime2D] : [.anime2D, .liveAction]
            hint = lower.contains("anime")
                ? "Crisp lines & clean shading for Anime, cartoons & 2D art"
                : "Fast, lightweight upscaler for quick everyday renders"
        } else {
            category = .bestOverall
            profiles = [.liveAction]
            hint = "High-detail neural upscaling for camera clips & live-action"
        }

        // Quality score based on architecture + weight capacity
        var score = 76
        if lower.contains("swinir") || lower.contains("hat") || lower.contains("dat") { score += 16 }
        else if lower.contains("nomos") || lower.contains("ultrasharp") || lower.contains("realesrgan") || lower.contains("esrgan") { score += 11 }
        else if lower.contains("span") || lower.contains("srgan") { score += 8 }

        if sizeMB >= 50 { score += 7 }
        else if sizeMB >= 25 { score += 5 }
        else if sizeMB >= 10 { score += 3 }
        else if sizeMB < 4 { score -= 3 }

        if lower.contains("x4") || lower.contains("4x") { score += 2 }
        if lower.contains("fp32") { score += 1 }
        if lower.contains("tiny") || lower.contains("lite") { score -= 4 }

        score = max(65, min(95, score))
        let tier: ModelQualityTier
        if score >= 91 { tier = .ultra }
        else if score >= 85 { tier = .high }
        else if score >= 79 { tier = .balanced }
        else { tier = .fast }

        return (score, tier, category, profiles, hint)
    }

    // MARK: - Internal Helpers

    private static func searchRepos(query: String, limit: Int) async -> [HFModelSummary] {
        guard let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "https://huggingface.co/api/models?search=\(encoded)&sort=downloads&direction=-1&limit=\(limit)") else {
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

    private static func fetchRepoSHA(repoID: String) async -> String? {
        guard let url = URL(string: "https://huggingface.co/api/models/\(repoID)") else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 8
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let decoded = try? JSONDecoder().decode(HFModelSummary.self, from: data) else {
            return nil
        }
        return decoded.sha ?? decoded.lastModified
    }

    private static func resolveCoreMLRepo(
        repoID: String,
        kind: FluxaModelKind,
        downloads: Int,
        sha: String
    ) async -> FluxaModelSpec? {
        if FluxaModelCatalog.builtIn.contains(where: { $0.repoID.caseInsensitiveCompare(repoID) == .orderedSame }) {
            return nil
        }
        guard let url = URL(string: "https://huggingface.co/api/models/\(repoID)/tree/main") else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 8
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let entries = try? JSONDecoder().decode([HFTreeEntry].self, from: data) else {
            return nil
        }

        let candidate = entries.first(where: { $0.path.hasSuffix(".mlmodelc") })
            ?? entries.first(where: { $0.path.hasSuffix(".mlpackage") })
        guard let bundle = candidate else { return nil }

        let totalSize = await computeBundleSize(repoID: repoID, subpath: bundle.path)
        guard totalSize > 500_000, totalSize < 350_000_000 else { return nil }

        let lower = repoID.lowercased()
        let isCompiled = bundle.path.hasSuffix(".mlmodelc")
        let scale = lower.contains("x2") || lower.contains("2x") ? 2 : 4
        let meta = scoreAndCategorize(repoID: repoID, bundlePath: bundle.path, kind: kind, sizeBytes: totalSize)

        let cleanID = repoID.lowercased().replacingOccurrences(of: "/", with: "-")
        let shortName = (repoID.split(separator: "/").last.map(String.init) ?? repoID)
            .replacingOccurrences(of: "-CoreML", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: "-coreml", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: "-", with: " ")

        return FluxaModelSpec(
            id: cleanID,
            name: shortName,
            subtitle: "Live HF · \(isCompiled ? "Pre-compiled ANE" : "Core ML Package")",
            kind: kind,
            category: meta.category,
            qualityScore: meta.score,
            qualityTier: meta.tier,
            bestForHint: meta.hint,
            repoID: repoID,
            subpath: bundle.path,
            bundleName: (bundle.path as NSString).lastPathComponent,
            isCompiledMLModelC: isCompiled,
            scaleFactor: kind == .interpolator ? 2 : scale,
            sizeBytes: totalSize,
            recommendedFor: meta.profiles,
            versionTag: String(sha.prefix(7)).isEmpty ? "live" : String(sha.prefix(7)),
            downloads: downloads,
            isBuiltIn: false
        )
    }

    private static func computeBundleSize(repoID: String, subpath: String) async -> Int64 {
        guard let encoded = subpath.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "https://huggingface.co/api/models/\(repoID)/tree/main/\(encoded)?recursive=true") else {
            return 0
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 8
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let entries = try? JSONDecoder().decode([HFTreeEntry].self, from: data) else {
            return 0
        }
        return entries
            .filter { $0.type == "file" }
            .reduce(Int64(0)) { $0 + ($1.lfs?.size ?? $1.size ?? 0) }
    }
}
