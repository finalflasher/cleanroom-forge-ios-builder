import SwiftUI

struct HomeView: View {
    @ObservedObject var repo = KinoRepository.shared
    @ObservedObject var settings = KinoSettings.shared
    @ObservedObject var playback = PlaybackEngine.shared
    @ObservedObject var castManager = CastManager.shared

    @State private var selectedEntry: CatalogEntry?
    @State private var showCastSheet = false
    @State private var heroIndex = 0

    var body: some View {
        NavigationStack {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 26) {
                    if repo.groupedMainCatalog.isEmpty {
                        emptyOrLoadingView
                    } else {
                        heroCarousel
                        continueWatchingShelf
                        recentlyAddedShelf
                        ForEach(MovieCategorizer.subCategories, id: \.self) { cat in
                            let items = repo.entries(forCategory: cat)
                            if !items.isEmpty {
                                categoryShelf(title: cat, entries: items)
                            }
                        }
                    }
                }
                .padding(.bottom, 120)
            }
            .background(Color.black.ignoresSafeArea())
            .ignoresSafeArea(edges: .top)
            .refreshable {
                await repo.refreshAll(force: true)
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    HStack(spacing: 6) {
                        Image(systemName: "play.tv.fill")
                            .font(.system(size: 15, weight: .bold))
                        Text("Kino")
                            .font(.system(size: 19, weight: .bold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay(Capsule().strokeBorder(.white.opacity(0.16), lineWidth: 0.6))
                }

                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showCastSheet = true
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: castManager.isAnyRemoteCasting ? "tv.fill" : "tv.badge.wifi")
                                .foregroundStyle(castManager.isAnyRemoteCasting ? .green : .white)
                            if castManager.isAnyRemoteCasting {
                                Text("Casting")
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(.green)
                            }
                        }
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(.ultraThinMaterial, in: Capsule())
                        .overlay(Capsule().strokeBorder(.white.opacity(0.16), lineWidth: 0.6))
                    }
                }
            }
            .toolbarBackground(.hidden, for: .navigationBar)
            .sheet(item: $selectedEntry) { entry in
                switch entry {
                case .movie(let m):
                    MovieDetailView(movie: m)
                case .series(let s):
                    SeriesDetailView(series: s)
                }
            }
            .sheet(isPresented: $showCastSheet) {
                CastSheetView()
            }
        }
    }

    private var heroCarousel: some View {
        let heroes = repo.heroEntries
        return TabView(selection: $heroIndex) {
            ForEach(Array(heroes.enumerated()), id: \.element.id) { idx, entry in
                let movie = entry.representative
                ZStack(alignment: .bottom) {
                    KinoCachedImage(urlString: movie.displayBackdropUrl)
                        .frame(height: 500)
                        .frame(maxWidth: .infinity)
                        .clipped()

                    LinearGradient(
                        stops: [
                            .init(color: .black.opacity(0.35), location: 0.0),
                            .init(color: .clear, location: 0.25),
                            .init(color: .black.opacity(0.55), location: 0.65),
                            .init(color: .black, location: 1.0)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )

                    VStack(spacing: 12) {
                        HStack(spacing: 6) {
                            Text(entry.category.uppercased())
                                .font(.system(size: 10, weight: .bold))
                                .tracking(1.0)
                                .foregroundStyle(.white.opacity(0.85))
                            if case .series(let s) = entry {
                                Text("• \(s.badgeText)")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(.white.opacity(0.8))
                            } else if !movie.meta.year.isEmpty {
                                Text("• \(movie.meta.year)")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(.white.opacity(0.75))
                            }
                            if movie.is4K {
                                Text("4K")
                                    .font(.system(size: 10, weight: .bold, design: .rounded))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(.white.opacity(0.22), in: RoundedRectangle(cornerRadius: 4))
                            }
                        }
                        .foregroundStyle(.white)

                        Text(entry.displayTitle)
                            .font(.system(size: 30, weight: .bold))
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.center)
                            .lineLimit(2)
                            .padding(.horizontal, 24)

                        if !movie.meta.overview.isEmpty {
                            Text(movie.meta.overview)
                                .font(.subheadline)
                                .foregroundStyle(.white.opacity(0.76))
                                .multilineTextAlignment(.center)
                                .lineLimit(2)
                                .padding(.horizontal, 28)
                        }

                        HStack(spacing: 10) {
                            Button {
                                if case .series(let s) = entry {
                                    playback.play(movie: s.allEpisodesSorted.first ?? movie)
                                } else {
                                    playback.play(movie: movie)
                                }
                            } label: {
                                Label("Play", systemImage: "play.fill")
                                    .font(.subheadline.weight(.bold))
                                    .foregroundStyle(.black)
                                    .padding(.horizontal, 26)
                                    .frame(height: 44)
                                    .background(.white, in: Capsule())
                            }

                            Button {
                                selectedEntry = entry
                            } label: {
                                Label(entry.isSeries ? "Episodes" : "Details", systemImage: entry.isSeries ? "list.bullet" : "info.circle")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 18)
                                    .frame(height: 44)
                                    .background(.ultraThinMaterial, in: Capsule())
                                    .overlay(Capsule().strokeBorder(.white.opacity(0.22), lineWidth: 0.6))
                            }
                        }
                        .padding(.top, 4)
                    }
                    .padding(.bottom, 34)
                }
                .tag(idx)
            }
        }
        .tabViewStyle(.page(indexDisplayMode: .automatic))
        .frame(height: 500)
    }

    @ViewBuilder
    private var continueWatchingShelf: some View {
        let items = repo.continueWatchingMovies
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                Text("Up Next")
                    .font(.title3.bold())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 18)

                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 14) {
                        ForEach(items) { movie in
                            if let prog = settings.progressMap[movie.mediaKey] {
                                Button {
                                    playback.play(movie: movie)
                                } label: {
                                    UpNextCardView(movie: movie, progress: prog)
                                }
                                .buttonStyle(.plain)
                                .contextMenu {
                                    Button("Details", systemImage: "info.circle") {
                                        selectedEntry = .movie(movie)
                                    }
                                    Button("Remove from Up Next", systemImage: "trash", role: .destructive) {
                                        settings.clearProgress(mediaKey: movie.mediaKey)
                                    }
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 18)
                }
            }
        }
    }

    private var recentlyAddedShelf: some View {
        categoryShelf(title: "Recently Added", entries: Array(repo.groupedMainCatalog.prefix(18)))
    }

    private func categoryShelf(title: String, entries: [CatalogEntry]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(title)
                    .font(.title3.bold())
                    .foregroundStyle(.white)
                Spacer()
                Text("\(entries.count)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.45))
            }
            .padding(.horizontal, 18)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 12) {
                    ForEach(entries.prefix(20)) { entry in
                        Button {
                            selectedEntry = entry
                        } label: {
                            CatalogCardView(entry: entry)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 18)
            }
        }
    }

    private var emptyOrLoadingView: some View {
        VStack(spacing: 16) {
            Spacer(minLength: 200)
            if repo.isLoadingMain {
                ProgressView()
                    .tint(.white)
                    .scaleEffect(1.3)
                Text(repo.statusMessage.isEmpty ? "Loading Kino Library…" : repo.statusMessage)
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.75))
            } else if let err = repo.errorMessage {
                Image(systemName: "wifi.exclamationmark")
                    .font(.largeTitle)
                    .foregroundStyle(.yellow)
                Text(err)
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.8))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
                Button("Retry Sync") {
                    Task { await repo.refreshAll(force: true) }
                }
                .buttonStyle(.borderedProminent)
                .tint(.white)
                .foregroundStyle(.black)
            } else {
                Text("No movies loaded yet.")
                    .foregroundStyle(.secondary)
                Button("Sync Kino Library") {
                    Task { await repo.refreshAll(force: true) }
                }
                .buttonStyle(.borderedProminent)
                .tint(.white)
                .foregroundStyle(.black)
            }
        }
        .frame(maxWidth: .infinity)
    }
}
