import Foundation
import Combine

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

    @Published var restrict18Plus: Bool {
        didSet { defaults.set(restrict18Plus, forKey: "kino_restrict_18_plus") }
    }

    @Published var preferredQuality: StreamQualityPreference {
        didSet { defaults.set(preferredQuality.rawValue, forKey: "kino_preferred_quality") }
    }

    @Published var lockScreenCastKeepAlive: Bool {
        didSet { defaults.set(lockScreenCastKeepAlive, forKey: "kino_lockscreen_keepalive") }
    }

    @Published var autoPiP: Bool {
        didSet { defaults.set(autoPiP, forKey: "kino_auto_pip") }
    }

    @Published var watchlistKeys: Set<String> {
        didSet { defaults.set(Array(watchlistKeys), forKey: "kino_watchlist_keys") }
    }

    @Published var progressMap: [String: WatchProgress] = [:]

    private init() {
        self.mainAlbumUrl = defaults.string(forKey: "kino_main_album_url")?.isEmpty == false
            ? defaults.string(forKey: "kino_main_album_url")!
            : Self.defaultMainAlbumUrl
        self.vault4KAlbumUrl = defaults.string(forKey: "kino_vault_4k_url")?.isEmpty == false
            ? defaults.string(forKey: "kino_vault_4k_url")!
            : Self.default4KVaultUrl
        self.cookieHeader = defaults.string(forKey: "kino_cookie_header") ?? ""
        self.tmdbApiKey = defaults.string(forKey: "kino_tmdb_api_key") ?? ""
        self.restrict18Plus = defaults.object(forKey: "kino_restrict_18_plus") as? Bool ?? true
        let qRaw = defaults.string(forKey: "kino_preferred_quality") ?? StreamQualityPreference.auto1080p.rawValue
        self.preferredQuality = StreamQualityPreference(rawValue: qRaw) ?? .auto1080p
        self.lockScreenCastKeepAlive = defaults.object(forKey: "kino_lockscreen_keepalive") as? Bool ?? true
        self.autoPiP = defaults.object(forKey: "kino_auto_pip") as? Bool ?? true
        self.watchlistKeys = Set(defaults.stringArray(forKey: "kino_watchlist_keys") ?? [])

        if let data = defaults.data(forKey: "kino_watch_progress_v1"),
           let decoded = try? JSONDecoder().decode([String: WatchProgress].self, from: data) {
            self.progressMap = decoded
        }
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

    func saveProgress(mediaKey: String, positionSec: Double, durationSec: Double) {
        guard durationSec > 10 else { return }
        let entry = WatchProgress(mediaKey: mediaKey, positionSec: positionSec, durationSec: durationSec, updatedAt: Date())
        progressMap[mediaKey] = entry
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
