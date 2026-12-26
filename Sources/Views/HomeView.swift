import SwiftUI
import UIKit

private struct HomeScrollOffsetKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

/// Native UIKit KVO observer for Home's vertical UIScrollView.
/// Reports exact pull-down distance (0 at rest, >0 when pulling down into the top black area)
/// and downward scroll distance at 120fps without NavigationStack coordinate-space issues.
private struct KinoHomeScrollObserver: UIViewRepresentable {
    var onMetrics: (CGFloat, CGFloat) -> Void

    final class Coordinator: NSObject {
        var onMetrics: (CGFloat, CGFloat) -> Void
        private var observation: NSKeyValueObservation?
        private weak var observedScrollView: UIScrollView?

        init(onMetrics: @escaping (CGFloat, CGFloat) -> Void) {
            self.onMetrics = onMetrics
        }

        private func isHorizontalScrollView(_ sv: UIScrollView) -> Bool {
            sv.contentSize.width > sv.bounds.width + 4 && sv.contentSize.height <= sv.bounds.height + 8
        }

        private func findHomeVerticalScrollView(in root: UIView) -> UIScrollView? {
            if let sv = root as? UIScrollView, sv.bounds.height > 300, !isHorizontalScrollView(sv) {
                return sv
            }
            for sub in root.subviews {
                if let found = findHomeVerticalScrollView(in: sub) {
                    return found
                }
            }
            return nil
        }

        func attach(from view: UIView) {
            // Walk up to find the enclosing UIScrollView or owning UIViewController.view
            var cur: UIView? = view.superview
            var targetSV: UIScrollView?
            while let v = cur {
                if let sv = v as? UIScrollView, !isHorizontalScrollView(sv) {
                    targetSV = sv
                    break
                }
                cur = v.superview
            }
            if targetSV == nil {
                var r: UIResponder? = view
                while let next = r {
                    if let vc = next as? UIViewController, let root = vc.view {
                        targetSV = findHomeVerticalScrollView(in: root)
                        break
                    }
                    r = next.next
                }
            }
            guard let sv = targetSV, sv !== observedScrollView else { return }
            observation?.invalidate()
            observedScrollView = sv
            observation = sv.observe(\.contentOffset, options: [.new]) { [weak self] scrollView, _ in
                let topEdge = -scrollView.adjustedContentInset.top
                let pullDown = max(0, topEdge - scrollView.contentOffset.y)
                let scrolledDown = max(0, scrollView.contentOffset.y - topEdge)
                DispatchQueue.main.async {
                    self?.onMetrics(pullDown, scrolledDown)
                }
            }
        }

        func detach() {
            observation?.invalidate()
            observation = nil
            observedScrollView = nil
        }
    }

    final class ProbeView: UIView {
        var onReady: ((UIView) -> Void)?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil { onReady?(self) }
        }
        override func layoutSubviews() {
            super.layoutSubviews()
            if window != nil { onReady?(self) }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onMetrics: onMetrics)
    }

    func makeUIView(context: Context) -> ProbeView {
        let v = ProbeView()
        v.backgroundColor = .clear
        v.isUserInteractionEnabled = false
        v.onReady = { [weak coord = context.coordinator] probe in
            coord?.attach(from: probe)
        }
        return v
    }

    func updateUIView(_ uiView: ProbeView, context: Context) {
        context.coordinator.onMetrics = onMetrics
        if uiView.window != nil {
            context.coordinator.attach(from: uiView)
        }
    }

    static func dismantleUIView(_ uiView: ProbeView, coordinator: Coordinator) {
        coordinator.detach()
    }
}


enum HomeQuickFilter: String, CaseIterable, Identifiable {
    case all = "All"
    case movies = "Movies"
    case series = "Series"
    case bollywood = "Bollywood"
    case hollywood = "Hollywood"
    case anime = "Anime"
    case south = "South"

    var id: String { rawValue }
}

struct ShelfSheetItem: Identifiable {
    let id = UUID()
    let title: String
    let entries: [CatalogEntry]
}

struct HomeView: View {
    @ObservedObject var repo = KinoRepository.shared
    @ObservedObject var settings = KinoSettings.shared
    @ObservedObject var playback = PlaybackEngine.shared
    @ObservedObject var castManager = CastManager.shared
    @ObservedObject var downloads = OfflineDownloadManager.shared

    @State private var selectedEntry: CatalogEntry?
    @State private var selectedFranchise: FranchiseGroup?
    @State private var selectedShelf: ShelfSheetItem?
    @State private var showCastSheet = false
    @State private var showSettingsSheet = false
    @State private var showArchivesSheet = false
    @State private var heroIndex = 0
    @State private var searchText = ""
    @State private var activeFilter: HomeQuickFilter = .all
    @State private var hideFloatingHeader = false
    @State private var pullDownOffset: CGFloat = 0
    @State private var scrolledDownOffset: CGFloat = 0
    @State private var isSearchMode = false
    @State private var hasTypedInSearch = false
    @State private var refreshToastMessage: String? = nil
    @State private var isPullRefreshing = false
    @State private var didTriggerPullHaptic = false
    @FocusState private var isSearchFocused: Bool

    private func exitSearchMode() {
        withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
            searchText = ""
            hasTypedInSearch = false
            isSearchFocused = false
            isSearchMode = false
            playback.isHomeSearchActive = false
        }
    }

    private let impactHaptic = UIImpactFeedbackGenerator(style: .light)
    private let selectionHaptic = UISelectionFeedbackGenerator()
    private let heroTimer = Timer.publish(every: 6.5, on: .main, in: .common).autoconnect()

    private let gridColumns = [
        GridItem(.adaptive(minimum: 108, maximum: 148), spacing: 14)
    ]

    private var searchResults: [CatalogEntry] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return [] }
        let sourceCatalog = settings.includeArchivesInSearch ? repo.groupedAllCatalog : repo.groupedMainCatalog
        let allowBroadMetadata = q.count >= 3

        let scored: [(entry: CatalogEntry, score: Int)] = sourceCatalog.compactMap { entry in
            let titleLower = entry.displayTitle.lowercased()
            let words = titleLower.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
            let rep = entry.representative

            var score = 0
            if titleLower.hasPrefix(q) {
                score = 100
            } else if words.contains(where: { $0.hasPrefix(q) }) {
                score = 80
            } else if titleLower.contains(q) {
                score = 60
            } else if case .series(let s) = entry,
                      s.allEpisodesSorted.contains(where: { $0.title.lowercased().contains(q) }) {
                score = 45
            } else if allowBroadMetadata {
                if rep.meta.cast.lowercased().contains(q) || rep.meta.year.lowercased().contains(q) {
                    score = 32
                } else if entry.category.lowercased().contains(q) {
                    score = 26
                } else if rep.meta.genres.lowercased().contains(q) || (rep.rawFilename ?? "").lowercased().contains(q) {
                    score = 16
                }
            }
            guard score > 0 else { return nil }
            return (entry, score)
        }

        // Sort strictly by relevance score first, then Main Library priority, then alphabetical
        let prioritized = scored.sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            let lMain = lhs.entry.representative.albumId == KinoSettings.albumIdMain
            let rMain = rhs.entry.representative.albumId == KinoSettings.albumIdMain
            if lMain != rMain { return lMain }
            if lhs.entry.isSeries != rhs.entry.isSeries { return lhs.entry.isSeries }
            return lhs.entry.displayTitle.localizedCaseInsensitiveCompare(rhs.entry.displayTitle) == .orderedAscending
        }

        var seen = Set<String>()
        var unique: [CatalogEntry] = []
        for item in prioritized {
            let entry = item.entry
            let normTitle = MovieTitleFormatter.searchQueryName(entry.displayTitle).lowercased()
            let key = "\(entry.isSeries ? "s" : "m")_\(normTitle)_\(entry.representative.meta.year)"
            if seen.insert(key).inserted {
                unique.append(entry)
            }
        }
        return unique
    }

    private var filteredEntries: [CatalogEntry] {
        switch activeFilter {
        case .all:
            return repo.groupedMainCatalog
        case .movies:
            return repo.groupedMainCatalog.filter { !$0.isSeries }
        case .series:
            return repo.groupedMainCatalog.filter { $0.isSeries }
        case .bollywood:
            let base = settings.showArchivesTab ? repo.groupedAllCatalog : repo.groupedMainCatalog
            return base.filter { $0.category.localizedCaseInsensitiveContains("bollywood") }
        case .hollywood:
            let base = settings.showArchivesTab ? repo.groupedAllCatalog : repo.groupedMainCatalog
            return base.filter { $0.category.localizedCaseInsensitiveContains("hollywood") }
        case .anime:
            let base = settings.showArchivesTab ? repo.groupedAllCatalog : repo.groupedMainCatalog
            return base.filter {
                $0.category.localizedCaseInsensitiveContains("anime") ||
                $0.representative.meta.genres.localizedCaseInsensitiveContains("anime") ||
                $0.representative.meta.genres.localizedCaseInsensitiveContains("animation")
            }
        case .south:
            let base = settings.showArchivesTab ? repo.groupedAllCatalog : repo.groupedMainCatalog
            return base.filter { $0.category.localizedCaseInsensitiveContains("south") }
        }
    }

    var body: some View {
        NavigationStack {
            GeometryReader { homeGeo in
                let screenWidth = max(homeGeo.size.width, 320)
                let trimmedQuery = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
                let isSearching = !trimmedQuery.isEmpty
                let searchActive = isSearchMode || isSearching
                let topSafeInset = max(homeGeo.safeAreaInsets.top, 48)

                ScrollViewReader { scrollProxy in
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: searchActive ? 14 : 18) {
                        if repo.groupedMainCatalog.isEmpty {
                            emptyOrLoadingView
                        } else {
                            if !searchActive {
                                heroCarousel(screenWidth: screenWidth)
                                    .transition(.opacity)
                            }

                            // Single persistent search bar instance: smoothly glides to top on tap with zero focus drop
                            VStack(spacing: 12) {
                                homeSearchBarRow(isSearchActive: searchActive)
                                    .padding(.top, searchActive ? (topSafeInset + 10) : 0)
                                if searchActive && !isSearching && !settings.recentSearches.isEmpty {
                                    recentSearchesRow
                                        .transition(.opacity)
                                }
                                if !searchActive {
                                    quickFilterBar
                                        .transition(.opacity)
                                }
                            }

                            if searchActive {
                                ZStack(alignment: .top) {
                                    // Tapping empty space anywhere below thumbnails smoothly returns to Home
                                    Color.clear
                                        .frame(minHeight: max(homeGeo.size.height - 160, 420))
                                        .contentShape(Rectangle())
                                        .onTapGesture {
                                            exitSearchMode()
                                        }

                                    if isSearching {
                                        inlineSearchResultsSection
                                            .transition(.opacity)
                                            .id("results_\(trimmedQuery.lowercased())")
                                    }
                                }
                                .animation(.easeInOut(duration: 0.22), value: trimmedQuery)
                                .transition(.opacity)
                            } else if activeFilter != .all {
                                filteredGridSection
                                    .transition(.opacity)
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
                    .id("homeTopAnchor")
                    .frame(width: screenWidth, alignment: .leading)
                    .animation(.spring(response: 0.34, dampingFraction: 0.86), value: searchActive)
                .background(
                    KinoHomeScrollObserver { pullDown, scrolledDown in
                        if abs(pullDown - pullDownOffset) > 0.5 {
                            pullDownOffset = pullDown
                        }
                        if abs(scrolledDown - scrolledDownOffset) > 1.0 {
                            scrolledDownOffset = scrolledDown
                        }
                        if pullDown >= 66 && !didTriggerPullHaptic && !isPullRefreshing {
                            didTriggerPullHaptic = true
                            impactHaptic.impactOccurred()
                        } else if pullDown < 12 && didTriggerPullHaptic {
                            didTriggerPullHaptic = false
                        }
                        let shouldHide = searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && scrolledDown > 170
                        if shouldHide != hideFloatingHeader {
                            withAnimation(.easeInOut(duration: 0.22)) {
                                hideFloatingHeader = shouldHide
                            }
                        }
                    }
                    .allowsHitTesting(false)
                )
                .padding(.bottom, 96)
            }
            .coordinateSpace(name: "homeScroll")
            .onChange(of: isSearchFocused) { _, focused in
                if focused && !isSearchMode {
                    withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
                        isSearchMode = true
                        playback.isHomeSearchActive = true
                    }
                    withAnimation(.easeOut(duration: 0.25)) {
                        scrollProxy.scrollTo("homeTopAnchor", anchor: .top)
                    }
                }
            }
            .onChange(of: searchText) { _, newValue in
                if !newValue.isEmpty {
                    hasTypedInSearch = true
                    if !isSearchMode {
                        withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
                            isSearchMode = true
                            playback.isHomeSearchActive = true
                        }
                    }
                } else if hasTypedInSearch {
                    // Clearing / backspacing all text smoothly returns to Home by default
                    exitSearchMode()
                }
            }
            .onPreferenceChange(HomeScrollOffsetKey.self) { minY in
                pullDownOffset = max(0, minY)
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
                      selectedShelf == nil,
                      !showCastSheet,
                      !showSettingsSheet,
                      !showArchivesSheet,
                      !playback.isPresented,
                      !hideFloatingHeader,
                      pullDownOffset <= 2,
                      !isPullRefreshing else { return }
                withAnimation(.easeInOut(duration: 0.55)) {
                    heroIndex = (heroIndex + 1) % heroes.count
                }
            }
            .background(
                Color(red: 0.03, green: 0.035, blue: 0.05)
                    .ignoresSafeArea()
            )
            .ignoresSafeArea(edges: .top)
            .scrollDismissesKeyboard(.interactively)
            .refreshable {
                impactHaptic.impactOccurred()
                withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                    isPullRefreshing = true
                    refreshToastMessage = nil
                }
                let totalCount = await repo.pullToRefreshDatabase()
                impactHaptic.impactOccurred()
                withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                    isPullRefreshing = false
                    refreshToastMessage = "Library refreshed · \(totalCount) titles"
                }
                Task {
                    try? await Task.sleep(nanoseconds: 2_400_000_000)
                    await MainActor.run {
                        withAnimation(.easeOut(duration: 0.25)) {
                            refreshToastMessage = nil
                        }
                    }
                }
            }
            .overlay(alignment: .top) {
                if !searchActive {
                    LinearGradient(
                        stops: [
                            .init(color: Color.black.opacity(0.28), location: 0.0),
                            .init(color: Color.black.opacity(0.10), location: 0.55),
                            .init(color: .clear, location: 1.0)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: topSafeInset + 52)
                    .ignoresSafeArea(edges: .top)
                    .allowsHitTesting(false)
                }
            }
            .overlay(alignment: .top) {
                ZStack {
                    if isPullRefreshing {
                        HStack(spacing: 8) {
                            ProgressView()
                                .tint(.white)
                                .scaleEffect(0.82)
                            Text("Refreshing library…")
                                .font(.system(size: 12.5, weight: .semibold, design: .rounded))
                                .foregroundStyle(.white)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .frostedCapsule(strokeOpacity: 0.18)
                        .shadow(color: .black.opacity(0.45), radius: 12, y: 4)
                        .transition(.opacity)
                    } else if let msg = refreshToastMessage {
                        HStack(spacing: 7) {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(.white)
                            Text(msg)
                                .font(.system(size: 12.5, weight: .semibold, design: .rounded))
                                .foregroundStyle(.white)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .frostedCapsule(strokeOpacity: 0.18)
                        .shadow(color: .black.opacity(0.45), radius: 12, y: 4)
                        .transition(.opacity)
                    } else if !searchActive && pullDownOffset > 6 {
                        let progress = min(max((pullDownOffset - 6) / 56.0, 0), 1)
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 16, weight: .bold))
                            .foregroundStyle(.white)
                            .rotationEffect(.degrees(Double(pullDownOffset - 6) * 4.2))
                            .frame(width: 40, height: 40)
                            .frostedCircle(strokeOpacity: 0.24)
                            .shadow(color: .black.opacity(0.5), radius: 10, y: 4)
                            .scaleEffect(0.62 + 0.38 * progress)
                            .opacity(Double(progress))
                            .transition(.identity)
                    }
                }
                .padding(.top, 8)
                .allowsHitTesting(false)
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        impactHaptic.impactOccurred()
                        if castManager.isAnyRemoteCasting && playback.currentMovie != nil {
                            playback.expandFromMiniPlayer()
                        } else {
                            showCastSheet = true
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: castManager.isAnyRemoteCasting ? "tv.fill" : "tv.badge.wifi")
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundStyle(.white)
                            if castManager.isAnyRemoteCasting {
                                Text("Casting")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.white)
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(
                            ZStack {
                                Capsule().fill(.ultraThinMaterial)
                                Capsule().fill(Color.white.opacity(castManager.isAnyRemoteCasting ? 0.16 : 0.04))
                            }
                        )
                        .overlay(
                            Capsule()
                                .strokeBorder(Color.white.opacity(castManager.isAnyRemoteCasting ? 0.28 : 0.12), lineWidth: 0.6)
                        )
                    }
                    .opacity((hideFloatingHeader || isSearchMode) ? 0 : 1)
                    .allowsHitTesting(!hideFloatingHeader && !isSearchMode)
                }

                ToolbarItem(placement: .topBarTrailing) {
                    HStack(spacing: 8) {
                        if settings.showArchivesTab {
                            Button {
                                impactHaptic.impactOccurred()
                                showArchivesSheet = true
                            } label: {
                                Image(systemName: "archivebox.fill")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .frame(width: 34, height: 34)
                                    .frostedCircle(strokeOpacity: 0.12)
                            }
                        }

                        Button {
                            impactHaptic.impactOccurred()
                            showSettingsSheet = true
                        } label: {
                            Image(systemName: "gearshape.fill")
                                .font(.system(size: 14.5, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 34, height: 34)
                                .frostedCircle(strokeOpacity: 0.12)
                        }
                    }
                    .opacity((hideFloatingHeader || isSearchMode) ? 0 : 1)
                    .allowsHitTesting(!hideFloatingHeader && !isSearchMode)
                }
            }
            .toolbarBackground(.hidden, for: .navigationBar)
            .fullScreenCover(item: $selectedEntry) { entry in
                Group {
                    switch entry {
                    case .movie(let m):
                        MovieDetailView(movie: m)
                    case .series(let s):
                        SeriesDetailView(series: s)
                    }
                }
                .fontDesign(.rounded)
                .kinoBlurBleedDismiss(showGrabber: false)
            }
            .fullScreenCover(item: $selectedFranchise) { franchise in
                FranchiseDetailSheet(franchise: franchise) { movie in
                    selectedFranchise = nil
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                        selectedEntry = .movie(movie)
                    }
                }
                .fontDesign(.rounded)
                .kinoBlurBleedDismiss(showGrabber: false)
            }
            .fullScreenCover(item: $selectedShelf) { shelf in
                ShelfGridSheet(title: shelf.title, entries: shelf.entries) { entry in
                    selectedShelf = nil
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                        selectedEntry = entry
                    }
                }
                .fontDesign(.rounded)
                .kinoBlurBleedDismiss(showGrabber: false)
            }
            .sheet(isPresented: $showCastSheet) {
                CastSheetView()
                    .fontDesign(.rounded)
            }
            .fullScreenCover(isPresented: $showSettingsSheet) {
                SettingsView()
                    .fontDesign(.rounded)
                    .kinoBlurBleedDismiss(showGrabber: false)
            }
            .fullScreenCover(isPresented: $showArchivesSheet) {
                Vault4KView()
                    .fontDesign(.rounded)
                    .kinoBlurBleedDismiss(showGrabber: false)
            }
            }
            }
        }
    }

    // MARK: - Clean Full-Width Matte Frosted Search Bar (No Surprise Me Button)

    private func homeSearchBarRow(isSearchActive: Bool) -> some View {
        HStack(spacing: 10) {
            HStack(spacing: 9) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.55))

                TextField("Search movies, series, cast…", text: $searchText)
                    .font(.system(size: 14.5, weight: .medium, design: .rounded))
                    .foregroundStyle(.white)
                    .tint(.white)
                    .submitLabel(.search)
                    .autocorrectionDisabled()
                    .focused($isSearchFocused)
                    .onSubmit {
                        settings.addRecentSearch(searchText)
                    }

                if !searchText.isEmpty {
                    Button {
                        exitSearchMode()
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
            .frostedCapsule(strokeOpacity: isSearchActive ? 0.18 : 0.12)

            if isSearchActive {
                Button("Cancel") {
                    exitSearchMode()
                }
                .font(.system(size: 14.5, weight: .semibold, design: .rounded))
                .foregroundStyle(.white.opacity(0.88))
                .buttonStyle(.plain)
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .padding(.horizontal, 18)
    }

    // MARK: - Recent Searches Chips

    private var recentSearchesRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(settings.recentSearches, id: \.self) { term in
                    Button {
                        searchText = term
                        isSearchFocused = false
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "clock.arrow.circlepath")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.white.opacity(0.55))
                            Text(term)
                                .font(.system(size: 12.5, weight: .medium, design: .rounded))
                                .foregroundStyle(.white.opacity(0.85))
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6.5)
                        .frostedCapsule(strokeOpacity: 0.10)
                    }
                    .buttonStyle(.plain)
                }

                Button {
                    withAnimation(.easeOut(duration: 0.18)) {
                        settings.clearRecentSearches()
                    }
                } label: {
                    Text("Clear")
                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white.opacity(0.45))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 18)
        }
        .transition(.opacity.combined(with: .move(edge: .top)))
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
                            settings.addRecentSearch(searchText)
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

    // MARK: - Hero Carousel (Apple TV+ Stretch-Zoom on Pull-Down + Breathing Gap + 6.5s Auto-Slide)

    private func heroCarousel(screenWidth: CGFloat) -> some View {
        let heroes = repo.heroEntries
        let baseHeight: CGFloat = 504
        // Extra top bleed (v1.13.4): blur + black gradient now extend 240pt ABOVE the
        // visible top border (was 140), so the poster edge dissolves well
        // outside the window instead of showing a border line inside the blur.
        let bleedAbove: CGFloat = 240
        // Downward compensation ~= extra bleed/gradient height added above:
        // sharp poster content shifts down so heads stay clear of the blur
        // that now starts just below the Dynamic Island.
        let posterTopOffset: CGFloat = 80
        let totalSlideHeight = baseHeight + bleedAbove

        return VStack(spacing: 0) {
            TabView(selection: $heroIndex) {
                ForEach(Array(heroes.enumerated()), id: \.element.id) { idx, entry in
                    let movie = entry.representative
                    ZStack(alignment: .bottom) {
                        ZStack(alignment: .top) {
                            // 1. Sharp hero poster, offset down by posterTopOffset so
                            // faces/heads sit below the blur zone and stay crystal clear.
                            KinoCachedImage(
                                urlString: movie.displayPosterUrl,
                                fallbackUrlString: movie.displayBackdropUrl
                            )
                            .frame(width: screenWidth, height: baseHeight, alignment: .top)
                            .clipped()
                            .mask(
                                LinearGradient(
                                    stops: [
                                        .init(color: .clear, location: 0.0),
                                        .init(color: .white.opacity(0.30), location: 0.07),
                                        .init(color: .white.opacity(0.88), location: 0.17),
                                        .init(color: .white, location: 0.23),
                                        .init(color: .white, location: 1.0)
                                    ],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )
                            .padding(.top, bleedAbove + posterTopOffset)

                            // 2. Stage-1 progressive blur: starts just below the
                            // Dynamic Island bottom (~55pt on screen) and strengthens upward;
                            // v1.13.5: whole blur zone shifted UP, ending at island bottom.
                            KinoCachedImage(
                                urlString: movie.displayPosterUrl,
                                fallbackUrlString: movie.displayBackdropUrl
                            )
                            .frame(width: screenWidth + 120, height: baseHeight + 120, alignment: .top)
                            .blur(radius: 20, opaque: true)
                            .frame(width: screenWidth, height: 170, alignment: .top)
                            .clipped()
                            .mask(
                                LinearGradient(
                                    stops: [
                                        .init(color: .clear, location: 0.0),
                                        .init(color: .white.opacity(0.75), location: 0.30),
                                        .init(color: .white.opacity(0.95), location: 0.62),
                                        .init(color: .white.opacity(0.70), location: 0.85),
                                        .init(color: .white.opacity(0.25), location: 0.95),
                                        .init(color: .clear, location: 1.0)
                                    ],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )
                            .padding(.top, bleedAbove - 115)
                            .allowsHitTesting(false)

                            // 3. Stage-2 HEAVY blur bleed: one tall layer from 240pt
                            // above the top border down to the Dynamic Island bottom only,
                            // fully opaque through the border so no edge/line shows.
                            KinoCachedImage(
                                urlString: movie.displayPosterUrl,
                                fallbackUrlString: movie.displayBackdropUrl
                            )
                            .frame(width: screenWidth + 160, height: baseHeight + 220, alignment: .top)
                            .blur(radius: 46, opaque: true)
                            .frame(width: screenWidth, height: 295, alignment: .top)
                            .clipped()
                            .mask(
                                LinearGradient(
                                    stops: [
                                        .init(color: .clear, location: 0.0),
                                        .init(color: .white.opacity(0.45), location: 0.28),
                                        .init(color: .white.opacity(0.90), location: 0.52),
                                        .init(color: .white, location: 0.68),
                                        .init(color: .white, location: 0.82),
                                        .init(color: .white.opacity(0.45), location: 0.94),
                                        .init(color: .clear, location: 1.0)
                                    ],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )
                            .allowsHitTesting(false)

                            // 4. Long smooth fade-to-black gradient over the whole
                            // bleed: near-black beyond the top border, easing to
                            // clear at the Dynamic Island bottom (v1.13.5).
                            LinearGradient(
                                stops: [
                                    .init(color: .black.opacity(0.96), location: 0.0),
                                    .init(color: .black.opacity(0.82), location: 0.45),
                                    .init(color: .black.opacity(0.58), location: 0.68),
                                    .init(color: .black.opacity(0.34), location: 0.82),
                                    .init(color: .black.opacity(0.14), location: 0.93),
                                    .init(color: .clear, location: 1.0)
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                            .frame(width: screenWidth, height: 295)
                            .allowsHitTesting(false)
                        }
                        .frame(width: screenWidth, height: totalSlideHeight, alignment: .top)

                        // Bottom readability fade ONLY (zero top scrim inside TabView so y = 0 has NO horizontal line!)
                        LinearGradient(
                            stops: [
                                .init(color: .clear, location: 0.0),
                                .init(color: .clear, location: 0.56),
                                .init(color: Color(red: 0.03, green: 0.035, blue: 0.05).opacity(0.55), location: 0.76),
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
                        .frame(width: screenWidth)
                        .padding(.bottom, 4)
                    }
                    .frame(width: screenWidth, height: totalSlideHeight)
                    .clipped()
                    .tag(idx)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .frame(height: totalSlideHeight)
            .padding(.top, -bleedAbove)

            if heroes.count > 1 {
                HStack(spacing: 7) {
                    ForEach(0..<heroes.count, id: \.self) { idx in
                        Circle()
                            .fill(idx == heroIndex ? Color.white : Color.white.opacity(0.32))
                            .frame(width: 6.5, height: 6.5)
                            .animation(.easeInOut(duration: 0.2), value: heroIndex)
                    }
                }
                .padding(.top, 14)
                .padding(.bottom, 0)
            }
        }
    }

    // MARK: - Home Shelves (with "See All" Full Grid Sheet)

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
                                    impactHaptic.impactOccurred()
                                    playback.play(movie: movie)
                                } label: {
                                    UpNextCardView(movie: movie, progress: prog)
                                        .contentShape(Rectangle())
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
            categoryShelf(title: "Recently Watched", entries: watched.prefix(24).map { .movie($0) })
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
        categoryShelf(title: "Recently Added", entries: Array(repo.groupedMainCatalog.prefix(30)))
    }

    private func categoryShelf(title: String, entries: [CatalogEntry]) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            Button {
                selectedShelf = ShelfSheetItem(title: title, entries: entries)
            } label: {
                HStack(alignment: .center, spacing: 6) {
                    Text(title)
                        .font(.system(size: 19, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.white.opacity(0.42))
                    Spacer()
                    Text("See All")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.45))
                }
                .padding(.horizontal, 18)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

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

    @ViewBuilder
    private var emptyOrLoadingView: some View {
        if repo.isLoadingMain {
            HomeSkeletonLoadingView()
        } else {
            VStack(spacing: 16) {
                Spacer(minLength: 200)
                if let err = repo.errorMessage {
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
                    Button("Sync Cinemon Library") {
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
}

// MARK: - Apple TV+ Shimmer Skeleton Loading View

struct HomeSkeletonLoadingView: View {
    @State private var shimmerPhase: CGFloat = -1.0

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            // Hero Skeleton
            shimmerRect(cornerRadius: 0)
                .frame(height: 460)
                .frame(maxWidth: .infinity)

            // Search Bar Skeleton
            shimmerRect(cornerRadius: 22)
                .frame(height: 44)
                .padding(.horizontal, 18)

            // Filter Pills Skeleton
            HStack(spacing: 8) {
                ForEach(0..<5, id: \.self) { _ in
                    shimmerRect(cornerRadius: 16)
                        .frame(width: 72, height: 32)
                }
            }
            .padding(.horizontal, 18)

            // 2 Poster Shelf Skeletons
            ForEach(0..<2, id: \.self) { _ in
                VStack(alignment: .leading, spacing: 12) {
                    shimmerRect(cornerRadius: 6)
                        .frame(width: 140, height: 18)
                        .padding(.horizontal, 18)

                    HStack(spacing: 12) {
                        ForEach(0..<4, id: \.self) { _ in
                            VStack(alignment: .leading, spacing: 7) {
                                shimmerRect(cornerRadius: 13)
                                    .frame(width: 120, height: 178)
                                shimmerRect(cornerRadius: 4)
                                    .frame(width: 92, height: 12)
                            }
                        }
                    }
                    .padding(.horizontal, 18)
                }
            }
        }
        .onAppear {
            withAnimation(.linear(duration: 1.35).repeatForever(autoreverses: false)) {
                shimmerPhase = 2.0
            }
        }
    }

    private func shimmerRect(cornerRadius: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(Color.white.opacity(0.06))
            .overlay(
                GeometryReader { geo in
                    LinearGradient(
                        colors: [.clear, Color.white.opacity(0.08), .clear],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                    .frame(width: geo.size.width * 0.65)
                    .offset(x: shimmerPhase * geo.size.width)
                }
                .clipped()
            )
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}

// MARK: - "See All" Shelf Full Grid Sheet with Sort Controls

enum ShelfSortMode: String, CaseIterable, Identifiable {
    case defaultOrder = "Default"
    case topRated = "Top Rated"
    case newest = "Newest"
    case titleAZ = "A–Z"

    var id: String { rawValue }
}

struct ShelfGridSheet: View {
    let title: String
    let entries: [CatalogEntry]
    let onSelect: (CatalogEntry) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var sortMode: ShelfSortMode = .defaultOrder

    private let columns = [
        GridItem(.adaptive(minimum: 110, maximum: 150), spacing: 14)
    ]

    private var sortedEntries: [CatalogEntry] {
        switch sortMode {
        case .defaultOrder:
            return entries
        case .topRated:
            return entries.sorted { $0.representative.meta.rating > $1.representative.meta.rating }
        case .newest:
            return entries.sorted {
                (Int($0.representative.meta.year) ?? 0) > (Int($1.representative.meta.year) ?? 0)
            }
        case .titleAZ:
            return entries.sorted { $0.displayTitle.localizedCaseInsensitiveCompare($1.displayTitle) == .orderedAscending }
        }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                KinoAmbientBackdrop(accent: Color(red: 0.14, green: 0.16, blue: 0.26))
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 16) {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(ShelfSortMode.allCases) { mode in
                                    let active = sortMode == mode
                                    Button {
                                        withAnimation(.snappy(duration: 0.22)) {
                                            sortMode = mode
                                        }
                                    } label: {
                                        Text(mode.rawValue)
                                            .font(.system(size: 13, weight: active ? .bold : .medium, design: .rounded))
                                            .foregroundStyle(active ? .white : .white.opacity(0.65))
                                            .padding(.horizontal, 14)
                                            .padding(.vertical, 7.5)
                                            .background(
                                                ZStack {
                                                    Capsule().fill(.ultraThinMaterial)
                                                    Capsule().fill(Color.white.opacity(active ? 0.18 : 0.03))
                                                }
                                            )
                                            .overlay(
                                                Capsule()
                                                    .strokeBorder(Color.white.opacity(active ? 0.28 : 0.09), lineWidth: active ? 0.75 : 0.5)
                                            )
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.horizontal, 16)
                        }

                        LazyVGrid(columns: columns, spacing: 18) {
                            ForEach(sortedEntries) { entry in
                                Button {
                                    onSelect(entry)
                                } label: {
                                    CatalogCardView(entry: entry, width: 112)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.bottom, 32)
                    }
                    .padding(.top, 8)
                }
            }
            .navigationTitle(title)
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
