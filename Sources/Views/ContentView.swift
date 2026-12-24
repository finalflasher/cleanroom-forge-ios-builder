import SwiftUI

struct ContentView: View {
    @ObservedObject var repo = KinoRepository.shared
    @ObservedObject var playback = PlaybackEngine.shared
    @ObservedObject var castManager = CastManager.shared

    var body: some View {
        ZStack(alignment: .bottom) {
            TabView {
                HomeView()
                    .tabItem {
                        Label("Home", systemImage: "play.tv.fill")
                    }

                Vault4KView()
                    .tabItem {
                        Label("4K Vault", systemImage: "4k.tv.fill")
                    }

                LibraryView()
                    .tabItem {
                        Label("Library", systemImage: "rectangle.stack.fill")
                    }

                SearchView()
                    .tabItem {
                        Label("Search", systemImage: "magnifyingglass")
                    }

                SettingsView()
                    .tabItem {
                        Label("Settings", systemImage: "gearshape.fill")
                    }
            }
            .tint(.white)

            // Floating Mini Cast Bar when casting in background while browsing library
            if !playback.isPresented, let movie = playback.currentMovie, castManager.isAnyRemoteCasting {
                Button {
                    playback.isPresented = true
                } label: {
                    HStack(spacing: 12) {
                        KinoCachedImage(urlString: movie.displayPosterUrl)
                            .frame(width: 36, height: 50)
                            .clipped()
                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))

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
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(.white.opacity(0.18), lineWidth: 0.6))
                    .shadow(color: .black.opacity(0.5), radius: 14, y: 6)
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 58)
            }
        }
        .preferredColorScheme(.dark)
        .fullScreenCover(isPresented: $playback.isPresented) {
            KinoPlayerView()
        }
        .task {
            await repo.refreshAll(force: repo.mainMovies.isEmpty)
        }
    }
}
