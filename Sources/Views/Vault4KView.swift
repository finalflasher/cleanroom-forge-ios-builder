import SwiftUI

struct Vault4KView: View {
    @ObservedObject var repo = KinoRepository.shared
    @State private var selectedEntry: CatalogEntry?

    private let columns = [
        GridItem(.adaptive(minimum: 112, maximum: 150), spacing: 14)
    ]

    var body: some View {
        NavigationStack {
            ZStack {
                KinoAmbientBackdrop(accent: Color(red: 0.14, green: 0.18, blue: 0.30))

                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 20) {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 6) {
                                Image(systemName: "4k.tv.fill")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.white.opacity(0.85))
                                Text("ORIGINAL VAULT")
                                    .font(.caption2.weight(.semibold))
                                    .tracking(1.1)
                                    .foregroundStyle(.white.opacity(0.58))
                            }
                            Text("4K Cinema Vault")
                                .font(.title2.weight(.bold))
                                .foregroundStyle(.white)
                            Text("Isolated high-bitrate 4K library with direct Original stream & TV Cast.")
                                .font(.caption)
                                .foregroundStyle(.white.opacity(0.62))
                        }
                        .padding(18)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .frostedSurface(cornerRadius: 20, strokeOpacity: 0.10)
                        .padding(.horizontal, 16)
                        .padding(.top, 8)

                        if repo.isLoadingVault && repo.groupedVaultCatalog.isEmpty {
                            VStack(spacing: 12) {
                                ProgressView().tint(.white)
                                Text("Syncing 4K Vault…")
                                    .font(.subheadline)
                                    .foregroundStyle(.white.opacity(0.6))
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.top, 80)
                        } else if repo.groupedVaultCatalog.isEmpty {
                            VStack(spacing: 12) {
                                Image(systemName: "4k.tv")
                                    .font(.largeTitle)
                                    .foregroundStyle(.white.opacity(0.4))
                                Text("4K Vault is empty")
                                    .foregroundStyle(.white.opacity(0.6))
                                Button("Sync 4K Vault") {
                                    Task { await repo.refreshVault4K(force: true) }
                                }
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.black)
                                .padding(.horizontal, 20)
                                .padding(.vertical, 10)
                                .background(.white, in: Capsule())
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.top, 80)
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
                        }
                    }
                    .padding(.bottom, 120)
                }
            }
            .navigationTitle("4K Vault")
            .toolbarBackground(.hidden, for: .navigationBar)
            .refreshable {
                await repo.refreshVault4K(force: true)
            }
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
        }
    }
}
