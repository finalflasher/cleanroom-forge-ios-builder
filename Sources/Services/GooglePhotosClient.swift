import Foundation

actor GooglePhotosClient {
    static let userAgent = "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/134.0.0.0 Safari/537.36"

    struct MediaMeta: Sendable {
        let rawFilename: String
        let sizeBytes: Int64
        let downloadUrl: String?
    }

    struct AlbumResult: Sendable {
        let movies: [MovieItem]
        let resolvedUrl: String
    }

    private var lastXsrfToken: String = ""
    private var lastSessionId: String = ""
    private var resolvedAlbumUrls: [String: String] = [:]

    private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    private let noRedirectDelegate = NoRedirectDelegate()
    private lazy var noRedirectSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 14
        cfg.timeoutIntervalForResource = 25
        cfg.httpShouldSetCookies = false
        cfg.httpCookieAcceptPolicy = .never
        return URLSession(configuration: cfg, delegate: noRedirectDelegate, delegateQueue: nil)
    }()

    private lazy var standardSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 15
        cfg.timeoutIntervalForResource = 30
        cfg.httpShouldSetCookies = false
        return URLSession(configuration: cfg)
    }()

    func fetchAlbumMovies(albumUrl: String, cookie: String, albumId: String) async throws -> AlbumResult {
        let (finalUrl, html) = try await fetchHtmlPreservingCookie(startUrl: albumUrl, cookie: cookie)
        resolvedAlbumUrls[albumId] = finalUrl
        resolvedAlbumUrls[albumUrl] = finalUrl

        if finalUrl.contains("accounts.google.com") {
            throw NSError(domain: "KinoPhotos", code: 401, userInfo: [NSLocalizedDescriptionKey: "Google Photos login required or cookie expired."])
        }

        if let xsrf = firstRegexGroup(pattern: "\"SNlM0e\":\"([^\"]+)\"", in: html) {
            lastXsrfToken = xsrf
        }
        if let sid = firstRegexGroup(pattern: "\"FdrFJe\":\"([^\"]+)\"", in: html) {
            lastSessionId = sid
        }

        let parsed = parseAllDataCallbacks(html: html, albumId: albumId)
        let movies = parsed.isEmpty ? parseUniversalRegex(html: html, albumId: albumId) : parsed
        return AlbumResult(movies: movies, resolvedUrl: finalUrl)
    }

    func fetchFilenamesBatch(
        albumUrl: String,
        albumId: String,
        movies: [MovieItem],
        cookie: String
    ) async -> [String: MediaMeta] {
        guard !movies.isEmpty else { return [:] }
        let activeUrl = resolvedAlbumUrls[albumId] ?? resolvedAlbumUrls[albumUrl] ?? albumUrl
        let shareKey = extractQueryParam(url: activeUrl, key: "key")
        var resolved: [String: MediaMeta] = [:]

        // Tier 1: fDcn4b batch RPC (works cookie-less on public /share/...?key=... albums!)
        if !lastXsrfToken.isEmpty || shareKey != nil {
            let keys = movies.map { $0.mediaKey }
            let chunks = stride(from: 0, to: keys.count, by: 15).map { Array(keys[$0..<min($0 + 15, keys.count)]) }
            var workingVariant = -1
            for chunk in chunks {
                let variants = workingVariant >= 0 ? [workingVariant] : (shareKey != nil ? [0, 2, 1] : [1])
                for v in variants {
                    if let res = await fetchViaFdcn4bBatch(keys: chunk, shareKey: shareKey, variant: v, referer: activeUrl, cookie: cookie), !res.isEmpty {
                        workingVariant = v
                        for (k, m) in res { resolved[k] = m }
                        break
                    }
                }
                if workingVariant < 0 { break }
                try? await Task.sleep(nanoseconds: 80_000_000)
            }
        }

        // Tier 2: Direct =dv Content-Disposition header-only probe for remaining items
        let missing = movies.filter { resolved[$0.mediaKey] == nil && $0.baseMediaUrl.hasPrefix("http") }
        if !missing.isEmpty {
            await withTaskGroup(of: (String, MediaMeta?).self) { group in
                var active = 0
                for m in missing {
                    if active >= 4 {
                        if let (k, meta) = await group.next(), let meta { resolved[k] = meta }
                        active -= 1
                    }
                    active += 1
                    group.addTask {
                        let baseClean = m.baseMediaUrl.components(separatedBy: "=").first ?? m.baseMediaUrl
                        let dvUrl = "\(baseClean)=dv"
                        let meta = await self.probeVideoHeaderMeta(downloadUrl: dvUrl, cookie: cookie)
                        return (m.mediaKey, meta)
                    }
                }
                for await (k, meta) in group {
                    if let meta { resolved[k] = meta }
                }
            }
        }

        return resolved
    }

    func resolvePlayableStream(
        albumUrl: String,
        movie: MovieItem,
        cookie: String,
        preference: StreamQualityPreference
    ) async throws -> ResolvedStream {
        let activeUrl = resolvedAlbumUrls[movie.albumId] ?? resolvedAlbumUrls[albumUrl] ?? albumUrl
        let shareKey = extractQueryParam(url: activeUrl, key: "key")
        let baseClean = movie.baseMediaUrl.components(separatedBy: "=").first ?? movie.baseMediaUrl

        let suffixes: [(String, String, Bool)]
        let isFastSeekMode = (preference == .auto1080p || preference == .hd720p)
        switch preference {
        case .smartAuto4K, .original4K:
            suffixes = [("=dv", "Original 4K", true), ("=m37", "DASH 1080p", false), ("=m22", "720p MP4", false), ("=m18", "360p MP4", false)]
        case .hd720p:
            suffixes = [("=m22", "720p MP4", false), ("=m37", "DASH 1080p", false), ("=m18", "360p MP4", false), ("=dv", "Original", true)]
        case .auto1080p:
            suffixes = [("=m37", "DASH 1080p", false), ("=m22", "720p MP4", false), ("=m18", "360p MP4", false), ("=dv", "Original", true)]
        }

        // Tier 1: Direct Google Photos FIFE URLs (header-only bytes(for:) probe so multi-GB bodies never buffer!)
        if baseClean.hasPrefix("http") {
            for (sfx, label, isOrig) in suffixes {
                if let stream = await resolveRedirectsToPlayable(
                    startUrl: "\(baseClean)\(sfx)",
                    cookie: cookie,
                    qualityLabel: label,
                    initialTitleHint: movie.rawFilename,
                    isOriginal: isOrig,
                    requireRange: false
                ) {
                    return stream
                }
            }
        }

        // Tier 2: Photo page HTML extraction for googlevideo.com/videoplayback, /pw/ FIFE URLs, or video-downloads
        var candidatePages: [String] = []
        let baseNoQuery = activeUrl.components(separatedBy: "?").first?.trimmingCharacters(in: CharacterSet(charactersIn: "/")) ?? ""
        let querySuffix = shareKey != nil ? "?key=\(shareKey!)" : ""
        if baseNoQuery.contains("/share/") || baseNoQuery.contains("/album/") {
            candidatePages.append("\(baseNoQuery)/photo/\(movie.mediaKey)\(querySuffix)")
        }
        candidatePages.append("https://photos.google.com/photo/\(movie.mediaKey)")

        for pageUrl in candidatePages {
            if let (_, pageHtml) = try? await fetchHtmlPreservingCookie(startUrl: pageUrl, cookie: cookie) {
                let gvUrls = extractGoogleVideoPlaybackUrls(pageHtml)
                for gv in gvUrls {
                    if let stream = await resolveRedirectsToPlayable(
                        startUrl: gv,
                        cookie: cookie,
                        qualityLabel: gv.contains("itag=37") ? "1080p MP4" : (gv.contains("itag=22") ? "720p MP4" : "MP4"),
                        initialTitleHint: movie.rawFilename,
                        isOriginal: false,
                        requireRange: false
                    ) {
                        return stream
                    }
                }

                // Video-specific /pw/ FIFE URLs from photo page (matches Kino Android TV Tier 3c)
                let cleanedHtml = cleanJsonEscapes(pageHtml)
                let pwBases = extractPwFifeBases(cleanedHtml)
                for pwBase in pwBases {
                    for (sfx, label, isOrig) in suffixes {
                        if let stream = await resolveRedirectsToPlayable(
                            startUrl: "\(pwBase)\(sfx)",
                            cookie: cookie,
                            qualityLabel: label,
                            initialTitleHint: movie.rawFilename,
                            isOriginal: isOrig,
                            requireRange: false
                        ) {
                            return stream
                        }
                    }
                }

                if let dl = extractVideoDownloadUrl(pageHtml) {
                    if let stream = await resolveRedirectsToPlayable(
                        startUrl: dl,
                        cookie: cookie,
                        qualityLabel: "Original",
                        initialTitleHint: movie.rawFilename,
                        isOriginal: true,
                        requireRange: false
                    ) {
                        return stream
                    }
                }
            }
        }

        // Tier 3: Cached download URL if available
        if let cached = movie.cachedDownloadUrl, let url = URL(string: cached) {
            return ResolvedStream(
                url: url,
                titleHint: movie.rawFilename,
                isOriginal: true,
                qualityLabel: "Original",
                headers: ["User-Agent": Self.userAgent],
                contentLength: -1,
                supportsRange: true
            )
        }

        // Tier 4: Direct FIFE fallback (lets AVPlayer follow redirects directly if edge rejected probe)
        if baseClean.hasPrefix("http") {
            let wantOrig = (preference == .original4K || preference == .smartAuto4K)
            let fallbackSuffix = wantOrig ? "=dv" : "=m37"
            if let url = URL(string: "\(baseClean)\(fallbackSuffix)") {
                var headers = [
                    "User-Agent": Self.userAgent,
                    "Referer": "https://photos.google.com/"
                ]
                if !cookie.isEmpty { headers["Cookie"] = cookie }
                return ResolvedStream(
                    url: url,
                    titleHint: movie.rawFilename,
                    isOriginal: wantOrig,
                    qualityLabel: wantOrig ? "Original 4K" : "DASH 1080p",
                    headers: headers,
                    contentLength: -1,
                    supportsRange: true,
                    isDashFastSeek: !wantOrig
                )
            }
        }

        throw NSError(domain: "KinoPhotos", code: 404, userInfo: [NSLocalizedDescriptionKey: "Could not resolve playable video stream. Check network or album permissions."])
    }

    // MARK: - Redirect & Header Resolution (Uses bytes(for:) so multi-GB bodies are NEVER downloaded!)

    private func fetchHtmlPreservingCookie(startUrl: String, cookie: String) async throws -> (String, String) {
        var currentUrl = startUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        for _ in 0..<8 {
            guard let url = URL(string: currentUrl) else {
                throw NSError(domain: "KinoPhotos", code: 400, userInfo: [NSLocalizedDescriptionKey: "Invalid album URL"])
            }
            var req = URLRequest(url: url)
            req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
            req.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")
            req.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
            if currentUrl.contains("photos.google.com") && !cookie.isEmpty {
                req.setValue(cookie, forHTTPHeaderField: "Cookie")
            }

            let (data, resp) = try await noRedirectSession.data(for: req)
            guard let http = resp as? HTTPURLResponse else {
                throw NSError(domain: "KinoPhotos", code: 500, userInfo: [NSLocalizedDescriptionKey: "Invalid HTTP response"])
            }

            if (300...399).contains(http.statusCode), let loc = http.value(forHTTPHeaderField: "Location") {
                guard let resolved = URL(string: loc, relativeTo: url)?.absoluteString else { break }
                currentUrl = resolved
                continue
            }

            guard (200...299).contains(http.statusCode) else {
                throw NSError(domain: "KinoPhotos", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "Google Photos returned HTTP \(http.statusCode)"])
            }

            let html = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
            return (currentUrl, html)
        }
        throw NSError(domain: "KinoPhotos", code: 310, userInfo: [NSLocalizedDescriptionKey: "Too many redirects loading album"])
    }

    private func resolveRedirectsToPlayable(
        startUrl: String,
        cookie: String,
        qualityLabel: String,
        initialTitleHint: String?,
        isOriginal: Bool,
        requireRange: Bool
    ) async -> ResolvedStream? {
        let cookieModes = cookie.isEmpty ? [false] : [true, false]
        for sendCookie in cookieModes {
            var current = startUrl
            var titleHint = initialTitleHint
            var redirectCookies: [String: String] = [:]

            for _ in 0..<8 {
                guard let url = URL(string: current) else { break }
                let isOriginalDl = current.contains("video-downloads.googleusercontent.com")
                let isGoogleVideo = current.contains("googlevideo.com")
                let isSelfSignedHost = isOriginalDl || isGoogleVideo
                let isFifeRedirector = current.contains("lh3.googleusercontent.com") ||
                    current.contains("photos.fife.usercontent.google.com") ||
                    current.contains("photos.google.com")

                var req = URLRequest(url: url)
                req.httpMethod = "GET"
                req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
                req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
                if !isFifeRedirector {
                    req.setValue("bytes=0-1023", forHTTPHeaderField: "Range")
                }
                if !isOriginalDl {
                    req.setValue("https://photos.google.com/", forHTTPHeaderField: "Referer")
                }
                if isGoogleVideo {
                    req.setValue("https://photos.google.com", forHTTPHeaderField: "Origin")
                }

                let extraCk = redirectCookies.map { "\($0.key)=\($0.value)" }.joined(separator: "; ")
                var combinedCk = ""
                if sendCookie && !isSelfSignedHost && !cookie.isEmpty && !extraCk.isEmpty {
                    combinedCk = "\(cookie); \(extraCk)"
                } else if sendCookie && !isSelfSignedHost && !cookie.isEmpty {
                    combinedCk = cookie
                } else if !extraCk.isEmpty {
                    combinedCk = extraCk
                }
                if !combinedCk.isEmpty {
                    req.setValue(combinedCk, forHTTPHeaderField: "Cookie")
                }

                do {
                    // CRITICAL: bytes(for:) returns immediately once HTTP headers arrive without downloading the multi-GB body!
                    let (asyncBytes, resp) = try await noRedirectSession.bytes(for: req)
                    defer { asyncBytes.task.cancel() }
                    guard let http = resp as? HTTPURLResponse else { break }

                    // Collect any Set-Cookie from redirect hops
                    for (k, v) in http.allHeaderFields {
                        if String(describing: k).lowercased() == "set-cookie", let str = v as? String {
                            for part in str.components(separatedBy: ",") {
                                let pair = part.components(separatedBy: ";").first?.trimmingCharacters(in: .whitespaces) ?? ""
                                if let eq = pair.firstIndex(of: "=") {
                                    let ckName = String(pair[..<eq]).trimmingCharacters(in: .whitespaces)
                                    let ckVal = String(pair[pair.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
                                    if !ckName.isEmpty && !ckName.contains(" ") {
                                        redirectCookies[ckName] = ckVal
                                    }
                                }
                            }
                        }
                    }

                    if (300...399).contains(http.statusCode), let loc = http.value(forHTTPHeaderField: "Location") {
                        guard let nextUrl = URL(string: loc, relativeTo: url)?.absoluteString else { break }
                        if nextUrl.contains("accounts.google.com") { break }
                        current = nextUrl
                        continue
                    }

                    let code = http.statusCode
                    let ok = (200...299).contains(code)
                    let ct = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
                    if let cd = http.value(forHTTPHeaderField: "Content-Disposition"),
                       let fn = Self.parseContentDispositionFilename(cd) {
                        titleHint = fn
                    }

                    let acceptRanges = (http.value(forHTTPHeaderField: "Accept-Ranges") ?? "").lowercased()
                    let contentRange = http.value(forHTTPHeaderField: "Content-Range") ?? ""
                    let supportsRange = (code == 206) || acceptRanges == "bytes" || current.contains("googlevideo.com")

                    var contentLen: Int64 = -1
                    if let slash = contentRange.lastIndex(of: "/"),
                       let total = Int64(contentRange[contentRange.index(after: slash)...].trimmingCharacters(in: .whitespaces)) {
                        contentLen = total
                    } else if code == 200, let clStr = http.value(forHTTPHeaderField: "Content-Length"), let cl = Int64(clStr) {
                        contentLen = cl
                    }
                    if contentLen <= 0, let clenStr = firstRegexGroup(pattern: "[?&]clen=(\\d+)", in: current), let cl = Int64(clenStr) {
                        contentLen = cl
                    }

                    let isBadType = ct.hasPrefix("text/html") || ct.hasPrefix("image/") || ct.hasPrefix("text/plain")
                    if ok && !isBadType && (!requireRange || supportsRange) {
                        var headers: [String: String] = ["User-Agent": Self.userAgent]
                        if !isOriginalDl {
                            headers["Referer"] = "https://photos.google.com/"
                        }
                        if isGoogleVideo {
                            headers["Origin"] = "https://photos.google.com"
                        }
                        let finalExtra = redirectCookies.map { "\($0.key)=\($0.value)" }.joined(separator: "; ")
                        if sendCookie && !isSelfSignedHost && !cookie.isEmpty {
                            headers["Cookie"] = finalExtra.isEmpty ? cookie : "\(cookie); \(finalExtra)"
                        } else if !finalExtra.isEmpty {
                            headers["Cookie"] = finalExtra
                        }

                        if let finalUrl = URL(string: current) {
                            return ResolvedStream(
                                url: finalUrl,
                                titleHint: titleHint,
                                isOriginal: isOriginal,
                                qualityLabel: qualityLabel,
                                headers: headers,
                                contentLength: contentLen,
                                supportsRange: supportsRange,
                                isDashFastSeek: !isOriginal && supportsRange
                            )
                        }
                    }
                    break
                } catch {
                    break
                }
            }
        }
        return nil
    }

    // MARK: - fDcn4b Batch RPC

    private func fetchViaFdcn4bBatch(
        keys: [String],
        shareKey: String?,
        variant: Int,
        referer: String,
        cookie: String
    ) async -> [String: MediaMeta]? {
        var batchItems: [[Any]] = []
        for (idx, key) in keys.enumerated() {
            let innerArgs: String
            switch variant {
            case 0: innerArgs = "[\"\(key)\",1,\"\(shareKey ?? "")\"]"
            case 2: innerArgs = "[\"\(key)\",null,\"\(shareKey ?? "")\"]"
            default: innerArgs = "[\"\(key)\",1]"
            }
            batchItems.append(["fDcn4b", innerArgs, NSNull(), String(idx)])
        }
        guard let envData = try? JSONSerialization.data(withJSONObject: [batchItems]),
              let envStr = String(data: envData, encoding: .utf8) else { return nil }

        let rpcIds = keys.map { _ in "fDcn4b" }.joined(separator: ",")
        let sidPart = lastSessionId.isEmpty ? "" : "&f.sid=\(urlEncode(lastSessionId))"
        guard let url = URL(string: "https://photos.google.com/_/PhotosUi/data/batchexecute?rpcids=\(rpcIds)\(sidPart)") else { return nil }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("https://photos.google.com", forHTTPHeaderField: "Origin")
        req.setValue(referer, forHTTPHeaderField: "Referer")
        req.setValue("application/x-www-form-urlencoded;charset=UTF-8", forHTTPHeaderField: "Content-Type")
        if !cookie.isEmpty { req.setValue(cookie, forHTTPHeaderField: "Cookie") }

        var bodyStr = "f.req=\(urlEncode(envStr))"
        if !lastXsrfToken.isEmpty {
            bodyStr += "&at=\(urlEncode(lastXsrfToken))"
        }
        req.httpBody = bodyStr.data(using: .utf8)

        guard let (data, _) = try? await standardSession.data(for: req),
              let respText = String(data: data, encoding: .utf8) else { return nil }

        var out: [String: MediaMeta] = [:]
        for (reqIdxStr, innerStr) in extractWrbPayloads(respText) {
            guard let idx = Int(reqIdxStr), idx >= 0, idx < keys.count else { continue }
            let key = keys[idx]
            if let innerData = innerStr.data(using: .utf8),
               let arr = try? JSONSerialization.jsonObject(with: innerData) as? [Any] {
                let primary = (arr.first as? [Any]) ?? arr
                let cand2 = primary.count > 2 ? (primary[2] as? String ?? "").trimmingCharacters(in: .whitespaces) : ""
                let cand3 = primary.count > 3 ? (primary[3] as? String ?? "").trimmingCharacters(in: .whitespaces) : ""
                let fn: String
                if looksLikeFilename(cand2) { fn = cand2 }
                else if looksLikeFilename(cand3) { fn = cand3 }
                else { fn = extractFilenameFromText(innerStr) ?? "" }
                let sz = findPlausibleSize(primary, preferredIndex: 5)
                if !fn.isEmpty { out[key] = MediaMeta(rawFilename: fn, sizeBytes: sz, downloadUrl: nil) }
            } else if let fn = extractFilenameFromText(innerStr), !fn.isEmpty {
                out[key] = MediaMeta(rawFilename: fn, sizeBytes: 0, downloadUrl: nil)
            }
        }
        return out
    }

    private func probeVideoHeaderMeta(downloadUrl: String, cookie: String) async -> MediaMeta? {
        guard let url = URL(string: downloadUrl) else { return nil }
        var req = URLRequest(url: url)
        req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        if !cookie.isEmpty { req.setValue(cookie, forHTTPHeaderField: "Cookie") }
        guard let (asyncBytes, resp) = try? await standardSession.bytes(for: req) else { return nil }
        defer { asyncBytes.task.cancel() }
        guard let http = resp as? HTTPURLResponse else { return nil }
        let fn = Self.parseContentDispositionFilename(http.value(forHTTPHeaderField: "Content-Disposition"))
        let cr = http.value(forHTTPHeaderField: "Content-Range") ?? ""
        var len: Int64 = 0
        if let slash = cr.lastIndex(of: "/"),
           let total = Int64(cr[cr.index(after: slash)...].trimmingCharacters(in: .whitespaces)) {
            len = total
        } else if let cl = http.value(forHTTPHeaderField: "Content-Length"), let v = Int64(cl) {
            len = v
        }
        guard let fn, !fn.isEmpty else { return nil }
        return MediaMeta(rawFilename: fn, sizeBytes: max(0, len), downloadUrl: downloadUrl)
    }

    // MARK: - Album HTML Parsing (Exact Kino Port)

    private func parseAllDataCallbacks(html: String, albumId: String) -> [MovieItem] {
        var allEntries: [MovieItem] = []
        var videoOnlyEntries: [MovieItem] = []
        var seenKeys = Set<String>()

        let marker = "AF_initDataCallback("
        var searchStart = html.startIndex

        while let startRange = html.range(of: marker, range: searchStart..<html.endIndex) {
            guard let dataRange = html.range(of: "data:", range: startRange.upperBound..<html.endIndex) else { break }
            guard let bracketIdx = html[dataRange.upperBound...].firstIndex(of: "[") else { break }

            if html.distance(from: dataRange.upperBound, to: bracketIdx) > 30 {
                searchStart = startRange.upperBound
                continue
            }

            guard let (jsonSlice, endIdx) = extractBalancedArray(in: html, from: bracketIdx) else {
                searchStart = startRange.upperBound
                continue
            }
            searchStart = endIdx

            guard jsonSlice.contains("AF1Qip"),
                  let data = jsonSlice.data(using: .utf8),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [Any] else { continue }

            let candidateLists = [root.first as? [Any], root.count > 1 ? root[1] as? [Any] : nil].compactMap { $0 }
            for items in candidateLists {
                for rawEntry in items {
                    guard let entry = rawEntry as? [Any],
                          let mediaKey = entry.first as? String,
                          mediaKey.hasPrefix("AF1Qip"), mediaKey.count >= 20,
                          entry.count > 1,
                          let meta = entry[1] as? [Any],
                          let baseUrl = meta.first as? String,
                          baseUrl.hasPrefix("https://"),
                          seenKeys.insert(mediaKey).inserted else { continue }

                    let width = (meta.count > 1 ? (meta[1] as? NSNumber)?.intValue : nil) ?? 0
                    let height = (meta.count > 2 ? (meta[2] as? NSNumber)?.intValue : nil) ?? 0

                    let entryStr: String
                    if let ed = try? JSONSerialization.data(withJSONObject: entry),
                       let s = String(data: ed, encoding: .utf8) {
                        entryStr = s
                    } else {
                        entryStr = ""
                    }

                    let durationMs = findDurationMs(entry: entry, entryStr: entryStr)
                    let embeddedDownload = extractVideoDownloadUrl(entryStr)
                    let isVideo = durationMs > 0 || embeddedDownload != nil || entryStr.contains("76647426") || entryStr.contains("googlevideo")

                    let rawTitle = extractFilenameFromText(entryStr)
                    let se = rawTitle != nil ? MovieTitleFormatter.parseSeasonEpisode(rawTitle!) : (0, 0)
                    let cleanTitle: String
                    if let rawTitle, !rawTitle.isEmpty {
                        cleanTitle = MovieTitleFormatter.formatDisplayTitle(rawTitle)
                    } else {
                        let num = (isVideo ? videoOnlyEntries.count : allEntries.count) + 1
                        let dur = MovieTitleFormatter.formatDurationMs(durationMs)
                        cleanTitle = dur.isEmpty ? "Movie #\(num)" : "Movie #\(num) (\(dur))"
                    }

                    let item = MovieItem(
                        mediaKey: mediaKey,
                        title: cleanTitle,
                        thumbnailUrl: "\(baseUrl)=w640-h360-c",
                        baseMediaUrl: baseUrl,
                        durationMs: durationMs,
                        width: width,
                        height: height,
                        fileSizeBytes: 0,
                        cachedDownloadUrl: embeddedDownload,
                        rawFilename: rawTitle,
                        albumId: albumId,
                        seasonNum: se.0,
                        episodeNum: se.1
                    )
                    allEntries.append(item)
                    if isVideo { videoOnlyEntries.append(item) }
                }
            }
        }

        return videoOnlyEntries.isEmpty ? allEntries : videoOnlyEntries
    }

    private func parseUniversalRegex(html: String, albumId: String) -> [MovieItem] {
        var list: [MovieItem] = []
        var seen = Set<String>()
        let pattern = "\\[\"(AF1Qip[A-Za-z0-9_\\-]{20,})\",\\[\"(https://(?:photos\\.fife\\.usercontent\\.google\\.com|lh3\\.googleusercontent\\.com)/[^\"]+)\",(\\d+),(\\d+)"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let matches = MovieTitleFormatter.allMatches(regex, in: html)
        for m in matches {
            guard let key = MovieTitleFormatter.group(m, at: 1, in: html),
                  let baseUrl = MovieTitleFormatter.group(m, at: 2, in: html),
                  seen.insert(key).inserted else { continue }
            let w = Int(MovieTitleFormatter.group(m, at: 3, in: html) ?? "") ?? 0
            let h = Int(MovieTitleFormatter.group(m, at: 4, in: html) ?? "") ?? 0
            list.append(MovieItem(
                mediaKey: key,
                title: "Movie #\(list.count + 1)",
                thumbnailUrl: "\(baseUrl)=w640-h360-c",
                baseMediaUrl: baseUrl,
                width: w,
                height: h,
                albumId: albumId
            ))
        }
        return list
    }

    private func extractBalancedArray(in text: String, from openIdx: String.Index) -> (String, String.Index)? {
        var depth = 0
        var inString = false
        var escaped = false
        var idx = openIdx
        while idx < text.endIndex {
            let c = text[idx]
            if inString {
                if escaped { escaped = false }
                else if c == "\\" { escaped = true }
                else if c == "\"" { inString = false }
            } else {
                if c == "\"" { inString = true }
                else if c == "[" { depth += 1 }
                else if c == "]" {
                    depth -= 1
                    if depth == 0 {
                        let next = text.index(after: idx)
                        return (String(text[openIdx..<next]), next)
                    }
                }
            }
            idx = text.index(after: idx)
        }
        return nil
    }

    private func findDurationMs(entry: [Any], entryStr: String) -> Int64 {
        if let m = firstRegexGroup(pattern: "\"76647426\":\\[(\\d{4,9})", in: entryStr), let v = Int64(m) {
            return v
        }
        if entry.count > 1, let meta = entry[1] as? [Any], meta.count > 9,
           let v = (meta[9] as? NSNumber)?.int64Value, (10_000...36_000_000).contains(v) {
            return v
        }
        for i in 2..<entry.count {
            if let dict = entry[i] as? [String: Any] {
                for (_, val) in dict {
                    if let arr = val as? [Any], let first = (arr.first as? NSNumber)?.int64Value,
                       (15_000...36_000_000).contains(first) {
                        return first
                    }
                }
            }
        }
        return 0
    }

    // MARK: - String Helpers

    private func extractPwFifeBases(_ cleanedHtml: String) -> [String] {
        var out: [String] = []
        var seen = Set<String>()
        guard let regex = try? NSRegularExpression(pattern: "https://(?:lh3\\.googleusercontent\\.com|photos\\.fife\\.usercontent\\.google\\.com)/pw/[A-Za-z0-9_\\-]{25,}") else {
            return []
        }
        for m in MovieTitleFormatter.allMatches(regex, in: cleanedHtml) {
            if let r = Range(m.range, in: cleanedHtml) {
                let base = String(cleanedHtml[r]).components(separatedBy: "=").first ?? ""
                if !base.isEmpty && seen.insert(base).inserted {
                    out.append(base)
                    if out.count >= 3 { break }
                }
            }
        }
        return out
    }

    private func extractWrbPayloads(_ respText: String) -> [(String, String)] {
        var results: [(String, String)] = []
        for line in respText.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("[["),
                  let data = trimmed.data(using: .utf8),
                  let outer = try? JSONSerialization.jsonObject(with: data) as? [Any] else { continue }
            for rawItem in outer {
                guard let item = rawItem as? [Any],
                      (item.first as? String) == "wrb.fr",
                      item.count > 2,
                      let inner = item[2] as? String,
                      !inner.isEmpty, inner != "null" else { continue }
                let reqIdx = item.count > 6 ? (item[6] as? String ?? "generic") : "generic"
                results.append((reqIdx, inner))
            }
        }
        return results
    }

    private func cleanJsonEscapes(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\\\\u003d", with: "=")
            .replacingOccurrences(of: "\\u003d", with: "=")
            .replacingOccurrences(of: "\\\\u0026", with: "&")
            .replacingOccurrences(of: "\\u0026", with: "&")
            .replacingOccurrences(of: "\\\\/", with: "/")
            .replacingOccurrences(of: "\\/", with: "/")
    }

    private func extractVideoDownloadUrl(_ text: String) -> String? {
        let cleaned = cleanJsonEscapes(text)
        return firstRegexMatch(pattern: "https://video-downloads\\.googleusercontent\\.com/[A-Za-z0-9_\\-./?=&%~+]+", in: cleaned)
    }

    private func extractGoogleVideoPlaybackUrls(_ text: String) -> [String] {
        let cleaned = cleanJsonEscapes(text)
        var out: [String] = []
        var seen = Set<String>()

        if let regex = try? NSRegularExpression(pattern: "https://[A-Za-z0-9._-]+\\.googlevideo\\.com/videoplayback[^\"'\\\\\\s<>|,]+") {
            for m in MovieTitleFormatter.allMatches(regex, in: cleaned) {
                if let r = Range(m.range, in: cleaned) {
                    let s = String(cleaned[r])
                    if seen.insert(s).inserted { out.append(s) }
                }
            }
        }
        if let regex = try? NSRegularExpression(pattern: "https%3A%2F%2F[A-Za-z0-9._-]+\\.googlevideo\\.com%2Fvideoplayback[^\"'\\\\\\s<>|,]+", options: [.caseInsensitive]) {
            for m in MovieTitleFormatter.allMatches(regex, in: cleaned) {
                if let r = Range(m.range, in: cleaned),
                   let decoded = String(cleaned[r]).removingPercentEncoding,
                   decoded.hasPrefix("https://"),
                   seen.insert(decoded).inserted {
                    out.append(decoded)
                }
            }
        }

        return out.sorted { a, b in
            scoreGoogleVideo(a) > scoreGoogleVideo(b)
        }.prefix(5).map { $0 }
    }

    private func scoreGoogleVideo(_ url: String) -> Int {
        if url.contains("itag=37") || url.contains("itag%3D37") { return 100 }
        if url.contains("itag=22") || url.contains("itag%3D22") { return 80 }
        if url.contains("itag=18") || url.contains("itag%3D18") { return 60 }
        if url.contains("mime=video/mp4") { return 40 }
        return 10
    }

    private func extractFilenameFromText(_ text: String) -> String? {
        let cleaned = text.replacingOccurrences(of: "\\\"", with: "\"")
        return firstRegexGroup(pattern: "\"([^\"\\\\]{3,220}\\.(?:mkv|mp4|mov|avi|webm|m4v|ts))\"", in: cleaned, caseInsensitive: true)
    }

    private func looksLikeFilename(_ s: String) -> Bool {
        guard s.count >= 3 && s.count <= 260 else { return false }
        if s.hasPrefix("http") || s.hasPrefix("AF1Qip") || s == "null" { return false }
        return s.contains(".") && !s.contains("\n")
    }

    private func findPlausibleSize(_ arr: [Any], preferredIndex: Int) -> Int64 {
        if preferredIndex < arr.count, let v = (arr[preferredIndex] as? NSNumber)?.int64Value,
           (10_000_000...300_000_000_000).contains(v) {
            return v
        }
        for item in arr {
            if let v = (item as? NSNumber)?.int64Value, (10_000_000...300_000_000_000).contains(v) {
                return v
            }
        }
        return 0
    }

    private func extractQueryParam(url: String, key: String) -> String? {
        guard let comps = URLComponents(string: url) else { return nil }
        return comps.queryItems?.first(where: { $0.name == key })?.value
    }

    private func urlEncode(_ str: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return str.addingPercentEncoding(withAllowedCharacters: allowed) ?? str
    }

    private func firstRegexGroup(pattern: String, in text: String, caseInsensitive: Bool = false) -> String? {
        let opts: NSRegularExpression.Options = caseInsensitive ? [.caseInsensitive] : []
        guard let regex = try? NSRegularExpression(pattern: pattern, options: opts),
              let m = MovieTitleFormatter.firstMatch(regex, in: text) else { return nil }
        return MovieTitleFormatter.group(m, at: 1, in: text)
    }

    private func firstRegexMatch(pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let m = MovieTitleFormatter.firstMatch(regex, in: text),
              let r = Range(m.range, in: text) else { return nil }
        return String(text[r])
    }

    static func parseContentDispositionFilename(_ header: String?) -> String? {
        guard let header, !header.isEmpty else { return nil }
        if let regex = try? NSRegularExpression(pattern: "filename\\*\\s*=\\s*(?:UTF-8''|utf-8'')([^;\\r\\n]+)", options: [.caseInsensitive]),
           let m = MovieTitleFormatter.firstMatch(regex, in: header),
           let enc = MovieTitleFormatter.group(m, at: 1, in: header) {
            let trimmed = enc.trimmingCharacters(in: CharacterSet(charactersIn: "\"").union(.whitespaces))
            return trimmed.removingPercentEncoding ?? trimmed
        }
        if let regex = try? NSRegularExpression(pattern: "filename\\s*=\\s*\"([^\"]+)\"", options: [.caseInsensitive]),
           let m = MovieTitleFormatter.firstMatch(regex, in: header),
           let fn = MovieTitleFormatter.group(m, at: 1, in: header) {
            return fn.trimmingCharacters(in: .whitespaces)
        }
        if let regex = try? NSRegularExpression(pattern: "filename\\s*=\\s*([^;\\r\\n]+)", options: [.caseInsensitive]),
           let m = MovieTitleFormatter.firstMatch(regex, in: header),
           let fn = MovieTitleFormatter.group(m, at: 1, in: header) {
            return fn.trimmingCharacters(in: CharacterSet(charactersIn: "\"").union(.whitespaces))
        }
        return nil
    }
}
