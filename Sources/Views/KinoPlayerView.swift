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
        view.backgroundColor = .clear
        view.isOpaque = false
        view.playerLayer.backgroundColor = UIColor.clear.cgColor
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

/// Intercepts iPhone hardware Volume Up / Down buttons during Chromecast/DLNA casting
/// and forwards volume deltas directly to the TV while keeping iPhone speaker volume silent/unchanged.
struct CastHardwareVolumeBridge: UIViewRepresentable {
    final class Coordinator: NSObject {
        weak var volumeView: MPVolumeView?
        private var observer: NSKeyValueObservation?
        private var isResetting = false
        private let anchorVolume: Float = 0.5
        private var savedSystemVolume: Float?

        func start(with volumeView: MPVolumeView) {
            self.volumeView = volumeView
            let session = AVAudioSession.sharedInstance()
            try? session.setActive(true)
            savedSystemVolume = session.outputVolume

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                self?.resetSliderToAnchor()
            }

            observer = session.observe(\.outputVolume, options: [.new]) { [weak self] _, change in
                guard let self, !self.isResetting, let newVal = change.newValue else { return }
                let delta = newVal - self.anchorVolume
                guard abs(delta) > 0.005 else { return }
                Task { @MainActor in
                    guard CastManager.shared.activeCastDevice != nil else { return }
                    let target = min(max(CastManager.shared.castVolume + delta, 0.0), 1.0)
                    CastManager.shared.setVolume(target)
                }
                self.resetSliderToAnchor()
            }
        }

        private func resetSliderToAnchor() {
            guard let slider = volumeView?.subviews.compactMap({ $0 as? UISlider }).first else { return }
            isResetting = true
            slider.value = anchorVolume
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                self?.isResetting = false
            }
        }

        func stop() {
            observer?.invalidate()
            observer = nil
            if let saved = savedSystemVolume,
               let slider = volumeView?.subviews.compactMap({ $0 as? UISlider }).first {
                isResetting = true
                slider.value = saved
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> MPVolumeView {
        let v = MPVolumeView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        v.showsVolumeSlider = true
        v.alpha = 0.01
        context.coordinator.start(with: v)
        return v
    }

    func updateUIView(_ uiView: MPVolumeView, context: Context) {}

    static func dismantleUIView(_ uiView: MPVolumeView, coordinator: Coordinator) {
        coordinator.stop()
    }
}

/// Native Apple MPVolumeView styled cleanly in crisp monochrome white that ALSO bridges
/// iPhone hardware Volume Up/Down button presses AND slider drags directly to Samsung/Smart TV
/// UPnP RenderingControl volume + AVPlayer stream volume during AirPlay Video casting.
struct NativeAirPlayVolumeSlider: UIViewRepresentable {
    final class Coordinator: NSObject {
        private var volumeObserver: NSKeyValueObservation?
        private weak var observedSlider: UISlider?
        private var lastForwarded: Float = -1

        func start(container: StyledVolumeContainer) {
            let session = AVAudioSession.sharedInstance()
            try? session.setActive(true)
            lastForwarded = session.outputVolume

            // Observe iPhone hardware Volume Up / Down button presses
            volumeObserver = session.observe(\.outputVolume, options: [.new]) { [weak self] _, change in
                guard let self, let val = change.newValue else { return }
                self.forwardVolume(val)
            }

            attachSliderTarget(in: container)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self, weak container] in
                if let container { self?.attachSliderTarget(in: container) }
            }
        }

        func attachSliderTarget(in container: StyledVolumeContainer) {
            guard let slider = container.volumeView.subviews.compactMap({ $0 as? UISlider }).first else { return }
            if observedSlider !== slider {
                observedSlider?.removeTarget(self, action: #selector(sliderValueChanged(_:)), for: .valueChanged)
                slider.addTarget(self, action: #selector(sliderValueChanged(_:)), for: .valueChanged)
                observedSlider = slider
            }
        }

        @objc private func sliderValueChanged(_ sender: UISlider) {
            forwardVolume(sender.value)
        }

        private func forwardVolume(_ val: Float) {
            guard abs(val - lastForwarded) > 0.004 else { return }
            lastForwarded = val
            Task { @MainActor in
                guard CastManager.shared.isAirPlayActive || PlaybackEngine.shared.isExternalDisplayActive else { return }
                CastManager.shared.setAirPlayAndTvVolume(val)
            }
        }

        func stop() {
            volumeObserver?.invalidate()
            volumeObserver = nil
            observedSlider?.removeTarget(self, action: #selector(sliderValueChanged(_:)), for: .valueChanged)
            observedSlider = nil
        }
    }

    final class StyledVolumeContainer: UIView {
        let volumeView = MPVolumeView(frame: .zero)
        var onSliderAvailable: ((StyledVolumeContainer) -> Void)?
        private weak var styledSlider: UISlider?

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .clear
            volumeView.showsVolumeSlider = true
            volumeView.tintColor = .white
            volumeView.translatesAutoresizingMaskIntoConstraints = false
            addSubview(volumeView)
            NSLayoutConstraint.activate([
                volumeView.leadingAnchor.constraint(equalTo: leadingAnchor),
                volumeView.trailingAnchor.constraint(equalTo: trailingAnchor),
                volumeView.centerYAnchor.constraint(equalTo: centerYAnchor),
                volumeView.heightAnchor.constraint(equalToConstant: 28)
            ])
            applyMonochromeStyle()
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func layoutSubviews() {
            super.layoutSubviews()
            applyMonochromeStyle()
            onSliderAvailable?(self)
        }

        private func applyMonochromeStyle() {
            guard let slider = volumeView.subviews.compactMap({ $0 as? UISlider }).first,
                  styledSlider !== slider else { return }
            styledSlider = slider
            slider.minimumTrackTintColor = .white
            slider.maximumTrackTintColor = UIColor.white.withAlphaComponent(0.24)
            slider.tintColor = .white
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> StyledVolumeContainer {
        let container = StyledVolumeContainer()
        container.onSliderAvailable = { [weak coord = context.coordinator] c in
            coord?.attachSliderTarget(in: c)
        }
        context.coordinator.start(container: container)
        return container
    }

    func updateUIView(_ uiView: StyledVolumeContainer, context: Context) {
        context.coordinator.attachSliderTarget(in: uiView)
    }

    static func dismantleUIView(_ uiView: StyledVolumeContainer, coordinator: Coordinator) {
        coordinator.stop()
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
    @State private var showEpisodesSheet = false
    @State private var showMoreMenu = false
    @State private var showCastMoreMenu = false
    @State private var isScrubbing = false
    @State private var scrubValue: Double = 0
    @State private var zoomScale: CGFloat = 1.0
    @State private var lastZoomScale: CGFloat = 1.0
    @State private var isPinchingZoom = false
    @State private var scrubStartTime: Double = 0
    @State private var lastScrubHapticMinute: Int = -1
    private let selectionHaptic = UISelectionFeedbackGenerator()

    // Screen Lock
    @State private var isScreenLocked = false
    @State private var showUnlockPill = false

    // Swipe-Down Minimize & Long-Press 2x Speed
    @State private var dragDownOffset: CGFloat = 0
    @State private var minimizeStartDy: CGFloat = 0
    @State private var castDragStartDy: CGFloat? = nil
    @State private var isDismissingOut: Bool = false
    @State private var longPressTask: Task<Void, Never>?

    // Kino Gesture HUDs (Brightness / Volume / Horizontal Scrub / Swipe-Down Minimize)
    private enum ActiveGestureAxis { case none, brightness, volume, horizontalScrub, minimizeDown }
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

    private let impactHaptic = UIImpactFeedbackGenerator(style: .light)

    private var isCastingMode: Bool {
        castManager.activeCastDevice != nil || castManager.isAirPlayActive || playback.isExternalDisplayActive
    }

    private var isAnyOverlayOpen: Bool {
        showMoreMenu || showCastSheet || showToolsSheet || showSubtitlesSheet || showEpisodesSheet || isScrubbing
    }

    var body: some View {
        let controlsDragOpacity = max(0.0, 1.0 - Double(min(max(dragDownOffset / 120.0, 0), 1)))
        let blackCanvasOpacity: Double = 1.0

        return ZStack {
            // Static frosted blur during drag (zero GPU kernel churn); smoothly unblurs ONLY on release
            KinoStaticBlurBackdrop(isVisible: !isDismissingOut)
                .ignoresSafeArea()
                .allowsHitTesting(false)

            // Hidden system volume slider bridge (local phone playback only; never mounted during AirPlay/Cast)
            if !isCastingMode {
                SystemVolumeController(volume: $currentVolume, triggerUpdate: $volumeUpdateTick)
                    .frame(width: 1, height: 1)
                    .opacity(0.001)
                    .allowsHitTesting(false)
            }

            if isCastingMode {
                castRemoteView
            } else {
                GeometryReader { geo in
                    let safeInsets = geo.safeAreaInsets
                    let fullWidth = geo.size.width + safeInsets.leading + safeInsets.trailing
                    let fullHeight = geo.size.height + safeInsets.top + safeInsets.bottom

                    ZStack {
                        Color.black
                            .opacity(blackCanvasOpacity)

                        // Video Surface
                        KinoPlayerSurfaceView()
                            .scaleEffect(zoomScale)
                            .ignoresSafeArea()

                        // Gesture Layer (Brightness Left, Volume Right, Swipe-Down Center Minimize, Horizontal Scrub, Double-Tap ±10s, Long-Press 2x, Pinch Zoom)
                        Color.clear
                            .contentShape(Rectangle())
                            .ignoresSafeArea()
                            .gesture(
                                DragGesture(minimumDistance: 12, coordinateSpace: .global)
                                    .onChanged { value in
                                        guard !isScreenLocked else { return }
                                        longPressTask?.cancel()
                                        if playback.isTempFastForwarding { playback.endTemp2xSpeed() }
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
                                        longPressTask?.cancel()
                                        isPinchingZoom = true
                                        zoomScale = min(max(lastZoomScale * val, 1.0), 2.5)
                                    }
                                    .onEnded { _ in
                                        if zoomScale < 1.06 {
                                            withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                                                zoomScale = 1.0
                                            }
                                            lastZoomScale = 1.0
                                        } else {
                                            lastZoomScale = zoomScale
                                        }
                                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.65) {
                                            withAnimation(.easeOut(duration: 0.2)) {
                                                isPinchingZoom = false
                                            }
                                        }
                                    }
                            )
                            .onTapGesture(count: 2) { loc in
                                guard !isScreenLocked else { return }
                                longPressTask?.cancel()
                                let forward = loc.x >= geo.size.width / 2
                                impactHaptic.impactOccurred()
                                playback.seek(by: forward ? 10 : -10)
                                triggerDoubleTapBadge(forward: forward)
                            }
                            .onTapGesture(count: 1) {
                                longPressTask?.cancel()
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
                            .onLongPressGesture(minimumDuration: 0.35, maximumDistance: 25, pressing: { pressing in
                                guard !isScreenLocked else { return }
                                if pressing {
                                    longPressTask?.cancel()
                                    longPressTask = Task {
                                        try? await Task.sleep(nanoseconds: 350_000_000)
                                        if !Task.isCancelled {
                                            await MainActor.run {
                                                if gestureAxis == .none && !isScrubbing {
                                                    impactHaptic.impactOccurred()
                                                    playback.beginTemp2xSpeed()
                                                }
                                            }
                                        }
                                    }
                                } else {
                                    longPressTask?.cancel()
                                    if playback.isTempFastForwarding {
                                        playback.endTemp2xSpeed()
                                    }
                                }
                            }, perform: {})

                        // External SRT Subtitle Overlay (Styled by Subtitle Appearance Controls)
                        if !playback.activeSubtitleText.isEmpty {
                            VStack {
                                Spacer()
                                styledSubtitleView(playback.activeSubtitleText)
                                    .padding(.horizontal, 24)
                                    .padding(.bottom, showControls ? 168 : 34)
                            }
                            .allowsHitTesting(false)
                        }

                        // Live Pinch-to-Zoom Pill
                        if isPinchingZoom {
                            VStack {
                                Text(String(format: "%.2f×", zoomScale))
                                    .font(.system(size: 13, weight: .bold, design: .rounded).monospacedDigit())
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 7)
                                    .frostedCapsule(strokeOpacity: 0.16)
                                    .padding(.top, 56)
                                Spacer()
                            }
                            .allowsHitTesting(false)
                            .transition(.opacity.combined(with: .scale(scale: 0.92)))
                        }

                        // Long-Press 2x Speed Pill
                        if playback.isTempFastForwarding {
                            VStack {
                                HStack(spacing: 6) {
                                    Text("2x")
                                        .font(.system(size: 13, weight: .bold, design: .rounded))
                                    Image(systemName: "forward.fill")
                                        .font(.system(size: 11, weight: .bold))
                                }
                                .foregroundStyle(.white)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 7)
                                .frostedCapsule(strokeOpacity: 0.16)
                                .padding(.top, 56)
                                Spacer()
                            }
                            .allowsHitTesting(false)
                            .transition(.opacity.combined(with: .scale(scale: 0.92)))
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
                                        impactHaptic.impactOccurred()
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
                                    .padding(.bottom, showControls ? 166 : 36)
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
                                            impactHaptic.impactOccurred()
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
                                    .padding(.bottom, showControls ? 166 : 36)
                                }
                            }
                            .transition(.move(edge: .trailing).combined(with: .opacity))
                        }

                        // Floating Status Toast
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
                                    impactHaptic.impactOccurred()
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

                        if !isScreenLocked && (showControls || showMoreMenu || playback.isResolving || playback.errorMessage != nil) {
                            localOverlayControls(safeInsets: safeInsets)
                                .opacity(controlsDragOpacity)
                                .transition(.opacity)
                        }

                        if showMoreMenu && !isScreenLocked {
                            moreMenuOverlay(in: geo.size)
                                .padding(.top, safeInsets.top)
                                .padding(.bottom, safeInsets.bottom)
                                .padding(.leading, safeInsets.leading)
                                .padding(.trailing, safeInsets.trailing)
                                .opacity(controlsDragOpacity)
                                .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .topTrailing)))
                        }
                    }
                    .frame(width: fullWidth, height: fullHeight)
                    .offset(y: dragDownOffset)
                    .ignoresSafeArea()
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
        .sheet(isPresented: $showEpisodesSheet) {
            if let series = playback.currentSeriesGroup {
                PlayerEpisodesSheetView(series: series)
                    .fontDesign(.rounded)
            }
        }
        .onChange(of: showMoreMenu) { _, open in
            if open { hideControlsTask?.cancel() } else { scheduleHideControls() }
        }
        .onChange(of: showCastSheet) { _, open in
            if open { hideControlsTask?.cancel() } else { scheduleHideControls() }
        }
        .onChange(of: showToolsSheet) { _, open in
            if open { hideControlsTask?.cancel() } else { scheduleHideControls() }
        }
        .onChange(of: showSubtitlesSheet) { _, open in
            if open { hideControlsTask?.cancel() } else { scheduleHideControls() }
        }
        .onChange(of: showEpisodesSheet) { _, open in
            if open { hideControlsTask?.cancel() } else { scheduleHideControls() }
        }
        .onAppear {
            dragDownOffset = 0
            currentBrightness = UIScreen.main.brightness
            currentVolume = AVAudioSession.sharedInstance().outputVolume
            scheduleHideControls()
        }
        .onDisappear {
            longPressTask?.cancel()
            playback.endTemp2xSpeed()
        }
    }

    @ViewBuilder
    private func styledSubtitleView(_ text: String) -> some View {
        let base = Text(text)
            .font(.system(size: settings.subtitleTextSize.pointSize, weight: .semibold, design: .rounded))
            .foregroundStyle(.white)
            .multilineTextAlignment(.center)

        switch settings.subtitleBgStyle {
        case .shadow:
            base
                .shadow(color: .black.opacity(0.95), radius: 3, x: 0, y: 1.5)
                .shadow(color: .black.opacity(0.85), radius: 6, x: 0, y: 2)
        case .frosted:
            base
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .frostedSurface(cornerRadius: 10, strokeOpacity: 0.12)
        case .transparent:
            base
                .shadow(color: .black.opacity(0.65), radius: 2, x: 0, y: 1)
        }
    }

    // MARK: - Gesture Handlers (Brightness Left / Volume Right / Center Swipe-Down Minimize / Horizontal Scrub)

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
                let xRatio = value.startLocation.x / max(size.width, 1)
                if xRatio < 0.30 {
                    gestureAxis = .brightness
                    gestureStartBrightness = UIScreen.main.brightness
                } else if xRatio > 0.70 {
                    gestureAxis = .volume
                    gestureStartVolume = AVAudioSession.sharedInstance().outputVolume
                } else if dy > 0 {
                    gestureAxis = .minimizeDown
                    minimizeStartDy = dy
                } else {
                    gestureAxis = .volume
                    gestureStartVolume = AVAudioSession.sharedInstance().outputVolume
                }
            }
            hudHideTask?.cancel()
            if gestureAxis == .minimizeDown {
                hudVisibleType = .none
            } else {
                hudVisibleType = gestureAxis
            }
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

        case .minimizeDown:
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) {
                dragDownOffset = max(0, dy - minimizeStartDy)
            }

        case .none:
            break
        }
    }

    private func handleDragEnded(_ value: DragGesture.Value) {
        if gestureAxis == .horizontalScrub {
            playback.seek(to: horizontalPreviewTime)
        } else if gestureAxis == .minimizeDown {
            if dragDownOffset > 72 || value.predictedEndTranslation.height > 140 {
                impactHaptic.impactOccurred()
                let dropY = max(UIScreen.main.bounds.height + 60, dragDownOffset + 240)
                KinoPlayerWindowManager.shared.skipNextHideAnimation = true
                withAnimation(.easeOut(duration: 0.26)) {
                    isDismissingOut = true
                    dragDownOffset = dropY
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.26) {
                    playback.minimizeToMiniPlayer()
                    var tx = Transaction()
                    tx.disablesAnimations = true
                    withTransaction(tx) {
                        isDismissingOut = false
                        dragDownOffset = 0
                    }
                }
            } else {
                withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                    dragDownOffset = 0
                }
            }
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

        case .none, .minimizeDown:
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

    // MARK: - Clean Apple TV+ Cinema Overlay Controls (Matte Frosted Glass)

    private func localOverlayControls(safeInsets: EdgeInsets) -> some View {
        ZStack {
            LinearGradient(
                stops: [
                    .init(color: .black.opacity(0.68), location: 0.0),
                    .init(color: .clear, location: 0.28),
                    .init(color: .clear, location: 0.68),
                    .init(color: .black.opacity(0.82), location: 1.0)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()
            .allowsHitTesting(false)

            VStack(spacing: 0) {
                // Clean, Uncluttered Top Bar: Minimize + Full Readable Movie Title + 2 Right Buttons (Cast + More)
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 12) {
                        Button {
                            impactHaptic.impactOccurred()
                            playback.minimizeToMiniPlayer()
                        } label: {
                            Image(systemName: "chevron.down")
                                .font(.system(size: 15, weight: .bold))
                                .foregroundStyle(.white)
                                .frame(width: 38, height: 38)
                                .frostedCircle(strokeOpacity: 0.13)
                        }

                        VStack(alignment: .leading, spacing: 3) {
                            Text(playback.currentMovie?.title ?? "Playing")
                                .font(.system(size: 16.5, weight: .bold, design: .rounded))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)

                            HStack(spacing: 6) {

                                if let hdr = playback.hdrBadgeText {
                                    Text(hdr)
                                        .font(.system(size: 9.5, weight: .bold, design: .rounded))
                                        .tracking(0.5)
                                        .foregroundStyle(.white.opacity(0.92))
                                        .padding(.horizontal, 6.5)
                                        .padding(.vertical, 2)
                                        .frostedCapsule(strokeOpacity: 0.24)
                                }
                                if playback.audioDelayMs != 0 {
                                    Text("\(playback.audioDelayMs > 0 ? "+" : "")\(playback.audioDelayMs)ms")
                                        .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                                        .foregroundStyle(.cyan)
                                }
                                if playback.nightModeEnabled {
                                    Image(systemName: "waveform")
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(.white.opacity(0.62))
                                }
                                if playback.sleepTimerOption != .off {
                                    Image(systemName: "timer")
                                        .font(.system(size: 10))
                                        .foregroundStyle(.purple)
                                }
                            }
                            .lineLimit(1)
                        }

                        Spacer(minLength: 8)

                        // Cast Button (Chromecast / DLNA / AirPlay)
                        Button {
                            showCastSheet = true
                        } label: {
                            Image(systemName: "tv.badge.wifi")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 38, height: 38)
                                .frostedCircle(strokeOpacity: 0.13)
                        }

                        // Custom Matte Frosted Glass More Menu (zero landscape clip, zero scroll reset, pauses auto-hide)
                        Button {
                            impactHaptic.impactOccurred()
                            hideControlsTask?.cancel()
                            withAnimation(.spring(response: 0.24, dampingFraction: 0.86)) {
                                showMoreMenu.toggle()
                            }
                        } label: {
                            Image(systemName: showMoreMenu ? "xmark" : "ellipsis")
                                .font(.system(size: 15, weight: .bold))
                                .foregroundStyle(.white)
                                .frame(width: 38, height: 38)
                                .frostedCircle(strokeOpacity: showMoreMenu ? 0.24 : 0.13)
                        }
                        .buttonStyle(.plain)
                    }

                    // Live Stream Info / Buffer Health Pill (when enabled)
                    if settings.showStreamInfo && !playback.streamInfoText.isEmpty {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(playback.isBuffering ? Color.orange : Color.green)
                                .frame(width: 6, height: 6)
                            Text(playback.streamInfoText)
                                .font(.system(size: 11, weight: .semibold, design: .rounded))
                                .foregroundStyle(.white.opacity(0.86))
                        }
                        .padding(.horizontal, 11)
                        .padding(.vertical, 5)
                        .frostedCapsule(strokeOpacity: 0.12)
                        .padding(.leading, 50)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)

                Spacer()

                // Bottom Sleek Scrubber + Evenly Spaced Matte Frosted Action Bar
                VStack(spacing: 14) {
                    scrubberBar
                        .padding(.horizontal, 20)

                    bottomActionDock
                        .padding(.horizontal, 18)
                }
                .padding(.bottom, 16)
            }
            .padding(.top, safeInsets.top)
            .padding(.bottom, safeInsets.bottom)
            .padding(.leading, safeInsets.leading)
            .padding(.trailing, safeInsets.trailing)

            // Dead-Center Transport Controls (anchored strictly to full-screen geometric center in Portrait & Landscape)
            Group {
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
                    HStack(spacing: 42) {
                        Button {
                            impactHaptic.impactOccurred()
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
                            impactHaptic.impactOccurred()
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
                            .frostedCircle(strokeOpacity: 0.15)
                        }

                        Button {
                            impactHaptic.impactOccurred()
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
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            .ignoresSafeArea()
        }
    }

    private var bottomActionDock: some View {
        HStack(spacing: 0) {
            dockButton(
                icon: playback.activeSubtitleLabel == "Off" ? "captions.bubble" : "captions.bubble.fill",
                label: "Subtitles",
                tint: playback.activeSubtitleLabel == "Off" ? .white : .cyan
            ) {
                showSubtitlesSheet = true
            }

            dockButton(
                icon: "waveform",
                label: "Audio",
                tint: (playback.audioDelayMs != 0 || playback.nightModeEnabled) ? .cyan : .white
            ) {
                showToolsSheet = true
            }

            if playback.currentSeriesGroup != nil {
                dockButton(icon: "list.bullet.rectangle", label: "Episodes", tint: .white) {
                    showEpisodesSheet = true
                }
            }

            dockButton(
                icon: "pip.enter",
                label: "PiP",
                tint: playback.isPiPPossible ? .white : .white.opacity(0.4)
            ) {
                playback.startPiP()
            }
            .disabled(!playback.isPiPPossible)

            dockButton(icon: "lock.fill", label: "Lock", tint: .white) {
                impactHaptic.impactOccurred()
                withAnimation(.easeInOut(duration: 0.2)) {
                    isScreenLocked = true
                    showControls = false
                    showUnlockPill = false
                }
            }

            dockButton(icon: "rotate.right", label: "Rotate", tint: .white) {
                impactHaptic.impactOccurred()
                KinoOrientationHelper.togglePlayerOrientation()
                scheduleHideControls()
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 8)
        .frostedCapsule(strokeOpacity: 0.12)
    }

    private func dockButton(icon: String, label: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .semibold))
                Text(label)
                    .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                    .lineLimit(1)
            }
            .foregroundStyle(tint)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Cast Remote Mode UI (Native Apple Music / Apple TV Now Playing Architecture)

    private var castRemoteView: some View {
        GeometryReader { proxy in
            let pageWidth = max(proxy.size.width, 320)
            let pageHeight = max(proxy.size.height, 640)
            let posterHeight = min(max(pageHeight * 0.36, 210), 295)
            let posterWidth = posterHeight * 0.68
            let isRemotePlaying = castManager.activeCastDevice != nil ? castManager.castIsPlaying : playback.isPlaying
            let destLabel = castManager.activeDestinationName.isEmpty ? "AirPlay" : castManager.activeDestinationName

            VStack(spacing: 0) {
                // Hardware volume button bridge for Chromecast/DLNA TV volume control
                if castManager.activeCastDevice != nil {
                    CastHardwareVolumeBridge()
                        .frame(width: 1, height: 1)
                        .opacity(0.001)
                        .allowsHitTesting(false)
                }

                // Native Apple Sheet Grabber (tap or swipe down to minimize to Mini Player; zero top clutter)
                Capsule()
                    .fill(Color.white.opacity(0.32))
                    .frame(width: 38, height: 5)
                    .padding(.top, 10)
                    .padding(.bottom, 18)
                    .contentShape(Rectangle().size(width: 120, height: 34))
                    .onTapGesture {
                        impactHaptic.impactOccurred()
                        playback.minimizeToMiniPlayer()
                    }

                Spacer(minLength: 4)

                // Hero Artwork (Apple TV / Apple Music generous proportions & deep ambient shadow)
                if let movie = playback.currentMovie {
                    KinoCachedImage(urlString: movie.displayPosterUrl, fallbackUrlString: movie.thumbnailUrl)
                        .frame(width: posterWidth, height: posterHeight)
                        .clipped()
                        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 20, style: .continuous)
                                .strokeBorder(.white.opacity(0.14), lineWidth: 0.6)
                        )
                        .shadow(color: .black.opacity(0.55), radius: 28, y: 14)
                }

                Spacer(minLength: 18)

                // Left-Aligned Title & Metadata + Right-Aligned Native Apple `⋯` More Circle
                if let movie = playback.currentMovie {
                    HStack(alignment: .center, spacing: 14) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(movie.title)
                                .font(.system(size: 20, weight: .bold, design: .rounded))
                                .foregroundStyle(.white)
                                .lineLimit(2)

                            HStack(spacing: 5) {
                                if !movie.meta.year.isEmpty {
                                    Text(movie.meta.year)
                                }
                                if !movie.category.isEmpty {
                                    if !movie.meta.year.isEmpty { Text("·") }
                                    Text(movie.category)
                                }
                                if playback.audioDelayMs != 0 {
                                    Text("· \(playback.audioDelayMs > 0 ? "+" : "")\(playback.audioDelayMs)ms")
                                }
                            }
                            .font(.system(size: 14, weight: .medium, design: .rounded))
                            .foregroundStyle(.white.opacity(0.60))
                            .lineLimit(1)
                        }

                        Spacer(minLength: 4)

                        Button {
                            impactHaptic.impactOccurred()
                            withAnimation(.spring(response: 0.26, dampingFraction: 0.86)) {
                                showCastMoreMenu.toggle()
                            }
                        } label: {
                            Image(systemName: "ellipsis")
                                .font(.system(size: 14, weight: .bold))
                                .foregroundStyle(.white.opacity(0.92))
                                .frame(width: 34, height: 34)
                                .frostedCircle(strokeOpacity: 0.14)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 28)
                }

                // Exact-Timestamp Skip Intro Pill on iPhone Remote while Casting / AirPlaying to TV
                if let intro = playback.introInterval,
                   (playback.showSkipIntro || (castManager.activeCastDevice != nil && castManager.castPositionSec >= intro.startSec && castManager.castPositionSec <= intro.endSec)) {
                    HStack {
                        Spacer()
                        Button {
                            impactHaptic.impactOccurred()
                            playback.skipIntro()
                        } label: {
                            HStack(spacing: 7) {
                                Image(systemName: "forward.end.fill")
                                    .font(.system(size: 12, weight: .bold))
                                Text("Skip Intro")
                                    .font(.system(size: 13.5, weight: .semibold, design: .rounded))
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 9)
                            .frostedCapsule(strokeOpacity: 0.22)
                            .shadow(color: .black.opacity(0.45), radius: 12, y: 4)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 28)
                    .padding(.top, 12)
                    .transition(.opacity.combined(with: .scale(scale: 0.94)))
                }

                // Clean Apple Scrubber
                scrubberBar
                    .padding(.horizontal, 28)
                    .padding(.top, 20)

                // Spacious Borderless Apple Transport Controls (Apple Music / Apple TV style)
                HStack(spacing: 48) {
                    Button {
                        impactHaptic.impactOccurred()
                        playback.seek(by: -10)
                    } label: {
                        Image(systemName: "gobackward.10")
                            .font(.system(size: 28, weight: .medium))
                            .foregroundStyle(.white.opacity(0.92))
                            .frame(width: 48, height: 48)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    Button {
                        impactHaptic.impactOccurred()
                        playback.togglePlayPause()
                    } label: {
                        Image(systemName: isRemotePlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 44, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 64, height: 64)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    Button {
                        impactHaptic.impactOccurred()
                        playback.seek(by: 10)
                    } label: {
                        Image(systemName: "goforward.10")
                            .font(.system(size: 28, weight: .medium))
                            .foregroundStyle(.white.opacity(0.92))
                            .frame(width: 48, height: 48)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .padding(.top, 22)

                // Real Native Apple Volume Control (AirPlay 2 MPVolumeView + Chromecast/DLNA Cast v2 Slider)
                HStack(spacing: 12) {
                    Image(systemName: "speaker.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.55))

                    if castManager.activeCastDevice != nil {
                        Slider(
                            value: Binding(
                                get: { Double(castManager.castVolume) },
                                set: { newVal in castManager.setVolume(Float(newVal)) }
                            ),
                            in: 0...1
                        )
                        .tint(.white)
                    } else {
                        NativeAirPlayVolumeSlider()
                            .frame(height: 30)
                    }

                    Image(systemName: "speaker.wave.3.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.55))
                }
                .padding(.horizontal, 28)
                .padding(.top, 22)

                Spacer(minLength: 16)

                // Minimal Apple Music-Style 3-Action Footer (Subtitles · AirPlay/Cast Destination · Play on iPhone)
                HStack(alignment: .center) {
                    Button {
                        impactHaptic.impactOccurred()
                        showSubtitlesSheet = true
                    } label: {
                        Image(systemName: playback.activeSubtitleLabel == "Off" ? "captions.bubble" : "captions.bubble.fill")
                            .font(.system(size: 19, weight: .medium))
                            .foregroundStyle(playback.activeSubtitleLabel == "Off" ? .white.opacity(0.68) : .white)
                            .frame(width: 48, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    Spacer()

                    Button {
                        impactHaptic.impactOccurred()
                        showCastSheet = true
                    } label: {
                        VStack(spacing: 4) {
                            Image(systemName: castManager.activeCastDevice != nil ? "tv.fill" : "airplayvideo")
                                .font(.system(size: 19, weight: .medium))
                                .foregroundStyle(.white)
                            Text(destLabel)
                                .font(.system(size: 11, weight: .semibold, design: .rounded))
                                .foregroundStyle(.white.opacity(0.75))
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    Spacer()

                    Button {
                        impactHaptic.impactOccurred()
                        playback.stopCastingAndResumeLocal()
                    } label: {
                        Image(systemName: "iphone")
                            .font(.system(size: 19, weight: .medium))
                            .foregroundStyle(.white.opacity(0.68))
                            .frame(width: 48, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Play Back on iPhone")
                }
                .padding(.horizontal, 34)
                .padding(.bottom, 16)
            }
            .padding(.top, proxy.safeAreaInsets.top)
            .padding(.bottom, proxy.safeAreaInsets.bottom)
            .frame(width: pageWidth, height: pageHeight + proxy.safeAreaInsets.top + proxy.safeAreaInsets.bottom, alignment: .top)
            .background {
                ZStack {
                    Color(red: 0.04, green: 0.045, blue: 0.06)
                    if let poster = playback.currentMovie?.displayPosterUrl ?? playback.currentMovie?.displayBackdropUrl {
                        KinoCachedImage(urlString: poster)
                            .scaledToFill()
                            .frame(width: pageWidth, height: pageHeight + 160)
                            .clipped()
                            .blur(radius: 75)
                            .opacity(0.42)
                    }
                    LinearGradient(
                        colors: [.black.opacity(0.32), .black.opacity(0.58)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                }
                .ignoresSafeArea()
            }
            .offset(y: dragDownOffset)
            .ignoresSafeArea()
            .simultaneousGesture(
                DragGesture(minimumDistance: 14, coordinateSpace: .global)
                    .onChanged { value in
                        guard !showCastMoreMenu, !isScrubbing else { return }
                        // Allow swipe-down anywhere above the bottom volume slider & footer (top 72% of screen)
                        guard value.startLocation.y < UIScreen.main.bounds.height * 0.72 else { return }
                        if value.translation.height > 0 && abs(value.translation.height) > abs(value.translation.width) * 1.2 {
                            if castDragStartDy == nil {
                                castDragStartDy = value.translation.height
                            }
                            let delta = max(0, value.translation.height - (castDragStartDy ?? 0))
                            var tx = Transaction()
                            tx.disablesAnimations = true
                            withTransaction(tx) {
                                dragDownOffset = delta
                            }
                        }
                    }
                    .onEnded { value in
                        castDragStartDy = nil
                        guard !showCastMoreMenu, dragDownOffset > 0 else { return }
                        if dragDownOffset > 72 || value.predictedEndTranslation.height > 140 {
                            impactHaptic.impactOccurred()
                            let dropY = max(UIScreen.main.bounds.height + 60, dragDownOffset + 240)
                            KinoPlayerWindowManager.shared.skipNextHideAnimation = true
                            withAnimation(.easeOut(duration: 0.26)) {
                                isDismissingOut = true
                                dragDownOffset = dropY
                            }
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.26) {
                                playback.minimizeToMiniPlayer()
                                var tx = Transaction()
                                tx.disablesAnimations = true
                                withTransaction(tx) {
                                    isDismissingOut = false
                                    dragDownOffset = 0
                                }
                            }
                        } else {
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                                dragDownOffset = 0
                            }
                        }
                    }
            )
            .overlay {
                if showCastMoreMenu {
                    castMoreMenuOverlay(pageWidth: pageWidth)
                        .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .center)))
                }
            }
        }
    }

    private func castMoreMenuOverlay(pageWidth: CGFloat) -> some View {
        ZStack {
            Color.black.opacity(0.45)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture {
                    withAnimation(.easeOut(duration: 0.18)) {
                        showCastMoreMenu = false
                    }
                }

            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("Playback Options")
                        .font(.system(size: 15, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                    Spacer()
                    Button {
                        withAnimation(.easeOut(duration: 0.18)) {
                            showCastMoreMenu = false
                        }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.white.opacity(0.8))
                            .frame(width: 26, height: 26)
                            .background(Color.white.opacity(0.10), in: Circle())
                    }
                    .buttonStyle(.plain)
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("SPEED")
                        .font(.system(size: 10, weight: .bold, design: .rounded))
                        .tracking(0.8)
                        .foregroundStyle(.white.opacity(0.48))

                    HStack(spacing: 6) {
                        ForEach([Float(0.75), 1.0, 1.25, 1.5, 2.0], id: \.self) { rate in
                            let active = abs(playback.playbackRate - rate) < 0.01
                            Button {
                                impactHaptic.impactOccurred()
                                playback.setRate(rate)
                            } label: {
                                Text(String(format: "%.2g×", rate))
                                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                                    .foregroundStyle(active ? .black : .white.opacity(0.88))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 8)
                                    .background(Capsule().fill(active ? Color.white : Color.white.opacity(0.09)))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                if playback.isExternalDisplayActive {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("VIDEO FIT")
                            .font(.system(size: 10, weight: .bold, design: .rounded))
                            .tracking(0.8)
                            .foregroundStyle(.white.opacity(0.48))

                        HStack(spacing: 6) {
                            ForEach(VideoAspectMode.allCases) { mode in
                                let active = playback.aspectMode == mode
                                Button {
                                    impactHaptic.impactOccurred()
                                    playback.aspectMode = mode
                                    playback.updateLayerGravity()
                                } label: {
                                    Text(mode == .cropToFit ? "Crop" : mode.rawValue)
                                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                                        .foregroundStyle(active ? .black : .white.opacity(0.88))
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 8)
                                        .background(Capsule().fill(active ? Color.white : Color.white.opacity(0.09)))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }

                VStack(spacing: 8) {
                    Button {
                        impactHaptic.impactOccurred()
                        showCastMoreMenu = false
                        showToolsSheet = true
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "waveform")
                                .font(.system(size: 13.5, weight: .semibold))
                            Text("Audio Sync & Night Mode")
                                .font(.system(size: 13.5, weight: .semibold, design: .rounded))
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.45))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 11)
                        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .buttonStyle(.plain)

                    if playback.currentSeriesGroup != nil {
                        Button {
                            impactHaptic.impactOccurred()
                            showCastMoreMenu = false
                            showEpisodesSheet = true
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "list.bullet.rectangle")
                                    .font(.system(size: 13.5, weight: .semibold))
                                Text("Episodes")
                                    .font(.system(size: 13.5, weight: .semibold, design: .rounded))
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(.white.opacity(0.45))
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 11)
                            .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }

                    Button {
                        impactHaptic.impactOccurred()
                        showCastMoreMenu = false
                        playback.closePlayer()
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 14, weight: .semibold))
                            Text("Stop & Close")
                                .font(.system(size: 14, weight: .bold, design: .rounded))
                        }
                        .foregroundStyle(Color.red.opacity(0.95))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 11)
                        .background(Color.red.opacity(0.15), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(18)
            .frame(width: min(320, pageWidth - 44))
            .frostedSurface(cornerRadius: 24, strokeOpacity: 0.16)
            .shadow(color: .black.opacity(0.55), radius: 26, y: 12)
        }
    }

    // MARK: - Sleek Custom Thin Frosted Scrubber (Apple TV+ Style)

    private var scrubberBar: some View {
        let maxDur = max(playback.duration, 1)
        let displayedTime = isScrubbing ? scrubValue : min(playback.currentTime, maxDur)
        let fraction = CGFloat(min(max(displayedTime / maxDur, 0), 1))

        let scrubDelta = scrubValue - scrubStartTime
        let deltaSign = scrubDelta >= 0 ? "+" : "-"

        return VStack(spacing: 8) {
            GeometryReader { geo in
                let barHeight: CGFloat = isScrubbing ? 7 : 4.5
                let thumbCenterX = max(58, min(geo.size.width - 58, geo.size.width * fraction))

                ZStack(alignment: .leading) {
                    if isScrubbing {
                        HStack(spacing: 6) {
                            Text(MovieTitleFormatter.formatTimeSeconds(scrubValue))
                                .font(.system(size: 12, weight: .bold, design: .rounded).monospacedDigit())
                                .foregroundStyle(.white)
                            Text("\(deltaSign)\(MovieTitleFormatter.formatTimeSeconds(abs(scrubDelta)))")
                                .font(.system(size: 11, weight: .semibold, design: .rounded).monospacedDigit())
                                .foregroundStyle(.white.opacity(0.68))
                        }
                        .padding(.horizontal, 11)
                        .padding(.vertical, 5)
                        .frostedCapsule(strokeOpacity: 0.16)
                        .position(x: thumbCenterX, y: -18)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                    }

                    Capsule()
                        .fill(Color.white.opacity(0.24))
                        .frame(height: barHeight)

                    Capsule()
                        .fill(Color.white)
                        .frame(width: max(barHeight, geo.size.width * fraction), height: barHeight)

                    if isScrubbing {
                        Circle()
                            .fill(.white)
                            .frame(width: 14, height: 14)
                            .shadow(color: .black.opacity(0.45), radius: 4, y: 1)
                            .offset(x: max(0, min(geo.size.width - 14, geo.size.width * fraction - 7)))
                    }
                }
                .frame(maxHeight: .infinity, alignment: .center)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            if !isScrubbing {
                                scrubStartTime = playback.currentTime
                                lastScrubHapticMinute = Int(playback.currentTime / 60.0)
                                selectionHaptic.prepare()
                            }
                            let ratio = min(max(value.location.x / max(geo.size.width, 1), 0), 1)
                            isScrubbing = true
                            scrubValue = Double(ratio) * maxDur
                            let curMin = Int(scrubValue / 60.0)
                            if curMin != lastScrubHapticMinute {
                                lastScrubHapticMinute = curMin
                                selectionHaptic.selectionChanged()
                            }
                            hideControlsTask?.cancel()
                        }
                        .onEnded { value in
                            let ratio = min(max(value.location.x / max(geo.size.width, 1), 0), 1)
                            let target = Double(ratio) * maxDur
                            playback.seek(to: target)
                            isScrubbing = false
                            scheduleHideControls()
                        }
                )
            }
            .frame(height: 24)
            .animation(.easeOut(duration: 0.15), value: isScrubbing)

            HStack {
                Text(MovieTitleFormatter.formatTimeSeconds(displayedTime))
                Spacer()
                if !playback.estimatedEndTimeText.isEmpty {
                    Text(playback.estimatedEndTimeText)
                        .foregroundStyle(.white.opacity(0.86))
                }
                Spacer()
                Text("-\(MovieTitleFormatter.formatTimeSeconds(max(0, maxDur - displayedTime)))")
            }
            .font(.system(size: 11.5, weight: .medium, design: .rounded).monospacedDigit())
            .foregroundStyle(.white.opacity(0.75))
        }
    }

    private func moreMenuOverlay(in size: CGSize) -> some View {
        let isLandscape = size.width > size.height
        let panelWidth: CGFloat = isLandscape ? min(360, size.width - 40) : min(332, size.width - 32)
        let maxPanelHeight = max(210, size.height - (isLandscape ? 28 : 110))

        return ZStack(alignment: isLandscape ? .center : .topTrailing) {
            Color.black.opacity(0.32)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture {
                    withAnimation(.easeOut(duration: 0.18)) {
                        showMoreMenu = false
                    }
                }

            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        Text("Playback Options")
                            .font(.system(size: 14, weight: .bold, design: .rounded))
                            .foregroundStyle(.white)
                        Spacer()
                        Button {
                            withAnimation(.easeOut(duration: 0.18)) {
                                showMoreMenu = false
                            }
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(.white.opacity(0.8))
                                .frame(width: 26, height: 26)
                                .background(Color.white.opacity(0.10), in: Circle())
                        }
                        .buttonStyle(.plain)
                    }

                    // Video Fit
                    VStack(alignment: .leading, spacing: 6) {
                        Text("VIDEO FIT")
                            .font(.system(size: 10, weight: .bold, design: .rounded))
                            .tracking(0.8)
                            .foregroundStyle(.white.opacity(0.48))

                        HStack(spacing: 6) {
                            ForEach(VideoAspectMode.allCases) { mode in
                                let active = playback.aspectMode == mode
                                Button {
                                    impactHaptic.impactOccurred()
                                    playback.aspectMode = mode
                                    playback.updateLayerGravity()
                                    zoomScale = 1.0
                                    lastZoomScale = 1.0
                                } label: {
                                    Text(mode == .cropToFit ? "Crop" : mode.rawValue)
                                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                                        .foregroundStyle(active ? .black : .white.opacity(0.88))
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 7.5)
                                        .background(
                                            Capsule().fill(active ? Color.white : Color.white.opacity(0.08))
                                        )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }

                    // Quality (Clean labels — zero DASH / 4K / (=dv) clutter)
                    VStack(alignment: .leading, spacing: 6) {
                        Text("QUALITY")
                            .font(.system(size: 10, weight: .bold, design: .rounded))
                            .tracking(0.8)
                            .foregroundStyle(.white.opacity(0.48))

                        HStack(spacing: 6) {
                            ForEach(StreamQualityPreference.allCases) { q in
                                let active = settings.preferredQuality == q
                                Button {
                                    impactHaptic.impactOccurred()
                                    settings.preferredQuality = q
                                    if let m = playback.currentMovie {
                                        playback.play(movie: m, qualityOverride: q, forceStartPosition: playback.currentTime)
                                    }
                                    withAnimation(.easeOut(duration: 0.18)) {
                                        showMoreMenu = false
                                    }
                                } label: {
                                    Text(q.displayName)
                                        .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.8)
                                        .foregroundStyle(active ? .black : .white.opacity(0.88))
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 7.5)
                                        .padding(.horizontal, 4)
                                        .background(
                                            Capsule().fill(active ? Color.white : Color.white.opacity(0.08))
                                        )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }

                    // Playback Speed
                    VStack(alignment: .leading, spacing: 6) {
                        Text("SPEED")
                            .font(.system(size: 10, weight: .bold, design: .rounded))
                            .tracking(0.8)
                            .foregroundStyle(.white.opacity(0.48))

                        HStack(spacing: 6) {
                            ForEach([Float(0.75), 1.0, 1.25, 1.5, 2.0], id: \.self) { rate in
                                let active = abs(playback.playbackRate - rate) < 0.01
                                Button {
                                    impactHaptic.impactOccurred()
                                    playback.setRate(rate)
                                } label: {
                                    Text(String(format: "%.2g×", rate))
                                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                                        .foregroundStyle(active ? .black : .white.opacity(0.88))
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 7.5)
                                        .background(
                                            Capsule().fill(active ? Color.white : Color.white.opacity(0.08))
                                        )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }

                    // Compact 2-Column Tools Grid
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                        if let m = playback.currentMovie {
                            Button {
                                impactHaptic.impactOccurred()
                                settings.addBookmark(mediaKey: m.mediaKey, positionSec: playback.currentTime)
                                playback.showToast("Bookmarked at \(MovieTitleFormatter.formatTimeSeconds(playback.currentTime))")
                                withAnimation(.easeOut(duration: 0.18)) {
                                    showMoreMenu = false
                                }
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "bookmark.fill")
                                        .font(.system(size: 12, weight: .semibold))
                                    Text("Bookmark")
                                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                                        .lineLimit(1)
                                }
                                .foregroundStyle(.white)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 9)
                                .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }

                        Button {
                            impactHaptic.impactOccurred()
                            settings.showStreamInfo.toggle()
                            if settings.showStreamInfo { playback.refreshStreamInfoText() }
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "chart.bar")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(settings.showStreamInfo ? .cyan : .white.opacity(0.75))
                                Text(settings.showStreamInfo ? "Stats: On" : "Stats: Off")
                                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                                    .lineLimit(1)
                            }
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 9)
                            .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                        .buttonStyle(.plain)

                        Button {
                            impactHaptic.impactOccurred()
                            showMoreMenu = false
                            playback.closePlayer()
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 12, weight: .semibold))
                                Text("Stop Player")
                                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                                    .lineLimit(1)
                            }
                            .foregroundStyle(Color.red.opacity(0.95))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 9)
                            .background(Color.red.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(16)
            }
            .frame(width: panelWidth)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxHeight: maxPanelHeight)
            .frostedSurface(cornerRadius: 22, strokeOpacity: 0.16)
            .shadow(color: .black.opacity(0.55), radius: 24, y: 10)
            .padding(.top, isLandscape ? 0 : 60)
            .padding(.trailing, isLandscape ? 0 : 16)
        }
    }

    private func scheduleHideControls() {
        hideControlsTask?.cancel()
        guard !isAnyOverlayOpen else { return }
        hideControlsTask = Task {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            if !Task.isCancelled && playback.isPlaying && !isAnyOverlayOpen {
                await MainActor.run {
                    withAnimation(.easeOut(duration: 0.25)) {
                        showControls = false
                    }
                }
            }
        }
    }
}

// MARK: - In-Player Quick Episode Drawer (Web Series)

struct PlayerEpisodesSheetView: View {
    let series: SeriesGroup
    @ObservedObject var playback = PlaybackEngine.shared
    @ObservedObject var settings = KinoSettings.shared
    @Environment(\.dismiss) private var dismiss

    @State private var selectedSeason: Int = 1

    var body: some View {
        NavigationStack {
            ZStack {
                KinoAmbientBackdrop(accent: Color(red: 0.14, green: 0.18, blue: 0.28))

                VStack(spacing: 14) {
                    if series.seasons.count > 1 {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(series.seasons) { sg in
                                    let active = selectedSeason == sg.seasonNumber
                                    Button {
                                        selectedSeason = sg.seasonNumber
                                    } label: {
                                        Text(sg.title)
                                            .font(.caption.weight(.bold))
                                            .foregroundStyle(active ? .black : .white)
                                            .padding(.horizontal, 14)
                                            .padding(.vertical, 8)
                                            .background(active ? Color.white : Color.white.opacity(0.11), in: Capsule())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.horizontal, 16)
                        }
                        .padding(.top, 6)
                    }

                    ScrollView(.vertical, showsIndicators: false) {
                        LazyVStack(spacing: 10) {
                            let eps = series.seasons.first(where: { $0.seasonNumber == selectedSeason })?.episodes ?? series.allEpisodesSorted
                            ForEach(eps) { ep in
                                let isCurrent = playback.currentMovie?.mediaKey == ep.mediaKey
                                let se = SeriesGrouper.effectiveSeasonEpisode(for: ep)
                                Button {
                                    playback.play(movie: ep)
                                    dismiss()
                                } label: {
                                    HStack(spacing: 12) {
                                        KinoCachedImage(
                                            urlString: ep.displayBackdropUrl,
                                            fallbackUrlString: ep.thumbnailUrl
                                        )
                                        .frame(width: 104, height: 60)
                                        .clipped()
                                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                                .strokeBorder(isCurrent ? Color.cyan : Color.white.opacity(0.12), lineWidth: isCurrent ? 1.5 : 0.5)
                                        )

                                        VStack(alignment: .leading, spacing: 3) {
                                            HStack(spacing: 6) {
                                                Text(String(format: "E%02d", max(1, se.episode)))
                                                    .font(.caption2.weight(.bold))
                                                    .foregroundStyle(isCurrent ? .cyan : .white.opacity(0.6))
                                                if isCurrent {
                                                    Text("NOW PLAYING")
                                                        .font(.system(size: 9.5, weight: .bold, design: .rounded))
                                                        .foregroundStyle(.cyan)
                                                }
                                            }
                                            Text(ep.title)
                                                .font(.subheadline.weight(.semibold))
                                                .foregroundStyle(.white)
                                                .lineLimit(1)
                                            if !ep.formattedDuration.isEmpty {
                                                Text(ep.formattedDuration)
                                                    .font(.caption2)
                                                    .foregroundStyle(.white.opacity(0.55))
                                            }
                                        }

                                        Spacer()

                                        if settings.isWatched(ep.mediaKey) {
                                            Image(systemName: "checkmark.circle.fill")
                                                .foregroundStyle(.green)
                                        } else {
                                            Image(systemName: isCurrent ? "waveform" : "play.circle.fill")
                                                .font(.title3)
                                                .foregroundStyle(isCurrent ? .cyan : .white.opacity(0.75))
                                        }
                                    }
                                    .padding(10)
                                    .frostedSurface(cornerRadius: 15, strokeOpacity: isCurrent ? 0.22 : 0.09)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.bottom, 24)
                    }
                }
            }
            .navigationTitle(series.showTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
            .onAppear {
                if let current = playback.currentMovie {
                    let se = SeriesGrouper.effectiveSeasonEpisode(for: current)
                    if se.season > 0 && series.seasons.contains(where: { $0.seasonNumber == se.season }) {
                        selectedSeason = se.season
                    } else if let first = series.seasons.first?.seasonNumber {
                        selectedSeason = first
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .preferredColorScheme(.dark)
    }
}

// MARK: - Player Audio Tracks, Audio Delay, Sleep Timer & Bookmarks Frosted Sheet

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
                        // Dual-Audio Track Switcher (Hindi / English / Multi-Audio)
                        if !playback.audioTrackNames.isEmpty {
                            VStack(alignment: .leading, spacing: 10) {
                                Label("Audio Language", systemImage: "globe")
                                    .font(.subheadline.weight(.bold))
                                    .foregroundStyle(.white)

                                VStack(spacing: 0) {
                                    ForEach(Array(playback.audioTrackNames.enumerated()), id: \.offset) { idx, name in
                                        Button {
                                            playback.selectAudioTrack(index: idx)
                                        } label: {
                                            HStack {
                                                Text(name)
                                                    .font(.subheadline.weight(.medium))
                                                    .foregroundStyle(.white)
                                                Spacer()
                                                if playback.selectedAudioTrackIndex == idx {
                                                    Image(systemName: "checkmark")
                                                        .font(.caption.bold())
                                                        .foregroundStyle(.cyan)
                                                }
                                            }
                                            .padding(.vertical, 10)
                                            .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)

                                        if idx < playback.audioTrackNames.count - 1 {
                                            Rectangle()
                                                .fill(Color.white.opacity(0.08))
                                                .frame(height: 0.5)
                                        }
                                    }
                                }
                            }
                            .padding(16)
                            .frostedSurface(cornerRadius: 18, strokeOpacity: 0.10)
                        }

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

                        // Smart Volume Stabilizer (RMS Dynamic Range Compressor)
                        HStack(spacing: 12) {
                            Image(systemName: "waveform")
                                .font(.title3)
                                .foregroundStyle(.white.opacity(0.88))
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Smart Volume Stabilizer")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.white)
                                Text("Evens out loud action scenes & boosts quiet dialogue")
                                    .font(.caption)
                                    .foregroundStyle(.white.opacity(0.58))
                            }
                            Spacer()
                            Toggle("", isOn: Binding(
                                get: { playback.nightModeEnabled },
                                set: { _ in playback.toggleNightMode() }
                            ))
                            .labelsHidden()
                            .tint(Color.white.opacity(0.42))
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

// MARK: - Subtitles Picker Sheet (Embedded + OpenSubtitles + Appearance Controls)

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
                        // Primary "Off" button pinned right at the top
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
                                    Image(systemName: "checkmark")
                                        .font(.subheadline.weight(.bold))
                                        .foregroundStyle(.white)
                                }
                            }
                            .padding(14)
                            .frostedSurface(cornerRadius: 14, strokeOpacity: playback.activeSubtitleLabel == "Off" ? 0.22 : 0.10)
                        }
                        .buttonStyle(.plain)

                        // Subtitle Appearance Controls
                        VStack(alignment: .leading, spacing: 12) {
                            Text("APPEARANCE")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(.white.opacity(0.45))

                            HStack(spacing: 8) {
                                Text("Size")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.white.opacity(0.75))
                                Spacer()
                                ForEach(SubtitleTextSize.allCases) { sz in
                                    let active = settings.subtitleTextSize == sz
                                    Button {
                                        settings.subtitleTextSize = sz
                                    } label: {
                                        Text(sz.rawValue)
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(active ? .black : .white)
                                            .padding(.horizontal, 12)
                                            .padding(.vertical, 6)
                                            .background(active ? Color.white : Color.white.opacity(0.10), in: Capsule())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }

                            HStack(spacing: 8) {
                                Text("Style")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.white.opacity(0.75))
                                Spacer()
                                ForEach(SubtitleBgStyle.allCases) { style in
                                    let active = settings.subtitleBgStyle == style
                                    Button {
                                        settings.subtitleBgStyle = style
                                    } label: {
                                        Text(style.rawValue)
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(active ? .black : .white)
                                            .padding(.horizontal, 12)
                                            .padding(.vertical, 6)
                                            .background(active ? Color.white : Color.white.opacity(0.10), in: Capsule())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                        .padding(14)
                        .frostedSurface(cornerRadius: 16, strokeOpacity: 0.10)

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
