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
    @Published var isPiPPossible = false

    let player = AVPlayer()
    private var timeObserver: Any?
    private var statusObserver: NSKeyValueObservation?
    private var externalPlaybackObserver: NSKeyValueObservation?
    private var timeControlObserver: NSKeyValueObservation?
    private var pipPossibleObserver: NSKeyValueObservation?
    private var autoPiPCancellable: AnyCancellable?
    private weak var phonePlayerLayer: AVPlayerLayer?
    private var externalWindow: UIWindow?
    private var externalPlayerLayer: AVPlayerLayer?
    private var pipController: AVPictureInPictureController?
    private var artworkImage: UIImage?
    private var didFallbackToMP4 = false

    private var keepAliveEngine: AVAudioEngine?
    private var keepAliveNode: AVAudioPlayerNode?

    private override init() {
        super.init()
        configureAudioSession()
        configurePlayerDefaults()
        configureRemoteCommands()
        observeLifecycleAndScreens()
        autoPiPCancellable = KinoSettings.shared.$autoPiP.sink { [weak self] enabled in
            self?.pipController?.canStartPictureInPictureAutomaticallyFromInline = enabled
        }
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
                self.syncLiveActivity(force: true)
            }
        }

        externalPlaybackObserver = player.observe(\.isExternalPlaybackActive, options: [.new]) { [weak self] p, _ in
            Task { @MainActor in
                guard let self else { return }
                self.isExternalDisplayActive = p.isExternalPlaybackActive || (self.externalWindow != nil)
                CastManager.shared.refreshAirPlayAndExternalStatus()
                self.syncLiveActivity(force: true)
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
                self.syncLiveActivity(force: false)
            }
        }
    }

    func play(movie: MovieItem, qualityOverride: StreamQualityPreference? = nil) {
        currentMovie = movie
        isPresented = true
        isResolving = true
        errorMessage = nil
        artworkImage = nil
        didFallbackToMP4 = (qualityOverride == .auto1080p || qualityOverride == .hd720p)
        configureAudioSession()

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

                if let castDev = CastManager.shared.activeCastDevice {
                    self.player.pause()
                    self.startBackgroundCastKeepAlive()
                    CastManager.shared.castMovie(to: castDev, stream: stream, movie: movie, startPositionSec: resumeSec)
                    self.updateNowPlayingInfo()
                    self.startLiveActivity(for: movie, stream: stream)
                    return
                }

                self.startAVPlayer(stream: stream, resumeSec: resumeSec)
                self.startLiveActivity(for: movie, stream: stream)
            } catch {
                self.isResolving = false
                self.errorMessage = error.localizedDescription
            }
        }
    }

    private func startAVPlayer(stream: ResolvedStream, resumeSec: Double) {
        stopBackgroundCastKeepAlive()
        configureAudioSession()
        let asset = AVURLAsset(url: stream.url, options: ["AVURLAssetHTTPHeaderFieldsKey": stream.headers])
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = 12.0

        statusObserver = item.observe(\.status, options: [.new]) { [weak self] observed, _ in
            Task { @MainActor in
                guard let self else { return }
                if observed.status == .failed {
                    // If an Original (=dv) MKV file isn't supported natively by AVPlayer, transparently fall back to 1080p MP4!
                    if stream.isOriginal && !self.didFallbackToMP4, let movie = self.currentMovie {
                        self.didFallbackToMP4 = true
                        self.play(movie: movie, qualityOverride: .auto1080p)
                        return
                    }
                    self.errorMessage = observed.error?.localizedDescription ?? "Video playback failed."
                } else if observed.status == .readyToPlay {
                    if resumeSec > 5 {
                        await self.player.seek(to: CMTime(seconds: resumeSec, preferredTimescale: 600))
                    }
                    self.player.rate = self.playbackRate
                    self.pipController?.canStartPictureInPictureAutomaticallyFromInline = KinoSettings.shared.autoPiP
                    self.attachExternalDisplayIfConnected()
                    self.updateNowPlayingInfo()
                    self.syncLiveActivity(force: true)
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
        syncLiveActivity(force: true)
    }

    func stopCastingAndResumeLocal() {
        let pos = CastManager.shared.castPositionSec
        CastManager.shared.disconnectCast()
        stopBackgroundCastKeepAlive()
        if let stream = currentStream {
            startAVPlayer(stream: stream, resumeSec: pos)
        }
        syncLiveActivity(force: true)
    }

    func togglePlayPause() {
        if CastManager.shared.activeCastDevice != nil {
            CastManager.shared.togglePlayPause()
            isPlaying = CastManager.shared.castIsPlaying
            updateNowPlayingInfo()
            syncLiveActivity(force: true)
            return
        }
        if player.timeControlStatus == .playing {
            player.pause()
        } else {
            configureAudioSession()
            player.rate = playbackRate
        }
        updateNowPlayingInfo()
        syncLiveActivity(force: true)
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
            syncLiveActivity(force: true)
            return
        }
        let target = CMTime(seconds: clamped, preferredTimescale: 600)
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
        updateNowPlayingInfo()
        syncLiveActivity(force: true)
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
        if isPiPActive {
            pipController?.stopPictureInPicture()
        }
        player.pause()
        player.replaceCurrentItem(with: nil)
        detachExternalDisplayWindow()
        if CastManager.shared.activeCastDevice == nil {
            stopBackgroundCastKeepAlive()
            LiveActivityManager.shared.end()
        }
        isPresented = false
    }

    // MARK: - Live Activity Sync

    private func startLiveActivity(for movie: MovieItem, stream: ResolvedStream) {
        let se = SeriesGrouper.effectiveSeasonEpisode(for: movie)
        let sub = (se.season > 0 && se.episode > 0)
            ? String(format: "S%02d · E%02d", se.season, se.episode)
            : (movie.meta.year.isEmpty ? movie.category : "\(movie.category) · \(movie.meta.year)")
        let qShort = movie.is4K ? "4K" : (stream.qualityLabel.contains("720") ? "720p" : "1080p")
        LiveActivityManager.shared.start(
            mediaKey: movie.mediaKey,
            title: movie.title,
            subtitle: sub,
            qualityLabel: qShort,
            destinationName: CastManager.shared.activeDestinationName,
            isCasting: CastManager.shared.isAnyRemoteCasting || isExternalDisplayActive,
            isPlaying: true,
            currentTime: currentTime,
            duration: duration
        )
    }

    private func syncLiveActivity(force: Bool) {
        guard let movie = currentMovie else { return }
        let qShort = movie.is4K ? "4K" : ((currentStream?.qualityLabel.contains("720") == true) ? "720p" : "1080p")
        LiveActivityManager.shared.update(
            isPlaying: isPlaying,
            isCasting: CastManager.shared.isAnyRemoteCasting || isExternalDisplayActive,
            currentTime: currentTime,
            duration: duration,
            destinationName: CastManager.shared.activeDestinationName,
            qualityLabel: qShort,
            force: force
        )
    }

    // MARK: - Phone AVPlayerLayer & Native Auto-PiP Attachment

    func registerPhonePlayerLayer(_ layer: AVPlayerLayer) {
        if phonePlayerLayer === layer, pipController != nil {
            layer.player = player
            updateLayerGravity()
            pipController?.canStartPictureInPictureAutomaticallyFromInline = KinoSettings.shared.autoPiP
            return
        }
        phonePlayerLayer = layer
        layer.player = player
        updateLayerGravity()
        configureAudioSession()

        if AVPictureInPictureController.isPictureInPictureSupported() {
            let pip = AVPictureInPictureController(playerLayer: layer)
            pip?.delegate = self
            pip?.canStartPictureInPictureAutomaticallyFromInline = KinoSettings.shared.autoPiP
            pipPossibleObserver = pip?.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] controller, _ in
                Task { @MainActor in
                    self?.isPiPPossible = controller.isPictureInPicturePossible
                }
            }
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
        guard let pip = pipController, pip.isPictureInPicturePossible else { return }
        configureAudioSession()
        pip.startPictureInPicture()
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

    // MARK: - Lock-Screen, Screen-Off & Auto-PiP Lifecycle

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
        let isRemoteOrExternal = player.isExternalPlaybackActive || externalWindow != nil || CastManager.shared.activeCastDevice != nil

        // CRITICAL: Never detach phonePlayerLayer when Auto-PiP is active/enabled for local playback,
        // because iOS needs the attached AVPlayerLayer to transition smoothly into Picture-in-Picture!
        if isRemoteOrExternal {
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
        } else if !KinoSettings.shared.autoPiP && KinoSettings.shared.lockScreenCastKeepAlive {
            // Audio-only background continuation when Auto-PiP is turned off
            if !isPiPActive {
                phonePlayerLayer?.player = nil
            }
            if isPlaying {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                    guard let self else { return }
                    if self.player.timeControlStatus != .playing {
                        self.player.rate = self.playbackRate
                    }
                }
            }
        }

        syncLiveActivity(force: true)
    }

    private func handleWillEnterForeground() {
        if let phoneLayer = phonePlayerLayer, phoneLayer.player == nil {
            phoneLayer.player = player
        }
        attachExternalDisplayIfConnected()
        CastManager.shared.refreshAirPlayAndExternalStatus()
        syncLiveActivity(force: true)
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
        } catch {}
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

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        Task { @MainActor in
            self.isPresented = true
            completionHandler(true)
        }
    }
}
