import SwiftUI

struct Vault4KView: View {
    @ObservedObject var repo = KinoRepository.shared
    @State private var selectedEntry: CatalogEntry?
    @Environment(\.dismiss) private var dismiss

    private let columns = [
        GridItem(.adaptive(minimum: 112, maximum: 150), spacing: 14)
    ]

    var body: some View {
        NavigationStack {
            ZStack {
                KinoAmbientBackdrop(accent: Color(red: 0.14, green: 0.18, blue: 0.30))

                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 20) {
                        if repo.isLoadingVault && repo.groupedVaultCatalog.isEmpty {
                            VStack(spacing: 12) {
                                ProgressView().tint(.white)
                                Text("Syncing Archives…")
                                    .font(.subheadline)
                                    .foregroundStyle(.white.opacity(0.6))
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.top, 96)
                        } else if repo.groupedVaultCatalog.isEmpty {
                            VStack(spacing: 12) {
                                Image(systemName: "archivebox")
                                    .font(.largeTitle)
                                    .foregroundStyle(.white.opacity(0.4))
                                Text("Archives is empty")
                                    .foregroundStyle(.white.opacity(0.6))
                                Button("Sync Archives") {
                                    Task { await repo.refreshVault4K(force: true) }
                                }
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 20)
                                .padding(.vertical, 10)
                                .frostedCapsule(strokeOpacity: 0.14)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.top, 96)
                        } else {
                            LazyVGrid(columns: columns, spacing: 18) {
                                ForEach(repo.groupedVaultCatalog) { entry in
                                    Button {
                                        selectedEntry = entry
                                    } label: {
                                        CatalogCardView(entry: entry, width: 114)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.horizontal, 16)
                            .padding(.top, 8)
                        }
                    }
                    .padding(.bottom, 44)
                }
            }
            .navigationTitle("Archives")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 30, height: 30)
                            .frostedCircle(strokeOpacity: 0.14)
                    }
                }
            }
            .toolbarBackground(.hidden, for: .navigationBar)
            .refreshable {
                await repo.refreshVault4K(force: true)
            }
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
}
