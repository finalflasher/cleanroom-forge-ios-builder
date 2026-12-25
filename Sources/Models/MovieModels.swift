import Foundation

struct EnrichedMeta: Codable, Equatable, Hashable {
    var posterUrl: String = ""
    var backdropUrl: String = ""
    var rating: Double = 0.0
    var year: String = ""
    var overview: String = ""
    var genres: String = ""
    var cast: String = ""
    var collectionName: String = ""
    var tmdbId: Int = 0
    var isMature: Bool = false
    var category: String = ""
    var runtimeMin: Int = 0
    var languages: String? = nil
}

struct MovieItem: Identifiable, Codable, Equatable, Hashable {
    var id: String { "\(albumId)_\(mediaKey)" }
    var mediaKey: String
    var title: String
    var thumbnailUrl: String
    var baseMediaUrl: String
    var durationMs: Int64 = 0
    var width: Int = 0
    var height: Int = 0
    var fileSizeBytes: Int64 = 0
    var cachedDownloadUrl: String? = nil
    var rawFilename: String? = nil
    var albumId: String = "default"
    var seasonNum: Int = 0
    var episodeNum: Int = 0
    var meta: EnrichedMeta = EnrichedMeta()

    var is4K: Bool {
        width >= 3000 || height >= 1600 ||
        (rawFilename?.localizedCaseInsensitiveContains("2160p") ?? false) ||
        (rawFilename?.localizedCaseInsensitiveContains("4k") ?? false) ||
        albumId == KinoSettings.albumId4KVault
    }

    var displayPosterUrl: String {
        if !meta.posterUrl.isEmpty { return meta.posterUrl }
        return thumbnailUrl
    }

    var displayBackdropUrl: String {
        if !meta.backdropUrl.isEmpty { return meta.backdropUrl }
        if !meta.posterUrl.isEmpty { return meta.posterUrl }
        if !thumbnailUrl.isEmpty {
            let base = baseMediaUrl.components(separatedBy: "=").first ?? baseMediaUrl
            if base.hasPrefix("http") { return "\(base)=w1280-h720-c" }
            return thumbnailUrl
        }
        return ""
    }

    var formattedDuration: String {
        if durationMs > 0 {
            return MovieTitleFormatter.formatDurationMs(durationMs)
        }
        if meta.runtimeMin > 0 {
            let h = meta.runtimeMin / 60
            let m = meta.runtimeMin % 60
            return h > 0 ? "\(h)h \(m)m" : "\(m)m"
        }
        return ""
    }

    var techTags: [String] {
        var tags: [String] = []
        if is4K { tags.append("4K") }
        else if width >= 1800 || height >= 900 { tags.append("HD") }
        tags.append(contentsOf: MovieTitleFormatter.extractTechTags(rawFilename))
        return Array(tags.prefix(4))
    }

    var category: String {
        MovieCategorizer.categoryFor(self)
    }

    var isSeries: Bool {
        seasonNum > 0 || episodeNum > 0 || category == MovieCategorizer.catWebSeries
    }
}

struct ResolvedStream: Equatable {
    let url: URL
    let titleHint: String?
    let isOriginal: Bool
    let qualityLabel: String
    let headers: [String: String]
    let contentLength: Int64
    let supportsRange: Bool
    var isDashFastSeek: Bool = false
    var isOfflineLocal: Bool = false
}

enum StreamQualityPreference: String, CaseIterable, Identifiable, Codable {
    case smartAuto4K = "Smart Auto (4K → DASH)"
    case auto1080p = "Fast-Seek 1080p / DASH"
    case hd720p = "720p MP4"
    case original4K = "Always Original 4K (=dv)"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .smartAuto4K: return "Auto"
        case .auto1080p: return "High"
        case .hd720p: return "Data Saver"
        case .original4K: return "Original"
        }
    }
}

enum VideoAspectMode: String, CaseIterable, Identifiable {
    case fit = "Fit"
    case cropToFit = "Crop to Fit"
    case stretch = "Stretch"

    var id: String { rawValue }
}

enum LibrarySortMode: String, CaseIterable, Identifiable {
    case recent = "Recently Added"
    case az = "A–Z"
    case year = "Release Year"
    case duration = "Duration"

    var id: String { rawValue }
}

struct WatchProgress: Codable, Equatable {
    var mediaKey: String
    var positionSec: Double
    var durationSec: Double
    var updatedAt: Date

    var fraction: Double {
        guard durationSec > 1 else { return 0 }
        return min(max(positionSec / durationSec, 0), 1)
    }

    var isFinished: Bool {
        fraction >= 0.93
    }
}

struct SceneBookmark: Identifiable, Codable, Equatable, Hashable {
    var id: String = UUID().uuidString
    var mediaKey: String
    var positionSec: Double
    var label: String
    var createdAt: Date = Date()
}

struct SubtitleCue: Equatable {
    let startSec: Double
    let endSec: Double
    let text: String
}

struct SubtitleTrackOption: Identifiable, Equatable {
    let id: String
    let title: String
    let language: String
    let isEmbedded: Bool
    let downloadUrl: String?
    let fileId: Int?
}

struct IntroInterval: Equatable {
    let startSec: Double
    let endSec: Double
}

enum SleepTimerOption: Int, CaseIterable, Identifiable {
    case off = 0
    case min15 = 15
    case min30 = 30
    case min60 = 60
    case endOfMovie = -1

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .off: return "Off"
        case .min15: return "15 Minutes"
        case .min30: return "30 Minutes"
        case .min60: return "60 Minutes"
        case .endOfMovie: return "End of Movie"
        }
    }
}

enum CastProtocolKind: String, Codable {
    case airplay = "AirPlay"
    case chromecast = "Chromecast"
    case dlna = "DLNA / Smart TV"
    case externalDisplay = "HDMI / External Display"
}

struct DiscoveredCastDevice: Identifiable, Equatable, Hashable {
    let id: String
    let name: String
    let host: String
    let port: Int
    let kind: CastProtocolKind
    let controlURL: URL?
    var renderingControlURL: URL? = nil
    let modelName: String
}

enum SubtitleTextSize: String, CaseIterable, Identifiable, Codable {
    case small = "Small"
    case medium = "Medium"
    case large = "Large"

    var id: String { rawValue }
    var pointSize: Double {
        switch self {
        case .small: return 14
        case .medium: return 17
        case .large: return 21
        }
    }
}

enum SubtitleBgStyle: String, CaseIterable, Identifiable, Codable {
    case shadow = "Shadow"
    case frosted = "Frosted Box"
    case transparent = "Clear"

    var id: String { rawValue }
}
