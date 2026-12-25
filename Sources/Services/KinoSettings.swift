import Foundation
import Combine

extension Notification.Name {
    static let kinoRequestCast = Notification.Name("kinoRequestCastMovie")
}

@MainActor
final class KinoSettings: ObservableObject {
    static let shared = KinoSettings()

    static let defaultMainAlbumUrl = "https://photos.google.com/share/AF1QipMwBUd4z3t7gWplifhWrxanx1QCvXqELRn0Yfil_y43bRnAqIBTKtf3Ia2EOEnS6A?key=dEZxT3ZsWmRkYTZzc0hFZGM2TnU2UzVCcjBjMHZn"
    static let default4KVaultUrl = "https://photos.google.com/share/AF1QipM5g0haMr5RG2nhZETpWnmHFnRXyAelmK9T-FrhCObBg9prIzAygyyoeIJ73DWpQw?key=RE5xaDhnYlYzOWJZSmFNb283MWo0TnI2WDNlQ1pB"
    static let albumIdMain = "default"
    static let albumId4KVault = "vault_4k"

    private let defaults = UserDefaults.standard

    @Published var mainAlbumUrl: String {
        didSet { defaults.set(mainAlbumUrl.trimmingCharacters(in: .whitespacesAndNewlines), forKey: "kino_main_album_url") }
    }

    @Published var vault4KAlbumUrl: String {
        didSet { defaults.set(vault4KAlbumUrl.trimmingCharacters(in: .whitespacesAndNewlines), forKey: "kino_vault_4k_url") }
    }

    @Published var cookieHeader: String {
        didSet {
            let cleaned = cookieHeader
                .replacingOccurrences(of: "\r", with: "")
                .replacingOccurrences(of: "\n", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            defaults.set(cleaned, forKey: "kino_cookie_header")
        }
    }

    @Published var tmdbApiKey: String {
        didSet { defaults.set(tmdbApiKey.trimmingCharacters(in: .whitespacesAndNewlines), forKey: "kino_tmdb_api_key") }
    }

    @Published var openSubtitlesApiKey: String {
        didSet { defaults.set(openSubtitlesApiKey.trimmingCharacters(in: .whitespacesAndNewlines), forKey: "kino_opensubtitles_api_key") }
    }

    @Published var restrict18Plus: Bool {
        didSet { defaults.set(restrict18Plus, forKey: "kino_restrict_18_plus") }
    }

    @Published var kidsPin: String {
        didSet { defaults.set(kidsPin.trimmingCharacters(in: .whitespacesAndNewlines), forKey: "kino_kids_pin") }
    }

    @Published var showArchivesTab: Bool {
        didSet { defaults.set(showArchivesTab, forKey: "kino_show_archives_tab") }
    }

    @Published var includeArchivesInSearch: Bool {
        didSet { defaults.set(includeArchivesInSearch, forKey: "kino_include_archives_in_search") }
    }

    @Published var ambientGlowEnabled: Bool {
        didSet { defaults.set(ambientGlowEnabled, forKey: "kino_ambient_glow_enabled") }
    }

    @Published var recentSearches: [String] {
        didSet { defaults.set(recentSearches, forKey: "kino_recent_searches") }
    }

    @Published var preferredQuality: StreamQualityPreference {
        didSet { defaults.set(preferredQuality.rawValue, forKey: "kino_preferred_quality") }
    }

    @Published var defaultAudioDelayMs: Int {
        didSet { defaults.set(defaultAudioDelayMs, forKey: "kino_default_audio_delay_ms") }
    }

    @Published var nightModeEnabled: Bool {
        didSet { defaults.set(nightModeEnabled, forKey: "kino_night_mode_enabled") }
    }

    @Published var lockScreenCastKeepAlive: Bool {
        didSet { defaults.set(lockScreenCastKeepAlive, forKey: "kino_lockscreen_keepalive") }
    }

    @Published var autoPiP: Bool {
        didSet { defaults.set(autoPiP, forKey: "kino_auto_pip") }
    }

    @Published var autoNextEpisode: Bool {
        didSet { defaults.set(autoNextEpisode, forKey: "kino_auto_next_episode") }
    }

    @Published var subtitleTextSize: SubtitleTextSize {
        didSet { defaults.set(subtitleTextSize.rawValue, forKey: "kino_subtitle_text_size") }
    }

    @Published var subtitleBgStyle: SubtitleBgStyle {
        didSet { defaults.set(subtitleBgStyle.rawValue, forKey: "kino_subtitle_bg_style") }
    }

    @Published var showStreamInfo: Bool {
        didSet { defaults.set(showStreamInfo, forKey: "kino_show_stream_info") }
    }

    @Published var watchlistKeys: Set<String> {
        didSet { defaults.set(Array(watchlistKeys), forKey: "kino_watchlist_keys") }
    }

    @Published var watchedKeys: Set<String> {
        didSet { defaults.set(Array(watchedKeys), forKey: "kino_watched_keys") }
    }

    @Published var progressMap: [String: WatchProgress] = [:]
    @Published var perMovieAudioDelayMs: [String: Int] = [:]
    @Published var bookmarksMap: [String: [SceneBookmark]] = [:]

    private init() {
        self.mainAlbumUrl = defaults.string(forKey: "kino_main_album_url")?.isEmpty == false
            ? defaults.string(forKey: "kino_main_album_url")!
            : Self.defaultMainAlbumUrl
        self.vault4KAlbumUrl = defaults.string(forKey: "kino_vault_4k_url")?.isEmpty == false
            ? defaults.string(forKey: "kino_vault_4k_url")!
            : Self.default4KVaultUrl
        self.cookieHeader = defaults.string(forKey: "kino_cookie_header") ?? ""
        self.tmdbApiKey = defaults.string(forKey: "kino_tmdb_api_key") ?? ""
        self.openSubtitlesApiKey = defaults.string(forKey: "kino_opensubtitles_api_key") ?? ""
        self.restrict18Plus = defaults.object(forKey: "kino_restrict_18_plus") as? Bool ?? true
        self.kidsPin = defaults.string(forKey: "kino_kids_pin") ?? ""
        self.showArchivesTab = defaults.object(forKey: "kino_show_archives_tab") as? Bool ?? false
        self.includeArchivesInSearch = defaults.object(forKey: "kino_include_archives_in_search") as? Bool ?? false
        self.ambientGlowEnabled = defaults.object(forKey: "kino_ambient_glow_enabled") as? Bool ?? true
        self.recentSearches = defaults.stringArray(forKey: "kino_recent_searches") ?? []

        let qRaw = defaults.string(forKey: "kino_preferred_quality") ?? StreamQualityPreference.smartAuto4K.rawValue
        self.preferredQuality = StreamQualityPreference(rawValue: qRaw) ?? .smartAuto4K

        self.defaultAudioDelayMs = defaults.object(forKey: "kino_default_audio_delay_ms") as? Int ?? 0
        self.nightModeEnabled = defaults.object(forKey: "kino_night_mode_enabled") as? Bool ?? false
        self.lockScreenCastKeepAlive = defaults.object(forKey: "kino_lockscreen_keepalive") as? Bool ?? true
        self.autoPiP = defaults.object(forKey: "kino_auto_pip") as? Bool ?? true
        self.autoNextEpisode = defaults.object(forKey: "kino_auto_next_episode") as? Bool ?? true
        let subSzRaw = defaults.string(forKey: "kino_subtitle_text_size") ?? SubtitleTextSize.medium.rawValue
        self.subtitleTextSize = SubtitleTextSize(rawValue: subSzRaw) ?? .medium
        let subBgRaw = defaults.string(forKey: "kino_subtitle_bg_style") ?? SubtitleBgStyle.frosted.rawValue
        self.subtitleBgStyle = SubtitleBgStyle(rawValue: subBgRaw) ?? .frosted
        self.showStreamInfo = defaults.object(forKey: "kino_show_stream_info") as? Bool ?? false
        self.watchlistKeys = Set(defaults.stringArray(forKey: "kino_watchlist_keys") ?? [])
        self.watchedKeys = Set(defaults.stringArray(forKey: "kino_watched_keys") ?? [])

        if let data = defaults.data(forKey: "kino_watch_progress_v1"),
           let decoded = try? JSONDecoder().decode([String: WatchProgress].self, from: data) {
            self.progressMap = decoded
        }
        if let data = defaults.data(forKey: "kino_movie_audio_delay_v1"),
           let decoded = try? JSONDecoder().decode([String: Int].self, from: data) {
            self.perMovieAudioDelayMs = decoded
        }
        if let data = defaults.data(forKey: "kino_scene_bookmarks_v1"),
           let decoded = try? JSONDecoder().decode([String: [SceneBookmark]].self, from: data) {
            self.bookmarksMap = decoded
        }
    }

    func addRecentSearch(_ term: String) {
        let cleaned = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleaned.count >= 2 else { return }
        var list = recentSearches.filter { $0.caseInsensitiveCompare(cleaned) != .orderedSame }
        list.insert(cleaned, at: 0)
        recentSearches = Array(list.prefix(5))
    }

    func clearRecentSearches() {
        recentSearches = []
    }

    func toggleWatchlist(_ mediaKey: String) {
        if watchlistKeys.contains(mediaKey) {
            watchlistKeys.remove(mediaKey)
        } else {
            watchlistKeys.insert(mediaKey)
        }
    }

    func isInWatchlist(_ mediaKey: String) -> Bool {
        watchlistKeys.contains(mediaKey)
    }

    func toggleWatched(_ mediaKey: String) {
        if watchedKeys.contains(mediaKey) {
            watchedKeys.remove(mediaKey)
        } else {
            watchedKeys.insert(mediaKey)
        }
    }

    func isWatched(_ mediaKey: String) -> Bool {
        if watchedKeys.contains(mediaKey) { return true }
        return progressMap[mediaKey]?.isFinished == true
    }

    func audioDelayMs(for mediaKey: String) -> Int {
        perMovieAudioDelayMs[mediaKey] ?? defaultAudioDelayMs
    }

    func setAudioDelayMs(_ ms: Int, for mediaKey: String) {
        let clamped = min(max(ms, -500), 1000)
        perMovieAudioDelayMs[mediaKey] = clamped
        if let data = try? JSONEncoder().encode(perMovieAudioDelayMs) {
            defaults.set(data, forKey: "kino_movie_audio_delay_v1")
        }
    }

    func bookmarks(for mediaKey: String) -> [SceneBookmark] {
        (bookmarksMap[mediaKey] ?? []).sorted { $0.positionSec < $1.positionSec }
    }

    func addBookmark(mediaKey: String, positionSec: Double, label: String? = nil) {
        let formatted = MovieTitleFormatter.formatTimeSeconds(positionSec)
        let bm = SceneBookmark(
            mediaKey: mediaKey,
            positionSec: positionSec,
            label: (label?.isEmpty == false ? label! : "Scene at \(formatted)")
        )
        var list = bookmarksMap[mediaKey] ?? []
        list.append(bm)
        bookmarksMap[mediaKey] = list
        persistBookmarks()
    }

    func removeBookmark(mediaKey: String, id: String) {
        bookmarksMap[mediaKey]?.removeAll { $0.id == id }
        persistBookmarks()
    }

    private func persistBookmarks() {
        if let data = try? JSONEncoder().encode(bookmarksMap) {
            defaults.set(data, forKey: "kino_scene_bookmarks_v1")
        }
    }

    func saveProgress(mediaKey: String, positionSec: Double, durationSec: Double) {
        guard durationSec > 10 else { return }
        let entry = WatchProgress(mediaKey: mediaKey, positionSec: positionSec, durationSec: durationSec, updatedAt: Date())
        progressMap[mediaKey] = entry
        if entry.isFinished {
            watchedKeys.insert(mediaKey)
        }
        if let data = try? JSONEncoder().encode(progressMap) {
            defaults.set(data, forKey: "kino_watch_progress_v1")
        }
    }

    func clearProgress(mediaKey: String) {
        progressMap.removeValue(forKey: mediaKey)
        if let data = try? JSONEncoder().encode(progressMap) {
            defaults.set(data, forKey: "kino_watch_progress_v1")
        }
    }

    func resetDefaultAlbums() {
        mainAlbumUrl = Self.defaultMainAlbumUrl
        vault4KAlbumUrl = Self.default4KVaultUrl
    }
}
