import SwiftUI
import UIKit
import ImageIO
import CoreImage

// MARK: - Cost-Aware Image & Pre-Baked Blur Memory Cache

final class KinoImageMemoryCache {
    static let shared = KinoImageMemoryCache()
    private let cache = NSCache<NSString, UIImage>()
    private let blurCache = NSCache<NSString, UIImage>()

    static let lowPrioritySession: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.urlCache = URLCache(memoryCapacity: 32 * 1024 * 1024, diskCapacity: 200 * 1024 * 1024)
        cfg.requestCachePolicy = .returnCacheDataElseLoad
        cfg.httpMaximumConnectionsPerHost = 6
        return URLSession(configuration: cfg)
    }()

    private init() {
        cache.countLimit = 280
        cache.totalCostLimit = 120 * 1024 * 1024
        blurCache.countLimit = 80
        blurCache.totalCostLimit = 24 * 1024 * 1024
    }

    static func imageByteCost(_ image: UIImage) -> Int {
        if let cg = image.cgImage {
            return cg.bytesPerRow * cg.height
        }
        let scale = image.scale
        return Int(image.size.width * scale * image.size.height * scale * 4)
    }

    func image(for url: String, maxPixelSize: CGFloat? = nil) -> UIImage? {
        guard !url.isEmpty else { return nil }
        if let maxPx = maxPixelSize {
            let bucket = maxPx <= 500 ? "t|" : "f|"
            if let exact = cache.object(forKey: (bucket + url) as NSString) {
                return exact
            }
            // A full-resolution poster can always satisfy a smaller card thumbnail cleanly
            if maxPx <= 500, let full = cache.object(forKey: ("f|" + url) as NSString) {
                return full
            }
        }
        return cache.object(forKey: ("f|" + url) as NSString) ?? cache.object(forKey: ("t|" + url) as NSString)
    }

    func set(_ image: UIImage, for url: String, maxPixelSize: CGFloat = 1200) {
        guard !url.isEmpty else { return }
        let bucket = maxPixelSize <= 500 ? "t|" : "f|"
        cache.setObject(image, forKey: (bucket + url) as NSString, cost: Self.imageByteCost(image))
    }

    func blurredImage(for key: String) -> UIImage? {
        guard !key.isEmpty else { return nil }
        return blurCache.object(forKey: key as NSString)
    }

    func setBlurredImage(_ image: UIImage, for key: String) {
        guard !key.isEmpty else { return }
        blurCache.setObject(image, forKey: key as NSString, cost: Self.imageByteCost(image))
    }

    func remove(for url: String) {
        guard !url.isEmpty else { return }
        cache.removeObject(forKey: ("t|" + url) as NSString)
        cache.removeObject(forKey: ("f|" + url) as NSString)
        blurCache.removeObject(forKey: "ambient|\(url)" as NSString)
    }
}

// MARK: - Hardware-Accelerated CoreImage Downsampler & Seamless Clamped Blur Baker

enum KinoImageProcessor {
    private static let ciContext = CIContext(options: [
        .useSoftwareRenderer: false,
        .cacheIntermediates: false
    ])

    /// Decodes image data directly at a bounded pixel dimension via ImageIO so
    /// small poster cards never allocate 15–30 MB full-resolution uncompressed bitmaps.
    static func downsample(data: Data, maxPixelSize: CGFloat) -> UIImage? {
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary) else {
            return nil
        }
        let downsampleOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(64, Int(maxPixelSize))
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, downsampleOptions as CFDictionary) else {
            guard let fallback = UIImage(data: data) else { return nil }
            return fallback.preparingForDisplay() ?? fallback
        }
        return UIImage(cgImage: cg)
    }

    /// Generates a single-pass seamless top-bleed + Dynamic-Island blur bitmap from the exact
    /// same top-aligned aspect-fill crop as the sharp hero poster:
    /// - Uses CoreImage `clampedToExtent()` so row-0 colors diffuse smoothly upward into `-bleedAbove`
    ///   with ZERO horizontal seam, ZERO flipped mirror strip, and ZERO width-mismatch zoom.
    /// - Bakes downscaled to ~220px wide so rendering stays locked at 120fps with negligible GPU cost.
    static func makeTopBleedBlur(
        from image: UIImage,
        targetWidth: CGFloat,
        posterHeight: CGFloat,
        posterTopInset: CGFloat = 14,
        bleedAbove: CGFloat = 300,
        bottomTail: CGFloat = 46
    ) -> UIImage? {
        let imgW = image.size.width
        let imgH = image.size.height
        guard imgW > 16, imgH > 16, targetWidth > 16, posterHeight > 16 else { return nil }

        // Downscale factor (~220px wide texture is indistinguishable under heavy Gaussian blur and 10x faster)
        let renderW = min(220.0, max(120.0, targetWidth * 0.55))
        let k = renderW / targetWidth
        let slicePt: CGFloat = max(72.0, bottomTail + 28.0)
        let slicePx = max(24, Int(ceil(slicePt * k)))
        let renderWInt = max(64, Int(ceil(renderW)))

        // Draw exact top-aligned aspect-fill crop of the poster's top `slicePt` points
        let scale = max(targetWidth / imgW, posterHeight / imgH)
        let drawW = imgW * scale * k
        let drawH = imgH * scale * k
        let drawX = (CGFloat(renderWInt) - drawW) * 0.5

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: renderWInt,
            height: slicePx,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else {
            return nil
        }
        ctx.interpolationQuality = .high
        // CGContext is bottom-up: top of image should touch y = slicePx
        let drawY = CGFloat(slicePx) - drawH
        if let cg = image.cgImage {
            ctx.draw(cg, in: CGRect(x: drawX, y: drawY, width: drawW, height: drawH))
        } else {
            UIGraphicsPushContext(ctx)
            ctx.translateBy(x: 0, y: CGFloat(slicePx))
            ctx.scaleBy(x: 1, y: -1)
            image.draw(in: CGRect(x: drawX, y: 0, width: drawW, height: drawH))
            UIGraphicsPopContext()
        }

        guard let topSliceCG = ctx.makeImage() else { return nil }
        let ciBase = CIImage(cgImage: topSliceCG)
        let blurSigma = Double(max(6.0, 15.0 * k))
        let blurred = ciBase
            .clampedToExtent()
            .applyingGaussianBlur(sigma: blurSigma)

        // In bottom-up CI coords: top edge of poster (`y_screen = posterTopInset`) sits at `y_ci = slicePx`.
        let totalPt = bleedAbove + posterTopInset + bottomTail
        let cropRect = CGRect(
            x: 0,
            y: CGFloat(slicePx) - bottomTail * k,
            width: CGFloat(renderWInt),
            height: totalPt * k
        ).integral

        guard let outCG = ciContext.createCGImage(blurred, from: cropRect) else { return nil }
        return UIImage(cgImage: outCG)
    }

    /// Tiny heavily-blurred ambient background image (128px max edge) replacing live radius-65/75 SwiftUI blurs.
    static func makeAmbientBlur(from image: UIImage) -> UIImage? {
        let imgW = image.size.width
        let imgH = image.size.height
        guard imgW > 16, imgH > 16 else { return nil }
        let maxDim: CGFloat = 128
        let scale = min(maxDim / imgW, maxDim / imgH, 1.0)
        let w = max(24, Int((imgW * scale).rounded()))
        let h = max(24, Int((imgH * scale).rounded()))

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ), let cg = image.cgImage else {
            return nil
        }
        ctx.interpolationQuality = .medium
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let smallCG = ctx.makeImage() else { return nil }

        let base = CIImage(cgImage: smallCG)
        let blurred = base
            .clampedToExtent()
            .applyingGaussianBlur(sigma: 14.0)
        guard let outCG = ciContext.createCGImage(blurred, from: base.extent) else { return nil }
        return UIImage(cgImage: outCG)
    }
}

struct KinoCachedImage: View {
    let urlString: String
    var fallbackUrlString: String = ""
    var contentMode: ContentMode = .fill
    var maxPixelSize: CGFloat = 1200

    @State private var loadedImage: UIImage?
    @State private var loadedKey: String = ""

    private var requestKey: String {
        let bucket = maxPixelSize <= 500 ? "t" : "f"
        return "\(bucket)|\(urlString)|\(fallbackUrlString)"
    }

    private func cachedSync() -> UIImage? {
        if loadedKey == requestKey, let img = loadedImage {
            return img
        }
        if let primary = KinoImageMemoryCache.shared.image(for: urlString, maxPixelSize: maxPixelSize) {
            return primary
        }
        if !fallbackUrlString.isEmpty, let fb = KinoImageMemoryCache.shared.image(for: fallbackUrlString, maxPixelSize: maxPixelSize) {
            return fb
        }
        return nil
    }

    static func fetchAndDecode(
        urlString: String,
        fallbackUrlString: String,
        maxPixelSize: CGFloat
    ) async -> UIImage? {
        let candidates = [urlString, fallbackUrlString].filter { !$0.isEmpty }
        guard !candidates.isEmpty else { return nil }

        if let cached = KinoImageMemoryCache.shared.image(for: urlString, maxPixelSize: maxPixelSize) {
            return cached
        }
        if !fallbackUrlString.isEmpty, let fb = KinoImageMemoryCache.shared.image(for: fallbackUrlString, maxPixelSize: maxPixelSize) {
            return fb
        }

        let result: (String, UIImage)? = await Task.detached(priority: .utility) {
            for candidate in candidates {
                guard let url = URL(string: candidate) else { continue }
                var req = URLRequest(url: url)
                req.cachePolicy = .returnCacheDataElseLoad
                req.setValue(GooglePhotosClient.userAgent, forHTTPHeaderField: "User-Agent")
                guard let (data, resp) = try? await KinoImageMemoryCache.lowPrioritySession.data(for: req),
                      let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
                      let decoded = KinoImageProcessor.downsample(data: data, maxPixelSize: maxPixelSize),
                      decoded.size.width > 16, decoded.size.height > 16 else {
                    continue
                }
                return (candidate, decoded)
            }
            return nil
        }.value

        if let (resolvedUrl, decoded) = result {
            if !urlString.isEmpty { KinoImageMemoryCache.shared.set(decoded, for: urlString, maxPixelSize: maxPixelSize) }
            KinoImageMemoryCache.shared.set(decoded, for: resolvedUrl, maxPixelSize: maxPixelSize)
            return decoded
        }
        return nil
    }

    var body: some View {
        Group {
            if let img = cachedSync() {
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
        .task(id: requestKey) {
            let key = requestKey
            if let cached = KinoImageMemoryCache.shared.image(for: urlString, maxPixelSize: maxPixelSize)
                ?? KinoImageMemoryCache.shared.image(for: fallbackUrlString, maxPixelSize: maxPixelSize) {
                loadedKey = key
                loadedImage = cached
                return
            }
            if let decoded = await Self.fetchAndDecode(
                urlString: urlString,
                fallbackUrlString: fallbackUrlString,
                maxPixelSize: maxPixelSize
            ), !Task.isCancelled {
                loadedKey = key
                loadedImage = decoded
            }
        }
    }
}

/// Pre-baked ambient blurred backdrop replacing expensive live SwiftUI `.blur(radius: 65/75)`.
struct KinoAmbientBlurredImage: View {
    let urlString: String
    var fallbackUrlString: String = ""

    @State private var blurred: UIImage?
    @State private var loadedKey: String = ""

    private var ambientKey: String { "ambient|\(urlString)|\(fallbackUrlString)" }

    var body: some View {
        Group {
            if let img = (loadedKey == ambientKey ? blurred : nil) ?? KinoImageMemoryCache.shared.blurredImage(for: ambientKey) {
                Image(uiImage: img)
                    .resizable()
                    .scaledToFill()
            } else {
                Color.clear
            }
        }
        .task(id: ambientKey) {
            let key = ambientKey
            if let cached = KinoImageMemoryCache.shared.blurredImage(for: key) {
                loadedKey = key
                blurred = cached
                return
            }
            guard let src = await KinoCachedImage.fetchAndDecode(
                urlString: urlString,
                fallbackUrlString: fallbackUrlString,
                maxPixelSize: 640
            ), !Task.isCancelled else { return }
            let baked = await Task.detached(priority: .utility) {
                KinoImageProcessor.makeAmbientBlur(from: src)
            }.value
            if let baked, !Task.isCancelled {
                KinoImageMemoryCache.shared.setBlurredImage(baked, for: key)
                loadedKey = key
                blurred = baked
            }
        }
    }
}

struct CatalogCardView: View {
    let entry: CatalogEntry
    var width: CGFloat = 124
    var showTitle: Bool = true

    private var height: CGFloat { width * 1.48 }
    private var movie: MovieItem { entry.representative }

    private var playTarget: MovieItem {
        if case .series(let s) = entry {
            return s.allEpisodesSorted.first ?? movie
        }
        return movie
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            // Zero-clutter edge-to-edge Apple TV+ poster artwork (no 4K/HD/tech corner badges)
            ZStack(alignment: .top) {
                if case .series = entry {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.white.opacity(0.11))
                        .frame(width: width - 12, height: height)
                        .offset(y: -4)
                }

                KinoCachedImage(
                    urlString: movie.displayPosterUrl,
                    fallbackUrlString: movie.thumbnailUrl,
                    maxPixelSize: max(360, width * 3.0)
                )
                .frame(width: width, height: height)
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 13, style: .continuous)
                        .strokeBorder(.white.opacity(0.10), lineWidth: 0.5)
                )
                .shadow(color: .black.opacity(0.4), radius: 8, y: 4)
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
            Button {
                PlaybackEngine.shared.play(movie: playTarget)
            } label: {
                Label("Play", systemImage: "play.fill")
            }

            Button {
                KinoSettings.shared.toggleWatchlist(movie.mediaKey)
            } label: {
                let saved = KinoSettings.shared.isInWatchlist(movie.mediaKey)
                Label(
                    saved ? "Remove from Watchlist" : "Add to Watchlist",
                    systemImage: saved ? "bookmark.slash" : "bookmark"
                )
            }

            if !entry.isSeries {
                Button {
                    KinoSettings.shared.toggleWatched(movie.mediaKey)
                } label: {
                    let watched = KinoSettings.shared.isWatched(movie.mediaKey)
                    Label(
                        watched ? "Mark Unwatched" : "Mark Watched",
                        systemImage: watched ? "checkmark.circle.fill" : "checkmark.circle"
                    )
                }
            }

            Button {
                NotificationCenter.default.post(name: .kinoRequestCast, object: playTarget)
            } label: {
                Label("Cast to TV", systemImage: "tv.badge.wifi")
            }

            Divider()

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
