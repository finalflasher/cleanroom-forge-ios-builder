import Foundation
import AVFoundation
import AVKit
import MediaPlayer
import UIKit
import Combine

@MainActor
final class PlaybackEngine: NSObject, ObservableObject {
    static let shared = PlaybackEngine()

    @Published var currentMovie: MovieItem? = nil
    @Published var currentStream: ResolvedStream? = nil
    @Published var isPresented = false
    @Published var isResolving = false
    @Published var isPlaying = false
    @Published var isBuffering = false
    @Published var currentTime: Double = 0
    @Published var duration: Double = 0
    @Published var playbackRate: Float = 1.0
    @Published var aspectMode: VideoAspectMode = .fit
    @Published var errorMessage: String? = nil
    @Published var isExternalDisplayActive = false
    @Published var isPiPActive = false

    let player = AVPlayer()
    private var timeObserver: Any?
    private var statusObserver: NSKeyValueObservation?
    private var externalPlaybackObserver: NSKeyValueObservation?
    private var timeControlObserver: NSKeyValueObservation?
    private weak var phonePlayerLayer: AVPlayerLayer?
    private var externalWindow: UIWindow?
    private var externalPlayerLayer: AVPlayerLayer?
    private var pipController: AVPictureInPictureController?
    private var artworkImage: UIImage?

    // Silent keep-alive audio engine used ONLY while casting to Chromecast/DLNA so iOS never suspends
    // the local HTTP proxy or CastV2 TCP socket when the user locks their iPhone or turns off the screen.
    private var keepAliveEngine: AVAudioEngine?
    private var keepAliveNode: AVAudioPlayerNode?

    private override init() {
        super.init()
        configureAudioSession()
        configurePlayerDefaults()
        configureRemoteCommands()
        observeLifecycleAndScreens()
    }

    func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .moviePlayback, options: [.allowAirPlay, .allowBluetoothA2DP])
        try? session.setActive(true)
    }

    private func configurePlayerDefaults() {
        player.allowsExternalPlayback = true
        player.usesExternalPlaybackWhileExternalScreenIsActive = true
        player.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
        player.automaticallyWaitsToMinimizeStalling = true
        player.preventsDisplaySleepDuringVideoPlayback = true

        timeControlObserver = player.observe(\.timeControlStatus, options: [.new]) { [weak self] p, _ in
            Task { @MainActor in
                guard let self else { return }
                self.isPlaying = (p.timeControlStatus == .playing)
                self.isBuffering = (p.timeControlStatus == .waitingToPlayAtSpecifiedRate)
                self.updateNowPlayingInfo()
            }
        }

        externalPlaybackObserver = player.observe(\.isExternalPlaybackActive, options: [.new]) { [weak self] p, _ in
            Task { @MainActor in
                guard let self else { return }
                self.isExternalDisplayActive = p.isExternalPlaybackActive || (self.externalWindow != nil)
                CastManager.shared.refreshAirPlayAndExternalStatus()
            }
        }

        let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor in
                guard let self else { return }
                if CastManager.shared.activeCastDevice != nil {
                    self.currentTime = CastManager.shared.castPositionSec
                    if CastManager.shared.castDurationSec > 1 {
                        self.duration = CastManager.shared.castDurationSec
                    }
                    self.isPlaying = CastManager.shared.castIsPlaying
                } else {
                    let secs = time.seconds
                    if secs.isFinite && secs >= 0 { self.currentTime = secs }
                    if let d = self.player.currentItem?.duration.seconds, d.isFinite && d > 0 {
                        self.duration = d
                    }
                }
                if let movie = self.currentMovie, self.duration > 15, Int(self.currentTime) % 5 == 0 {
                    KinoSettings.shared.saveProgress(mediaKey: movie.mediaKey, positionSec: self.currentTime, durationSec: self.duration)
                }
                self.updateNowPlayingInfo()
            }
        }
    }

    func play(movie: MovieItem, qualityOverride: StreamQualityPreference? = nil) {
        currentMovie = movie
        isPresented = true
        isResolving = true
        errorMessage = nil
        artworkImage = nil
        configureAudioSession()

        // Load poster artwork asynchronously for Lock Screen Now Playing
        if let url = URL(string: movie.displayPosterUrl) {
            Task.detached { [weak self] in
                if let (data, _) = try? await URLSession.shared.data(from: url),
                   let img = UIImage(data: data) {
                    await MainActor.run {
                        self?.artworkImage = img
                        self?.updateNowPlayingInfo()
                    }
                }
            }
        }

        Task {
            do {
                let stream = try await KinoRepository.shared.resolveStream(for: movie, qualityOverride: qualityOverride)
                self.currentStream = stream
                self.isResolving = false

                let resumeSec = KinoSettings.shared.progressMap[movie.mediaKey].flatMap { $0.isFinished ? nil : $0.positionSec } ?? 0

                // If user is already casting to a Chromecast/DLNA TV, hand off directly to that TV!
                if let castDev = CastManager.shared.activeCastDevice {
                    self.player.pause()
                    self.startBackgroundCastKeepAlive()
                    CastManager.shared.castMovie(to: castDev, stream: stream, movie: movie, startPositionSec: resumeSec)
                    self.updateNowPlayingInfo()
                    return
                }

                self.startAVPlayer(stream: stream, resumeSec: resumeSec)
            } catch {
                self.isResolving = false
                self.errorMessage = error.localizedDescription
            }
        }
    }

    private func startAVPlayer(stream: ResolvedStream, resumeSec: Double) {
        stopBackgroundCastKeepAlive()
        let asset = AVURLAsset(url: stream.url, options: ["AVURLAssetHTTPHeaderFieldsKey": stream.headers])
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = 12.0

        statusObserver = item.observe(\.status, options: [.new]) { [weak self] observed, _ in
            Task { @MainActor in
                guard let self else { return }
                if observed.status == .failed {
                    self.errorMessage = observed.error?.localizedDescription ?? "Video playback failed."
                } else if observed.status == .readyToPlay {
                    if resumeSec > 5 {
                        await self.player.seek(to: CMTime(seconds: resumeSec, preferredTimescale: 600))
                    }
                    self.player.rate = self.playbackRate
                    self.attachExternalDisplayIfConnected()
                    self.updateNowPlayingInfo()
                }
            }
        }

        player.replaceCurrentItem(with: item)
        player.play()
        attachExternalDisplayIfConnected()
        updateNowPlayingInfo()
    }

    func switchToCastDevice(_ device: DiscoveredCastDevice) {
        guard let movie = currentMovie, let stream = currentStream else { return }
        let pos = currentTime
        player.pause()
        startBackgroundCastKeepAlive()
        CastManager.shared.castMovie(to: device, stream: stream, movie: movie, startPositionSec: pos)
        updateNowPlayingInfo()
    }

    func stopCastingAndResumeLocal() {
        let pos = CastManager.shared.castPositionSec
        CastManager.shared.disconnectCast()
        stopBackgroundCastKeepAlive()
        if let stream = currentStream {
            startAVPlayer(stream: stream, resumeSec: pos)
        }
    }

    func togglePlayPause() {
        if CastManager.shared.activeCastDevice != nil {
            CastManager.shared.togglePlayPause()
            isPlaying = CastManager.shared.castIsPlaying
            updateNowPlayingInfo()
            return
        }
        if player.timeControlStatus == .playing {
            player.pause()
        } else {
            player.rate = playbackRate
        }
        updateNowPlayingInfo()
    }

    func seek(by deltaSeconds: Double) {
        seek(to: max(0, min(duration > 0 ? duration : currentTime + deltaSeconds, currentTime + deltaSeconds)))
    }

    func seek(to seconds: Double) {
        let clamped = max(0, seconds)
        currentTime = clamped
        if CastManager.shared.activeCastDevice != nil {
            CastManager.shared.seek(to: clamped)
            updateNowPlayingInfo()
            return
        }
        let target = CMTime(seconds: clamped, preferredTimescale: 600)
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
        updateNowPlayingInfo()
    }

    func setRate(_ rate: Float) {
        playbackRate = rate
        if player.timeControlStatus == .playing {
            player.rate = rate
        }
    }

    func closePlayer() {
        if let movie = currentMovie, duration > 15 {
            KinoSettings.shared.saveProgress(mediaKey: movie.mediaKey, positionSec: currentTime, durationSec: duration)
        }
        player.pause()
        player.replaceCurrentItem(with: nil)
        detachExternalDisplayWindow()
        if CastManager.shared.activeCastDevice == nil {
            stopBackgroundCastKeepAlive()
        }
        isPresented = false
    }

    // MARK: - Phone AVPlayerLayer & PiP Attachment

    func registerPhonePlayerLayer(_ layer: AVPlayerLayer) {
        phonePlayerLayer = layer
        layer.player = player
        updateLayerGravity()
        if AVPictureInPictureController.isPictureInPictureSupported() {
            let pip = AVPictureInPictureController(playerLayer: layer)
            pip?.delegate = self
            pip?.canStartPictureInPictureAutomaticallyFromInline = KinoSettings.shared.autoPiP
            pipController = pip
        }
    }

    func updateLayerGravity() {
        let gravity: AVLayerVideoGravity
        switch aspectMode {
        case .fit: gravity = .resizeAspect
        case .cropToFit: gravity = .resizeAspectFill
        case .stretch: gravity = .resize
        }
        phonePlayerLayer?.videoGravity = gravity
        externalPlayerLayer?.videoGravity = .resizeAspect
    }

    func startPiP() {
        pipController?.startPictureInPicture()
    }

    // MARK: - Dedicated External Display (USB-C / HDMI / AirPlay Screen)

    private func attachExternalDisplayIfConnected() {
        guard UIScreen.screens.count > 1 else {
            detachExternalDisplayWindow()
            return
        }
        guard externalWindow == nil else {
            externalPlayerLayer?.player = player
            isExternalDisplayActive = true
            return
        }

        // Attach to connected non-interactive external display scene if available
        let externalScene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first(where: { $0.session.role == .windowExternalDisplayNonInteractive })

        let window: UIWindow
        if let externalScene {
            window = UIWindow(windowScene: externalScene)
        } else {
            let extScreen = UIScreen.screens[1]
            window = UIWindow(frame: extScreen.bounds)
        }

        let vc = UIViewController()
        vc.view.backgroundColor = .black
        let layer = AVPlayerLayer(player: player)
        layer.frame = vc.view.bounds
        layer.videoGravity = .resizeAspect
        vc.view.layer.addSublayer(layer)

        window.rootViewController = vc
        window.isHidden = false
        externalWindow = window
        externalPlayerLayer = layer
        isExternalDisplayActive = true
    }

    private func detachExternalDisplayWindow() {
        externalPlayerLayer?.player = nil
        externalPlayerLayer?.removeFromSuperlayer()
        externalPlayerLayer = nil
        externalWindow?.isHidden = true
        externalWindow = nil
        isExternalDisplayActive = player.isExternalPlaybackActive
    }

    // MARK: - Lock-Screen & Screen-Off Continuous Playback Guard

    private func observeLifecycleAndScreens() {
        NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.handleEnteredBackground() }
        }

        NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.handleWillEnterForeground() }
        }

        NotificationCenter.default.addObserver(
            forName: UIScreen.didConnectNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                if self?.isPresented == true { self?.attachExternalDisplayIfConnected() }
            }
        }

        NotificationCenter.default.addObserver(
            forName: UIScreen.didDisconnectNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.detachExternalDisplayWindow() }
        }
    }

    private func handleEnteredBackground() {
        // CRITICAL iOS LOCK-SCREEN FIX:
        // When screen locks / app backgrounds, detaching ONLY the phone screen's AVPlayerLayer
        // prevents iOS from auto-pausing AVPlayer! Meanwhile:
        // - AirPlay 2 continues uninterrupted on TV
        // - External HDMI/USB-C display keeps its own externalPlayerLayer attached & playing
        // - Chromecast/DLNA stays alive via silent AVAudioEngine keep-alive
        guard KinoSettings.shared.lockScreenCastKeepAlive || player.isExternalPlaybackActive || externalWindow != nil || CastManager.shared.activeCastDevice != nil else {
            return
        }
        if !isPiPActive {
            phonePlayerLayer?.player = nil
        }
        if isPlaying && CastManager.shared.activeCastDevice == nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                guard let self else { return }
                if self.player.timeControlStatus != .playing {
                    self.player.rate = self.playbackRate
                }
            }
        }
    }

    private func handleWillEnterForeground() {
        if let phoneLayer = phonePlayerLayer, phoneLayer.player == nil {
            phoneLayer.player = player
        }
        attachExternalDisplayIfConnected()
        CastManager.shared.refreshAirPlayAndExternalStatus()
    }

    private func startBackgroundCastKeepAlive() {
        guard KinoSettings.shared.lockScreenCastKeepAlive, keepAliveEngine == nil else { return }
        configureAudioSession()
        let engine = AVAudioEngine()
        let node = AVAudioPlayerNode()
        engine.attach(node)
        let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1)!
        engine.connect(node, to: engine.mainMixerNode, format: format)
        engine.mainMixerNode.outputVolume = 0.0

        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44100) else { return }
        buffer.frameLength = 44100
        do {
            try engine.start()
            node.scheduleBuffer(buffer, at: nil, options: .loops, completionHandler: nil)
            node.play()
            keepAliveEngine = engine
            keepAliveNode = node
        } catch {
            // Best effort
        }
    }

    private func stopBackgroundCastKeepAlive() {
        keepAliveNode?.stop()
        keepAliveEngine?.stop()
        keepAliveNode = nil
        keepAliveEngine = nil
    }

    // MARK: - Lock Screen Now Playing & Remote Commands

    private func configureRemoteCommands() {
        let cc = MPRemoteCommandCenter.shared()
        cc.playCommand.isEnabled = true
        cc.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if !self.isPlaying { self.togglePlayPause() }
            }
            return .success
        }

        cc.pauseCommand.isEnabled = true
        cc.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if self.isPlaying { self.togglePlayPause() }
            }
            return .success
        }

        cc.togglePlayPauseCommand.isEnabled = true
        cc.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.togglePlayPause() }
            return .success
        }

        cc.skipForwardCommand.isEnabled = true
        cc.skipForwardCommand.preferredIntervals = [10]
        cc.skipForwardCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.seek(by: 10) }
            return .success
        }

        cc.skipBackwardCommand.isEnabled = true
        cc.skipBackwardCommand.preferredIntervals = [10]
        cc.skipBackwardCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.seek(by: -10) }
            return .success
        }

        cc.changePlaybackPositionCommand.isEnabled = true
        cc.changePlaybackPositionCommand.addTarget { [weak self] event in
            if let posEvent = event as? MPChangePlaybackPositionCommandEvent {
                Task { @MainActor in self?.seek(to: posEvent.positionTime) }
                return .success
            }
            return .commandFailed
        }
    }

    private func updateNowPlayingInfo() {
        guard let movie = currentMovie else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: movie.title,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTime,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? Double(playbackRate) : 0.0
        ]
        let dest = CastManager.shared.activeDestinationName
        let subtitle = dest.isEmpty ? (currentStream?.qualityLabel ?? "Kino Cinema") : "Casting to \(dest)"
        info[MPMediaItemPropertyArtist] = subtitle
        if duration > 1 {
            info[MPMediaItemPropertyPlaybackDuration] = duration
        }
        if let img = artworkImage {
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: img.size) { _ in img }
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
}

extension PlaybackEngine: AVPictureInPictureControllerDelegate {
    nonisolated func pictureInPictureControllerWillStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor in self.isPiPActive = true }
    }
    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor in self.isPiPActive = false }
    }
}
