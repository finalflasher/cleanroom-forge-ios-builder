import SwiftUI

struct LibraryView: View {
    @ObservedObject var repo = KinoRepository.shared
    @State private var selectedCategory = MovieCategorizer.catAll
    @State private var sortMode: LibrarySortMode = .recent
    @State private var selectedEntry: CatalogEntry?

    private let categories = [
        MovieCategorizer.catAll,
        MovieCategorizer.catWebSeries,
        MovieCategorizer.catBollywood,
        MovieCategorizer.catHollywood,
        MovieCategorizer.catSouth,
        MovieCategorizer.catAnimation,
        MovieCategorizer.catWatchlist
    ]

    private let columns = [
        GridItem(.adaptive(minimum: 110, maximum: 150), spacing: 14)
    ]

    private var filteredEntries: [CatalogEntry] {
        let base = repo.entries(forCategory: selectedCategory)
        switch sortMode {
        case .recent:
            return base
        case .az:
            return base.sorted { $0.displayTitle.localizedCaseInsensitiveCompare($1.displayTitle) == .orderedAscending }
        case .year:
            return base.sorted { $0.representative.meta.year > $1.representative.meta.year }
        case .duration:
            return base.sorted { $0.representative.durationMs > $1.representative.durationMs }
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 16) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(categories, id: \.self) { cat in
                                let active = selectedCategory == cat
                                Button {
                                    withAnimation(.snappy(duration: 0.2)) {
                                        selectedCategory = cat
                                    }
                                } label: {
                                    Text(cat)
                                        .font(.subheadline.weight(active ? .bold : .medium))
                                        .foregroundStyle(active ? .black : .white.opacity(0.85))
                                        .padding(.horizontal, 14)
                                        .padding(.vertical, 8)
                                        .background(
                                            active ? AnyShapeStyle(.white) : AnyShapeStyle(.ultraThinMaterial),
                                            in: Capsule()
                                        )
                                        .overlay(
                                            Capsule().strokeBorder(.white.opacity(active ? 0 : 0.14), lineWidth: 0.6)
                                        )
                                }
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 4)
                    }

                    if filteredEntries.isEmpty {
                        VStack(spacing: 10) {
                            Image(systemName: "film.stack")
                                .font(.largeTitle)
                                .foregroundStyle(.secondary)
                            Text("No titles in \(selectedCategory)")
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 100)
                    } else {
                        LazyVGrid(columns: columns, spacing: 18) {
                            ForEach(filteredEntries) { entry in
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
                .padding(.bottom, 120)
            }
            .background(Color.black.ignoresSafeArea())
            .navigationTitle("Library")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Picker("Sort By", selection: $sortMode) {
                            ForEach(LibrarySortMode.allCases) { mode in
                                Text(mode.rawValue).tag(mode)
                            }
                        }
                    } label: {
                        Image(systemName: "arrow.up.arrow.down.circle")
                            .foregroundStyle(.white)
                    }
                }
            }
            .refreshable {
                await repo.refreshMainLibrary(force: true)
            }
            .sheet(item: $selectedEntry) { entry in
                switch entry {
                case .movie(let m):
                    MovieDetailView(movie: m)
                case .series(let s):
                    SeriesDetailView(series: s)
                }
            }
        }
    }
}
