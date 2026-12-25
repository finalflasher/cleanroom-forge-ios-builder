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
        case .vault: return "4K"
        case .settings: return "Settings"
        }
    }

    var icon: String {
        switch self {
        case .home: return "play.tv.fill"
        case .vault: return "4k.tv.fill"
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
    @ObservedObject var playback = PlaybackEngine.shared
    @ObservedObject var castManager = CastManager.shared

    @State private var activeTab: KinoTab = .home
    @State private var hoveredTabDuringDrag: KinoTab? = nil
    @State private var dragIndex: CGFloat? = nil
    @State private var isDraggingTabBar = false

    private let selectionHaptic = UISelectionFeedbackGenerator()
    private let impactHaptic = UIImpactFeedbackGenerator(style: .light)

    var body: some View {
        ZStack(alignment: .bottom) {
            // Keep all 3 tabs alive in memory so switching tabs never destroys/rebuilds ScrollViews!
            ZStack {
                HomeView()
                    .opacity(activeTab == .home ? 1 : 0)
                    .allowsHitTesting(activeTab == .home)

                Vault4KView()
                    .opacity(activeTab == .vault ? 1 : 0)
                    .allowsHitTesting(activeTab == .vault)

                SettingsView()
                    .opacity(activeTab == .settings ? 1 : 0)
                    .allowsHitTesting(activeTab == .settings)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            VStack(spacing: 10) {
                // YouTube-Style Live Video Mini Player docked right above the 3-tab bar
                if !playback.isPresented,
                   let movie = playback.currentMovie,
                   (playback.isMinimized || castManager.isAnyRemoteCasting) {
                    youtubeMiniPlayerBar(movie: movie)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }

                // 120fps Butter-Smooth Matte Frosted Glass 3-Tab Capsule (Strictly Concentric 5pt Inset)
                frostedSwipeableTabBar
            }
            .padding(.bottom, 6)
            .animation(.spring(response: 0.30, dampingFraction: 0.86), value: playback.isMinimized)
        }
        .preferredColorScheme(.dark)
        .fontDesign(.rounded)
        .fullScreenCover(isPresented: $playback.isPresented) {
            KinoPlayerView()
                .fontDesign(.rounded)
        }
        .task {
            await repo.refreshAll(force: repo.mainMovies.isEmpty)
        }
    }

    private func youtubeMiniPlayerBar(movie: MovieItem) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                // Live 16:9 AVPlayerLayer preview (or poster when casting remotely)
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
                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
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
                            if let q = playback.currentStream?.qualityLabel {
                                Text(q)
                            }
                            if let hdr = playback.hdrBadgeText {
                                Text("· \(hdr)")
                                    .foregroundStyle(.orange)
                            }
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
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(.white.opacity(0.75))
                        .frame(width: 30, height: 30)
                        .background(Color.white.opacity(0.09), in: Circle())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)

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
        let tabs = KinoTab.allCases
        let count = CGFloat(tabs.count)
        let visualSelectedTab = hoveredTabDuringDrag ?? activeTab
        let inset: CGFloat = 5 // Strictly uniform 5pt inset on top, bottom, left, and right (concentric capsule)

        return GeometryReader { geo in
            let innerWidth = max(1, geo.size.width - inset * 2)
            let slotWidth = innerWidth / count
            let currentPos = dragIndex ?? CGFloat(activeTab.rawValue)
            let clampedPos = min(max(currentPos, 0), count - 1)

            ZStack(alignment: .leading) {
                // Concentric inner frosted pill: R_inner = R_outer - 5pt, uniform 5pt margin on all 4 edges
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
                        if let targetTab = KinoTab(rawValue: nearestInt), targetTab != hoveredTabDuringDrag {
                            selectionHaptic.selectionChanged()
                            hoveredTabDuringDrag = targetTab
                        }
                    }
                    .onEnded { value in
                        let rawIdx = (value.location.x - inset) / slotWidth - 0.5
                        let nearestInt = Int(min(max(rawIdx, 0), count - 1).rounded())
                        let finalTab = KinoTab(rawValue: nearestInt) ?? activeTab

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
        .padding(.horizontal, 44)
    }
}
