import SwiftUI
import AVFoundation
import UIKit

struct KinoMiniPlayerVideoView: UIViewRepresentable {
    final class MiniVideoContainer: UIView {
        override static var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }

    func makeUIView(context: Context) -> MiniVideoContainer {
        let view = MiniVideoContainer()
        view.backgroundColor = .clear
        view.isOpaque = false
        view.playerLayer.backgroundColor = UIColor.clear.cgColor
        PlaybackEngine.shared.registerMiniPlayerLayer(view.playerLayer)
        return view
    }

    func updateUIView(_ uiView: MiniVideoContainer, context: Context) {
        PlaybackEngine.shared.registerMiniPlayerLayer(uiView.playerLayer)
    }
}

struct ContentView: View {
    @ObservedObject var repo = KinoRepository.shared
    @ObservedObject var settings = KinoSettings.shared
    @ObservedObject var playback = PlaybackEngine.shared
    @ObservedObject var castManager = CastManager.shared

    @State private var miniPlayerDragX: CGFloat = 0
    @State private var castMovieRequest: MovieItem? = nil
    @State private var showLaunchSplash = true
    @State private var launchMinTimeElapsed = false

    private let impactHaptic = UIImpactFeedbackGenerator(style: .light)

    var body: some View {
        ZStack(alignment: .bottom) {
            HomeView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            // Bottom-Grounded Concentric iPhone-Corner Live Mini Player (hidden during Home search; never floats over keyboard)
            if !playback.isPresented,
               !playback.isHomeSearchActive,
               let movie = playback.currentMovie,
               (playback.isMinimized || castManager.isAnyRemoteCasting) {
                ZStack(alignment: .bottom) {
                    // Solid bottom obsidian edge scrim so background Up Next titles never peek below the pill
                    LinearGradient(
                        stops: [
                            .init(color: .clear, location: 0.0),
                            .init(color: Color.black.opacity(0.78), location: 0.36),
                            .init(color: Color.black, location: 0.72),
                            .init(color: Color.black, location: 1.0)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: 132)
                    .ignoresSafeArea(edges: .bottom)
                    .allowsHitTesting(false)

                    youtubeMiniPlayerBar(movie: movie)
                        .offset(x: miniPlayerDragX)
                        .opacity(max(0.2, 1.0 - Double(abs(miniPlayerDragX)) / 240.0))
                        .gesture(
                            DragGesture(minimumDistance: 12)
                                .onChanged { value in
                                    if abs(value.translation.width) > abs(value.translation.height) {
                                        miniPlayerDragX = value.translation.width
                                    }
                                }
                                .onEnded { value in
                                    if abs(value.translation.width) > 95 || abs(value.predictedEndTranslation.width) > 180 {
                                        impactHaptic.impactOccurred()
                                        let dir: CGFloat = value.translation.width >= 0 ? 420 : -420
                                        withAnimation(.easeOut(duration: 0.2)) {
                                            miniPlayerDragX = dir
                                        }
                                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                                            playback.closePlayer()
                                            miniPlayerDragX = 0
                                        }
                                    } else {
                                        withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                                            miniPlayerDragX = 0
                                        }
                                    }
                                }
                        )
                        .padding(.bottom, 2)
                }
                .ignoresSafeArea(.keyboard, edges: .bottom)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            if showLaunchSplash {
                CinemonLaunchSplashView()
                    .transition(.opacity)
                    .zIndex(999)
            }
        }
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .animation(.spring(response: 0.30, dampingFraction: 0.86), value: playback.isMinimized)
        .animation(.easeInOut(duration: 0.2), value: playback.isHomeSearchActive)
        .preferredColorScheme(.dark)
        .fontDesign(.rounded)
        .onReceive(NotificationCenter.default.publisher(for: .kinoRequestCast)) { notif in
            if let movie = notif.object as? MovieItem {
                castMovieRequest = movie
            }
        }
        .sheet(item: $castMovieRequest) { movie in
            CastSheetView(movieToCast: movie)
                .fontDesign(.rounded)
        }
        .task {
            async let refreshTask: Void = repo.refreshAll(force: repo.mainMovies.isEmpty)
            try? await Task.sleep(nanoseconds: 420_000_000)
            launchMinTimeElapsed = true
            tryDismissLaunchSplash()
            await refreshTask
            tryDismissLaunchSplash(force: true)
        }
        .onChange(of: repo.groupedMainCatalog.count) { _, _ in
            tryDismissLaunchSplash()
        }
        .onChange(of: repo.isLoadingMain) { _, _ in
            tryDismissLaunchSplash()
        }
    }

    private func tryDismissLaunchSplash(force: Bool = false) {
        guard showLaunchSplash else { return }
        let ready = !repo.groupedMainCatalog.isEmpty || (!repo.isLoadingMain && repo.errorMessage != nil) || force
        guard launchMinTimeElapsed && ready else { return }
        withAnimation(.easeOut(duration: 0.34)) {
            showLaunchSplash = false
        }
    }

    private func cleanMiniSubtitle(for movie: MovieItem) -> String {
        var parts: [String] = []
        if !movie.meta.year.isEmpty { parts.append(movie.meta.year) }
        if !movie.category.isEmpty { parts.append(movie.category) }
        return parts.isEmpty ? "Cinemon" : parts.joined(separator: " · ")
    }

    private func youtubeMiniPlayerBar(movie: MovieItem) -> some View {
        // Concentric iPhone display-corner geometry: Outer R = 28pt continuous, Padding = 10pt -> Inner thumbnail R = 18pt
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                ZStack {
                    // Always keep crisp movie artwork underneath so paused/buffering states are never a black box
                    KinoCachedImage(
                        urlString: movie.displayBackdropUrl,
                        fallbackUrlString: movie.displayPosterUrl
                    )
                    if !castManager.isAnyRemoteCasting && playback.isPlaying {
                        KinoMiniPlayerVideoView()
                    }
                }
                .frame(width: 78, height: 46)
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(.white.opacity(0.12), lineWidth: 0.5)
                )

                VStack(alignment: .leading, spacing: 2) {
                    Text(movie.title)
                        .font(.system(size: 13.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white)
                        .lineLimit(1)

                    HStack(spacing: 5) {
                        if castManager.isAnyRemoteCasting {
                            Image(systemName: "tv.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(.white.opacity(0.82))
                            Text(castManager.activeDestinationName.isEmpty ? "TV Display" : castManager.activeDestinationName)
                                .foregroundStyle(.white.opacity(0.82))
                        } else {
                            Text(cleanMiniSubtitle(for: movie))
                        }
                    }
                    .font(.system(size: 11, weight: .medium, design: .rounded))
                    .foregroundStyle(.white.opacity(0.62))
                    .lineLimit(1)
                }

                Spacer(minLength: 4)

                Button {
                    impactHaptic.impactOccurred()
                    playback.togglePlayPause()
                } label: {
                    let isCurrentlyPlaying = castManager.activeCastDevice != nil ? castManager.castIsPlaying : playback.isPlaying
                    Image(systemName: isCurrentlyPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 34)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Button {
                    impactHaptic.impactOccurred()
                    withAnimation(.easeOut(duration: 0.2)) {
                        playback.closePlayer()
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12.5, weight: .bold))
                        .foregroundStyle(.white.opacity(0.75))
                        .frame(width: 30, height: 30)
                        .background(Color.white.opacity(0.09), in: Circle())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 10)
            .padding(.top, 10)
            .padding(.bottom, 7)

            // Subtle inset progress bar respecting the 28pt concentric corners
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.14))
                    Capsule().fill(Color.white.opacity(0.92))
                        .frame(width: max(0, geo.size.width * CGFloat(playback.progressFraction)))
                }
            }
            .frame(height: 2.5)
            .padding(.horizontal, 22)
            .padding(.bottom, 5)
        }
        .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
        .frostedSurface(cornerRadius: 28, strokeOpacity: 0.15)
        .shadow(color: .black.opacity(0.55), radius: 18, y: 8)
        .contentShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
        .onTapGesture {
            impactHaptic.impactOccurred()
            playback.expandFromMiniPlayer()
        }
        .padding(.horizontal, 12)
    }
}

// MARK: - Seamless Apple-Style OLED Launch & Loading Screen

private struct CinemonLaunchSplashView: View {
    var body: some View {
        ZStack {
            Color.black
                .ignoresSafeArea()

            VStack(spacing: 22) {
                Image("LaunchLogo")
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(width: 92, height: 92)
                    .shadow(color: .white.opacity(0.08), radius: 18, y: 4)

                VStack(spacing: 12) {
                    Text("Cinemon")
                        .font(.system(size: 20, weight: .semibold, design: .rounded))
                        .tracking(0.4)
                        .foregroundStyle(.white.opacity(0.92))

                    ProgressView()
                        .progressViewStyle(.circular)
                        .tint(.white.opacity(0.75))
                        .scaleEffect(0.92)
                }
            }
        }
        .allowsHitTesting(true)
    }
}
