import SwiftUI

struct Vault4KView: View {
    @ObservedObject var repo = KinoRepository.shared
    @State private var selectedEntry: CatalogEntry?

    private let columns = [
        GridItem(.adaptive(minimum: 112, maximum: 150), spacing: 14)
    ]

    var body: some View {
        NavigationStack {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 20) {
                    ZStack(alignment: .bottomLeading) {
                        LinearGradient(
                            colors: [Color(red: 0.14, green: 0.16, blue: 0.24), Color.black],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                        .frame(height: 146)
                        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 20, style: .continuous)
                                .strokeBorder(.white.opacity(0.16), lineWidth: 0.8)
                        )

                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 6) {
                                Image(systemName: "4k.tv.fill")
                                    .foregroundStyle(.white)
                                Text("DEDICATED ORIGINAL VAULT")
                                    .font(.caption2.weight(.bold))
                                    .tracking(1.0)
                                    .foregroundStyle(.white.opacity(0.7))
                            }
                            Text("4K Cinema Vault")
                                .font(.title2.bold())
                                .foregroundStyle(.white)
                            Text("Isolated high-bitrate 4K library • Plays Original (=dv) stream first with AirPlay & TV Cast.")
                                .font(.caption)
                                .foregroundStyle(.white.opacity(0.68))
                        }
                        .padding(18)
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 8)

                    if repo.isLoadingVault && repo.groupedVaultCatalog.isEmpty {
                        VStack(spacing: 12) {
                            ProgressView().tint(.white)
                            Text("Syncing 4K Vault…")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 80)
                    } else if repo.groupedVaultCatalog.isEmpty {
                        VStack(spacing: 12) {
                            Image(systemName: "4k.tv")
                                .font(.largeTitle)
                                .foregroundStyle(.secondary)
                            Text("4K Vault is empty")
                                .foregroundStyle(.secondary)
                            Button("Sync 4K Vault") {
                                Task { await repo.refreshVault4K(force: true) }
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.white)
                            .foregroundStyle(.black)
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
            .background(Color.black.ignoresSafeArea())
            .navigationTitle("4K Vault")
            .refreshable {
                await repo.refreshVault4K(force: true)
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
