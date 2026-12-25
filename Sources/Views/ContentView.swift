import SwiftUI
import AVFoundation
import UIKit

enum KinoTab: Int, CaseIterable, Identifiable {
    case home = 0
    case vault = 1
    case settings = 2

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .home: return "Home"
        case .vault: return "Archives"
        case .settings: return "Settings"
        }
    }

    var icon: String {
        switch self {
        case .home: return "play.tv.fill"
        case .vault: return "archivebox.fill"
        case .settings: return "gearshape.fill"
        }
    }
}

struct KinoMiniPlayerVideoView: UIViewRepresentable {
    final class MiniVideoContainer: UIView {
        override static var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }

    func makeUIView(context: Context) -> MiniVideoContainer {
        let view = MiniVideoContainer()
        view.backgroundColor = .black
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

    @State private var activeTab: KinoTab = .home
    @State private var hoveredTabDuringDrag: KinoTab? = nil
    @State private var dragIndex: CGFloat? = nil
    @State private var isDraggingTabBar = false
    @State private var miniPlayerDragX: CGFloat = 0
    @State private var castMovieRequest: MovieItem? = nil

    private let selectionHaptic = UISelectionFeedbackGenerator()
    private let impactHaptic = UIImpactFeedbackGenerator(style: .light)

    private var visibleTabs: [KinoTab] {
        settings.showArchivesTab ? [.home, .vault, .settings] : [.home, .settings]
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            ZStack {
                HomeView()
                    .opacity(activeTab == .home ? 1 : 0)
                    .allowsHitTesting(activeTab == .home)

                if settings.showArchivesTab {
                    Vault4KView()
                        .opacity(activeTab == .vault ? 1 : 0)
                        .allowsHitTesting(activeTab == .vault)
                }

                SettingsView()
                    .opacity(activeTab == .settings ? 1 : 0)
                    .allowsHitTesting(activeTab == .settings)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            VStack(spacing: 10) {
                // YouTube-Style Live Video Mini Player with Horizontal Swipe-to-Dismiss
                if !playback.isPresented,
                   let movie = playback.currentMovie,
                   (playback.isMinimized || castManager.isAnyRemoteCasting) {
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
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }

                // 120fps Matte Frosted Glass Concentric Tab Capsule (2 tabs by default, 3 when Archives enabled)
                frostedSwipeableTabBar
            }
            .padding(.bottom, 6)
            .animation(.spring(response: 0.30, dampingFraction: 0.86), value: playback.isMinimized)
            .animation(.spring(response: 0.28, dampingFraction: 0.86), value: settings.showArchivesTab)
        }
        .preferredColorScheme(.dark)
        .fontDesign(.rounded)
        .onChange(of: settings.showArchivesTab) { _, enabled in
            if !enabled && activeTab == .vault {
                activeTab = .home
            }
        }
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
            await repo.refreshAll(force: repo.mainMovies.isEmpty)
        }
    }

    private func cleanMiniSubtitle(for movie: MovieItem) -> String {
        var parts: [String] = []
        if !movie.meta.year.isEmpty { parts.append(movie.meta.year) }
        if !movie.category.isEmpty { parts.append(movie.category) }
        return parts.isEmpty ? "Kino" : parts.joined(separator: " · ")
    }

    private func youtubeMiniPlayerBar(movie: MovieItem) -> some View {
        // Strictly concentric geometry: Outer R = 16pt, Padding = 8pt -> Inner thumbnail R = 8pt
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                ZStack {
                    if castManager.isAnyRemoteCasting {
                        KinoCachedImage(
                            urlString: movie.displayBackdropUrl,
                            fallbackUrlString: movie.displayPosterUrl
                        )
                    } else {
                        KinoMiniPlayerVideoView()
                    }
                }
                .frame(width: 78, height: 44)
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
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
                                .foregroundStyle(.green)
                            Text(castManager.activeDestinationName)
                                .foregroundStyle(.green)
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
                    Image(systemName: playback.isPlaying ? "pause.fill" : "play.fill")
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
            .padding(8)

            // Thin progress bar along bottom edge
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Rectangle().fill(Color.white.opacity(0.14))
                    Rectangle().fill(Color.white.opacity(0.92))
                        .frame(width: max(0, geo.size.width * CGFloat(playback.progressFraction)))
                }
            }
            .frame(height: 2.5)
        }
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .frostedSurface(cornerRadius: 16, strokeOpacity: 0.13)
        .shadow(color: .black.opacity(0.50), radius: 16, y: 6)
        .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .onTapGesture {
            impactHaptic.impactOccurred()
            playback.expandFromMiniPlayer()
        }
        .padding(.horizontal, 16)
    }

    private var frostedSwipeableTabBar: some View {
        let tabs = visibleTabs
        let count = CGFloat(tabs.count)
        let activeIdx = CGFloat(tabs.firstIndex(of: activeTab) ?? 0)
        let visualSelectedTab = hoveredTabDuringDrag ?? activeTab
        let inset: CGFloat = 5 // Exact 5pt uniform inset on top, bottom, left, and right

        return GeometryReader { geo in
            let innerWidth = max(1, geo.size.width - inset * 2)
            let slotWidth = innerWidth / count
            let currentPos = dragIndex ?? activeIdx
            let clampedPos = min(max(currentPos, 0), count - 1)

            ZStack(alignment: .leading) {
                // Concentric inner frosted pill: R_outer = 29pt, R_inner = 24pt (R_outer - 5pt)
                Capsule()
                    .fill(Color.white.opacity(isDraggingTabBar ? 0.18 : 0.13))
                    .overlay(
                        Capsule()
                            .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5)
                    )
                    .frame(width: slotWidth, height: max(1, geo.size.height - inset * 2))
                    .offset(x: inset + clampedPos * slotWidth)
                    .transaction { tx in
                        if isDraggingTabBar {
                            tx.animation = nil
                        }
                    }

                HStack(spacing: 0) {
                    ForEach(tabs) { tab in
                        let isSelected = visualSelectedTab == tab
                        Button {
                            guard activeTab != tab else { return }
                            selectionHaptic.selectionChanged()
                            withAnimation(.spring(response: 0.26, dampingFraction: 0.84)) {
                                activeTab = tab
                            }
                        } label: {
                            VStack(spacing: 3) {
                                Image(systemName: tab.icon)
                                    .font(.system(size: 16, weight: isSelected ? .semibold : .regular))
                                    .scaleEffect(isSelected ? 1.05 : 1.0)
                                Text(tab.title)
                                    .font(.system(size: 10.5, weight: isSelected ? .semibold : .medium, design: .rounded))
                            }
                            .foregroundStyle(isSelected ? .white : .white.opacity(0.52))
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, inset)
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .frostedCapsule(strokeOpacity: 0.12)
            .shadow(color: .black.opacity(0.45), radius: 18, y: 8)
            .contentShape(Capsule())
            .highPriorityGesture(
                DragGesture(minimumDistance: 6)
                    .onChanged { value in
                        if !isDraggingTabBar {
                            isDraggingTabBar = true
                            selectionHaptic.prepare()
                        }
                        let rawIdx = (value.location.x - inset) / slotWidth - 0.5
                        let bounded = min(max(rawIdx, 0), count - 1)
                        dragIndex = bounded

                        let nearestInt = Int(bounded.rounded())
                        if nearestInt >= 0, nearestInt < tabs.count {
                            let targetTab = tabs[nearestInt]
                            if targetTab != hoveredTabDuringDrag {
                                selectionHaptic.selectionChanged()
                                hoveredTabDuringDrag = targetTab
                            }
                        }
                    }
                    .onEnded { value in
                        let rawIdx = (value.location.x - inset) / slotWidth - 0.5
                        let nearestInt = Int(min(max(rawIdx, 0), count - 1).rounded())
                        let finalTab = (nearestInt >= 0 && nearestInt < tabs.count) ? tabs[nearestInt] : activeTab

                        withAnimation(.spring(response: 0.26, dampingFraction: 0.84)) {
                            activeTab = finalTab
                            hoveredTabDuringDrag = nil
                            dragIndex = nil
                            isDraggingTabBar = false
                        }
                    }
            )
        }
        .frame(height: 58)
        .padding(.horizontal, tabs.count == 2 ? 84 : 44)
    }
}
