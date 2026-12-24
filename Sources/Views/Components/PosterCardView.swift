import SwiftUI
import UIKit

final class KinoImageMemoryCache {
    static let shared = KinoImageMemoryCache()
    private let cache = NSCache<NSString, UIImage>()
    private init() {
        cache.countLimit = 220
        cache.totalCostLimit = 120 * 1024 * 1024
    }
    func image(for url: String) -> UIImage? {
        cache.object(forKey: url as NSString)
    }
    func set(_ image: UIImage, for url: String) {
        cache.setObject(image, forKey: url as NSString)
    }
}

struct KinoCachedImage: View {
    let urlString: String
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
                    LinearGradient(
                        colors: [Color(white: 0.14), Color(white: 0.08)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                    Image(systemName: "film")
                        .font(.title2)
                        .foregroundStyle(.white.opacity(0.18))
                }
            }
        }
        .task(id: urlString) {
            guard !urlString.isEmpty else { return }
            if let cached = KinoImageMemoryCache.shared.image(for: urlString) {
                loadedImage = cached
                return
            }
            guard let url = URL(string: urlString) else { return }
            var req = URLRequest(url: url)
            req.cachePolicy = .returnCacheDataElseLoad
            req.setValue(GooglePhotosClient.userAgent, forHTTPHeaderField: "User-Agent")
            if let (data, _) = try? await URLSession.shared.data(for: req),
               let uiImg = UIImage(data: data) {
                KinoImageMemoryCache.shared.set(uiImg, for: urlString)
                await MainActor.run { loadedImage = uiImg }
            }
        }
    }
}

struct CatalogCardView: View {
    let entry: CatalogEntry
    var width: CGFloat = 126
    var showTitle: Bool = true

    private var height: CGFloat { width * 1.48 }
    private var movie: MovieItem { entry.representative }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            ZStack(alignment: .topTrailing) {
                // Subtle stacked-edge depth for grouped Series cards
                if case .series = entry {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(.white.opacity(0.14))
                        .frame(width: width - 12, height: height)
                        .offset(y: -5)
                }

                KinoCachedImage(urlString: movie.displayPosterUrl)
                    .frame(width: width, height: height)
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 13, style: .continuous)
                            .strokeBorder(.white.opacity(0.16), lineWidth: 0.6)
                    )
                    .shadow(color: .black.opacity(0.45), radius: 8, y: 5)

                VStack(alignment: .trailing, spacing: 4) {
                    if case .series(let group) = entry {
                        Text(group.shortBadgeText)
                            .font(.system(size: 9.5, weight: .bold, design: .rounded))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6.5)
                            .padding(.vertical, 3)
                            .background(.ultraThinMaterial, in: Capsule())
                            .overlay(Capsule().strokeBorder(.white.opacity(0.32), lineWidth: 0.5))
                    } else if movie.is4K {
                        Text("4K")
                            .font(.system(size: 9, weight: .bold, design: .rounded))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2.5)
                            .background(.ultraThinMaterial, in: Capsule())
                            .overlay(Capsule().strokeBorder(.white.opacity(0.28), lineWidth: 0.5))
                    }
                }
                .padding(6)
            }
            .padding(.top, entry.isSeries ? 5 : 0)

            if showTitle {
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.displayTitle)
                        .font(.system(size: 13, weight: .semibold))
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
                                if !movie.meta.year.isEmpty { Text("•") }
                                Text(movie.formattedDuration)
                            }
                        }
                    }
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.56))
                    .lineLimit(1)
                }
                .frame(width: width, alignment: .leading)
            }
        }
    }
}

struct PosterCardView: View {
    let movie: MovieItem
    var width: CGFloat = 126
    var showTitle: Bool = true

    var body: some View {
        CatalogCardView(entry: .movie(movie), width: width, showTitle: showTitle)
    }
}

struct UpNextCardView: View {
    let movie: MovieItem
    let progress: WatchProgress

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            ZStack(alignment: .bottomLeading) {
                KinoCachedImage(urlString: movie.displayBackdropUrl)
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
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.9))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(.ultraThinMaterial, in: Capsule())
                    }
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(.white.opacity(0.28))
                            Capsule().fill(.white)
                                .frame(width: max(8, geo.size.width * progress.fraction))
                        }
                    }
                    .frame(height: 3.5)
                }
                .padding(10)
            }
            .frame(width: 244, height: 138)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(.white.opacity(0.16), lineWidth: 0.6)
            )
            .shadow(color: .black.opacity(0.45), radius: 10, y: 6)

            Text(movie.title)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .frame(width: 244, alignment: .leading)
        }
    }
}
