import SwiftUI

struct MovieDetailView: View {
    let movie: MovieItem
    @ObservedObject var settings = KinoSettings.shared
    @ObservedObject var repo = KinoRepository.shared
    @ObservedObject var playback = PlaybackEngine.shared
    @Environment(\.dismiss) private var dismiss

    @State private var showCastSheet = false

    private var relatedEpisodes: [MovieItem] {
        guard movie.seasonNum > 0 else { return [] }
        let showPrefix = MovieTitleFormatter.searchQueryName(movie.title).lowercased()
        guard showPrefix.count >= 2 else { return [] }
        return repo.allVisibleMovies
            .filter { $0.seasonNum > 0 && MovieTitleFormatter.searchQueryName($0.title).lowercased() == showPrefix }
            .sorted { ($0.seasonNum, $0.episodeNum) < ($1.seasonNum, $1.episodeNum) }
    }

    private var progress: WatchProgress? {
        settings.progressMap[movie.mediaKey]
    }

    var body: some View {
        NavigationStack {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    // Full-bleed Apple TV+ Hero Header
                    ZStack(alignment: .bottomLeading) {
                        KinoCachedImage(urlString: movie.displayBackdropUrl)
                            .frame(height: 360)
                            .frame(maxWidth: .infinity)
                            .clipped()

                        LinearGradient(
                            stops: [
                                .init(color: .black.opacity(0.15), location: 0.0),
                                .init(color: .black.opacity(0.55), location: 0.55),
                                .init(color: .black, location: 1.0)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )

                        VStack(alignment: .leading, spacing: 10) {
                            // Category & Quality Pills
                            HStack(spacing: 6) {
                                Text(movie.category.uppercased())
                                    .font(.system(size: 10, weight: .bold))
                                    .tracking(0.8)
                                    .foregroundStyle(.white.opacity(0.85))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(.ultraThinMaterial, in: Capsule())

                                ForEach(movie.techTags, id: \.self) { tag in
                                    Text(tag)
                                        .font(.system(size: 10, weight: .bold, design: .rounded))
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 3)
                                        .background(.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                                }
                            }

                            Text(movie.title)
                                .font(.system(size: 28, weight: .bold))
                                .foregroundStyle(.white)
                                .lineLimit(3)

                            HStack(spacing: 8) {
                                if !movie.meta.year.isEmpty { Text(movie.meta.year) }
                                if !movie.formattedDuration.isEmpty {
                                    Text("•")
                                    Text(movie.formattedDuration)
                                }
                                if movie.meta.rating > 0.1 {
                                    Text("•")
                                    Label(String(format: "%.1f", movie.meta.rating), systemImage: "star.fill")
                                        .foregroundStyle(.yellow)
                                }
                                if movie.fileSizeBytes > 0 {
                                    Text("•")
                                    Text(MovieTitleFormatter.formatSize(movie.fileSizeBytes))
                                }
                            }
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.white.opacity(0.76))
                        }
                        .padding(.horizontal, 20)
                        .padding(.bottom, 18)
                    }

                    // Primary Apple TV Action Buttons
                    VStack(spacing: 12) {
                        Button {
                            dismiss()
                            playback.play(movie: movie)
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "play.fill")
                                Text(progress != nil && !(progress!.isFinished) ? "Resume • \(MovieTitleFormatter.formatTimeSeconds(progress!.positionSec))" : "Play")
                            }
                            .font(.headline)
                            .foregroundStyle(.black)
                            .frame(maxWidth: .infinity)
                            .frame(height: 50)
                            .background(.white, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }

                        HStack(spacing: 10) {
                            Button {
                                showCastSheet = true
                            } label: {
                                Label("Cast to TV", systemImage: "tv.badge.wifi")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 44)
                                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.white.opacity(0.15), lineWidth: 0.6))
                            }

                            Button {
                                settings.toggleWatchlist(movie.mediaKey)
                            } label: {
                                let saved = settings.isInWatchlist(movie.mediaKey)
                                Label(saved ? "In Watchlist" : "Watchlist", systemImage: saved ? "checkmark" : "plus")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 44)
                                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.white.opacity(0.15), lineWidth: 0.6))
                            }
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 4)

                    // Overview, Genres & Cast
                    VStack(alignment: .leading, spacing: 14) {
                        if !movie.meta.overview.isEmpty {
                            Text(movie.meta.overview)
                                .font(.body)
                                .foregroundStyle(.white.opacity(0.88))
                                .lineSpacing(4)
                        }

                        if !movie.meta.genres.isEmpty {
                            HStack(alignment: .top, spacing: 6) {
                                Text("Genres:")
                                    .foregroundStyle(.white.opacity(0.5))
                                Text(movie.meta.genres)
                                    .foregroundStyle(.white.opacity(0.85))
                            }
                            .font(.subheadline)
                        }

                        if !movie.meta.cast.isEmpty {
                            HStack(alignment: .top, spacing: 6) {
                                Text("Starring:")
                                    .foregroundStyle(.white.opacity(0.5))
                                Text(movie.meta.cast)
                                    .foregroundStyle(.white.opacity(0.85))
                            }
                            .font(.subheadline)
                        }

                        // Episodes shelf if Web Series
                        if relatedEpisodes.count > 1 {
                            VStack(alignment: .leading, spacing: 10) {
                                Text("Episodes")
                                    .font(.title3.bold())
                                    .foregroundStyle(.white)
                                    .padding(.top, 8)

                                ForEach(relatedEpisodes) { ep in
                                    Button {
                                        dismiss()
                                        playback.play(movie: ep)
                                    } label: {
                                        HStack(spacing: 12) {
                                            KinoCachedImage(urlString: ep.thumbnailUrl)
                                                .frame(width: 112, height: 64)
                                                .clipped()
                                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                            VStack(alignment: .leading, spacing: 3) {
                                                Text("S\(ep.seasonNum) • E\(ep.episodeNum)")
                                                    .font(.caption.weight(.bold))
                                                    .foregroundStyle(.white.opacity(0.6))
                                                Text(ep.title)
                                                    .font(.subheadline.weight(.semibold))
                                                    .foregroundStyle(.white)
                                                    .lineLimit(1)
                                                if !ep.formattedDuration.isEmpty {
                                                    Text(ep.formattedDuration)
                                                        .font(.caption2)
                                                        .foregroundStyle(.secondary)
                                                }
                                            }
                                            Spacer()
                                            Image(systemName: "play.circle.fill")
                                                .font(.title2)
                                                .foregroundStyle(.white.opacity(0.85))
                                        }
                                        .padding(10)
                                        .background(Color(white: 0.1), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                    }
                                }
                            }
                        }

                        if let raw = movie.rawFilename, !raw.isEmpty {
                            Text("File: \(raw)")
                                .font(.caption2)
                                .foregroundStyle(.white.opacity(0.36))
                                .padding(.top, 8)
                        }
                    }
                    .padding(20)
                }
            }
            .background(Color.black.ignoresSafeArea())
            .ignoresSafeArea(edges: .top)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 30, height: 30)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showCastSheet) {
            CastSheetView(movieToCast: movie)
        }
    }
}
