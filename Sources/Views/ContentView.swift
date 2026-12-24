import SwiftUI

enum KinoTab: Int, CaseIterable, Identifiable {
    case home = 0
    case vault = 1
    case library = 2
    case search = 3
    case settings = 4

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .home: return "Home"
        case .vault: return "4K"
        case .library: return "Library"
        case .search: return "Search"
        case .settings: return "Settings"
        }
    }

    var icon: String {
        switch self {
        case .home: return "play.tv.fill"
        case .vault: return "4k.tv.fill"
        case .library: return "rectangle.stack.fill"
        case .search: return "magnifyingglass"
        case .settings: return "gearshape.fill"
        }
    }
}

struct ContentView: View {
    @ObservedObject var repo = KinoRepository.shared
    @ObservedObject var playback = PlaybackEngine.shared
    @ObservedObject var castManager = CastManager.shared
    @State private var activeTab: KinoTab = .home

    var body: some View {
        ZStack(alignment: .bottom) {
            Group {
                switch activeTab {
                case .home: HomeView()
                case .vault: Vault4KView()
                case .library: LibraryView()
                case .search: SearchView()
                case .settings: SettingsView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            VStack(spacing: 10) {
                // Floating Mini Cast Bar when casting in background while browsing
                if !playback.isPresented, let movie = playback.currentMovie, castManager.isAnyRemoteCasting {
                    Button {
                        playback.isPresented = true
                    } label: {
                        HStack(spacing: 12) {
                            KinoCachedImage(urlString: movie.displayPosterUrl)
                                .frame(width: 34, height: 48)
                                .clipped()
                                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))

                            VStack(alignment: .leading, spacing: 2) {
                                Text(movie.title)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                                Label(castManager.activeDestinationName, systemImage: "tv.fill")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.green)
                            }

                            Spacer()

                            Button {
                                playback.togglePlayPause()
                            } label: {
                                Image(systemName: playback.isPlaying ? "pause.fill" : "play.fill")
                                    .font(.title3)
                                    .foregroundStyle(.white)
                                    .padding(8)
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(.white.opacity(0.22), lineWidth: 0.7))
                        .shadow(color: .black.opacity(0.5), radius: 14, y: 6)
                    }
                    .padding(.horizontal, 16)
                }

                // Floating Apple Liquid Glass Tab Bar Pill
                floatingLiquidGlassTabBar
            }
            .padding(.bottom, 6)
        }
        .preferredColorScheme(.dark)
        .fullScreenCover(isPresented: $playback.isPresented) {
            KinoPlayerView()
        }
        .task {
            await repo.refreshAll(force: repo.mainMovies.isEmpty)
        }
    }

    private var floatingLiquidGlassTabBar: some View {
        HStack(spacing: 4) {
            ForEach(KinoTab.allCases) { tab in
                let isSelected = activeTab == tab
                Button {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                        activeTab = tab
                    }
                } label: {
                    VStack(spacing: 3) {
                        Image(systemName: tab.icon)
                            .font(.system(size: 16, weight: isSelected ? .bold : .medium))
                        Text(tab.title)
                            .font(.system(size: 10, weight: isSelected ? .bold : .medium))
                    }
                    .foregroundStyle(isSelected ? .white : .white.opacity(0.55))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .background(
                        Group {
                            if isSelected {
                                Capsule()
                                    .fill(.white.opacity(0.16))
                                    .overlay(Capsule().strokeBorder(.white.opacity(0.24), lineWidth: 0.6))
                            }
                        }
                    )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(
                    LinearGradient(
                        colors: [.white.opacity(0.32), .white.opacity(0.08), .white.opacity(0.2)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 0.8
                )
        )
        .shadow(color: .black.opacity(0.55), radius: 20, y: 10)
        .padding(.horizontal, 16)
    }
}
