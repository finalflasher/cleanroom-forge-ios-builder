import SwiftUI
import UIKit

private struct HomeScrollOffsetKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

enum HomeQuickFilter: String, CaseIterable, Identifiable {
    case all = "All"
    case movies = "Movies"
    case series = "Series"
    case uhd4K = "4K"
    case bollywood = "Bollywood"
    case hollywood = "Hollywood"
    case anime = "Anime"
    case south = "South"

    var id: String { rawValue }
}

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
    @State private var searchText = ""
    @State private var activeFilter: HomeQuickFilter = .all
    @State private var hideFloatingHeader = false
    @FocusState private var isSearchFocused: Bool

    private let impactHaptic = UIImpactFeedbackGenerator(style: .light)
    private let selectionHaptic = UISelectionFeedbackGenerator()
    private let heroTimer = Timer.publish(every: 6.5, on: .main, in: .common).autoconnect()

    private let gridColumns = [
        GridItem(.adaptive(minimum: 108, maximum: 148), spacing: 14)
    ]

    private var searchResults: [CatalogEntry] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return [] }
        return repo.groupedAllCatalog.filter { entry in
            if entry.displayTitle.lowercased().contains(q) { return true }
            if entry.category.lowercased().contains(q) { return true }
            let rep = entry.representative
            if rep.meta.genres.lowercased().contains(q) { return true }
            if rep.meta.cast.lowercased().contains(q) { return true }
            if rep.meta.year.lowercased().contains(q) { return true }
            if (rep.rawFilename ?? "").lowercased().contains(q) { return true }
            if case .series(let s) = entry {
                return s.allEpisodesSorted.contains(where: { $0.title.lowercased().contains(q) })
            }
            return false
        }
    }

    private var filteredEntries: [CatalogEntry] {
        switch activeFilter {
        case .all:
            return repo.groupedMainCatalog
        case .movies:
            return repo.groupedMainCatalog.filter { !$0.isSeries }
        case .series:
            return repo.groupedMainCatalog.filter { $0.isSeries }
        case .uhd4K:
            return repo.groupedAllCatalog.filter { $0.representative.is4K }
        case .bollywood:
            return repo.groupedAllCatalog.filter { $0.category.localizedCaseInsensitiveContains("bollywood") }
        case .hollywood:
            return repo.groupedAllCatalog.filter { $0.category.localizedCaseInsensitiveContains("hollywood") }
        case .anime:
            return repo.groupedAllCatalog.filter {
                $0.category.localizedCaseInsensitiveContains("anime") ||
                $0.representative.meta.genres.localizedCaseInsensitiveContains("anime") ||
                $0.representative.meta.genres.localizedCaseInsensitiveContains("animation")
            }
        case .south:
            return repo.groupedAllCatalog.filter { $0.category.localizedCaseInsensitiveContains("south") }
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 22) {
                    if repo.groupedMainCatalog.isEmpty {
                        emptyOrLoadingView
                    } else if !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        homeSearchBarRow
                            .padding(.top, 96)
                        inlineSearchResultsSection
                    } else {
                        heroCarousel
                        VStack(spacing: 12) {
                            homeSearchBarRow
                            quickFilterBar
                        }

                        if activeFilter != .all {
                            filteredGridSection
                        } else {
                            continueWatchingShelf
                            watchlistShelf
                            offlineDownloadsShelf
                            recentlyAddedShelf
                            franchiseCollectionsShelf
                            ForEach(MovieCategorizer.subCategories, id: \.self) { cat in
                                let items = repo.entries(forCategory: cat)
                                if !items.isEmpty {
                                    categoryShelf(title: cat, entries: items)
                                }
                            }
                            recentlyWatchedShelf
                        }
                    }
                }
                .background(
                    GeometryReader { geo in
                        Color.clear.preference(
                            key: HomeScrollOffsetKey.self,
                            value: geo.frame(in: .named("homeScroll")).minY
                        )
                    }
                )
                .padding(.bottom, 148)
            }
            .coordinateSpace(name: "homeScroll")
            .onPreferenceChange(HomeScrollOffsetKey.self) { minY in
                let shouldHide = searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && minY < -170
                if shouldHide != hideFloatingHeader {
                    withAnimation(.easeInOut(duration: 0.22)) {
                        hideFloatingHeader = shouldHide
                    }
                }
            }
            .onReceive(heroTimer) { _ in
                let heroes = repo.heroEntries
                guard heroes.count > 1,
                      searchText.isEmpty,
                      activeFilter == .all,
                      selectedEntry == nil,
                      selectedFranchise == nil,
                      !showCastSheet,
                      !playback.isPresented,
                      !hideFloatingHeader else { return }
                withAnimation(.easeInOut(duration: 0.55)) {
                    heroIndex = (heroIndex + 1) % heroes.count
                }
            }
            .background(Color(red: 0.03, green: 0.035, blue: 0.05).ignoresSafeArea())
            .ignoresSafeArea(edges: .top)
            .scrollDismissesKeyboard(.interactively)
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
                    .opacity(hideFloatingHeader ? 0 : 1)
                    .allowsHitTesting(!hideFloatingHeader)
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
                    .opacity(hideFloatingHeader ? 0 : 1)
                    .allowsHitTesting(!hideFloatingHeader)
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

    // MARK: - Inline Matte Frosted Search Bar + 1-Tap Surprise Me

    private var homeSearchBarRow: some View {
        HStack(spacing: 10) {
            HStack(spacing: 9) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.55))

                TextField("Search movies, series, cast, 4K…", text: $searchText)
                    .font(.system(size: 14.5, weight: .medium, design: .rounded))
                    .foregroundStyle(.white)
                    .tint(.white)
                    .submitLabel(.search)
                    .autocorrectionDisabled()
                    .focused($isSearchFocused)

                if !searchText.isEmpty {
                    Button {
                        withAnimation(.easeOut(duration: 0.18)) {
                            searchText = ""
                            isSearchFocused = false
                        }
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 15))
                            .foregroundStyle(.white.opacity(0.55))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 14)
            .frame(height: 44)
            .frostedCapsule(strokeOpacity: 0.12)

            // 1-Tap "Surprise Me" random unwatched movie picker
            Button {
                pickSurpriseMovie()
            } label: {
                Image(systemName: "die.face.5.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .frostedCircle(strokeOpacity: 0.12)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Surprise Me")
        }
        .padding(.horizontal, 18)
    }

    // MARK: - Compact Frosted Genre / Type Filter Pills

    private var quickFilterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(HomeQuickFilter.allCases) { filter in
                    let isSelected = activeFilter == filter
                    Button {
                        guard activeFilter != filter else { return }
                        selectionHaptic.selectionChanged()
                        withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                            activeFilter = filter
                        }
                    } label: {
                        Text(filter.rawValue)
                            .font(.system(size: 13, weight: isSelected ? .bold : .medium, design: .rounded))
                            .foregroundStyle(isSelected ? .white : .white.opacity(0.68))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7.5)
                            .background(
                                ZStack {
                                    Capsule().fill(.ultraThinMaterial)
                                    Capsule().fill(Color.white.opacity(isSelected ? 0.18 : 0.03))
                                }
                            )
                            .overlay(
                                Capsule()
                                    .strokeBorder(Color.white.opacity(isSelected ? 0.28 : 0.09), lineWidth: isSelected ? 0.75 : 0.5)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 18)
        }
    }

    @ViewBuilder
    private var filteredGridSection: some View {
        let items = filteredEntries
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(activeFilter.rawValue)
                    .font(.system(size: 19, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                Spacer()
                Text("\(items.count)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.45))
            }
            .padding(.horizontal, 18)

            if items.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "film.stack")
                        .font(.system(size: 30))
                        .foregroundStyle(.white.opacity(0.32))
                    Text("No titles in \(activeFilter.rawValue)")
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.58))
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 36)
            } else {
                LazyVGrid(columns: gridColumns, spacing: 18) {
                    ForEach(items) { entry in
                        Button {
                            selectedEntry = entry
                        } label: {
                            CatalogCardView(entry: entry, width: 112)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
            }
        }
    }

    private func pickSurpriseMovie() {
        let unwatched = repo.allVisibleMovies.filter { !settings.isWatched($0.mediaKey) && !$0.title.hasPrefix("Movie #") }
        let pool = unwatched.isEmpty ? repo.allVisibleMovies : unwatched
        guard let pick = pool.randomElement() else { return }
        impactHaptic.impactOccurred()
        selectedEntry = .movie(pick)
    }

    @ViewBuilder
    private var inlineSearchResultsSection: some View {
        let results = searchResults
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(results.isEmpty ? "No Matches" : "Results")
                    .font(.system(size: 19, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                Spacer()
                Text("\(results.count)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.45))
            }
            .padding(.horizontal, 18)

            if results.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "film.stack")
                        .font(.system(size: 32))
                        .foregroundStyle(.white.opacity(0.32))
                    Text("No titles matched \"\(searchText)\"")
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.58))
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 48)
            } else {
                LazyVGrid(columns: gridColumns, spacing: 18) {
                    ForEach(results) { entry in
                        Button {
                            isSearchFocused = false
                            selectedEntry = entry
                        } label: {
                            CatalogCardView(entry: entry, width: 112)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
            }
        }
    }

    // MARK: - Hero Carousel (Clean Breathing Gap Above Page Dots + 6.5s Auto-Slide)

    private var heroCarousel: some View {
        let heroes = repo.heroEntries
        return TabView(selection: $heroIndex) {
            ForEach(Array(heroes.enumerated()), id: \.element.id) { idx, entry in
                let movie = entry.representative
                ZStack(alignment: .bottom) {
                    KinoCachedImage(
                        urlString: movie.displayBackdropUrl,
                        fallbackUrlString: movie.displayPosterUrl
                    )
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
                                impactHaptic.impactOccurred()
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
                    // Generous 54pt bottom padding gives ~18pt crisp breathing gap above page indicator dots
                    .padding(.bottom, 54)
                }
                .tag(idx)
            }
        }
        .tabViewStyle(.page(indexDisplayMode: .automatic))
        .frame(height: 485)
    }

    // MARK: - Home Shelves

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
                                    Button("Refresh Poster", systemImage: "arrow.clockwise") {
                                        repo.forceRefreshPoster(for: movie)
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
    private var watchlistShelf: some View {
        let wl = repo.entries(forCategory: MovieCategorizer.catWatchlist)
        if !wl.isEmpty {
            categoryShelf(title: "My Watchlist", entries: wl)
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
    private var recentlyWatchedShelf: some View {
        let watched = repo.recentlyWatchedMovies
        if !watched.isEmpty {
            categoryShelf(title: "Recently Watched", entries: watched.prefix(16).map { .movie($0) })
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
