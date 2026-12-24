import SwiftUI
import AVFoundation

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
        PlaybackEngine.shared.updateLayerGravity()
    }
}

struct KinoPlayerView: View {
    @ObservedObject var playback = PlaybackEngine.shared
    @ObservedObject var castManager = CastManager.shared

    @State private var showControls = true
    @State private var hideControlsTask: Task<Void, Never>?
    @State private var showCastSheet = false
    @State private var isScrubbing = false
    @State private var scrubValue: Double = 0
    @State private var zoomScale: CGFloat = 1.0
    @State private var lastZoomScale: CGFloat = 1.0

    private var isCastingMode: Bool {
        castManager.activeCastDevice != nil || castManager.isAirPlayActive || playback.isExternalDisplayActive
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if isCastingMode {
                castRemoteView
            } else {
                // Native Full-Screen Video Surface with 1.0x–3.0x Pinch-to-Zoom
                KinoPlayerSurfaceView()
                    .scaleEffect(zoomScale)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture {
                        withAnimation(.easeInOut(duration: 0.22)) {
                            showControls.toggle()
                        }
                        scheduleHideControls()
                    }
                    .gesture(
                        MagnificationGesture()
                            .onChanged { val in
                                zoomScale = min(max(lastZoomScale * val, 1.0), 3.0)
                            }
                            .onEnded { _ in
                                lastZoomScale = zoomScale
                            }
                    )

                if showControls || playback.isResolving || playback.errorMessage != nil {
                    localOverlayControls
                        .transition(.opacity)
                }
            }
        }
        .statusBarHidden(!showControls && !isCastingMode)
        .persistentSystemOverlays(.hidden)
        .sheet(isPresented: $showCastSheet) {
            CastSheetView()
        }
        .onAppear {
            scheduleHideControls()
        }
    }

    // MARK: - Local Cinema Overlay Controls (Apple TV Liquid Glass Style)

    private var localOverlayControls: some View {
        ZStack {
            LinearGradient(
                stops: [
                    .init(color: .black.opacity(0.65), location: 0.0),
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
                HStack(spacing: 12) {
                    Button {
                        playback.closePlayer()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 38, height: 38)
                            .background(.ultraThinMaterial, in: Circle())
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        Text(playback.currentMovie?.title ?? "Playing")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        if let q = playback.currentStream?.qualityLabel {
                            Text(q)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.white.opacity(0.7))
                        }
                    }

                    Spacer()

                    // Native AirPlay 2 Picker
                    AirPlayPickerView(tintColor: .white, activeTintColor: .systemBlue)
                        .frame(width: 36, height: 36)
                        .background(.ultraThinMaterial, in: Circle())

                    // Unified Cast to TV Sheet (Chromecast + DLNA + HDMI)
                    Button {
                        showCastSheet = true
                    } label: {
                        Image(systemName: "tv.badge.wifi")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 38, height: 38)
                            .background(.ultraThinMaterial, in: Circle())
                    }

                    // Picture-in-Picture
                    Button {
                        playback.startPiP()
                    } label: {
                        Image(systemName: "pip.enter")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 38, height: 38)
                            .background(.ultraThinMaterial, in: Circle())
                    }

                    // Aspect, Quality & Speed Menu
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
                                        playback.play(movie: m, qualityOverride: q)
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
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 38, height: 38)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                }
                .padding(.horizontal, 18)
                .padding(.top, 12)

                Spacer()

                // Center Playback Controls or Status
                if playback.isResolving {
                    VStack(spacing: 12) {
                        ProgressView()
                            .tint(.white)
                            .scaleEffect(1.3)
                        Text("Resolving stream…")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.white.opacity(0.85))
                    }
                } else if let err = playback.errorMessage {
                    VStack(spacing: 12) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.largeTitle)
                            .foregroundStyle(.yellow)
                        Text(err)
                            .font(.subheadline)
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 30)
                        Button("Retry") {
                            if let m = playback.currentMovie { playback.play(movie: m) }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.white)
                        .foregroundStyle(.black)
                    }
                } else {
                    HStack(spacing: 42) {
                        Button {
                            playback.seek(by: -10)
                            scheduleHideControls()
                        } label: {
                            Image(systemName: "gobackward.10")
                                .font(.system(size: 28, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 56, height: 56)
                                .background(.ultraThinMaterial, in: Circle())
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
                                        .font(.system(size: 32, weight: .bold))
                                        .foregroundStyle(.white)
                                }
                            }
                            .frame(width: 72, height: 72)
                            .background(.ultraThinMaterial, in: Circle())
                            .overlay(Circle().strokeBorder(.white.opacity(0.25), lineWidth: 0.8))
                        }

                        Button {
                            playback.seek(by: 10)
                            scheduleHideControls()
                        } label: {
                            Image(systemName: "goforward.10")
                                .font(.system(size: 28, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 56, height: 56)
                                .background(.ultraThinMaterial, in: Circle())
                        }
                    }
                }

                Spacer()

                // Bottom Scrub Bar
                scrubberBar
                    .padding(.horizontal, 20)
                    .padding(.bottom, 22)
            }
        }
    }

    // MARK: - Apple TV Remote & Lock-Screen Cast Mode UI

    private var castRemoteView: some View {
        ZStack {
            if let poster = playback.currentMovie?.displayBackdropUrl {
                KinoCachedImage(urlString: poster)
                    .ignoresSafeArea()
                    .blur(radius: 42)
                    .overlay(Color.black.opacity(0.62).ignoresSafeArea())
            }

            VStack(spacing: 22) {
                HStack {
                    Button {
                        playback.closePlayer()
                    } label: {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 16, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 38, height: 38)
                            .background(.ultraThinMaterial, in: Circle())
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
                        .background(.ultraThinMaterial, in: Capsule())
                        .overlay(Capsule().strokeBorder(.white.opacity(0.2), lineWidth: 0.6))
                    }

                    Spacer()

                    AirPlayPickerView(tintColor: .white, activeTintColor: .systemBlue)
                        .frame(width: 38, height: 38)
                        .background(.ultraThinMaterial, in: Circle())
                }
                .padding(.horizontal, 20)
                .padding(.top, 16)

                Spacer()

                if let movie = playback.currentMovie {
                    KinoCachedImage(urlString: movie.displayPosterUrl)
                        .frame(width: 190, height: 280)
                        .clipped()
                        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(.white.opacity(0.22), lineWidth: 0.8))
                        .shadow(color: .black.opacity(0.6), radius: 22, y: 12)

                    VStack(spacing: 6) {
                        Text(movie.title)
                            .font(.title3.bold())
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.center)
                            .lineLimit(2)

                        HStack(spacing: 6) {
                            Image(systemName: "lock.shield.fill")
                                .foregroundStyle(.green)
                            Text("Lock-Screen Safe • Playback continues with screen off")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.white.opacity(0.82))
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(.ultraThinMaterial, in: Capsule())
                    }
                    .padding(.horizontal, 24)
                }

                scrubberBar
                    .padding(.horizontal, 24)

                HStack(spacing: 40) {
                    Button { playback.seek(by: -10) } label: {
                        Image(systemName: "gobackward.10")
                            .font(.system(size: 26, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 54, height: 54)
                            .background(.ultraThinMaterial, in: Circle())
                    }

                    Button { playback.togglePlayPause() } label: {
                        Image(systemName: playback.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 32, weight: .bold))
                            .foregroundStyle(.black)
                            .frame(width: 72, height: 72)
                            .background(.white, in: Circle())
                    }

                    Button { playback.seek(by: 10) } label: {
                        Image(systemName: "goforward.10")
                            .font(.system(size: 26, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 54, height: 54)
                            .background(.ultraThinMaterial, in: Circle())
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
                    .background(.ultraThinMaterial, in: Capsule())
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
