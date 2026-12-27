import Foundation
import AVFoundation
import AVKit
import MediaPlayer
import UIKit
import Combine
import CoreMedia
import CoreVideo

@MainActor
final class PlaybackEngine: NSObject, ObservableObject {
    static let shared = PlaybackEngine()

    @Published var currentMovie: MovieItem? = nil
    @Published var currentStream: ResolvedStream? = nil
    @Published var currentSeriesGroup: SeriesGroup? = nil
    @Published var isPresented = false
    @Published var isMinimized = false
    @Published var isResolving = false
    @Published var isPlaying = false
    @Published var isBuffering = false
    @Published var currentTime: Double = 0
    @Published var duration: Double = 0
    @Published var playbackRate: Float = 1.0
    @Published var isTempFastForwarding = false
    @Published var aspectMode: VideoAspectMode = .fit
    @Published var errorMessage: String? = nil
    @Published var statusToast: String? = nil
    @Published var isExternalDisplayActive = false
    @Published var isHomeSearchActive = false
    @Published var isPiPActive = false
    @Published var isPiPPossible = false

    // Kino v1.4.0 Live Stream Telemetry, HDR & Dual-Audio
    @Published var hdrBadgeText: String? = nil
    @Published var streamInfoText: String = ""
    @Published var audioTrackNames: [String] = []
    @Published var selectedAudioTrackIndex: Int? = nil

    // Kino v1.3.0 Controls State
    @Published var audioDelayMs: Int = 0
    @Published var nightModeEnabled: Bool = true
    @Published var sleepTimerOption: SleepTimerOption = .off
    @Published var sleepTimerRemainingSec: Int = 0

    // Subtitles & Skip Intro
    @Published var embeddedSubtitleNames: [String] = []
    @Published var selectedEmbeddedSubtitleIndex: Int? = nil
    @Published var externalSubtitleCues: [SubtitleCue] = []
    @Published var activeSubtitleText: String = ""
    @Published var activeSubtitleLabel: String = "Off"
    @Published var introInterval: IntroInterval? = nil
    @Published var showSkipIntro = false
    private var dismissedIntroForCurrentMovie = false

    // Auto-Next Episode Countdown
    @Published var nextEpisodeCandidate: MovieItem? = nil
    @Published var showNextEpisodeCard = false
    @Published var nextEpisodeCountdown = 10
    private var dismissedNextEpisodeForCurrentMovie = false

    let player = AVPlayer()
    private let audioTapContext = AudioProcessorTapContext()
    private var timeObserver: Any?
    private var statusObserver: NSKeyValueObservation?
    private var externalPlaybackObserver: NSKeyValueObservation?
    private var timeControlObserver: NSKeyValueObservation?
    private var pipPossibleObserver: NSKeyValueObservation?
    private var autoPiPCancellable: AnyCancellable?
    private var sleepTimerTask: Task<Void, Never>?
    private var toastTask: Task<Void, Never>?
    private var stallWatchdogTask: Task<Void, Never>?
    private weak var phonePlayerLayer: AVPlayerLayer?
    private weak var miniPlayerLayer: AVPlayerLayer?
    private var externalWindow: UIWindow?
    private var externalPlayerLayer: AVPlayerLayer?
    private var pipController: AVPictureInPictureController?
    private var artworkImage: UIImage?
    private var didFallbackToMP4 = false
    private var isSwitchingToDash = false
    private var pendingInitialSeekSec: Double? = nil
    private var activeItemToken = UUID()
    private var isUsingLocalProxyForAirPlay = false

    private var keepAliveEngine: AVAudioEngine?
    private var keepAliveNode: AVAudioPlayerNode?

    private static let endTimeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "h:mm a"
        return df
    }()

    var estimatedEndTimeText: String {
        guard duration > 5 else { return "" }
        let remain = max(0, duration - currentTime)
        let rate = max(Double(isTempFastForwarding ? 2.0 : playbackRate), 0.25)
        let finishDate = Date().addingTimeInterval(remain / rate)
        return "Ends at \(Self.endTimeFormatter.string(from: finishDate))"
    }

    var progressFraction: Double {
        guard duration > 1 else { return 0 }
        return min(max(currentTime / duration, 0), 1)
    }

    private override init() {
        super.init()
        configureAudioSession()
        configurePlayerDefaults()
        configureRemoteCommands()
        observeLifecycleAndScreens()
        nightModeEnabled = KinoSettings.shared.nightModeEnabled
        audioTapContext.nightModeEnabled = nightModeEnabled
        autoPiPCancellable = KinoSettings.shared.$autoPiP.sink { [weak self] enabled in
            self?.pipController?.canStartPictureInPictureAutomaticallyFromInline = enabled
        }
        // Kino v1.5.0: End any stale Live Activity so only native iOS Lock Screen media controls show
        LiveActivityManager.shared.end()
    }

    func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .moviePlayback, policy: .longFormVideo)
        } catch {
            try? session.setCategory(.playback, mode: .moviePlayback, options: [.allowAirPlay, .allowBluetoothA2DP])
        }
        try? session.setActive(true)
    }

    private func configurePlayerDefaults() {
        player.allowsExternalPlayback = true
        player.appliesMediaSelectionCriteriaAutomatically = false
        player.usesExternalPlaybackWhileExternalScreenIsActive = true
        player.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
        player.automaticallyWaitsToMinimizeStalling = true
        player.preventsDisplaySleepDuringVideoPlayback = true

        timeControlObserver = player.observe(\.timeControlStatus, options: [.new]) { [weak self] p, _ in
            Task { @MainActor in
                guard let self else { return }
                if CastManager.shared.activeCastDevice != nil {
                    if p.timeControlStatus == .playing {
                        p.pause()
                        p.isMuted = true
                    }
                    self.isPlaying = CastManager.shared.castIsPlaying
                    self.isBuffering = false
                    return
                }
                self.isPlaying = (p.timeControlStatus == .playing)
                self.isBuffering = (p.timeControlStatus == .waitingToPlayAtSpecifiedRate) || (self.pendingInitialSeekSec != nil)
                if self.isPlaying {
                    self.stallWatchdogTask?.cancel()
                    self.stallWatchdogTask = nil
                }
                self.updateNowPlayingInfo()
                self.syncLiveActivity(force: true)
            }
        }

        externalPlaybackObserver = player.observe(\.isExternalPlaybackActive, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in
                guard let self else { return }
                CastManager.shared.refreshAirPlayAndExternalStatus(externalVideoActive: self.player.isExternalPlaybackActive)
                self.isExternalDisplayActive = CastManager.shared.isAirPlayActive || (self.externalWindow != nil)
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
                    if self.pendingInitialSeekSec == nil && !self.isSwitchingToDash {
                        let secs = time.seconds
                        if secs.isFinite && secs >= 0 { self.currentTime = secs }
                    }
                    if let d = self.player.currentItem?.duration.seconds, d.isFinite && d > 0 {
                        self.duration = d
                    }
                }

                // Update external SRT subtitle cue
                self.updateActiveSubtitleCue()

                // Update live stream info (resolution, bitrate, buffer) when enabled
                if KinoSettings.shared.showStreamInfo {
                    self.refreshStreamInfoText()
                }

                // Update Skip Intro pill (works for local playback, AirPlay 2, AND Chromecast/DLNA!)
                if let intro = self.introInterval, !self.dismissedIntroForCurrentMovie {
                    let activePos = CastManager.shared.activeCastDevice != nil ? CastManager.shared.castPositionSec : self.currentTime
                    self.showSkipIntro = (activePos >= intro.startSec && activePos <= intro.endSec)
                } else {
                    self.showSkipIntro = false
                }

                // Auto-Next Episode countdown in final 15 seconds
                self.evaluateAutoNextEpisode()

                // End-of-movie Sleep Timer
                if self.sleepTimerOption == .endOfMovie, self.duration > 30, (self.duration - self.currentTime) <= 1.5, self.isPlaying {
                    self.player.pause()
                    self.sleepTimerOption = .off
                    self.showToast("Sleep Timer paused playback")
                }

                if let movie = self.currentMovie, self.duration > 15, Int(self.currentTime) % 5 == 0 {
                    KinoSettings.shared.saveProgress(mediaKey: movie.mediaKey, positionSec: self.currentTime, durationSec: self.duration)
                }
                self.updateNowPlayingInfo()
                self.syncLiveActivity(force: false)
            }
        }
    }

    private func isNonNativeContainer(_ movie: MovieItem) -> Bool {
        let low = (movie.rawFilename ?? "").lowercased()
        return low.hasSuffix(".mkv") || low.hasSuffix(".avi") || low.hasSuffix(".webm") || low.hasSuffix(".flv") || low.hasSuffix(".wmv")
    }

    func play(movie: MovieItem, qualityOverride: StreamQualityPreference? = nil, forceStartPosition: Double? = nil) {
        stallWatchdogTask?.cancel()
        stallWatchdogTask = nil
        player.pause()
        player.replaceCurrentItem(with: nil)

        currentMovie = movie
        currentSeriesGroup = KinoRepository.shared.seriesGroup(containing: movie)
        currentTime = 0
        duration = movie.durationMs > 1000 ? Double(movie.durationMs) / 1000.0 : 0
        isPlaying = false
        isBuffering = true
        isMinimized = false
        isPresented = true
        KinoPlayerWindowManager.shared.ensurePresented()
        isResolving = true
        isTempFastForwarding = false
        errorMessage = nil
        artworkImage = nil
        isSwitchingToDash = false
        didFallbackToMP4 = (qualityOverride == .auto1080p || qualityOverride == .hd720p)
        dismissedIntroForCurrentMovie = false
        dismissedNextEpisodeForCurrentMovie = false
        showNextEpisodeCard = false
        showSkipIntro = false
        introInterval = nil
        externalSubtitleCues = []
        activeSubtitleText = ""
        activeSubtitleLabel = "Off"
        embeddedSubtitleNames = []
        selectedEmbeddedSubtitleIndex = nil
        audioTrackNames = []
        selectedAudioTrackIndex = nil
        hdrBadgeText = nil
        streamInfoText = ""

        // Load per-movie audio delay & night mode
        let savedDelay = KinoSettings.shared.audioDelayMs(for: movie.mediaKey)
        audioDelayMs = savedDelay
        audioTapContext.delayMs = savedDelay
        nightModeEnabled = KinoSettings.shared.nightModeEnabled
        audioTapContext.nightModeEnabled = nightModeEnabled

        nextEpisodeCandidate = KinoRepository.shared.nextEpisode(after: movie)
        configureAudioSession()

        // Background 1:1 square-cropped artwork & intro lookup for Control Center / Lock Screen / Dynamic Island
        if let url = URL(string: movie.displayPosterUrl) {
            Task.detached(priority: .background) { [weak self] in
                if let (data, _) = try? await URLSession.shared.data(from: url),
                   let rawImg = UIImage(data: data) {
                    let squareImg = Self.makeSquareArtwork(from: rawImg, targetSize: 600)
                    await MainActor.run {
                        self?.artworkImage = squareImg
                        self?.updateNowPlayingInfo()
                    }
                }
            }
        }
        Task.detached(priority: .utility) { [weak self] in
            if let intro = await SubtitleAndIntroService.shared.fetchIntroInterval(for: movie) {
                await MainActor.run {
                    if self?.currentMovie?.id == movie.id {
                        self?.introInterval = intro
                    }
                }
            }
        }

        let resumeSec: Double
        if let forced = forceStartPosition {
            resumeSec = forced
        } else {
            resumeSec = KinoSettings.shared.progressMap[movie.mediaKey].flatMap { $0.isFinished ? nil : $0.positionSec } ?? 0
        }

        // Priority 0: Offline Downloaded Local File!
        if qualityOverride == nil, let localURL = OfflineDownloadManager.shared.localFileURL(for: movie.mediaKey) {
            let offlineStream = ResolvedStream(
                url: localURL,
                titleHint: movie.rawFilename,
                isOriginal: false,
                qualityLabel: "Offline Saved",
                headers: [:],
                contentLength: -1,
                supportsRange: true,
                isDashFastSeek: true,
                isOfflineLocal: true
            )
            currentStream = offlineStream
            isResolving = false
            startAVPlayer(stream: offlineStream, resumeSec: resumeSec)
            startLiveActivity(for: movie, stream: offlineStream)
            return
        }

        // Smart Auto-4K -> DASH Resume & Non-Native Container Rule:
        // 1) Non-native iOS containers (.mkv, .avi, .webm, .flv, .wmv) stall on AVPlayer in Original mode -> start directly in 1080p DASH/MP4 (<1s start).
        // 2) If resuming mid-movie (> 30s), start directly in Fast-Seek DASH 1080p.
        let basePref = qualityOverride ?? KinoSettings.shared.preferredQuality
        let effectivePref: StreamQualityPreference
        if basePref == .smartAuto4K && isNonNativeContainer(movie) {
            effectivePref = .auto1080p
            didFallbackToMP4 = true
        } else if basePref == .smartAuto4K && resumeSec > 30 {
            effectivePref = .auto1080p
        } else {
            effectivePref = basePref
        }

        Task {
            do {
                let stream = try await KinoRepository.shared.resolveStream(for: movie, qualityOverride: effectivePref)
                self.currentStream = stream
                self.isResolving = false

                if let castDev = CastManager.shared.activeCastDevice {
                    self.silenceAndUnloadLocalPlayerForCast()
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

        let itemToken = UUID()
        activeItemToken = itemToken
        let wantsSeek = resumeSec > 5
        pendingInitialSeekSec = wantsSeek ? resumeSec : nil
        if wantsSeek {
            currentTime = resumeSec
            isBuffering = true
        }

        guard CastManager.shared.activeCastDevice == nil else {
            silenceAndUnloadLocalPlayerForCast()
            return
        }
        player.isMuted = false
        CastManager.shared.refreshAirPlayAndExternalStatus()
        let isAirPlay = CastManager.shared.isAirPlayActive

        let asset: AVURLAsset
        if stream.isOfflineLocal {
            // Offline/cached local video: stream via LAN proxy when AirPlay is active so TV plays instantly, else direct file://
            if isAirPlay, let proxyUrl = LocalStreamProxy.shared.start(for: stream) {
                isUsingLocalProxyForAirPlay = true
                asset = AVURLAsset(url: proxyUrl)
            } else {
                isUsingLocalProxyForAirPlay = false
                asset = AVURLAsset(url: stream.url)
            }
        } else if let proxyUrl = LocalStreamProxy.shared.start(for: stream) {
            // Always serve remote streams via LAN proxy on Wi-Fi so AirPlay 2 TV handoff works on frame 1 without stripped headers
            isUsingLocalProxyForAirPlay = true
            asset = AVURLAsset(url: proxyUrl)
        } else {
            isUsingLocalProxyForAirPlay = false
            asset = AVURLAsset(url: stream.url, options: ["AVURLAssetHTTPHeaderFieldsKey": stream.headers])
        }
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = stream.isOriginal ? 18.0 : 12.0

        // Only attach MTAudioProcessingTap when user actually enabled Audio Delay or Night Mode (never during AirPlay 2)
        if !isAirPlay && (audioDelayMs != 0 || nightModeEnabled) {
            let tapCtx = audioTapContext
            Task {
                if !CastManager.shared.isAirPlayActive,
                   let mix = await AudioProcessorTapFactory.makeAudioMix(for: item, context: tapCtx) {
                    item.audioMix = mix
                }
            }
        }

        var didHandleReady = false
        statusObserver = item.observe(\.status, options: [.initial, .new]) { [weak self] observed, _ in
            Task { @MainActor in
                guard let self, self.activeItemToken == itemToken else { return }
                if observed.status == .failed {
                    let targetPos = self.pendingInitialSeekSec ?? max(resumeSec, self.currentTime)
                    self.pendingInitialSeekSec = nil
                    if stream.isOriginal && !self.didFallbackToMP4, let movie = self.currentMovie {
                        self.didFallbackToMP4 = true
                        self.play(movie: movie, qualityOverride: .auto1080p, forceStartPosition: targetPos)
                        return
                    }
                    self.errorMessage = observed.error?.localizedDescription ?? "Video playback failed."
                } else if observed.status == .readyToPlay && !didHandleReady {
                    didHandleReady = true
                    if let targetSec = self.pendingInitialSeekSec, targetSec > 5 {
                        // Wait briefly for seekableTimeRanges to populate on remote MP4/DASH streams
                        for _ in 0..<8 {
                            guard self.activeItemToken == itemToken else { return }
                            if !observed.seekableTimeRanges.isEmpty { break }
                            try? await Task.sleep(nanoseconds: 120_000_000)
                        }
                        guard self.activeItemToken == itemToken else { return }
                        let latestTarget = self.pendingInitialSeekSec ?? targetSec
                        let itemDur = observed.duration.seconds
                        let clampedTarget = (itemDur.isFinite && itemDur > 10) ? min(latestTarget, max(0, itemDur - 2)) : latestTarget
                        let seekCM = CMTime(seconds: clampedTarget, preferredTimescale: 600)
                        let tol = CMTime(seconds: 1.5, preferredTimescale: 600)
                        let ok = await self.player.seek(to: seekCM, toleranceBefore: tol, toleranceAfter: tol)
                        guard self.activeItemToken == itemToken else { return }
                        let landed = self.player.currentTime().seconds
                        if !ok || !landed.isFinite || abs(landed - clampedTarget) > 15 {
                            try? await Task.sleep(nanoseconds: 320_000_000)
                            guard self.activeItemToken == itemToken else { return }
                            _ = await self.player.seek(to: seekCM, toleranceBefore: tol, toleranceAfter: tol)
                        }
                        guard self.activeItemToken == itemToken else { return }
                        let finalPos = self.player.currentTime().seconds
                        self.currentTime = (finalPos.isFinite && finalPos > 1) ? finalPos : clampedTarget
                        self.pendingInitialSeekSec = nil
                    }
                    self.isBuffering = true
                    self.player.rate = self.isTempFastForwarding ? 2.0 : self.playbackRate
                    self.pipController?.canStartPictureInPictureAutomaticallyFromInline = KinoSettings.shared.autoPiP
                    self.discoverEmbeddedSubtitles(for: observed)
                    self.discoverAudioTracks(for: observed)
                    self.detectHDRFormat(for: observed)
                    self.refreshStreamInfoText()
                    self.attachExternalDisplayIfConnected()
                    self.updateNowPlayingInfo()
                    self.syncLiveActivity(force: true)
                }
            }
        }

        if wantsSeek {
            player.pause()
            player.replaceCurrentItem(with: item)
        } else {
            player.replaceCurrentItem(with: item)
            player.play()
        }
        attachExternalDisplayIfConnected()
        updateNowPlayingInfo()

        // 6-second stall watchdog: if an Original stream fails to start playing (e.g., unsupported codec/container), auto-fallback to 1080p DASH
        stallWatchdogTask?.cancel()
        if stream.isOriginal && !stream.isOfflineLocal && !didFallbackToMP4, let watchedMovie = currentMovie {
            let watchedURL = stream.url
            stallWatchdogTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 6_000_000_000)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard let self,
                          self.currentMovie?.id == watchedMovie.id,
                          self.currentStream?.url == watchedURL,
                          !self.isPlaying,
                          self.currentTime < 1.5,
                          !self.didFallbackToMP4 else { return }
                    self.didFallbackToMP4 = true
                    self.play(movie: watchedMovie, qualityOverride: .auto1080p, forceStartPosition: max(resumeSec, self.currentTime))
                }
            }
        }
    }

    // MARK: - Live HDR Detection, Dual-Audio Track Switcher & Stream Health

    private func inferHDRFromFilename(_ name: String) -> String? {
        let low = name.lowercased()
        if low.contains("dolby vision") || low.contains("dovi") || low.contains(".dv.") || low.contains(" dv ") {
            return "DV"
        }
        if low.contains("hdr10+") || low.contains("hdr10plus") {
            return "HDR10+"
        }
        if low.contains("hdr10") {
            return "HDR10"
        }
        if low.contains("hdr") {
            return "HDR"
        }
        return nil
    }

    private func detectHDRFormat(for item: AVPlayerItem) {
        let fallback = inferHDRFromFilename(currentMovie?.rawFilename ?? currentMovie?.title ?? "")
        Task {
            guard let tracks = try? await item.asset.loadTracks(withMediaType: .video),
                  let videoTrack = tracks.first,
                  let descriptions = try? await videoTrack.load(.formatDescriptions),
                  let rawDesc = descriptions.first else {
                await MainActor.run {
                    self.hdrBadgeText = fallback
                }
                return
            }

            let desc = rawDesc as CMFormatDescription
            let subType = CMFormatDescriptionGetMediaSubType(desc)
            var detected: String? = nil

            // Dolby Vision FourCCs: 'dvh1', 'dvhe', 'dva1', 'dvav'
            let dvCodes: [FourCharCode] = [0x64766831, 0x64766865, 0x64766131, 0x64766176]
            if dvCodes.contains(subType) {
                detected = "DV"
            }

            if detected == nil, let exts = CMFormatDescriptionGetExtensions(desc) as? [String: Any] {
                if let tf = exts[kCVImageBufferTransferFunctionKey as String] as? String {
                    if tf == (kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String) {
                        detected = "HDR10"
                    } else if tf == (kCVImageBufferTransferFunction_ITU_R_2100_HLG as String) {
                        detected = "HLG"
                    }
                }
                if detected == nil,
                   let matrix = exts[kCVImageBufferYCbCrMatrixKey as String] as? String,
                   matrix == (kCVImageBufferYCbCrMatrix_ITU_R_2020 as String) {
                    detected = "HDR"
                }
            }

            await MainActor.run {
                // Strictly show HDR badge ONLY when the active playing video track is genuine HDR (auto-hides on SDR!)
                self.hdrBadgeText = detected
            }
        }
    }

    private func discoverAudioTracks(for item: AVPlayerItem) {
        Task {
            guard let group = try? await item.asset.loadMediaSelectionGroup(for: .audible) else { return }
            let names = group.options.map { opt -> String in
                let title = opt.displayName
                return title.isEmpty ? (opt.locale?.localizedString(forLanguageCode: opt.locale?.language.languageCode?.identifier ?? "") ?? "Track") : title
            }
            let currentOpt = item.currentMediaSelection.selectedMediaOption(in: group)
            let selectedIdx = currentOpt.flatMap { group.options.firstIndex(of: $0) }
            await MainActor.run {
                self.audioTrackNames = names
                self.selectedAudioTrackIndex = selectedIdx ?? (names.isEmpty ? nil : 0)
            }
        }
    }

    func selectAudioTrack(index: Int) {
        guard let item = player.currentItem else { return }
        selectedAudioTrackIndex = index
        Task {
            guard let group = try? await item.asset.loadMediaSelectionGroup(for: .audible),
                  index >= 0, index < group.options.count else { return }
            let opt = group.options[index]
            await MainActor.run {
                item.select(opt, in: group)
                self.showToast("Audio: \(opt.displayName)")
            }
        }
    }

    func refreshStreamInfoText() {
        guard let item = player.currentItem else {
            streamInfoText = ""
            return
        }
        var parts: [String] = []
        let size = item.presentationSize
        if size.width > 0 && size.height > 0 {
            parts.append("\(Int(size.width))×\(Int(size.height))")
        }
        if let hdr = hdrBadgeText {
            parts.append(hdr)
        }
        if let event = item.accessLog()?.events.last {
            let bps = event.observedBitrate > 0 ? event.observedBitrate : event.indicatedBitrate
            if bps > 0 {
                let mbps = bps / 1_000_000.0
                parts.append(String(format: "%.1f Mbps", mbps))
            }
        }
        if let rangeVal = item.loadedTimeRanges.first?.timeRangeValue {
            let bufferedEnd = CMTimeGetSeconds(CMTimeAdd(rangeVal.start, rangeVal.duration))
            if bufferedEnd.isFinite {
                let ahead = max(0, Int(bufferedEnd - currentTime))
                parts.append("Buf \(ahead)s")
            }
        }
        streamInfoText = parts.joined(separator: " · ")
    }

    // MARK: - YouTube-Style Live Mini Player & Temporary 2x Speed

    func minimizeToMiniPlayer() {
        guard currentMovie != nil else {
            closePlayer()
            return
        }
        KinoOrientationHelper.resetToDefault()
        isTempFastForwarding = false
        if isPlaying {
            player.rate = playbackRate
        }
        isMinimized = true
        isPresented = false
    }

    func expandFromMiniPlayer() {
        guard currentMovie != nil else { return }
        isMinimized = false
        isPresented = true
        KinoPlayerWindowManager.shared.ensurePresented()
        if let phoneLayer = phonePlayerLayer {
            phoneLayer.player = player
        }
    }

    func registerMiniPlayerLayer(_ layer: AVPlayerLayer) {
        miniPlayerLayer = layer
        layer.player = player
        layer.videoGravity = .resizeAspectFill
    }

    func beginTemp2xSpeed() {
        guard !isTempFastForwarding, CastManager.shared.activeCastDevice == nil else { return }
        isTempFastForwarding = true
        if player.timeControlStatus == .playing || isPlaying {
            player.rate = 2.0
        }
    }

    func endTemp2xSpeed() {
        guard isTempFastForwarding else { return }
        isTempFastForwarding = false
        if player.timeControlStatus == .playing || isPlaying {
            player.rate = playbackRate
        }
    }

    // MARK: - Smart Auto-4K -> DASH Seek Switch

    func seek(by deltaSeconds: Double) {
        seek(to: max(0, min(duration > 0 ? duration : currentTime + deltaSeconds, currentTime + deltaSeconds)))
    }

    func seek(to seconds: Double) {
        let clamped = max(0, seconds)
        let jumpDistance = abs(clamped - currentTime)

        // Kino Smart Auto-4K -> DASH Seek Switch:
        // If playing Original 4K (=dv) and user seeks far (> 60s), switch seamlessly to DASH 1080p for instant <1s seeking!
        if isSwitchingToDash {
            pendingInitialSeekSec = clamped
            currentTime = clamped
            return
        }

        if CastManager.shared.activeCastDevice == nil,
           let stream = currentStream,
           let movie = currentMovie,
           stream.isOriginal,
           !stream.isOfflineLocal,
           KinoSettings.shared.preferredQuality == .smartAuto4K,
           jumpDistance > 60 {
            isSwitchingToDash = true
            pendingInitialSeekSec = clamped
            currentTime = clamped
            player.pause()
            Task {
                do {
                    let dashStream = try await KinoRepository.shared.resolveStream(for: movie, qualityOverride: .auto1080p)
                    let finalTarget = self.pendingInitialSeekSec ?? clamped
                    self.currentStream = dashStream
                    self.isSwitchingToDash = false
                    self.startAVPlayer(stream: dashStream, resumeSec: finalTarget)
                } catch {
                    self.isSwitchingToDash = false
                    self.pendingInitialSeekSec = nil
                    let target = CMTime(seconds: clamped, preferredTimescale: 600)
                    _ = await self.player.seek(to: target, toleranceBefore: CMTime(seconds: 1.5, preferredTimescale: 600), toleranceAfter: CMTime(seconds: 1.5, preferredTimescale: 600))
                    self.player.rate = self.playbackRate
                }
            }
            return
        }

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

    // MARK: - Audio Delay, Night Mode, Sleep Timer

    func adjustAudioDelay(by deltaMs: Int) {
        setAudioDelay(audioDelayMs + deltaMs)
    }

    func setAudioDelay(_ ms: Int) {
        let clamped = min(max(ms, -500), 1000)
        audioDelayMs = clamped
        audioTapContext.delayMs = max(0, clamped)
        if let movie = currentMovie {
            KinoSettings.shared.setAudioDelayMs(clamped, for: movie.mediaKey)
        }
        let sign = clamped > 0 ? "+" : ""
        showToast("Audio Delay: \(sign)\(clamped) ms")
    }

    func toggleNightMode() {
        nightModeEnabled.toggle()
        audioTapContext.nightModeEnabled = nightModeEnabled
        KinoSettings.shared.nightModeEnabled = nightModeEnabled
        showToast(nightModeEnabled ? "Volume Stabilizer ON" : "Volume Stabilizer OFF")
    }

    func setSleepTimer(_ option: SleepTimerOption) {
        sleepTimerTask?.cancel()
        sleepTimerOption = option
        if option == .off {
            sleepTimerRemainingSec = 0
            showToast("Sleep Timer Off")
            return
        }
        if option == .endOfMovie {
            sleepTimerRemainingSec = 0
            showToast("Sleep Timer: End of Movie")
            return
        }
        sleepTimerRemainingSec = option.rawValue * 60
        showToast("Sleep Timer: \(option.label)")
        sleepTimerTask = Task { [weak self] in
            while let self, !Task.isCancelled, self.sleepTimerRemainingSec > 0 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if Task.isCancelled { break }
                self.sleepTimerRemainingSec -= 1
                if self.sleepTimerRemainingSec <= 0 {
                    if self.isPlaying { self.togglePlayPause() }
                    self.sleepTimerOption = .off
                    self.showToast("Sleep Timer paused playback")
                }
            }
        }
    }

    // MARK: - Subtitles, Skip Intro & Auto-Next Episode

    private func discoverEmbeddedSubtitles(for item: AVPlayerItem) {
        Task {
            guard let group = try? await item.asset.loadMediaSelectionGroup(for: .legible) else { return }
            let names = group.options.map { $0.displayName }
            await MainActor.run {
                self.embeddedSubtitleNames = names
                if self.activeSubtitleLabel == "Off" {
                    item.select(nil, in: group)
                }
            }
        }
    }

    func selectEmbeddedSubtitle(index: Int?) {
        externalSubtitleCues = []
        activeSubtitleText = ""
        selectedEmbeddedSubtitleIndex = index
        guard let item = player.currentItem else { return }
        Task {
            guard let group = try? await item.asset.loadMediaSelectionGroup(for: .legible) else { return }
            await MainActor.run {
                if let idx = index, idx >= 0, idx < group.options.count {
                    item.select(group.options[idx], in: group)
                    self.activeSubtitleLabel = group.options[idx].displayName
                } else {
                    item.select(nil, in: group)
                    self.activeSubtitleLabel = "Off"
                }
            }
        }
    }

    func loadExternalSubtitles(cues: [SubtitleCue], label: String) {
        selectEmbeddedSubtitle(index: nil)
        externalSubtitleCues = cues
        activeSubtitleLabel = label
        updateActiveSubtitleCue()
        showToast("Subtitles: \(label)")
    }

    func disableSubtitles() {
        selectEmbeddedSubtitle(index: nil)
        externalSubtitleCues = []
        activeSubtitleText = ""
        activeSubtitleLabel = "Off"
    }

    private func updateActiveSubtitleCue() {
        guard !externalSubtitleCues.isEmpty else {
            if !activeSubtitleText.isEmpty { activeSubtitleText = "" }
            return
        }
        let t = currentTime
        if let cue = externalSubtitleCues.first(where: { t >= $0.startSec && t <= $0.endSec }) {
            if activeSubtitleText != cue.text { activeSubtitleText = cue.text }
        } else if !activeSubtitleText.isEmpty {
            activeSubtitleText = ""
        }
    }

    func skipIntro() {
        guard let intro = introInterval else { return }
        dismissedIntroForCurrentMovie = true
        showSkipIntro = false
        seek(to: intro.endSec + 0.5)
        showToast("Skipped Intro")
    }

    private func evaluateAutoNextEpisode() {
        guard KinoSettings.shared.autoNextEpisode,
              let next = nextEpisodeCandidate,
              !dismissedNextEpisodeForCurrentMovie,
              duration > 60 else {
            if showNextEpisodeCard { showNextEpisodeCard = false }
            return
        }
        let remaining = duration - currentTime
        if remaining <= 15 && remaining > 0.5 {
            showNextEpisodeCard = true
            nextEpisodeCountdown = max(1, Int(ceil(remaining)))
        } else if remaining <= 0.5 && showNextEpisodeCard {
            showNextEpisodeCard = false
            play(movie: next)
        } else if showNextEpisodeCard && remaining > 18 {
            showNextEpisodeCard = false
        }
    }

    func playNextEpisodeNow() {
        guard let next = nextEpisodeCandidate else { return }
        showNextEpisodeCard = false
        play(movie: next)
    }

    func dismissNextEpisodeCard() {
        dismissedNextEpisodeForCurrentMovie = true
        showNextEpisodeCard = false
    }

    func showToast(_ message: String) {
        toastTask?.cancel()
        statusToast = message
        toastTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_400_000_000)
            if !Task.isCancelled {
                await MainActor.run { self?.statusToast = nil }
            }
        }
    }

    // MARK: - Casting, Play/Pause, Rate & Close

    private func silenceAndUnloadLocalPlayerForCast() {
        activeItemToken = UUID()
        pendingInitialSeekSec = nil
        isSwitchingToDash = false
        isUsingLocalProxyForAirPlay = false
        player.isMuted = true
        player.pause()
        player.replaceCurrentItem(with: nil)
    }

    func handleAirPlayRouteChanged(isAirPlayActive: Bool) {
        isExternalDisplayActive = isAirPlayActive || (externalWindow != nil)
        if !isAirPlayActive {
            player.volume = 1.0
        }
        guard CastManager.shared.activeCastDevice == nil,
              let stream = currentStream else {
            updateNowPlayingInfo()
            return
        }
        if isAirPlayActive {
            // Drop MTAudioProcessingTap immediately and ensure both cached local & remote videos stream via LAN proxy
            player.currentItem?.audioMix = nil
            if !isUsingLocalProxyForAirPlay {
                let pos = currentTime
                startAVPlayer(stream: stream, resumeSec: pos)
            }
        } else if stream.isOfflineLocal && isUsingLocalProxyForAirPlay {
            let pos = currentTime
            startAVPlayer(stream: stream, resumeSec: pos)
        }
        updateNowPlayingInfo()
    }

    func switchToCastDevice(_ device: DiscoveredCastDevice) {
        guard let movie = currentMovie, let stream = currentStream else { return }
        let pos = currentTime
        silenceAndUnloadLocalPlayerForCast()
        startBackgroundCastKeepAlive()
        CastManager.shared.castMovie(to: device, stream: stream, movie: movie, startPositionSec: pos)
        updateNowPlayingInfo()
        syncLiveActivity(force: true)
    }

    func stopCastingAndResumeLocal() {
        let pos = CastManager.shared.activeCastDevice != nil ? CastManager.shared.castPositionSec : currentTime
        CastManager.shared.disconnectCast()
        detachExternalDisplayWindow()
        stopBackgroundCastKeepAlive()
        player.isMuted = false
        // If pulling back from AirPlay, briefly disable external playback so iOS brings video back to iPhone
        if CastManager.shared.isAirPlayActive || player.isExternalPlaybackActive {
            player.allowsExternalPlayback = false
            isExternalDisplayActive = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                self?.player.allowsExternalPlayback = true
                CastManager.shared.refreshAirPlayAndExternalStatus(externalVideoActive: false)
            }
        }
        if let stream = currentStream {
            startAVPlayer(stream: stream, resumeSec: pos)
        }
        updateNowPlayingInfo()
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
            player.rate = isTempFastForwarding ? 2.0 : playbackRate
        }
        updateNowPlayingInfo()
        syncLiveActivity(force: true)
    }

    func setRate(_ rate: Float) {
        playbackRate = rate
        guard CastManager.shared.activeCastDevice == nil else { return }
        if player.timeControlStatus == .playing && !isTempFastForwarding {
            player.rate = rate
        }
    }

    func closePlayer() {
        stallWatchdogTask?.cancel()
        stallWatchdogTask = nil
        KinoOrientationHelper.resetToDefault()
        sleepTimerTask?.cancel()
        sleepTimerOption = .off
        sleepTimerRemainingSec = 0
        isTempFastForwarding = false
        if let movie = currentMovie, duration > 15 {
            KinoSettings.shared.saveProgress(mediaKey: movie.mediaKey, positionSec: currentTime, durationSec: duration)
        }
        if isPiPActive || pipController?.isPictureInPictureActive == true {
            pipController?.stopPictureInPicture()
        }
        player.pause()
        player.replaceCurrentItem(with: nil)
        miniPlayerLayer?.player = nil
        detachExternalDisplayWindow()
        if CastManager.shared.activeCastDevice == nil {
            stopBackgroundCastKeepAlive()
            LiveActivityManager.shared.end()
        }
        isPresented = false
        isMinimized = false
        currentMovie = nil
        currentStream = nil
        currentSeriesGroup = nil
        hdrBadgeText = nil
        streamInfoText = ""
        audioTrackNames = []
        selectedAudioTrackIndex = nil
        updateNowPlayingInfo()
    }

    // MARK: - Live Activity Sync (Disabled in v1.5.0 to avoid duplicate Lock Screen card below native media player)

    private func startLiveActivity(for movie: MovieItem, stream: ResolvedStream) {
        LiveActivityManager.shared.end()
    }

    private func syncLiveActivity(force: Bool) {
        // Native iOS Lock Screen media controls (MPNowPlayingInfoCenter) handle playback controls cleanly.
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
        externalPlayerLayer?.videoGravity = gravity
    }

    func startPiP() {
        guard let pip = pipController, pip.isPictureInPicturePossible else { return }
        configureAudioSession()
        pip.startPictureInPicture()
    }

    // MARK: - Dedicated External Display (USB-C / HDMI / AirPlay Screen)

    private func attachExternalDisplayIfConnected() {
        let hasRealExternal = UIScreen.screens.count > 1
            && !UIScreen.main.isCaptured
            && UIScreen.screens.dropFirst().contains(where: { $0.mirrored == nil })
        guard hasRealExternal else {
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
        updateLayerGravity()
        isExternalDisplayActive = true
    }

    private func detachExternalDisplayWindow() {
        externalPlayerLayer?.player = nil
        externalPlayerLayer?.removeFromSuperlayer()
        externalPlayerLayer = nil
        externalWindow?.isHidden = true
        externalWindow = nil
        isExternalDisplayActive = CastManager.shared.isAirPlayActive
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
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.handleDidBecomeActive() }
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
        } else if !KinoSettings.shared.autoPiP && KinoSettings.shared.lockScreenCastKeepAlive && CastManager.shared.activeCastDevice == nil {
            if !isPiPActive {
                phonePlayerLayer?.player = nil
            }
            if isPlaying {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                    guard let self, CastManager.shared.activeCastDevice == nil else { return }
                    if self.player.timeControlStatus != .playing {
                        self.player.rate = self.playbackRate
                    }
                }
            }
        }

        syncLiveActivity(force: true)
    }

    private func handleWillEnterForeground() {
        if isPiPActive || pipController?.isPictureInPictureActive == true {
            isMinimized = false
            isPresented = true
            pipController?.stopPictureInPicture()
        }
        if let phoneLayer = phonePlayerLayer, phoneLayer.player == nil {
            phoneLayer.player = player
        }
        if isMinimized, let miniLayer = miniPlayerLayer, miniLayer.player == nil {
            miniLayer.player = player
        }
        attachExternalDisplayIfConnected()
        CastManager.shared.refreshAirPlayAndExternalStatus()
        syncLiveActivity(force: true)
    }

    private func handleDidBecomeActive() {
        // Auto-restore full-screen playback immediately when returning to Kino while PiP is floating
        if isPiPActive || pipController?.isPictureInPictureActive == true {
            isMinimized = false
            isPresented = true
            pipController?.stopPictureInPicture()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                guard let self else { return }
                if self.pipController?.isPictureInPictureActive == true {
                    self.pipController?.stopPictureInPicture()
                }
                if let phoneLayer = self.phonePlayerLayer, phoneLayer.player == nil {
                    phoneLayer.player = self.player
                }
            }
        }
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
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? Double(isTempFastForwarding ? 2.0 : playbackRate) : 0.0
        ]
        let dest = CastManager.shared.activeDestinationName
        let cleanInfo: String = {
            var parts: [String] = []
            if !movie.meta.year.isEmpty { parts.append(movie.meta.year) }
            if !movie.category.isEmpty { parts.append(movie.category) }
            return parts.isEmpty ? "Cinemon" : parts.joined(separator: " · ")
        }()
        let subtitle = dest.isEmpty ? cleanInfo : "Casting to \(dest)"
        info[MPMediaItemPropertyArtist] = subtitle
        let effectiveDuration: Double = {
            if duration > 1 { return duration }
            if CastManager.shared.castDurationSec > 1 { return CastManager.shared.castDurationSec }
            if movie.durationMs > 1000 { return Double(movie.durationMs) / 1000.0 }
            return 0
        }()
        if effectiveDuration > 1 {
            info[MPMediaItemPropertyPlaybackDuration] = effectiveDuration
        }
        if let img = artworkImage {
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: img.size) { _ in img }
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    nonisolated private static func makeSquareArtwork(from image: UIImage, targetSize: CGFloat = 600) -> UIImage {
        let size = image.size
        guard size.width > 0, size.height > 0 else { return image }
        let scale = max(targetSize / size.width, targetSize / size.height)
        let drawWidth = size.width * scale
        let drawHeight = size.height * scale
        let originX = (targetSize - drawWidth) / 2.0
        // Slight upward bias (35%) on portrait posters so faces/titles stay centered in 1:1 Control Center square
        let originY = size.height > size.width ? (targetSize - drawHeight) * 0.35 : (targetSize - drawHeight) / 2.0
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: targetSize, height: targetSize), format: format)
        return renderer.image { _ in
            image.draw(in: CGRect(x: originX, y: originY, width: drawWidth, height: drawHeight))
        }
    }
}

extension PlaybackEngine: AVPictureInPictureControllerDelegate {
    nonisolated func pictureInPictureControllerWillStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor in self.isPiPActive = true }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor in
            self.isPiPActive = false
            if self.isPresented, let phoneLayer = self.phonePlayerLayer, phoneLayer.player == nil {
                phoneLayer.player = self.player
            }
        }
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        Task { @MainActor in
            self.isMinimized = false
            self.isPresented = true
            completionHandler(true)
        }
    }
}
