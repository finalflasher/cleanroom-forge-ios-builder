import SwiftUI
import AVFoundation
import MediaPlayer
import UIKit

struct KinoPlayerSurfaceView: UIViewRepresentable {
    final class PlayerContainerView: UIView {
        override static var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }

    func makeUIView(context: Context) -> PlayerContainerView {
        let view = PlayerContainerView()
        view.backgroundColor = .black
        PlaybackEngine.shared.registerPhonePlayerLayer(view.playerLayer)
        return view
    }

    func updateUIView(_ uiView: PlayerContainerView, context: Context) {
        PlaybackEngine.shared.registerPhonePlayerLayer(uiView.playerLayer)
        PlaybackEngine.shared.updateLayerGravity()
    }
}

/// Hidden MPVolumeView bridge for smooth iOS system volume control via right-side vertical swipe.
struct SystemVolumeController: UIViewRepresentable {
    @Binding var volume: Float
    @Binding var triggerUpdate: Int

    func makeUIView(context: Context) -> MPVolumeView {
        let v = MPVolumeView(frame: CGRect(x: -1000, y: -1000, width: 1, height: 1))
        v.showsVolumeSlider = true
        v.alpha = 0.001
        return v
    }

    func updateUIView(_ uiView: MPVolumeView, context: Context) {
        guard triggerUpdate > 0 else { return }
        if let slider = uiView.subviews.compactMap({ $0 as? UISlider }).first {
            if abs(slider.value - volume) > 0.005 {
                slider.value = volume
            }
        }
    }
}

struct KinoPlayerView: View {
    @ObservedObject var playback = PlaybackEngine.shared
    @ObservedObject var castManager = CastManager.shared
    @ObservedObject var settings = KinoSettings.shared

    @State private var showControls = true
    @State private var hideControlsTask: Task<Void, Never>?
    @State private var showCastSheet = false
    @State private var showToolsSheet = false
    @State private var showSubtitlesSheet = false
    @State private var isScrubbing = false
    @State private var scrubValue: Double = 0
    @State private var zoomScale: CGFloat = 1.0
    @State private var lastZoomScale: CGFloat = 1.0

    // Screen Lock
    @State private var isScreenLocked = false
    @State private var showUnlockPill = false

    // Kino Gesture HUDs (Brightness / Volume / Horizontal Scrub / Double-Tap Seek)
    private enum ActiveGestureAxis { case none, brightness, volume, horizontalScrub }
    @State private var gestureAxis: ActiveGestureAxis = .none
    @State private var gestureStartBrightness: CGFloat = UIScreen.main.brightness
    @State private var gestureStartVolume: Float = AVAudioSession.sharedInstance().outputVolume
    @State private var gestureStartTime: Double = 0
    @State private var currentBrightness: CGFloat = UIScreen.main.brightness
    @State private var currentVolume: Float = AVAudioSession.sharedInstance().outputVolume
    @State private var volumeUpdateTick: Int = 0
    @State private var hudVisibleType: ActiveGestureAxis = .none
    @State private var hudHideTask: Task<Void, Never>?
    @State private var horizontalPreviewTime: Double = 0
    @State private var horizontalDeltaSec: Double = 0
    @State private var doubleTapFeedback: String? = nil
    @State private var doubleTapIsForward: Bool = true

    private var isCastingMode: Bool {
        castManager.activeCastDevice != nil || castManager.isAirPlayActive || playback.isExternalDisplayActive
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            // Hidden system volume slider bridge
            SystemVolumeController(volume: $currentVolume, triggerUpdate: $volumeUpdateTick)
                .frame(width: 1, height: 1)
                .opacity(0.001)
                .allowsHitTesting(false)

            if isCastingMode {
                castRemoteView
            } else {
                GeometryReader { geo in
                    ZStack {
                        // Video Surface
                        KinoPlayerSurfaceView()
                            .scaleEffect(zoomScale)
                            .ignoresSafeArea()

                        // Gesture Layer (Brightness Left, Volume Right, Horizontal Scrub, Double-Tap ±10s, Pinch Zoom)
                        Color.clear
                            .contentShape(Rectangle())
                            .ignoresSafeArea()
                            .gesture(
                                DragGesture(minimumDistance: 12)
                                    .onChanged { value in
                                        guard !isScreenLocked else { return }
                                        handleDragChanged(value, in: geo.size)
                                    }
                                    .onEnded { value in
                                        guard !isScreenLocked else { return }
                                        handleDragEnded(value)
                                    }
                            )
                            .simultaneousGesture(
                                MagnificationGesture()
                                    .onChanged { val in
                                        guard !isScreenLocked else { return }
                                        zoomScale = min(max(lastZoomScale * val, 1.0), 3.0)
                                    }
                                    .onEnded { _ in
                                        lastZoomScale = zoomScale
                                    }
                            )
                            .onTapGesture(count: 2) { loc in
                                guard !isScreenLocked else { return }
                                let forward = loc.x >= geo.size.width / 2
                                playback.seek(by: forward ? 10 : -10)
                                triggerDoubleTapBadge(forward: forward)
                            }
                            .onTapGesture(count: 1) {
                                if isScreenLocked {
                                    withAnimation(.easeInOut(duration: 0.2)) {
                                        showUnlockPill.toggle()
                                    }
                                    if showUnlockPill {
                                        Task {
                                            try? await Task.sleep(nanoseconds: 3_000_000_000)
                                            await MainActor.run {
                                                withAnimation(.easeOut(duration: 0.25)) {
                                                    showUnlockPill = false
                                                }
                                            }
                                        }
                                    }
                                } else {
                                    withAnimation(.easeInOut(duration: 0.2)) {
                                        showControls.toggle()
                                    }
                                    scheduleHideControls()
                                }
                            }

                        // External SRT Subtitle Overlay
                        if !playback.activeSubtitleText.isEmpty {
                            VStack {
                                Spacer()
                                Text(playback.activeSubtitleText)
                                    .font(.system(size: 16, weight: .semibold, design: .rounded))
                                    .foregroundStyle(.white)
                                    .multilineTextAlignment(.center)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 7)
                                    .background(Color.black.opacity(0.68), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                    .padding(.horizontal, 24)
                                    .padding(.bottom, showControls ? 112 : 34)
                            }
                            .allowsHitTesting(false)
                        }

                        // Brightness / Volume / Scrub Gesture HUD
                        gestureHudOverlay

                        // Double-Tap ±10s Feedback Pill
                        if let badge = doubleTapFeedback {
                            HStack {
                                if doubleTapIsForward { Spacer() }
                                Label(badge, systemImage: doubleTapIsForward ? "goforward.10" : "gobackward.10")
                                    .font(.subheadline.weight(.bold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 10)
                                    .frostedCapsule(strokeOpacity: 0.14)
                                    .padding(.horizontal, 44)
                                if !doubleTapIsForward { Spacer() }
                            }
                            .allowsHitTesting(false)
                            .transition(.opacity.combined(with: .scale(scale: 0.92)))
                        }

                        // Skip Intro Floating Pill
                        if playback.showSkipIntro && !isScreenLocked {
                            VStack {
                                Spacer()
                                HStack {
                                    Spacer()
                                    Button {
                                        playback.skipIntro()
                                    } label: {
                                        Label("Skip Intro", systemImage: "forward.end.fill")
                                            .font(.subheadline.weight(.bold))
                                            .foregroundStyle(.black)
                                            .padding(.horizontal, 18)
                                            .padding(.vertical, 10)
                                            .background(.white, in: Capsule())
                                            .shadow(color: .black.opacity(0.45), radius: 12, y: 4)
                                    }
                                    .padding(.trailing, 20)
                                    .padding(.bottom, showControls ? 118 : 36)
                                }
                            }
                            .transition(.move(edge: .trailing).combined(with: .opacity))
                        }

                        // Auto-Next Episode Countdown Card
                        if playback.showNextEpisodeCard, let nextEp = playback.nextEpisodeCandidate, !isScreenLocked {
                            VStack {
                                Spacer()
                                HStack {
                                    Spacer()
                                    VStack(alignment: .leading, spacing: 10) {
                                        HStack {
                                            Text("NEXT EPISODE IN \(playback.nextEpisodeCountdown)s")
                                                .font(.caption2.weight(.bold))
                                                .tracking(0.8)
                                                .foregroundStyle(.white.opacity(0.7))
                                            Spacer()
                                            Button {
                                                playback.dismissNextEpisodeCard()
                                            } label: {
                                                Image(systemName: "xmark")
                                                    .font(.caption.bold())
                                                    .foregroundStyle(.white.opacity(0.75))
                                            }
                                        }

                                        Text(nextEp.title)
                                            .font(.subheadline.weight(.bold))
                                            .foregroundStyle(.white)
                                            .lineLimit(1)

                                        Button {
                                            playback.playNextEpisodeNow()
                                        } label: {
                                            Label("Play Now", systemImage: "play.fill")
                                                .font(.caption.weight(.bold))
                                                .foregroundStyle(.black)
                                                .frame(maxWidth: .infinity)
                                                .padding(.vertical, 8)
                                                .background(.white, in: Capsule())
                                        }
                                    }
                                    .padding(14)
                                    .frame(width: 240)
                                    .frostedSurface(cornerRadius: 18, strokeOpacity: 0.14)
                                    .shadow(color: .black.opacity(0.55), radius: 18, y: 6)
                                    .padding(.trailing, 20)
                                    .padding(.bottom, showControls ? 118 : 36)
                                }
                            }
                            .transition(.move(edge: .trailing).combined(with: .opacity))
                        }

                        // Floating Status Toast (DASH switch, Audio Delay, Sleep Timer, etc.)
                        if let toast = playback.statusToast {
                            VStack {
                                Text(toast)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 7)
                                    .frostedCapsule(strokeOpacity: 0.14)
                                    .padding(.top, 64)
                                Spacer()
                            }
                            .allowsHitTesting(false)
                            .transition(.move(edge: .top).combined(with: .opacity))
                        }

                        // Locked Screen Unlock Pill
                        if isScreenLocked && showUnlockPill {
                            VStack {
                                Spacer()
                                Button {
                                    withAnimation(.easeInOut(duration: 0.2)) {
                                        isScreenLocked = false
                                        showUnlockPill = false
                                        showControls = true
                                    }
                                    scheduleHideControls()
                                } label: {
                                    Label("Tap to Unlock Screen", systemImage: "lock.open.fill")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 18)
                                        .padding(.vertical, 10)
                                        .frostedCapsule(strokeOpacity: 0.16)
                                }
                                .padding(.bottom, 42)
                            }
                            .transition(.opacity)
                        }

                        if !isScreenLocked && (showControls || playback.isResolving || playback.errorMessage != nil) {
                            localOverlayControls
                                .transition(.opacity)
                        }
                    }
                }
            }
        }
        .fontDesign(.rounded)
        .statusBarHidden(!showControls && !isCastingMode)
        .persistentSystemOverlays(.hidden)
        .sheet(isPresented: $showCastSheet) {
            CastSheetView()
                .fontDesign(.rounded)
        }
        .sheet(isPresented: $showToolsSheet) {
            PlayerToolsSheetView()
                .fontDesign(.rounded)
        }
        .sheet(isPresented: $showSubtitlesSheet) {
            PlayerSubtitlesSheetView()
                .fontDesign(.rounded)
        }
        .onAppear {
            currentBrightness = UIScreen.main.brightness
            currentVolume = AVAudioSession.sharedInstance().outputVolume
            scheduleHideControls()
        }
    }

    // MARK: - Gesture Handlers (Brightness Left / Volume Right / Horizontal Scrub)

    private func handleDragChanged(_ value: DragGesture.Value, in size: CGSize) {
        let dx = value.translation.width
        let dy = value.translation.height

        if gestureAxis == .none {
            if abs(dx) > abs(dy) * 1.25 {
                gestureAxis = .horizontalScrub
                gestureStartTime = playback.currentTime
                horizontalPreviewTime = playback.currentTime
                horizontalDeltaSec = 0
            } else {
                let isLeftHalf = value.startLocation.x < size.width / 2
                if isLeftHalf {
                    gestureAxis = .brightness
                    gestureStartBrightness = UIScreen.main.brightness
                } else {
                    gestureAxis = .volume
                    gestureStartVolume = AVAudioSession.sharedInstance().outputVolume
                }
            }
            hudHideTask?.cancel()
            hudVisibleType = gestureAxis
        }

        switch gestureAxis {
        case .brightness:
            let delta = -dy / max(size.height * 0.65, 220)
            let nextVal = min(max(gestureStartBrightness + delta, 0.02), 1.0)
            currentBrightness = nextVal
            UIScreen.main.brightness = nextVal

        case .volume:
            let delta = Float(-dy / max(size.height * 0.65, 220))
            let nextVol = min(max(gestureStartVolume + delta, 0.0), 1.0)
            currentVolume = nextVol
            volumeUpdateTick += 1

        case .horizontalScrub:
            let maxDur = max(playback.duration, 1)
            let secsPerScreen = min(max(maxDur * 0.22, 60), 240)
            let deltaSec = Double(dx / max(size.width, 320)) * secsPerScreen
            horizontalDeltaSec = deltaSec
            horizontalPreviewTime = min(max(gestureStartTime + deltaSec, 0), maxDur)

        case .none:
            break
        }
    }

    private func handleDragEnded(_ value: DragGesture.Value) {
        if gestureAxis == .horizontalScrub {
            playback.seek(to: horizontalPreviewTime)
        }
        gestureAxis = .none
        hudHideTask?.cancel()
        hudHideTask = Task {
            try? await Task.sleep(nanoseconds: 750_000_000)
            if !Task.isCancelled {
                await MainActor.run {
                    withAnimation(.easeOut(duration: 0.22)) {
                        hudVisibleType = .none
                    }
                }
            }
        }
    }

    private func triggerDoubleTapBadge(forward: Bool) {
        doubleTapIsForward = forward
        withAnimation(.easeOut(duration: 0.15)) {
            doubleTapFeedback = forward ? "+10s" : "-10s"
        }
        Task {
            try? await Task.sleep(nanoseconds: 650_000_000)
            await MainActor.run {
                withAnimation(.easeOut(duration: 0.2)) {
                    doubleTapFeedback = nil
                }
            }
        }
    }

    @ViewBuilder
    private var gestureHudOverlay: some View {
        switch hudVisibleType {
        case .brightness:
            HStack {
                verticalFrostedMeter(
                    icon: currentBrightness < 0.35 ? "sun.min.fill" : "sun.max.fill",
                    value: Double(currentBrightness),
                    label: "\(Int(currentBrightness * 100))%"
                )
                .padding(.leading, 26)
                Spacer()
            }
            .allowsHitTesting(false)
            .transition(.opacity)

        case .volume:
            HStack {
                Spacer()
                verticalFrostedMeter(
                    icon: currentVolume <= 0.01 ? "speaker.slash.fill" : (currentVolume < 0.5 ? "speaker.wave.1.fill" : "speaker.wave.3.fill"),
                    value: Double(currentVolume),
                    label: "\(Int(currentVolume * 100))%"
                )
                .padding(.trailing, 26)
            }
            .allowsHitTesting(false)
            .transition(.opacity)

        case .horizontalScrub:
            let sign = horizontalDeltaSec >= 0 ? "+" : "-"
            VStack(spacing: 4) {
                Text(MovieTitleFormatter.formatTimeSeconds(horizontalPreviewTime))
                    .font(.title3.monospacedDigit().bold())
                    .foregroundStyle(.white)
                Text("\(sign)\(MovieTitleFormatter.formatTimeSeconds(abs(horizontalDeltaSec)))")
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.white.opacity(0.75))
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .frostedSurface(cornerRadius: 16, strokeOpacity: 0.14)
            .allowsHitTesting(false)
            .transition(.opacity)

        case .none:
            EmptyView()
        }
    }

    private func verticalFrostedMeter(icon: String, value: Double, label: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.white)

            GeometryReader { geo in
                ZStack(alignment: .bottom) {
                    Capsule().fill(Color.white.opacity(0.22))
                    Capsule().fill(Color.white)
                        .frame(height: max(6, geo.size.height * CGFloat(min(max(value, 0), 1))))
                }
            }
            .frame(width: 6, height: 118)

            Text(label)
                .font(.caption2.monospacedDigit().weight(.bold))
                .foregroundStyle(.white.opacity(0.88))
        }
        .padding(.vertical, 14)
        .padding(.horizontal, 12)
        .frostedSurface(cornerRadius: 20, strokeOpacity: 0.14)
    }

    // MARK: - Local Cinema Overlay Controls (Matte Frosted Glass)

    private var localOverlayControls: some View {
        ZStack {
            LinearGradient(
                stops: [
                    .init(color: .black.opacity(0.62), location: 0.0),
                    .init(color: .clear, location: 0.28),
                    .init(color: .clear, location: 0.72),
                    .init(color: .black.opacity(0.78), location: 1.0)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()
            .allowsHitTesting(false)

            VStack {
                // Top Bar
                HStack(spacing: 8) {
                    Button {
                        playback.closePlayer()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 36, height: 36)
                            .frostedCircle(strokeOpacity: 0.12)
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        Text(playback.currentMovie?.title ?? "Playing")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        HStack(spacing: 6) {
                            if let q = playback.currentStream?.qualityLabel {
                                Text(q)
                            }
                            if playback.audioDelayMs != 0 {
                                Text("· \(playback.audioDelayMs > 0 ? "+" : "")\(playback.audioDelayMs)ms")
                                    .foregroundStyle(.cyan)
                            }
                            if playback.nightModeEnabled {
                                Text("· Night")
                                    .foregroundStyle(.orange)
                            }
                            if playback.sleepTimerOption != .off {
                                Text("· Sleep")
                                    .foregroundStyle(.purple)
                            }
                        }
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.68))
                    }

                    Spacer()

                    Button {
                        showSubtitlesSheet = true
                    } label: {
                        Image(systemName: playback.activeSubtitleLabel == "Off" ? "captions.bubble" : "captions.bubble.fill")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(playback.activeSubtitleLabel == "Off" ? .white : .cyan)
                            .frame(width: 36, height: 36)
                            .frostedCircle(strokeOpacity: 0.12)
                    }

                    Button {
                        showToolsSheet = true
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 36, height: 36)
                            .frostedCircle(strokeOpacity: 0.12)
                    }

                    AirPlayPickerView(tintColor: .white, activeTintColor: .systemBlue)
                        .frame(width: 36, height: 36)
                        .frostedCircle(strokeOpacity: 0.12)

                    Button {
                        showCastSheet = true
                    } label: {
                        Image(systemName: "tv.badge.wifi")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 36, height: 36)
                            .frostedCircle(strokeOpacity: 0.12)
                    }

                    Button {
                        playback.startPiP()
                    } label: {
                        Image(systemName: "pip.enter")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(playback.isPiPPossible ? .white : .white.opacity(0.45))
                            .frame(width: 36, height: 36)
                            .frostedCircle(strokeOpacity: 0.12)
                    }
                    .disabled(!playback.isPiPPossible)

                    Menu {
                        Section("Video Fit") {
                            ForEach(VideoAspectMode.allCases) { mode in
                                Button {
                                    playback.aspectMode = mode
                                    playback.updateLayerGravity()
                                    zoomScale = 1.0
                                    lastZoomScale = 1.0
                                } label: {
                                    Label(mode.rawValue, systemImage: playback.aspectMode == mode ? "checkmark" : "")
                                }
                            }
                        }
                        Section("Quality") {
                            ForEach(StreamQualityPreference.allCases) { q in
                                Button(q.rawValue) {
                                    if let m = playback.currentMovie {
                                        playback.play(movie: m, qualityOverride: q, forceStartPosition: playback.currentTime)
                                    }
                                }
                            }
                        }
                        Section("Speed") {
                            ForEach([Float(0.75), 1.0, 1.25, 1.5, 2.0], id: \.self) { rate in
                                Button {
                                    playback.setRate(rate)
                                } label: {
                                    Label("\(String(format: "%.2gx", rate))", systemImage: playback.playbackRate == rate ? "checkmark" : "")
                                }
                            }
                        }
                        Section("Actions") {
                            Button {
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    isScreenLocked = true
                                    showControls = false
                                    showUnlockPill = false
                                }
                            } label: {
                                Label("Lock Screen", systemImage: "lock.fill")
                            }
                            if let m = playback.currentMovie {
                                Button {
                                    settings.addBookmark(mediaKey: m.mediaKey, positionSec: playback.currentTime)
                                    playback.showToast("Bookmarked at \(MovieTitleFormatter.formatTimeSeconds(playback.currentTime))")
                                } label: {
                                    Label("Bookmark Scene", systemImage: "bookmark.fill")
                                }
                            }
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 36, height: 36)
                            .frostedCircle(strokeOpacity: 0.12)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)

                Spacer()

                if playback.isResolving {
                    VStack(spacing: 12) {
                        ProgressView()
                            .tint(.white)
                            .scaleEffect(1.25)
                        Text("Loading stream…")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.white.opacity(0.85))
                    }
                    .padding(.horizontal, 24)
                    .padding(.vertical, 18)
                    .frostedSurface(cornerRadius: 18, strokeOpacity: 0.10)
                } else if let err = playback.errorMessage {
                    VStack(spacing: 12) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.title)
                            .foregroundStyle(.yellow)
                        Text(err)
                            .font(.subheadline)
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.center)
                        Button("Retry") {
                            if let m = playback.currentMovie { playback.play(movie: m) }
                        }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 24)
                        .padding(.vertical, 9)
                        .background(.white, in: Capsule())
                    }
                    .padding(22)
                    .frostedSurface(cornerRadius: 20, strokeOpacity: 0.10)
                    .padding(.horizontal, 28)
                } else {
                    HStack(spacing: 40) {
                        Button {
                            playback.seek(by: -10)
                            scheduleHideControls()
                        } label: {
                            Image(systemName: "gobackward.10")
                                .font(.system(size: 26, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 56, height: 56)
                                .frostedCircle(strokeOpacity: 0.12)
                        }

                        Button {
                            playback.togglePlayPause()
                            scheduleHideControls()
                        } label: {
                            ZStack {
                                if playback.isBuffering {
                                    ProgressView().tint(.white)
                                } else {
                                    Image(systemName: playback.isPlaying ? "pause.fill" : "play.fill")
                                        .font(.system(size: 30, weight: .bold))
                                        .foregroundStyle(.white)
                                }
                            }
                            .frame(width: 72, height: 72)
                            .frostedCircle(strokeOpacity: 0.14)
                        }

                        Button {
                            playback.seek(by: 10)
                            scheduleHideControls()
                        } label: {
                            Image(systemName: "goforward.10")
                                .font(.system(size: 26, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 56, height: 56)
                                .frostedCircle(strokeOpacity: 0.12)
                        }
                    }
                }

                Spacer()

                scrubberBar
                    .padding(.horizontal, 20)
                    .padding(.bottom, 22)
            }
        }
    }

    // MARK: - Cast Remote Mode UI (Matte Frosted Glass)

    private var castRemoteView: some View {
        ZStack {
            if let poster = playback.currentMovie?.displayBackdropUrl {
                KinoCachedImage(urlString: poster)
                    .ignoresSafeArea()
                    .blur(radius: 44)
                    .overlay(Color.black.opacity(0.64).ignoresSafeArea())
            }

            VStack(spacing: 22) {
                HStack {
                    Button {
                        playback.closePlayer()
                    } label: {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 38, height: 38)
                            .frostedCircle(strokeOpacity: 0.12)
                    }

                    Spacer()

                    Button {
                        showCastSheet = true
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "tv.fill")
                                .foregroundStyle(.green)
                            Text(castManager.activeDestinationName.isEmpty ? "External Display" : castManager.activeDestinationName)
                                .font(.caption.weight(.bold))
                                .foregroundStyle(.white)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .frostedCapsule(strokeOpacity: 0.12)
                    }

                    Spacer()

                    AirPlayPickerView(tintColor: .white, activeTintColor: .systemBlue)
                        .frame(width: 38, height: 38)
                        .frostedCircle(strokeOpacity: 0.12)
                }
                .padding(.horizontal, 20)
                .padding(.top, 16)

                Spacer()

                if let movie = playback.currentMovie {
                    KinoCachedImage(urlString: movie.displayPosterUrl)
                        .frame(width: 186, height: 274)
                        .clipped()
                        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(.white.opacity(0.14), lineWidth: 0.6))
                        .shadow(color: .black.opacity(0.55), radius: 22, y: 12)

                    VStack(spacing: 6) {
                        Text(movie.title)
                            .font(.title3.bold())
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.center)
                            .lineLimit(2)

                        HStack(spacing: 6) {
                            Image(systemName: "lock.shield.fill")
                                .foregroundStyle(.green)
                            Text("Lock-Screen Safe · Keeps playing with screen off")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.white.opacity(0.82))
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .frostedCapsule(strokeOpacity: 0.10)
                    }
                    .padding(.horizontal, 24)
                }

                scrubberBar
                    .padding(.horizontal, 24)

                HStack(spacing: 40) {
                    Button { playback.seek(by: -10) } label: {
                        Image(systemName: "gobackward.10")
                            .font(.system(size: 25, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 54, height: 54)
                            .frostedCircle(strokeOpacity: 0.12)
                    }

                    Button { playback.togglePlayPause() } label: {
                        Image(systemName: playback.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 30, weight: .bold))
                            .foregroundStyle(.black)
                            .frame(width: 70, height: 70)
                            .background(.white, in: Circle())
                    }

                    Button { playback.seek(by: 10) } label: {
                        Image(systemName: "goforward.10")
                            .font(.system(size: 25, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 54, height: 54)
                            .frostedCircle(strokeOpacity: 0.12)
                    }
                }

                if castManager.activeCastDevice?.kind == .chromecast {
                    HStack(spacing: 12) {
                        Image(systemName: "speaker.fill")
                            .foregroundStyle(.white.opacity(0.7))
                        Slider(
                            value: Binding(
                                get: { Double(castManager.castVolume) },
                                set: { castManager.setVolume(Float($0)) }
                            ),
                            in: 0...1
                        )
                        .tint(.white)
                        Image(systemName: "speaker.wave.3.fill")
                            .foregroundStyle(.white.opacity(0.7))
                    }
                    .padding(.horizontal, 36)
                }

                if castManager.activeCastDevice != nil {
                    Button("Stop Casting & Play on iPhone") {
                        playback.stopCastingAndResumeLocal()
                    }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                    .frostedCapsule(strokeOpacity: 0.12)
                }

                Spacer()
            }
        }
    }

    private var scrubberBar: some View {
        VStack(spacing: 6) {
            let maxDur = max(playback.duration, 1)
            Slider(
                value: Binding(
                    get: { isScrubbing ? scrubValue : min(playback.currentTime, maxDur) },
                    set: { newVal in
                        isScrubbing = true
                        scrubValue = newVal
                    }
                ),
                in: 0...maxDur,
                onEditingChanged: { editing in
                    if !editing {
                        playback.seek(to: scrubValue)
                        isScrubbing = false
                        scheduleHideControls()
                    }
                }
            )
            .tint(.white)

            HStack {
                Text(MovieTitleFormatter.formatTimeSeconds(isScrubbing ? scrubValue : playback.currentTime))
                Spacer()
                if !playback.estimatedEndTimeText.isEmpty {
                    Text(playback.estimatedEndTimeText)
                        .foregroundStyle(.white.opacity(0.88))
                }
                Spacer()
                Text("-\(MovieTitleFormatter.formatTimeSeconds(max(0, maxDur - (isScrubbing ? scrubValue : playback.currentTime))))")
            }
            .font(.caption.monospacedDigit().weight(.medium))
            .foregroundStyle(.white.opacity(0.75))
        }
    }

    private func scheduleHideControls() {
        hideControlsTask?.cancel()
        hideControlsTask = Task {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            if !Task.isCancelled && playback.isPlaying && !isScrubbing {
                await MainActor.run {
                    withAnimation(.easeOut(duration: 0.25)) {
                        showControls = false
                    }
                }
            }
        }
    }
}

// MARK: - Player Audio, Sleep Timer & Bookmarks Frosted Sheet

struct PlayerToolsSheetView: View {
    @ObservedObject var playback = PlaybackEngine.shared
    @ObservedObject var settings = KinoSettings.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ZStack {
                KinoAmbientBackdrop(accent: Color(red: 0.14, green: 0.18, blue: 0.28))

                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 18) {
                        // Audio Delay (±50ms)
                        VStack(alignment: .leading, spacing: 12) {
                            HStack {
                                Label("Audio Delay", systemImage: "waveform.path.ecg")
                                    .font(.subheadline.weight(.bold))
                                    .foregroundStyle(.white)
                                Spacer()
                                let sign = playback.audioDelayMs > 0 ? "+" : ""
                                Text("\(sign)\(playback.audioDelayMs) ms")
                                    .font(.subheadline.monospacedDigit().weight(.bold))
                                    .foregroundStyle(playback.audioDelayMs == 0 ? .white.opacity(0.6) : .cyan)
                            }

                            HStack(spacing: 10) {
                                delayStepButton("-50 ms") { playback.adjustAudioDelay(by: -50) }
                                delayStepButton("Reset") { playback.setAudioDelay(0) }
                                delayStepButton("+50 ms") { playback.adjustAudioDelay(by: 50) }
                            }
                        }
                        .padding(16)
                        .frostedSurface(cornerRadius: 18, strokeOpacity: 0.10)

                        // Night Mode (Dialogue Boost)
                        HStack(spacing: 12) {
                            Image(systemName: "moon.stars.fill")
                                .font(.title3)
                                .foregroundStyle(.orange)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Night Mode (Dialogue Boost)")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.white)
                                Text("Boosts voices & softens loud explosions")
                                    .font(.caption)
                                    .foregroundStyle(.white.opacity(0.58))
                            }
                            Spacer()
                            Toggle("", isOn: Binding(
                                get: { playback.nightModeEnabled },
                                set: { _ in playback.toggleNightMode() }
                            ))
                            .labelsHidden()
                            .tint(.orange)
                        }
                        .padding(16)
                        .frostedSurface(cornerRadius: 18, strokeOpacity: 0.10)

                        // Sleep Timer
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Label("Sleep Timer", systemImage: "timer")
                                    .font(.subheadline.weight(.bold))
                                    .foregroundStyle(.white)
                                Spacer()
                                if playback.sleepTimerRemainingSec > 0 {
                                    Text(MovieTitleFormatter.formatTimeSeconds(Double(playback.sleepTimerRemainingSec)))
                                        .font(.caption.monospacedDigit().bold())
                                        .foregroundStyle(.purple)
                                }
                            }

                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 8) {
                                    ForEach(SleepTimerOption.allCases) { opt in
                                        let active = playback.sleepTimerOption == opt
                                        Button {
                                            playback.setSleepTimer(opt)
                                        } label: {
                                            Text(opt.label)
                                                .font(.caption.weight(.semibold))
                                                .foregroundStyle(active ? .black : .white)
                                                .padding(.horizontal, 13)
                                                .padding(.vertical, 8)
                                                .background(active ? Color.white : Color.white.opacity(0.10), in: Capsule())
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }
                        }
                        .padding(16)
                        .frostedSurface(cornerRadius: 18, strokeOpacity: 0.10)

                        // Scene Bookmarks
                        if let movie = playback.currentMovie {
                            let bookmarks = settings.bookmarks(for: movie.mediaKey)
                            VStack(alignment: .leading, spacing: 12) {
                                HStack {
                                    Label("Scene Bookmarks", systemImage: "bookmark.fill")
                                        .font(.subheadline.weight(.bold))
                                        .foregroundStyle(.white)
                                    Spacer()
                                    Button {
                                        settings.addBookmark(mediaKey: movie.mediaKey, positionSec: playback.currentTime)
                                    } label: {
                                        Label("Save Now", systemImage: "plus")
                                            .font(.caption.weight(.bold))
                                            .foregroundStyle(.black)
                                            .padding(.horizontal, 11)
                                            .padding(.vertical, 6)
                                            .background(.white, in: Capsule())
                                    }
                                }

                                if bookmarks.isEmpty {
                                    Text("No bookmarks saved for this title yet.")
                                        .font(.caption)
                                        .foregroundStyle(.white.opacity(0.5))
                                } else {
                                    ForEach(bookmarks) { bm in
                                        HStack {
                                            Button {
                                                playback.seek(to: bm.positionSec)
                                                dismiss()
                                            } label: {
                                                HStack(spacing: 10) {
                                                    Text(MovieTitleFormatter.formatTimeSeconds(bm.positionSec))
                                                        .font(.caption.monospacedDigit().bold())
                                                        .foregroundStyle(.cyan)
                                                    Text(bm.label)
                                                        .font(.subheadline.weight(.medium))
                                                        .foregroundStyle(.white)
                                                }
                                            }
                                            Spacer()
                                            Button {
                                                settings.removeBookmark(mediaKey: movie.mediaKey, id: bm.id)
                                            } label: {
                                                Image(systemName: "trash")
                                                    .font(.caption)
                                                    .foregroundStyle(.red.opacity(0.85))
                                            }
                                        }
                                        .padding(.vertical, 4)
                                    }
                                }
                            }
                            .padding(16)
                            .frostedSurface(cornerRadius: 18, strokeOpacity: 0.10)
                        }
                    }
                    .padding(16)
                }
            }
            .navigationTitle("Audio & Tools")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .preferredColorScheme(.dark)
    }

    private func delayStepButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(.bold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .background(Color.white.opacity(0.11), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Subtitles Picker Sheet (Embedded + OpenSubtitles)

struct PlayerSubtitlesSheetView: View {
    @ObservedObject var playback = PlaybackEngine.shared
    @ObservedObject var settings = KinoSettings.shared
    @Environment(\.dismiss) private var dismiss

    @State private var onlineResults: [SubtitleTrackOption] = []
    @State private var isSearching = false
    @State private var isLoadingTrack = false

    var body: some View {
        NavigationStack {
            ZStack {
                KinoAmbientBackdrop(accent: Color(red: 0.14, green: 0.18, blue: 0.28))

                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 16) {
                        Button {
                            playback.disableSubtitles()
                            dismiss()
                        } label: {
                            HStack {
                                Text("Off")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.white)
                                Spacer()
                                if playback.activeSubtitleLabel == "Off" {
                                    Image(systemName: "checkmark").foregroundStyle(.cyan)
                                }
                            }
                            .padding(14)
                            .frostedSurface(cornerRadius: 14, strokeOpacity: 0.10)
                        }

                        if !playback.embeddedSubtitleNames.isEmpty {
                            Text("EMBEDDED TRACKS")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(.white.opacity(0.45))
                                .padding(.leading, 6)

                            VStack(spacing: 0) {
                                ForEach(Array(playback.embeddedSubtitleNames.enumerated()), id: \.offset) { idx, name in
                                    Button {
                                        playback.selectEmbeddedSubtitle(index: idx)
                                        dismiss()
                                    } label: {
                                        HStack {
                                            Text(name)
                                                .font(.subheadline.weight(.medium))
                                                .foregroundStyle(.white)
                                            Spacer()
                                            if playback.selectedEmbeddedSubtitleIndex == idx {
                                                Image(systemName: "checkmark").foregroundStyle(.cyan)
                                            }
                                        }
                                        .padding(14)
                                    }
                                }
                            }
                            .frostedSurface(cornerRadius: 16, strokeOpacity: 0.10)
                        }

                        HStack {
                            Text("OPENSUBTITLES")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(.white.opacity(0.45))
                            Spacer()
                            if isSearching || isLoadingTrack {
                                ProgressView().tint(.white).scaleEffect(0.8)
                            }
                        }
                        .padding(.horizontal, 6)

                        if onlineResults.isEmpty && !isSearching {
                            Text("No online subtitles found for this title.")
                                .font(.caption)
                                .foregroundStyle(.white.opacity(0.55))
                                .padding(14)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .frostedSurface(cornerRadius: 14, strokeOpacity: 0.08)
                        } else {
                            VStack(spacing: 8) {
                                ForEach(onlineResults) { opt in
                                    Button {
                                        isLoadingTrack = true
                                        Task {
                                            let cues = await SubtitleAndIntroService.shared.fetchCues(for: opt, apiKey: settings.openSubtitlesApiKey)
                                            await MainActor.run {
                                                isLoadingTrack = false
                                                if !cues.isEmpty {
                                                    playback.loadExternalSubtitles(cues: cues, label: opt.language)
                                                    dismiss()
                                                } else {
                                                    playback.showToast("Could not load subtitle file")
                                                }
                                            }
                                        }
                                    } label: {
                                        HStack {
                                            Text(opt.title)
                                                .font(.footnote.weight(.medium))
                                                .foregroundStyle(.white)
                                                .lineLimit(2)
                                                .multilineTextAlignment(.leading)
                                            Spacer()
                                            Image(systemName: "arrow.down.circle")
                                                .foregroundStyle(.white.opacity(0.7))
                                        }
                                        .padding(12)
                                        .frostedSurface(cornerRadius: 14, strokeOpacity: 0.09)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                    .padding(16)
                }
            }
            .navigationTitle("Subtitles")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
            .task {
                guard let movie = playback.currentMovie else { return }
                isSearching = true
                onlineResults = await SubtitleAndIntroService.shared.searchSubtitles(for: movie, apiKey: settings.openSubtitlesApiKey)
                isSearching = false
            }
        }
        .presentationDetents([.medium, .large])
        .preferredColorScheme(.dark)
    }
}
