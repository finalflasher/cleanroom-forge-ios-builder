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
        return repo.groupedAllCatalog.filter { entry in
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
            ScrollView(.vertical, showsIndicators: false) {
                if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    VStack(alignment: .leading, spacing: 16) {
                        Text("Browse Categories")
                            .font(.headline)
                            .foregroundStyle(.white.opacity(0.8))
                            .padding(.horizontal, 16)
                            .padding(.top, 8)

                        LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
                            ForEach(MovieCategorizer.subCategories, id: \.self) { cat in
                                let count = repo.entries(forCategory: cat).count
                                Button {
                                    query = cat
                                } label: {
                                    ZStack(alignment: .bottomLeading) {
                                        LinearGradient(
                                            colors: categoryGradient(cat),
                                            startPoint: .topLeading,
                                            endPoint: .bottomTrailing
                                        )
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(cat)
                                                .font(.headline.bold())
                                                .foregroundStyle(.white)
                                            Text("\(count) titles")
                                                .font(.caption)
                                                .foregroundStyle(.white.opacity(0.72))
                                        }
                                        .padding(14)
                                    }
                                    .frame(height: 86)
                                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(.white.opacity(0.14), lineWidth: 0.6))
                                }
                            }
                        }
                        .padding(.horizontal, 16)
                    }
                    .padding(.bottom, 120)
                } else if results.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "magnifyingglass")
                            .font(.largeTitle)
                            .foregroundStyle(.secondary)
                        Text("No matches for \"\(query)\"")
                            .foregroundStyle(.secondary)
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
            .background(Color.black.ignoresSafeArea())
            .navigationTitle("Search")
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Movies, Series, Cast, Year")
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

    private func categoryGradient(_ cat: String) -> [Color] {
        switch cat {
        case MovieCategorizer.catBollywood: return [Color(red: 0.42, green: 0.14, blue: 0.18), Color(red: 0.16, green: 0.06, blue: 0.08)]
        case MovieCategorizer.catHollywood: return [Color(red: 0.12, green: 0.22, blue: 0.42), Color(red: 0.06, green: 0.10, blue: 0.20)]
        case MovieCategorizer.catWebSeries: return [Color(red: 0.24, green: 0.14, blue: 0.40), Color(red: 0.10, green: 0.06, blue: 0.18)]
        case MovieCategorizer.catSouth: return [Color(red: 0.36, green: 0.22, blue: 0.08), Color(red: 0.15, green: 0.09, blue: 0.04)]
        default: return [Color(red: 0.10, green: 0.30, blue: 0.28), Color(red: 0.05, green: 0.14, blue: 0.13)]
        }
    }
}
