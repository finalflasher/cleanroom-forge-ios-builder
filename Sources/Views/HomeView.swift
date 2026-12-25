import SwiftUI

struct HomeView: View {
    @ObservedObject var repo = KinoRepository.shared
    @ObservedObject var settings = KinoSettings.shared
    @ObservedObject var playback = PlaybackEngine.shared
    @ObservedObject var castManager = CastManager.shared
    @ObservedObject var downloads = OfflineDownloadManager.shared

    @State private var selectedEntry: CatalogEntry?
    @State private var selectedFranchise: FranchiseGroup?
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
                        offlineDownloadsShelf
                        recentlyAddedShelf
                        franchiseCollectionsShelf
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
            .background(Color(red: 0.03, green: 0.035, blue: 0.05).ignoresSafeArea())
            .ignoresSafeArea(edges: .top)
            .refreshable {
                await repo.refreshAll(force: true)
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    HStack(spacing: 6) {
                        Image(systemName: "play.tv.fill")
                            .font(.system(size: 14, weight: .semibold))
                        Text("Kino")
                            .font(.system(size: 17, weight: .bold, design: .rounded))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .frostedCapsule(strokeOpacity: 0.10)
                }

                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showCastSheet = true
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: castManager.isAnyRemoteCasting ? "tv.fill" : "tv.badge.wifi")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(castManager.isAnyRemoteCasting ? .green : .white)
                            if castManager.isAnyRemoteCasting {
                                Text("Casting")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.green)
                            }
                        }
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .frostedCapsule(strokeOpacity: 0.10)
                    }
                }
            }
            .toolbarBackground(.hidden, for: .navigationBar)
            .sheet(item: $selectedEntry) { entry in
                switch entry {
                case .movie(let m):
                    MovieDetailView(movie: m)
                        .fontDesign(.rounded)
                case .series(let s):
                    SeriesDetailView(series: s)
                        .fontDesign(.rounded)
                }
            }
            .sheet(item: $selectedFranchise) { franchise in
                FranchiseDetailSheet(franchise: franchise) { movie in
                    selectedFranchise = nil
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                        selectedEntry = .movie(movie)
                    }
                }
                .fontDesign(.rounded)
            }
            .sheet(isPresented: $showCastSheet) {
                CastSheetView()
                    .fontDesign(.rounded)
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
                        .frame(height: 485)
                        .frame(maxWidth: .infinity)
                        .clipped()

                    LinearGradient(
                        stops: [
                            .init(color: .black.opacity(0.32), location: 0.0),
                            .init(color: .clear, location: 0.25),
                            .init(color: Color(red: 0.03, green: 0.035, blue: 0.05).opacity(0.55), location: 0.65),
                            .init(color: Color(red: 0.03, green: 0.035, blue: 0.05), location: 1.0)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )

                    VStack(spacing: 10) {
                        HStack(spacing: 6) {
                            Text(entry.category.uppercased())
                                .font(.system(size: 10, weight: .semibold, design: .rounded))
                                .tracking(1.1)
                                .foregroundStyle(.white.opacity(0.82))
                            if case .series(let s) = entry {
                                Text("· \(s.badgeText)")
                                    .font(.system(size: 11, weight: .medium, design: .rounded))
                                    .foregroundStyle(.white.opacity(0.75))
                            } else if !movie.meta.year.isEmpty {
                                Text("· \(movie.meta.year)")
                                    .font(.system(size: 11, weight: .medium, design: .rounded))
                                    .foregroundStyle(.white.opacity(0.75))
                            }
                            if movie.is4K {
                                Text("4K")
                                    .font(.system(size: 9.5, weight: .bold, design: .rounded))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .frostedCapsule(strokeOpacity: 0.14)
                            }
                        }
                        .foregroundStyle(.white)

                        Text(entry.displayTitle)
                            .font(.system(size: 28, weight: .bold, design: .rounded))
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.center)
                            .lineLimit(2)
                            .padding(.horizontal, 24)

                        if !movie.meta.overview.isEmpty {
                            Text(movie.meta.overview)
                                .font(.footnote)
                                .foregroundStyle(.white.opacity(0.72))
                                .multilineTextAlignment(.center)
                                .lineLimit(2)
                                .padding(.horizontal, 30)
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
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.black)
                                    .padding(.horizontal, 26)
                                    .frame(height: 42)
                                    .background(.white, in: Capsule())
                            }

                            Button {
                                selectedEntry = entry
                            } label: {
                                Label(entry.isSeries ? "Episodes" : "Details", systemImage: entry.isSeries ? "list.bullet" : "info.circle")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 18)
                                    .frame(height: 42)
                                    .frostedCapsule(strokeOpacity: 0.12)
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
        .frame(height: 485)
    }

    @ViewBuilder
    private var continueWatchingShelf: some View {
        let items = repo.continueWatchingMovies
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                Text("Up Next")
                    .font(.system(size: 19, weight: .bold, design: .rounded))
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

    @ViewBuilder
    private var offlineDownloadsShelf: some View {
        let dlMovies = repo.downloadedMovies
        if !dlMovies.isEmpty {
            categoryShelf(title: "Downloaded Offline", entries: dlMovies.map { .movie($0) })
        }
    }

    @ViewBuilder
    private var franchiseCollectionsShelf: some View {
        if !repo.franchises.isEmpty {
            VStack(alignment: .leading, spacing: 11) {
                HStack(alignment: .firstTextBaseline) {
                    Text("Collections & Franchises")
                        .font(.system(size: 19, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                    Spacer()
                    Text("\(repo.franchises.count)")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.white.opacity(0.4))
                }
                .padding(.horizontal, 18)

                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 12) {
                        ForEach(repo.franchises) { franchise in
                            Button {
                                selectedFranchise = franchise
                            } label: {
                                FranchiseCardView(franchise: franchise)
                            }
                            .buttonStyle(.plain)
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
        VStack(alignment: .leading, spacing: 11) {
            HStack(alignment: .firstTextBaseline) {
                Text(title)
                    .font(.system(size: 19, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                Spacer()
                Text("\(entries.count)")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.white.opacity(0.4))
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
                    .scaleEffect(1.2)
                Text(repo.statusMessage.isEmpty ? "Loading Kino Library…" : repo.statusMessage)
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.7))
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
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.black)
                .padding(.horizontal, 22)
                .padding(.vertical, 10)
                .background(.white, in: Capsule())
            } else {
                Text("No movies loaded yet.")
                    .foregroundStyle(.secondary)
                Button("Sync Kino Library") {
                    Task { await repo.refreshAll(force: true) }
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.black)
                .padding(.horizontal, 22)
                .padding(.vertical, 10)
                .background(.white, in: Capsule())
            }
        }
        .frame(maxWidth: .infinity)
    }
}

struct FranchiseDetailSheet: View {
    let franchise: FranchiseGroup
    let onSelectMovie: (MovieItem) -> Void
    @Environment(\.dismiss) private var dismiss

    private let columns = [
        GridItem(.adaptive(minimum: 110, maximum: 150), spacing: 14)
    ]

    var body: some View {
        NavigationStack {
            ZStack {
                KinoAmbientBackdrop(accent: Color(red: 0.14, green: 0.16, blue: 0.26))
                ScrollView(.vertical, showsIndicators: false) {
                    LazyVGrid(columns: columns, spacing: 18) {
                        ForEach(franchise.movies) { movie in
                            Button {
                                onSelectMovie(movie)
                            } label: {
                                PosterCardView(movie: movie, width: 112)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(16)
                }
            }
            .navigationTitle(franchise.name)
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}
