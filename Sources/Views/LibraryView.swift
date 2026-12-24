import SwiftUI

struct LibraryView: View {
    @ObservedObject var repo = KinoRepository.shared
    @State private var selectedCategory = MovieCategorizer.catAll
    @State private var sortMode: LibrarySortMode = .recent
    @State private var selectedMovie: MovieItem?

    private let categories = [
        MovieCategorizer.catAll,
        MovieCategorizer.catWatchlist,
        MovieCategorizer.catBollywood,
        MovieCategorizer.catHollywood,
        MovieCategorizer.catWebSeries,
        MovieCategorizer.catSouth,
        MovieCategorizer.catAnimation
    ]

    private let columns = [
        GridItem(.adaptive(minimum: 110, maximum: 150), spacing: 14)
    ]

    private var filteredMovies: [MovieItem] {
        let base = repo.movies(forCategory: selectedCategory)
        switch sortMode {
        case .recent:
            return base
        case .az:
            return base.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
        case .year:
            return base.sorted { ($0.meta.year) > ($1.meta.year) }
        case .duration:
            return base.sorted { $0.durationMs > $1.durationMs }
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 16) {
                    // Apple Liquid Glass Category Filter Pills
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

                    if filteredMovies.isEmpty {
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
                            ForEach(filteredMovies) { movie in
                                Button {
                                    selectedMovie = movie
                                } label: {
                                    PosterCardView(movie: movie, width: 112)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 16)
                    }
                }
                .padding(.bottom, 100)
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
            .sheet(item: $selectedMovie) { movie in
                MovieDetailView(movie: movie)
            }
        }
    }
}
