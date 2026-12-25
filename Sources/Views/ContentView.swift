import SwiftUI
import UIKit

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
    @State private var dragIndex: CGFloat? = nil
    @State private var isDraggingTabBar = false
    @Namespace private var tabHighlightNS

    private let selectionHaptic = UISelectionFeedbackGenerator()

    var body: some View {
        ZStack(alignment: .bottom) {
            ZStack {
                switch activeTab {
                case .home:
                    HomeView()
                        .transition(.opacity)
                case .vault:
                    Vault4KView()
                        .transition(.opacity)
                case .library:
                    LibraryView()
                        .transition(.opacity)
                case .search:
                    SearchView()
                        .transition(.opacity)
                case .settings:
                    SettingsView()
                        .transition(.opacity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .animation(.easeOut(duration: 0.18), value: activeTab)

            VStack(spacing: 10) {
                // Floating Frosted Glass Mini Cast Bar when casting in background
                if !playback.isPresented, let movie = playback.currentMovie, castManager.isAnyRemoteCasting {
                    Button {
                        playback.isPresented = true
                    } label: {
                        HStack(spacing: 12) {
                            KinoCachedImage(urlString: movie.displayPosterUrl)
                                .frame(width: 34, height: 48)
                                .clipped()
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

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
                        .frostedSurface(cornerRadius: 18, strokeOpacity: 0.11)
                        .shadow(color: .black.opacity(0.45), radius: 14, y: 6)
                    }
                    .padding(.horizontal, 16)
                }

                // Floating Matte Frosted Glass Tab Bar with Interactive Swipe-to-Switch Animation
                frostedSwipeableTabBar
            }
            .padding(.bottom, 6)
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

    private var frostedSwipeableTabBar: some View {
        let tabs = KinoTab.allCases
        let count = CGFloat(tabs.count)

        return GeometryReader { geo in
            let innerWidth = max(1, geo.size.width - 12)
            let slotWidth = innerWidth / count
            let currentPos = dragIndex ?? CGFloat(activeTab.rawValue)
            let clampedPos = min(max(currentPos, 0), count - 1)

            ZStack(alignment: .leading) {
                // Smooth sliding matte frosted glass highlight pill
                Capsule()
                    .fill(Color.white.opacity(isDraggingTabBar ? 0.18 : 0.13))
                    .overlay(
                        Capsule()
                            .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5)
                    )
                    .frame(width: slotWidth - 4, height: geo.size.height - 10)
                    .scaleEffect(isDraggingTabBar ? 1.03 : 1.0)
                    .offset(x: 6 + clampedPos * slotWidth + 2)
                    .animation(
                        isDraggingTabBar
                            ? .interactiveSpring(response: 0.18, dampingFraction: 0.86)
                            : .spring(response: 0.32, dampingFraction: 0.80),
                        value: clampedPos
                    )
                    .animation(.easeOut(duration: 0.16), value: isDraggingTabBar)

                HStack(spacing: 0) {
                    ForEach(tabs) { tab in
                        let isSelected = activeTab == tab
                        Button {
                            guard activeTab != tab else { return }
                            selectionHaptic.selectionChanged()
                            withAnimation(.spring(response: 0.30, dampingFraction: 0.80)) {
                                activeTab = tab
                            }
                        } label: {
                            VStack(spacing: 3) {
                                Image(systemName: tab.icon)
                                    .font(.system(size: 16, weight: isSelected ? .semibold : .regular))
                                    .scaleEffect(isSelected ? 1.06 : 1.0)
                                Text(tab.title)
                                    .font(.system(size: 10, weight: isSelected ? .semibold : .medium, design: .rounded))
                            }
                            .foregroundStyle(isSelected ? .white : .white.opacity(0.52))
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 6)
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
                        let rawIdx = (value.location.x - 6) / slotWidth - 0.5
                        let bounded = min(max(rawIdx, 0), count - 1)
                        dragIndex = bounded

                        let nearestInt = Int(bounded.rounded())
                        if let targetTab = KinoTab(rawValue: nearestInt), targetTab != activeTab {
                            selectionHaptic.selectionChanged()
                            activeTab = targetTab
                        }
                    }
                    .onEnded { value in
                        let rawIdx = (value.location.x - 6) / slotWidth - 0.5
                        let nearestInt = Int(min(max(rawIdx, 0), count - 1).rounded())
                        withAnimation(.spring(response: 0.30, dampingFraction: 0.80)) {
                            if let targetTab = KinoTab(rawValue: nearestInt) {
                                activeTab = targetTab
                            }
                            dragIndex = nil
                            isDraggingTabBar = false
                        }
                    }
            )
        }
        .frame(height: 58)
        .padding(.horizontal, 18)
    }
}
