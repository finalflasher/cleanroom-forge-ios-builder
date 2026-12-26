import SwiftUI

struct SearchView: View {
    @ObservedObject var repo = KinoRepository.shared
    @State private var query = ""
    @State private var selectedEntry: CatalogEntry?

    private let columns = [
        GridItem(.adaptive(minimum: 110, maximum: 150), spacing: 14)
    ]

    private var results: [CatalogEntry] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return [] }
        let catalog = KinoSettings.shared.includeArchivesInSearch ? repo.groupedAllCatalog : repo.groupedMainCatalog
        return catalog.filter { entry in
            let m = entry.representative
            return entry.displayTitle.localizedCaseInsensitiveContains(q) ||
                (m.rawFilename?.localizedCaseInsensitiveContains(q) ?? false) ||
                m.meta.cast.localizedCaseInsensitiveContains(q) ||
                m.meta.genres.localizedCaseInsensitiveContains(q) ||
                m.meta.year.localizedCaseInsensitiveContains(q) ||
                entry.category.localizedCaseInsensitiveContains(q)
        }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                KinoAmbientBackdrop(accent: Color(red: 0.15, green: 0.16, blue: 0.26))

                ScrollView(.vertical, showsIndicators: false) {
                    if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        VStack(alignment: .leading, spacing: 14) {
                            Text("BROWSE CATEGORIES")
                                .font(.caption2.weight(.semibold))
                                .tracking(0.9)
                                .foregroundStyle(.white.opacity(0.45))
                                .padding(.horizontal, 20)
                                .padding(.top, 8)

                            LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
                                ForEach(MovieCategorizer.subCategories, id: \.self) { cat in
                                    let count = repo.entries(forCategory: cat).count
                                    Button {
                                        query = cat
                                    } label: {
                                        HStack {
                                            VStack(alignment: .leading, spacing: 4) {
                                                Text(cat)
                                                    .font(.subheadline.weight(.bold))
                                                    .foregroundStyle(.white)
                                                Text("\(count) titles")
                                                    .font(.caption)
                                                    .foregroundStyle(.white.opacity(0.55))
                                            }
                                            Spacer()
                                            Image(systemName: categoryIcon(cat))
                                                .font(.system(size: 16, weight: .semibold))
                                                .foregroundStyle(.white.opacity(0.65))
                                        }
                                        .padding(16)
                                        .frame(height: 78)
                                        .frostedSurface(cornerRadius: 16, strokeOpacity: 0.09)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.horizontal, 16)
                        }
                        .padding(.bottom, 120)
                    } else if results.isEmpty {
                        VStack(spacing: 10) {
                            Image(systemName: "magnifyingglass")
                                .font(.largeTitle)
                                .foregroundStyle(.white.opacity(0.4))
                            Text("No matches for \"\(query)\"")
                                .foregroundStyle(.white.opacity(0.6))
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 100)
                    } else {
                        LazyVGrid(columns: columns, spacing: 18) {
                            ForEach(results) { entry in
                                Button {
                                    selectedEntry = entry
                                } label: {
                                    CatalogCardView(entry: entry, width: 112)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(16)
                        .padding(.bottom, 120)
                    }
                }
            }
            .navigationTitle("Search")
            .toolbarBackground(.hidden, for: .navigationBar)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Movies, Series, Cast, Year")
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
        }
    }

    private func categoryIcon(_ cat: String) -> String {
        switch cat {
        case MovieCategorizer.catBollywood: return "sparkles"
        case MovieCategorizer.catHollywood: return "film.fill"
        case MovieCategorizer.catWebSeries: return "rectangle.stack.fill"
        case MovieCategorizer.catSouth: return "flame.fill"
        default: return "wand.and.stars"
        }
    }
}
