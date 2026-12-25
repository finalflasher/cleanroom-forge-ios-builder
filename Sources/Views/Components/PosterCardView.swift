import SwiftUI
import UIKit

final class KinoImageMemoryCache {
    static let shared = KinoImageMemoryCache()
    private let cache = NSCache<NSString, UIImage>()

    static let lowPrioritySession: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.urlCache = URLCache(memoryCapacity: 32 * 1024 * 1024, diskCapacity: 200 * 1024 * 1024)
        cfg.requestCachePolicy = .returnCacheDataElseLoad
        cfg.httpMaximumConnectionsPerHost = 4
        return URLSession(configuration: cfg)
    }()

    private init() {
        cache.countLimit = 260
        cache.totalCostLimit = 140 * 1024 * 1024
    }

    func image(for url: String) -> UIImage? {
        cache.object(forKey: url as NSString)
    }

    func set(_ image: UIImage, for url: String) {
        cache.setObject(image, forKey: url as NSString)
    }

    func remove(for url: String) {
        cache.removeObject(forKey: url as NSString)
    }
}

struct KinoCachedImage: View {
    let urlString: String
    var fallbackUrlString: String = ""
    var contentMode: ContentMode = .fill

    @State private var loadedImage: UIImage?

    var body: some View {
        Group {
            if let img = loadedImage ?? KinoImageMemoryCache.shared.image(for: urlString) {
                Image(uiImage: img)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
            } else {
                ZStack {
                    Color(white: 0.09)
                    Image(systemName: "film")
                        .font(.title3)
                        .foregroundStyle(.white.opacity(0.16))
                }
            }
        }
        .task(id: "\(urlString)|\(fallbackUrlString)") {
            let candidates = [urlString, fallbackUrlString].filter { !$0.isEmpty }
            guard !candidates.isEmpty else { return }

            if let cached = KinoImageMemoryCache.shared.image(for: urlString) {
                loadedImage = cached
                return
            }

            // Strictly low-priority background fetch + off-main-thread image decode for 120fps scrolling
            // Automatically falls back to secondary URL if primary poster/backdrop 404s.
            let result: (String, UIImage)? = await Task.detached(priority: .background) {
                for candidate in candidates {
                    guard let url = URL(string: candidate) else { continue }
                    var req = URLRequest(url: url)
                    req.cachePolicy = .returnCacheDataElseLoad
                    req.setValue(GooglePhotosClient.userAgent, forHTTPHeaderField: "User-Agent")
                    guard let (data, resp) = try? await KinoImageMemoryCache.lowPrioritySession.data(for: req),
                          let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
                          let uiImg = UIImage(data: data),
                          uiImg.size.width > 16, uiImg.size.height > 16 else {
                        continue
                    }
                    return (candidate, uiImg.preparingForDisplay() ?? uiImg)
                }
                return nil
            }.value

            if let (resolvedUrl, decoded) = result, !Task.isCancelled {
                KinoImageMemoryCache.shared.set(decoded, for: urlString)
                KinoImageMemoryCache.shared.set(decoded, for: resolvedUrl)
                loadedImage = decoded
            }
        }
    }
}

struct CatalogCardView: View {
    let entry: CatalogEntry
    var width: CGFloat = 124
    var showTitle: Bool = true
    @ObservedObject var settings = KinoSettings.shared
    @ObservedObject var downloads = OfflineDownloadManager.shared

    private var height: CGFloat { width * 1.48 }
    private var movie: MovieItem { entry.representative }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            ZStack(alignment: .topTrailing) {
                if case .series = entry {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.white.opacity(0.11))
                        .frame(width: width - 12, height: height)
                        .offset(y: -4)
                }

                KinoCachedImage(
                    urlString: movie.displayPosterUrl,
                    fallbackUrlString: movie.thumbnailUrl
                )
                .frame(width: width, height: height)
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 13, style: .continuous)
                        .strokeBorder(.white.opacity(0.10), lineWidth: 0.5)
                )
                .shadow(color: .black.opacity(0.4), radius: 8, y: 4)

                VStack(alignment: .trailing, spacing: 4) {
                    if case .series(let group) = entry {
                        Text(group.shortBadgeText)
                            .font(.system(size: 9.5, weight: .bold, design: .rounded))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6.5)
                            .padding(.vertical, 3)
                            .frostedCapsule(strokeOpacity: 0.14)
                    } else if movie.is4K {
                        Text("4K")
                            .font(.system(size: 9, weight: .bold, design: .rounded))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2.5)
                            .frostedCapsule(strokeOpacity: 0.14)
                    }

                    if !entry.isSeries && downloads.isDownloaded(movie.mediaKey) {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(.cyan)
                            .padding(3)
                            .frostedCircle(strokeOpacity: 0.12)
                    } else if !entry.isSeries && settings.isWatched(movie.mediaKey) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(.green)
                            .padding(3)
                            .frostedCircle(strokeOpacity: 0.12)
                    }
                }
                .padding(6)
            }
            .padding(.top, entry.isSeries ? 4 : 0)

            if showTitle {
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.displayTitle)
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    HStack(spacing: 4) {
                        if case .series(let group) = entry {
                            Text(group.badgeText)
                        } else {
                            if !movie.meta.year.isEmpty {
                                Text(movie.meta.year)
                            }
                            if !movie.formattedDuration.isEmpty {
                                if !movie.meta.year.isEmpty { Text("·") }
                                Text(movie.formattedDuration)
                            }
                        }
                    }
                    .font(.system(size: 11, weight: .medium, design: .rounded))
                    .foregroundStyle(.white.opacity(0.50))
                    .lineLimit(1)
                }
                .frame(width: width, alignment: .leading)
            }
        }
        .onAppear {
            if movie.meta.posterUrl.isEmpty {
                KinoRepository.shared.prioritizePosterEnrichment(for: movie)
            }
        }
        .contextMenu {
            if !entry.isSeries {
                Button {
                    settings.toggleWatchlist(mediaKey: movie.mediaKey)
                } label: {
                    Label(
                        settings.isInWatchlist(movie.mediaKey) ? "Remove from Watchlist" : "Add to Watchlist",
                        systemImage: settings.isInWatchlist(movie.mediaKey) ? "bookmark.slash" : "bookmark"
                    )
                }
            }
            Button {
                KinoRepository.shared.forceRefreshPoster(for: movie)
            } label: {
                Label("Refresh Poster", systemImage: "arrow.clockwise")
            }
        }
    }
}

struct PosterCardView: View {
    let movie: MovieItem
    var width: CGFloat = 124
    var showTitle: Bool = true

    var body: some View {
        CatalogCardView(entry: .movie(movie), width: width, showTitle: showTitle)
    }
}

struct FranchiseCardView: View {
    let franchise: FranchiseGroup

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            KinoCachedImage(
                urlString: franchise.representative.displayBackdropUrl,
                fallbackUrlString: franchise.representative.displayPosterUrl
            )
            .frame(width: 224, height: 126)
            .clipped()

            LinearGradient(
                colors: [.clear, .black.opacity(0.84)],
                startPoint: .top,
                endPoint: .bottom
            )

            VStack(alignment: .leading, spacing: 3) {
                Text("\(franchise.movies.count) MOVIES")
                    .font(.system(size: 9.5, weight: .bold, design: .rounded))
                    .tracking(0.8)
                    .foregroundStyle(.white.opacity(0.75))
                Text(franchise.name)
                    .font(.system(size: 15, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                    .lineLimit(1)
            }
            .padding(12)
        }
        .frame(width: 224, height: 126)
        .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 15, style: .continuous)
                .strokeBorder(.white.opacity(0.11), lineWidth: 0.5)
        )
        .shadow(color: .black.opacity(0.4), radius: 10, y: 5)
        .onAppear {
            if franchise.representative.meta.posterUrl.isEmpty {
                KinoRepository.shared.prioritizePosterEnrichment(for: franchise.representative)
            }
        }
    }
}

struct UpNextCardView: View {
    let movie: MovieItem
    let progress: WatchProgress

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            ZStack(alignment: .bottomLeading) {
                KinoCachedImage(
                    urlString: movie.displayBackdropUrl,
                    fallbackUrlString: movie.displayPosterUrl
                )
                .frame(width: 244, height: 138)
                .clipped()

                LinearGradient(
                    colors: [.clear, .black.opacity(0.75)],
                    startPoint: .center,
                    endPoint: .bottom
                )

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Image(systemName: "play.fill")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.black)
                            .frame(width: 22, height: 22)
                            .background(.white, in: Circle())
                        Spacer()
                        let remain = max(0, progress.durationSec - progress.positionSec)
                        Text("\(MovieTitleFormatter.formatTimeSeconds(remain)) left")
                            .font(.system(size: 10, weight: .semibold, design: .rounded))
                            .foregroundStyle(.white.opacity(0.9))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .frostedCapsule(strokeOpacity: 0.12)
                    }
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(.white.opacity(0.24))
                            Capsule().fill(.white)
                                .frame(width: max(8, geo.size.width * progress.fraction))
                        }
                    }
                    .frame(height: 3)
                }
                .padding(10)
            }
            .frame(width: 244, height: 138)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(.white.opacity(0.10), lineWidth: 0.5)
            )
            .shadow(color: .black.opacity(0.4), radius: 10, y: 5)

            Text(movie.title)
                .font(.system(size: 13.5, weight: .semibold, design: .rounded))
                .foregroundStyle(.white)
                .lineLimit(1)
                .frame(width: 244, alignment: .leading)
        }
        .onAppear {
            if movie.meta.posterUrl.isEmpty {
                KinoRepository.shared.prioritizePosterEnrichment(for: movie)
            }
        }
    }
}
