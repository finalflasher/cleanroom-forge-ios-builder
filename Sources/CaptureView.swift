import simd
import Combine
import SwiftUI
import UIKit

struct CaptureView: View {
    @StateObject private var camera = CameraManager()
    @StateObject private var motion = MotionManager()
    @StateObject private var locationManager = LocationManager()
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var jobManager = StitchJobManager.shared

    @State private var captureMode: CaptureMode = .fullSphere
    @State private var hdrMode: HDRMode = AppSettings.shared.enableHDR ? .bracket3 : .standard
    @State private var resolution: OutputResolution = .res8K
    @State private var autoLockExposure = true
    @State private var showEVSlider = false

    @State private var targets: [SphereTarget] = []
    @State private var shots: [CapturedShot] = []
    @State private var hasInitializedTargets = false
    @State private var lastThumbnail: UIImage?

    // Pure Auto-Capture alignment & adaptive stability state
    @State private var lockedTargetID: Int?
    @State private var isAlignedOnFirstDot = false
    @State private var holdProgress: CGFloat = 0
    @State private var isTooShakyWarning = false
    @State private var smoothedShake: Float = 0
    @State private var shakeHistory: [CGFloat] = Array(repeating: 0.08, count: 18)
    @State private var graphTickCounter: Int = 0
    @State private var brainTickCounter: Int = 0
    @State private var liveBrainDecision = AutonomousDecision(
        detailMode: .mp12,
        recommendedResolution: .res8K,
        maxShutterSeconds: 1.0 / 30.0,
        burstFrames: 2,
        greenStabilityLimit: 0.080,
        isShaky: false,
        badgeText: "AUTO · 8K 2×",
        sceneIcon: "sun.haze.fill",
        isNightScene: false
    )

    private var activeResolution: OutputResolution {
        settings.cameraBrainMode == .manual ? resolution : liveBrainDecision.recommendedResolution
    }
    @State private var lastTickDate = Date()
    @State private var flashOpacity: Double = 0

    // Sheets & Toast
    @State private var showGallery = false
    @State private var showSettings = false
    @State private var showQueueSheet = false
    @State private var toastText: String?

    private let alignmentTimer = Timer.publish(every: 1.0 / 60.0, on: .main, in: .common).autoconnect()
    private let hapticLight = UIImpactFeedbackGenerator(style: .light)
    private let hapticMedium = UIImpactFeedbackGenerator(style: .medium)
    private let hapticNotify = UINotificationFeedbackGenerator()

    private var accentGold: Color { settings.accentColor }
    private var targetTint: Color { settings.accentColor.opacity(0.78) }
    private let warnAmber = Color(red: 1.0, green: 0.62, blue: 0.04)

    var capturedCount: Int { shots.count }
    var totalTargets: Int { max(1, targets.count) }
    var captureFraction: CGFloat {
        min(1.0, CGFloat(capturedCount) / CGFloat(totalTargets))
    }

    var body: some View {
        ZStack {
            settings.surfaceBackground.ignoresSafeArea()

            if camera.isAuthorized {
                CameraPreviewView(session: camera.session)
                    .ignoresSafeArea()
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "camera.viewfinder")
                        .font(.system(size: 40, weight: .light))
                        .foregroundStyle(accentGold.opacity(0.85))
                    Text(camera.statusError ?? "Requesting Camera Access…")
                        .font(.subheadline)
                        .foregroundStyle(settings.primaryText.opacity(0.85))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 36)
                }
            }

            // Subtle Material You tinted top & bottom vignette
            VStack(spacing: 0) {
                LinearGradient(colors: [settings.surfaceBackground.opacity(0.72), .clear], startPoint: .top, endPoint: .bottom)
                    .frame(height: 155)
                Spacer()
                LinearGradient(colors: [.clear, settings.surfaceBackground.opacity(0.85)], startPoint: .top, endPoint: .bottom)
                    .frame(height: 230)
            }
            .ignoresSafeArea()
            .allowsHitTesting(false)

            // 1:1 World-Locked 3D PhotoSphere Guidance + AR Ghost Preview Overlay
            GeometryReader { geo in
                ZStack {
                    if settings.showGhostPreview {
                        ForEach(Array(shots.enumerated()), id: \.element.id) { idx, shot in
                            let proj = motion.projectToScreen(
                                direction: shot.basis.forward,
                                screenSize: geo.size,
                                vFovRad: camera.vFovRad
                            )
                            if proj.visible {
                                GhostFrameFootprint(
                                    index: idx + 1,
                                    accentColor: accentGold,
                                    rollRad: motion.basis.roll - shot.basis.roll
                                )
                                .position(proj.point)
                            }
                        }
                    }

                    ForEach(targets) { target in
                        let proj = motion.projectToScreen(
                            direction: target.direction,
                            screenSize: geo.size,
                            vFovRad: camera.vFovRad
                        )
                        if proj.visible {
                            let isAligned = (target.id == lockedTargetID) && !target.isCaptured && proj.angleDeg < 4.0
                            MinimalTargetDot(
                                isCaptured: target.isCaptured,
                                isAligned: isAligned,
                                accentTint: targetTint,
                                accentGold: accentGold,
                                scale: CGFloat(settings.overlayScale)
                            )
                            .position(proj.point)
                        }
                    }

                    MinimalHorizonBar(
                        rollRad: motion.basis.roll,
                        accentGold: accentGold,
                        scale: CGFloat(settings.overlayScale)
                    )
                    .position(x: geo.size.width * 0.5, y: geo.size.height * 0.5)

                    MinimalReticleView(
                        progress: holdProgress,
                        isCapturing: camera.isCapturing,
                        isAligned: (shots.isEmpty && isAlignedOnFirstDot) || (lockedTargetID != nil && holdProgress > 0.04),
                        isShaky: isTooShakyWarning,
                        accentGold: accentGold,
                        warnAmber: warnAmber,
                        scale: CGFloat(settings.overlayScale)
                    )
                    .position(x: geo.size.width * 0.5, y: geo.size.height * 0.5)
                }
            }
            .ignoresSafeArea()
            .allowsHitTesting(false)

            // Crisp shutter flash
            Color.white
                .opacity(flashOpacity)
                .ignoresSafeArea()
                .allowsHitTesting(false)

            // Pro Material You Camera HUD (Top = read-only telemetry; Bottom = 100% thumb-reachable controls)
            let uScale = CGFloat(max(0.8, min(1.3, settings.uiScale)))
            let tScale = CGFloat(max(0.8, min(1.4, settings.uiTextScale)))
            VStack(spacing: 0) {
                // Ultra-minimal progress pill directly under the Dynamic Island
                if let job = jobManager.currentJob, job.isMinimized {
                    backgroundStitchPill(job: job)
                        .padding(.top, 2)
                        .transition(.scale(scale: 0.85).combined(with: .opacity))
                }

                HStack(alignment: .top, spacing: 10) {
                    if settings.showTelemetryPill {
                        smartTelemetryPill
                            .scaleEffect(uScale, anchor: .topLeading)
                    }
                    Spacer()
                    if settings.showMiniRadar {
                        MiniRadarGlobe(
                            targets: targets,
                            basis: motion.basis,
                            accentColor: accentGold,
                            glassColor: settings.hudGlassBackground,
                            borderColor: settings.tonalBorder
                        )
                        .scaleEffect(uScale, anchor: .topTrailing)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.top, 8)

                if let toast = toastText {
                    Text(toast)
                        .font(.system(size: 12 * min(1.35, tScale), weight: .semibold))
                        .foregroundStyle(settings.primaryText)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .background(settings.hudGlassBackground, in: Capsule())
                        .overlay(Capsule().stroke(settings.tonalBorder, lineWidth: 0.8))
                        .padding(.horizontal, 16)
                        .padding(.top, 8)
                        .transition(.opacity)
                }

                Spacer()

                Text(statusLine)
                    .font(.system(size: 12 * min(1.3, tScale), weight: .semibold))
                    .foregroundStyle(isTooShakyWarning ? warnAmber : settings.primaryText.opacity(0.92))
                    .shadow(color: .black.opacity(0.75), radius: 4, y: 1)
                    .padding(.bottom, 14 * uScale + max(0, (uScale - 1.0) * 26))

                if showEVSlider {
                    evSliderBar
                        .padding(.horizontal, 16)
                        .padding(.bottom, 10)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }

                // Thumb-Reachable Quick Pill Row: Lens + Auto/Hybrid/Manual + EV
                HStack(spacing: 8 * uScale) {
                    lensSwitcherPill
                    brainModeBadge
                    evQuickBadge
                }
                .scaleEffect(min(1.18, uScale), anchor: .bottom)
                .padding(.horizontal, 12)
                .padding(.bottom, 11 * uScale)

                topGlassBar
                    .padding(.horizontal, 14)
                    .padding(.bottom, 14 * uScale)

                bottomDeck
                    .scaleEffect(uScale, anchor: .bottom)
                    .padding(.horizontal, 22)
                    .padding(.bottom, 20)
            }

            // Foreground Stitching Overlay
            if let job = jobManager.currentJob, !job.isMinimized {
                foregroundStitchOverlay(job: job)
            }
        }
        .statusBarHidden(false)
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            settings.captureDetailMode = resolution.linkedDetailMode
            camera.checkPermissionsAndStart()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                camera.applyResolutionProfile(resolution)
            }
            motion.start()
            locationManager.startIfEnabled()
            hapticLight.prepare()
            hapticMedium.prepare()
            hapticNotify.prepare()
            loadLatestThumbnail()
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            camera.stop()
            motion.stop()
            locationManager.stop()
        }
        .onChange(of: settings.tagGPSLocation) { _, _ in
            locationManager.startIfEnabled()
        }
        .onChange(of: settings.captureDetailModeRaw) { _, _ in
            camera.applyCaptureDetailMode(settings.captureDetailMode)
        }
        .onChange(of: settings.enableHDR) { _, enabled in
            hdrMode = enabled ? .bracket3 : .standard
        }
        .onChange(of: settings.targetDensityRaw) { _, _ in
            if shots.isEmpty {
                regenerateTargets()
            }
        }
        .onReceive(alignmentTimer) { now in
            let dt = CGFloat(min(0.05, now.timeIntervalSince(lastTickDate)))
            lastTickDate = now
            handleAlignmentTick(dt: dt)
        }
        .fullScreenCover(item: $jobManager.completedResultToOpen) { res in
            SphereViewer360Sheet(
                edrImage: res.edrImage,
                fileURL: res.savedItem?.url,
                initialPitchRad: res.centerPitchRad,
                hdrBuffer: res.hdrBuffer,
                bounds: res.bounds,
                isPartialSphere: res.isPartialSphere,
                isEDR: res.isEDR
            )
        }
        .sheet(isPresented: $showGallery, onDismiss: { loadLatestThumbnail() }) {
            GalleryView()
        }
        .sheet(isPresented: $showSettings) {
            SettingsView()
        }
        .sheet(isPresented: $showQueueSheet) {
            StitchQueueSheet()
        }
    }

    // MARK: - Autonomous / Hybrid / Manual Camera Brain Badge
    private var brainModeBadge: some View {
        let isHybrid = (settings.cameraBrainMode == .hybrid)
        let isManual = (settings.cameraBrainMode == .manual)
        return Button {
            switch settings.cameraBrainMode {
            case .autonomous:
                settings.cameraBrainMode = .manual
                camera.applyResolutionProfile(resolution)
                showToast("Manual Mode · Locked to \(resolution.rawValue)")
            case .hybrid:
                settings.cameraBrainMode = .autonomous
                camera.setEVBias(0.0)
                autoLockExposure = true
                hdrMode = settings.enableHDR ? .bracket3 : .standard
                camera.setFPSMode(.auto)
                showToast("Auto Mode · Adjusts 8K–16K by lighting")
            case .manual:
                settings.cameraBrainMode = .autonomous
                showToast("Auto Mode · Adjusts 8K–16K by lighting")
            }
        } label: {
            let tScale = CGFloat(max(0.8, min(1.4, settings.uiTextScale)))
            HStack(spacing: 5) {
                Image(systemName: liveBrainDecision.sceneIcon)
                    .font(.system(size: 11.5 * tScale, weight: .semibold))
                Text(liveBrainDecision.badgeText)
                    .font(.system(size: 11.5 * tScale, weight: .bold).monospacedDigit())
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .foregroundStyle(isHybrid ? .black : (isManual ? settings.primaryText : settings.accentForeground))
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                isHybrid ? warnAmber : (isManual ? settings.hudGlassBackground : accentGold),
                in: Capsule()
            )
            .overlay(Capsule().stroke(settings.tonalBorder, lineWidth: 0.8))
        }
        .buttonStyle(.plain)
    }

    private func promoteToHybridIfAutonomous(_ reason: String) {
        if settings.cameraBrainMode == .autonomous {
            settings.cameraBrainMode = .hybrid
            showToast("Hybrid Mode · Adapted around \(reason)")
        }
    }

    // MARK: - Manual EV Quick Badge & Expandable Slider
    private var evQuickBadge: some View {
        Button {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                showEVSlider.toggle()
            }
        } label: {
            let tScale = CGFloat(max(0.8, min(1.4, settings.uiTextScale)))
            HStack(spacing: 4) {
                Image(systemName: "plusminus")
                    .font(.system(size: 11.5 * tScale, weight: .bold))
                Text(String(format: "%+.1f", camera.evBias))
                    .font(.system(size: 11.5 * tScale, weight: .bold).monospacedDigit())
            }
            .foregroundStyle(abs(camera.evBias) > 0.05 || showEVSlider ? settings.accentForeground : settings.primaryText)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                (abs(camera.evBias) > 0.05 || showEVSlider) ? accentGold : settings.hudGlassBackground,
                in: Capsule()
            )
            .overlay(Capsule().stroke(settings.tonalBorder, lineWidth: 0.8))
        }
        .buttonStyle(.plain)
    }

    private var evSliderBar: some View {
        HStack(spacing: 10) {
            Text("-2.0")
                .font(.system(size: 9.5, weight: .bold).monospacedDigit())
                .foregroundStyle(settings.secondaryText)
            Slider(
                value: Binding(
                    get: { Double(camera.evBias) },
                    set: {
                        let v = Float($0)
                        camera.setEVBias(v)
                        if abs(v) > 0.05 { promoteToHybridIfAutonomous(String(format: "EV %+.1f", v)) }
                    }
                ),
                in: -2.0...2.0,
                step: 0.1
            )
            .tint(accentGold)
            Text("+2.0")
                .font(.system(size: 9.5, weight: .bold).monospacedDigit())
                .foregroundStyle(settings.secondaryText)

            Button("0.0") {
                camera.setEVBias(0.0)
            }
            .font(.system(size: 10, weight: .bold).monospacedDigit())
            .foregroundStyle(settings.accentForeground)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(accentGold, in: Capsule())
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(settings.hudGlassBackground, in: Capsule())
        .overlay(Capsule().stroke(settings.tonalBorder, lineWidth: 0.9))
    }

    // MARK: - Floating Non-Blocking Background Stitch Pill (Dynamic Island Companion)
    @ViewBuilder
    private func backgroundStitchPill(job: StitchJob) -> some View {
        let pct = Int(round(job.progress * 100))
        if job.isCompleted && job.result != nil {
            return AnyView(
                HStack(spacing: 9) {
                    Button {
                        jobManager.openCompletedJob()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 13, weight: .bold))
                            Text("Ready · 100% · Tap to View")
                                .font(.system(size: 12.5, weight: .bold))
                                .monospacedDigit()
                        }
                        .foregroundStyle(settings.accentForeground)
                    }
                    .buttonStyle(.plain)

                    Button {
                        jobManager.dismissCurrentJob()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(settings.accentForeground.opacity(0.85))
                            .padding(3)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 15)
                .padding(.vertical, 7.5)
                .background(accentGold, in: Capsule())
                .shadow(color: .black.opacity(0.35), radius: 8, y: 3)
            )
        } else if job.errorMessage != nil {
            return AnyView(
                Button {
                    showQueueSheet = true
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 12.5, weight: .bold))
                            .foregroundStyle(.red)
                        Text("Stitch Failed · Tap to Retry")
                            .font(.system(size: 12.5, weight: .bold))
                            .foregroundStyle(settings.primaryText)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7.5)
                    .background(settings.hudGlassBackground, in: Capsule())
                    .overlay(Capsule().stroke(Color.red.opacity(0.6), lineWidth: 1.0))
                    .shadow(color: .black.opacity(0.35), radius: 8, y: 3)
                }
                .buttonStyle(.plain)
            )
        } else {
            return AnyView(
                Button {
                    showQueueSheet = true
                } label: {
                    VStack(spacing: 4.5) {
                        HStack(spacing: 7) {
                            if job.isPaused {
                                Image(systemName: "pause.fill")
                                    .font(.system(size: 11, weight: .bold))
                                    .foregroundStyle(warnAmber)
                            } else {
                                ZStack {
                                    Circle()
                                        .stroke(Color.white.opacity(0.22), lineWidth: 2.2)
                                    Circle()
                                        .trim(from: 0, to: max(0.06, job.progress))
                                        .stroke(accentGold, style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
                                        .rotationEffect(.degrees(-90))
                                }
                                .frame(width: 14, height: 14)
                            }
                            let labelPrefix = job.isPaused ? "Paused" : "Processing"
                            Text(jobManager.queuedJobCount > 0 ? "\(labelPrefix) · \(pct)% (+\(jobManager.queuedJobCount))" : "\(labelPrefix) · \(pct)%")
                                .font(.system(size: 12.5, weight: .bold))
                                .monospacedDigit()
                                .foregroundStyle(job.isPaused ? warnAmber : settings.primaryText)
                        }

                        GeometryReader { barGeo in
                            ZStack(alignment: .leading) {
                                Capsule()
                                    .fill(Color.white.opacity(0.16))
                                Capsule()
                                    .fill(job.isPaused ? warnAmber : accentGold)
                                    .frame(width: max(8, barGeo.size.width * CGFloat(max(0.03, min(1.0, job.progress)))))
                            }
                        }
                        .frame(width: 148, height: 3)
                    }
                    .padding(.horizontal, 15)
                    .padding(.vertical, 7)
                    .background(settings.hudGlassBackground, in: Capsule())
                    .overlay(Capsule().stroke(settings.tonalBorder, lineWidth: 0.95))
                    .shadow(color: .black.opacity(0.35), radius: 8, y: 3)
                }
                .buttonStyle(.plain)
            )
        }
    }

    // MARK: - Foreground Stitch Overlay
    private func foregroundStitchOverlay(job: StitchJob) -> some View {
        ZStack {
            settings.surfaceBackground.opacity(0.88).ignoresSafeArea()
            VStack(spacing: 14) {
                ProgressView(value: job.progress)
                    .progressViewStyle(.linear)
                    .tint(accentGold)
                    .frame(width: 230)

                Text(job.stageText)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(settings.primaryText)
                    .multilineTextAlignment(.center)

                Text("\(Int(job.progress * 100))% · \(settings.engine.title) · \(job.resolutionLabel)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(settings.secondaryText)

                if let err = job.errorMessage {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                    Button("Close") {
                        jobManager.dismissCurrentJob()
                    }
                    .font(.caption.weight(.bold))
                    .foregroundStyle(settings.accentForeground)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 8)
                    .background(accentGold, in: Capsule())
                } else {
                    Button {
                        withAnimation(.easeInOut(duration: 0.22)) {
                            jobManager.minimizeCurrentJob()
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "arrow.down.right.and.arrow.up.left")
                            Text("Minimize to Background")
                        }
                        .font(.caption.weight(.bold))
                        .foregroundStyle(accentGold)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .background(settings.elevatedSurface, in: Capsule())
                        .overlay(Capsule().stroke(accentGold.opacity(0.5), lineWidth: 0.9))
                    }
                    .padding(.top, 4)
                }
            }
            .padding(26)
            .background(settings.cardBackground, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(settings.tonalBorder, lineWidth: 1))
        }
    }

    private var stabilityColor: Color {
        if smoothedShake <= 0.075 { return Color(red: 0.20, green: 0.83, blue: 0.60) }
        if smoothedShake <= 0.175 { return Color(red: 1.0, green: 0.78, blue: 0.04) }
        return Color(red: 1.0, green: 0.27, blue: 0.23)
    }

    private var smartTelemetryPill: some View {
        HStack(spacing: 8) {
            if motion.isNodalDrifting && !shots.isEmpty {
                Image(systemName: "scope")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(warnAmber)
                Text("TURN IN PLACE · DON'T STEP")
                    .font(.system(size: 10, weight: .bold).monospacedDigit())
                    .foregroundStyle(warnAmber)
            } else {
                Circle()
                    .fill(stabilityColor)
                    .frame(width: 6, height: 6)
                Text("\(camera.shutterLabel) · \(camera.activeFPS)fps")
                    .font(.system(size: 10, weight: .semibold).monospacedDigit())
                    .foregroundStyle(settings.primaryText)

                if settings.showStabilityGraph {
                    Divider()
                        .frame(height: 11)
                        .overlay(settings.dividerColor)
                    MiniStabilityGraph(samples: shakeHistory, style: settings.stabilityGraphStyle)
                        .frame(width: 60, height: 16)
                }
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 5)
        .background(settings.hudGlassBackground, in: Capsule())
        .overlay(
            Capsule().stroke(
                settings.showStabilityGraph ? stabilityColor.opacity(0.45) : settings.tonalBorder,
                lineWidth: 0.8
            )
        )
        .animation(.easeInOut(duration: 0.22), value: stabilityColor)
    }

    private var statusLine: String {
        if camera.isCapturing {
            return "HOLD STILL · CAPTURING"
        }
        if isTooShakyWarning {
            return settings.dotLockMode == .autoGreen
                ? "Hold steady · Waiting for Green stability"
                : "Camera shaking · Hold steady for crisp capture"
        }
        let remaining = targets.filter { !$0.isCaptured }.count
        if shots.isEmpty {
            return isAlignedOnFirstDot
                ? "Dot aligned · Tap capture button to start"
                : "Align circle with any dot to unlock capture"
        }
        if shots.count == 1 {
            return "1 of \(totalTargets) captured · Align dots (Auto-capture ON)"
        }
        if remaining == 0 {
            return "All targets captured · Tap ✓ to stitch"
        }
        return "\(capturedCount) of \(totalTargets) captured · Tap ✓ to stitch or ✕ to clear"
    }

    private func cycleResolution() {
        let all = OutputResolution.allCases
        let current = activeResolution
        if let idx = all.firstIndex(of: current) {
            resolution = all[(idx + 1) % all.count]
            if settings.cameraBrainMode != .manual {
                settings.cameraBrainMode = .manual
            }
            settings.captureDetailMode = resolution.linkedDetailMode
            camera.applyResolutionProfile(resolution)
            showToast(resolution.profileToast)
        }
    }

    private var topGlassBar: some View {
        let s = CGFloat(max(0.8, min(2.0, settings.controlBarScale * settings.uiScale)))
        let ts = CGFloat(max(0.8, min(1.4, settings.uiTextScale)))
        let isTwoRow = s > 1.35
        let textSize = (isTwoRow ? (13.0 + (s - 1.35) * 2.5) : (11.5 * s)) * ts
        let iconSize = (isTwoRow ? (13.5 + (s - 1.35) * 2.5) : (12.0 * s)) * ts
        let padV = isTwoRow ? (8.0 + (s - 1.35) * 4.5) : (7.0 * s)

        return Group {
            if isTwoRow {
                VStack(spacing: 0) {
                    HStack(spacing: 0) {
                        Button {
                            let all = HDRMode.allCases
                            if let idx = all.firstIndex(of: hdrMode) {
                                hdrMode = all[(idx + 1) % all.count]
                                settings.enableHDR = (hdrMode != .standard)
                                showToast("\(hdrMode.rawValue) · \(hdrMode.subtitle)")
                            }
                        } label: {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(hdrMode == .standard ? settings.secondaryText.opacity(0.4) : accentGold)
                                    .frame(width: 7, height: 7)
                                Text(hdrMode.rawValue)
                                    .font(.system(size: textSize, weight: .bold))
                                    .foregroundStyle(hdrMode == .standard ? settings.secondaryText : settings.primaryText)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, padV)
                        }

                        Divider().frame(height: textSize + 6).overlay(settings.dividerColor)

                        Button {
                            cycleResolution()
                        } label: {
                            Text(activeResolution.rawValue)
                                .font(.system(size: textSize, weight: .bold).monospacedDigit())
                                .foregroundStyle(activeResolution.width >= 8192 ? accentGold : settings.primaryText)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, padV)
                        }

                        Divider().frame(height: textSize + 6).overlay(settings.dividerColor)

                        Button {
                            let all = FPSMode.allCases
                            if let idx = all.firstIndex(of: camera.fpsMode) {
                                let next = all[(idx + 1) % all.count]
                                camera.setFPSMode(next)
                                if settings.cameraBrainMode == .autonomous && next != .auto { promoteToHybridIfAutonomous(next.label) } else { showToast("Preview · \(next.label)") }
                            }
                        } label: {
                            Text(camera.fpsMode == .auto ? "AUTO" : "\(camera.fpsMode.rawValue)p")
                                .font(.system(size: textSize, weight: .bold).monospacedDigit())
                                .foregroundStyle(camera.fpsMode == .fps60 ? accentGold : settings.primaryText)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, padV)
                        }
                    }

                    Divider().overlay(settings.dividerColor)

                    HStack(spacing: 0) {
                        Button {
                            autoLockExposure.toggle()
                            if !autoLockExposure {
                                camera.setExposureAndWBLock(false)
                            } else if !shots.isEmpty {
                                camera.setExposureAndWBLock(true)
                            }
                            if settings.cameraBrainMode == .autonomous { promoteToHybridIfAutonomous("AE Lock") } else { showToast(autoLockExposure ? "AE/AWB Lock On" : "AE/AWB Lock Off") }
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: autoLockExposure ? "lock.fill" : "lock.open")
                                    .font(.system(size: iconSize, weight: .semibold))
                                Text(autoLockExposure ? "Lock Light" : "Auto Light")
                                    .font(.system(size: max(11, textSize - 2), weight: .semibold))
                            }
                            .foregroundStyle(autoLockExposure ? accentGold : settings.secondaryText)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, max(7, padV - 2))
                        }

                        Divider().frame(height: iconSize + 4).overlay(settings.dividerColor)

                        Button {
                            resetSession()
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "scope")
                                    .font(.system(size: iconSize, weight: .semibold))
                                Text("Recenter")
                                    .font(.system(size: max(11, textSize - 2), weight: .semibold))
                            }
                            .foregroundStyle(settings.primaryText)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, max(7, padV - 2))
                        }

                        Divider().frame(height: iconSize + 4).overlay(settings.dividerColor)

                        Button {
                            showSettings = true
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "gearshape.fill")
                                    .font(.system(size: iconSize, weight: .semibold))
                                Text("Settings")
                                    .font(.system(size: max(11, textSize - 2), weight: .semibold))
                            }
                            .foregroundStyle(accentGold)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, max(7, padV - 2))
                        }
                    }
                }
                .background(settings.hudGlassBackground, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(settings.tonalBorder, lineWidth: 0.95))
            } else {
                HStack(spacing: 0) {
                    Button {
                        let all = HDRMode.allCases
                        if let idx = all.firstIndex(of: hdrMode) {
                            hdrMode = all[(idx + 1) % all.count]
                            settings.enableHDR = (hdrMode != .standard)
                            showToast("\(hdrMode.rawValue) · \(hdrMode.subtitle)")
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(hdrMode == .standard ? settings.secondaryText.opacity(0.4) : accentGold)
                                .frame(width: 5.5 * s, height: 5.5 * s)
                            Text(hdrMode.rawValue)
                                .font(.system(size: textSize, weight: .semibold))
                                .foregroundStyle(hdrMode == .standard ? settings.secondaryText : settings.primaryText)
                        }
                        .padding(.horizontal, 10 * s)
                        .padding(.vertical, padV)
                    }

                    Divider().frame(height: 13 * s).overlay(settings.dividerColor)

                    Button {
                        cycleResolution()
                    } label: {
                        Text(activeResolution.rawValue)
                            .font(.system(size: textSize, weight: .semibold).monospacedDigit())
                            .foregroundStyle(activeResolution.width >= 8192 ? accentGold : settings.primaryText)
                            .padding(.horizontal, 9 * s)
                            .padding(.vertical, padV)
                    }

                    Divider().frame(height: 13 * s).overlay(settings.dividerColor)

                    Button {
                        let all = FPSMode.allCases
                        if let idx = all.firstIndex(of: camera.fpsMode) {
                            let next = all[(idx + 1) % all.count]
                            camera.setFPSMode(next)
                            if settings.cameraBrainMode == .autonomous && next != .auto { promoteToHybridIfAutonomous(next.label) } else { showToast("Preview · \(next.label)") }
                        }
                    } label: {
                        Text(camera.fpsMode == .auto ? "AUTO" : "\(camera.fpsMode.rawValue)p")
                            .font(.system(size: textSize, weight: .semibold).monospacedDigit())
                            .foregroundStyle(camera.fpsMode == .fps60 ? accentGold : settings.primaryText)
                            .padding(.horizontal, 9 * s)
                            .padding(.vertical, padV)
                    }

                    Spacer()

                    Button {
                        autoLockExposure.toggle()
                        if !autoLockExposure {
                            camera.setExposureAndWBLock(false)
                        } else if !shots.isEmpty {
                            camera.setExposureAndWBLock(true)
                        }
                        if settings.cameraBrainMode == .autonomous { promoteToHybridIfAutonomous("AE Lock") } else { showToast(autoLockExposure ? "AE/AWB Lock On" : "AE/AWB Lock Off") }
                    } label: {
                        Image(systemName: autoLockExposure ? "lock.fill" : "lock.open")
                            .font(.system(size: iconSize, weight: .semibold))
                            .foregroundStyle(autoLockExposure ? accentGold : settings.secondaryText)
                            .frame(width: 28 * s, height: 28 * s)
                    }

                    Button {
                        resetSession()
                    } label: {
                        Image(systemName: "scope")
                            .font(.system(size: iconSize, weight: .semibold))
                            .foregroundStyle(settings.primaryText)
                            .frame(width: 28 * s, height: 28 * s)
                    }

                    Button {
                        showSettings = true
                    } label: {
                        Image(systemName: "gearshape.fill")
                            .font(.system(size: iconSize, weight: .semibold))
                            .foregroundStyle(accentGold)
                            .frame(width: 28 * s, height: 28 * s)
                    }
                    .padding(.trailing, 4)
                }
                .background(settings.hudGlassBackground, in: Capsule())
                .overlay(Capsule().stroke(settings.tonalBorder, lineWidth: 0.85))
            }
        }
    }

    private var lensSwitcherPill: some View {
        HStack(spacing: 4) {
            ForEach(LensOption.allCases) { lens in
                let selected = camera.currentLens == lens
                Button {
                    guard shots.isEmpty else {
                        showToast("Tap red ✕ to clear before switching lens")
                        return
                    }
                    guard !selected else { return }
                    camera.switchLens(lens)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                        regenerateTargets()
                    }
                } label: {
                    Text(lens.rawValue)
                        .font(.system(size: 12, weight: .bold).monospacedDigit())
                        .foregroundStyle(selected ? settings.accentForeground : settings.primaryText.opacity(0.85))
                        .frame(width: 46, height: 32)
                        .background(selected ? accentGold : Color.clear, in: Capsule())
                }
            }
        }
        .padding(3)
        .background(settings.hudGlassBackground, in: Capsule())
        .overlay(Capsule().stroke(settings.tonalBorder, lineWidth: 0.8))
    }

    private var modeStrip: some View {
        HStack(spacing: 24) {
            ForEach(CaptureMode.allCases) { mode in
                let selected = captureMode == mode
                Button {
                    guard shots.isEmpty else {
                        showToast("Tap red ✕ to clear before changing mode")
                        return
                    }
                    captureMode = mode
                    regenerateTargets()
                } label: {
                    Text(mode.rawValue)
                        .font(.system(size: 12, weight: selected ? .bold : .medium))
                        .tracking(1.1)
                        .foregroundStyle(selected ? accentGold : settings.secondaryText)
                }
            }
        }
    }

    private var bottomDeck: some View {
        HStack(spacing: 0) {
            HStack {
                Button {
                    showGallery = true
                } label: {
                    Group {
                        if let thumb = lastThumbnail {
                            Image(uiImage: thumb)
                                .resizable()
                                .allowedDynamicRange(.high)
                                .scaledToFill()
                        } else {
                            ZStack {
                                settings.hudGlassBackground
                                Image(systemName: "photo.on.rectangle")
                                    .font(.system(size: 17, weight: .medium))
                                    .foregroundStyle(accentGold)
                            }
                        }
                    }
                    .frame(width: 46, height: 46)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .stroke(settings.tonalBorder, lineWidth: 1.2)
                    )
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity)

            // Center: Capture button ONLY appears when reticle is aligned on a target dot!
            if shots.isEmpty {
                ZStack {
                    Color.clear.frame(width: 74, height: 74)
                    if isAlignedOnFirstDot {
                        Button {
                            captureManualFirstShot()
                        } label: {
                            ZStack {
                                Circle()
                                    .strokeBorder(accentGold, lineWidth: 3.2)
                                    .frame(width: 74, height: 74)
                                Circle()
                                    .fill(accentGold)
                                    .frame(width: 60, height: 60)
                                VStack(spacing: 1) {
                                    Image(systemName: "camera.fill")
                                        .font(.system(size: 18, weight: .bold))
                                        .foregroundStyle(settings.accentForeground)
                                    Text("START")
                                        .font(.system(size: 8.5, weight: .heavy).monospacedDigit())
                                        .foregroundStyle(settings.accentForeground.opacity(0.85))
                                }
                            }
                        }
                        .disabled(camera.isCapturing || !camera.isAuthorized)
                        .transition(.scale(scale: 0.65).combined(with: .opacity))
                    }
                }
                .animation(.spring(response: 0.24, dampingFraction: 0.78), value: isAlignedOnFirstDot)
            } else if shots.count >= 2 {
                Button {
                    finishAndStitch()
                } label: {
                    ZStack {
                        Circle()
                            .strokeBorder(settings.tonalBorder, lineWidth: 2.5)
                            .frame(width: 72, height: 72)
                        Circle()
                            .trim(from: 0, to: max(0.05, captureFraction))
                            .stroke(accentGold, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                            .frame(width: 72, height: 72)
                            .rotationEffect(.degrees(-90))
                        Circle()
                            .fill(accentGold)
                            .frame(width: 56, height: 56)
                        Image(systemName: "checkmark")
                            .font(.system(size: 24, weight: .bold))
                            .foregroundStyle(settings.accentForeground)
                    }
                }
                .disabled(camera.isCapturing)
            } else {
                ZStack {
                    Circle()
                        .strokeBorder(settings.tonalBorder, lineWidth: 2.5)
                        .frame(width: 72, height: 72)
                    Circle()
                        .trim(from: 0, to: max(0.04, captureFraction))
                        .stroke(accentGold, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                        .frame(width: 72, height: 72)
                        .rotationEffect(.degrees(-90))
                    VStack(spacing: 1) {
                        Text("\(capturedCount)/\(totalTargets)")
                            .font(.system(size: 13, weight: .bold).monospacedDigit())
                            .foregroundStyle(settings.primaryText)
                        Text("AUTO")
                            .font(.system(size: 9, weight: .semibold))
                            .tracking(0.8)
                            .foregroundStyle(accentGold)
                    }
                }
            }

            HStack(spacing: 10) {
                Spacer(minLength: 0)

                Button {
                    hapticMedium.impactOccurred()
                    resetSession()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(shots.isEmpty ? .white.opacity(0.25) : .white)
                        .frame(width: 44, height: 44)
                        .background(
                            shots.isEmpty ? Color.red.opacity(0.18) : Color.red,
                            in: Circle()
                        )
                        .overlay(
                            Circle().stroke(Color.white.opacity(shots.isEmpty ? 0.08 : 0.25), lineWidth: 1)
                        )
                }
                .disabled(shots.isEmpty || camera.isCapturing)

                Button {
                    undoLastShot()
                } label: {
                    Image(systemName: "arrow.uturn.backward")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(shots.isEmpty ? settings.secondaryText.opacity(0.35) : settings.primaryText)
                        .frame(width: 38, height: 38)
                        .background(settings.hudGlassBackground, in: Circle())
                        .overlay(Circle().stroke(settings.tonalBorder, lineWidth: 0.7))
                }
                .disabled(shots.isEmpty || camera.isCapturing)
            }
            .frame(maxWidth: .infinity)
        }
    }

    // MARK: - Alignment & Capture Logic
    private func handleAlignmentTick(dt: CGFloat) {
        if !hasInitializedTargets && motion.isAvailable {
            hasInitializedTargets = true
            regenerateTargets()
            return
        }

        smoothedShake = smoothedShake * 0.82 + motion.angularSpeed * 0.18
        graphTickCounter += 1
        if graphTickCounter >= 3 {
            graphTickCounter = 0
            let norm = CGFloat(min(1.0, max(0.08, smoothedShake / 0.28)))
            shakeHistory.removeFirst()
            shakeHistory.append(norm)
        }
        brainTickCounter += 1
        if brainTickCounter >= 18 {
            brainTickCounter = 0
            let decision = AutonomousDecision.evaluate(
                brainMode: settings.cameraBrainMode,
                iso: camera.currentISO,
                shutterSeconds: camera.exposureDurationSeconds,
                shake: smoothedShake,
                resolution: resolution,
                evBias: camera.evBias,
                lens: camera.currentLens
            )
            if decision != liveBrainDecision {
                liveBrainDecision = decision
            }
            if settings.cameraBrainMode != .manual {
                camera.applyAutonomousDecision(decision)
            }
        }
        let resPlan = (burstFrames: liveBrainDecision.burstFrames, isShaky: liveBrainDecision.isShaky)

        let hasBlockingModal = (jobManager.currentJob != nil && !(jobManager.currentJob?.isMinimized ?? true))
        guard !camera.isCapturing, !hasBlockingModal, !targets.isEmpty else {
            holdProgress = 0
            isTooShakyWarning = false
            return
        }

        var bestID: Int?
        var bestAngle: Float = 999

        for t in targets where !t.isCaptured {
            let dotVal = max(-1.0, min(1.0, simd_dot(simd_normalize(t.direction), motion.basis.forward)))
            let angleDeg = acos(dotVal) * 180.0 / .pi
            if angleDeg < bestAngle {
                bestAngle = angleDeg
                bestID = t.id
            }
        }

        if shots.isEmpty {
            holdProgress = 0
            isTooShakyWarning = false
            let aligned = bestAngle < 4.5 && bestID != nil
            if aligned && !isAlignedOnFirstDot {
                hapticLight.impactOccurred()
            }
            isAlignedOnFirstDot = aligned
            lockedTargetID = aligned ? bestID : nil
            return
        }
        if isAlignedOnFirstDot { isAlignedOnFirstDot = false }

        let inTargetZone = bestAngle < 3.6
        let lockDuration = CGFloat(max(0.5, min(2.5, settings.dotLockDuration)))
        if inTargetZone, let tid = bestID {
            if lockedTargetID != tid {
                lockedTargetID = tid
                holdProgress = 0
                hapticLight.impactOccurred()
            }

            if settings.dotLockMode == .autoGreen {
                // Auto mode: strictly wait until stability graph reaches GREEN (matched to 4K/6K/8K tier)
                let greenLimit = liveBrainDecision.greenStabilityLimit
                let isGreenStable = (smoothedShake <= greenLimit && motion.angularSpeed <= greenLimit * 1.45)
                if !isGreenStable {
                    isTooShakyWarning = true
                    holdProgress = max(0, holdProgress - dt * 1.4)
                } else {
                    isTooShakyWarning = false
                    holdProgress = min(1.0, holdProgress + dt / lockDuration)
                    if holdProgress >= 1.0 {
                        holdProgress = 0
                        captureCurrentFrame(
                            targetID: tid,
                            burstFrames: resPlan.burstFrames,
                            isShaky: false
                        )
                    }
                }
            } else {
                // Manual timer mode: smoothly completes ring in user-chosen dotLockDuration (0.5s–2.5s)
                isTooShakyWarning = smoothedShake > 0.175
                holdProgress = min(1.0, holdProgress + dt / lockDuration)
                if holdProgress >= 1.0 {
                    holdProgress = 0
                    captureCurrentFrame(
                        targetID: tid,
                        burstFrames: resPlan.burstFrames,
                        isShaky: resPlan.isShaky
                    )
                }
            }
        } else {
            isTooShakyWarning = false
            lockedTargetID = bestAngle < 10.0 ? bestID : nil
            holdProgress = max(0, holdProgress - dt * 3.5)
        }
    }

    private func captureManualFirstShot() {
        guard !camera.isCapturing, shots.isEmpty, isAlignedOnFirstDot, let tid = lockedTargetID else { return }
        let resPlan = activeResolution.capturePlan(angularSpeed: smoothedShake)
        isAlignedOnFirstDot = false
        captureCurrentFrame(
            targetID: tid,
            burstFrames: resPlan.burstFrames,
            isShaky: resPlan.isShaky
        )
    }

    private func captureCurrentFrame(targetID: Int, burstFrames: Int, isShaky: Bool) {
        guard !camera.isCapturing else { return }

        let snapshotBasis = motion.basis
        let hFov = camera.hFovRad
        let vFov = camera.vFovRad
        let mode = hdrMode

        hapticMedium.impactOccurred()
        withAnimation(.easeOut(duration: 0.07)) { flashOpacity = 0.25 }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            withAnimation(.easeOut(duration: 0.16)) { flashOpacity = 0 }
        }

        camera.capturePhoto(hdrMode: mode, burstFrames: burstFrames, isShaky: isShaky) { buffer in
            guard let buf = buffer else { return }

            let shot = CapturedShot(
                targetID: targetID,
                hdrBuffer: buf,
                basis: snapshotBasis,
                hFovRad: hFov,
                vFovRad: vFov,
                isHDR: mode != .standard,
                timestamp: Date()
            )
            shots.append(shot)
            hapticNotify.notificationOccurred(.success)

            if let idx = targets.firstIndex(where: { $0.id == targetID }) {
                targets[idx].isCaptured = true
            }

            if shots.count == 1 {
                motion.resetNodalAnchor()
                if autoLockExposure {
                    camera.setExposureAndWBLock(true)
                }
            }
        }
    }

    private func undoLastShot() {
        guard let last = shots.popLast() else { return }
        if let tid = last.targetID, let idx = targets.firstIndex(where: { $0.id == tid }) {
            targets[idx].isCaptured = false
        }
        if shots.isEmpty {
            camera.setExposureAndWBLock(false)
        }
        showToast("Removed last frame")
    }

    private func resetSession() {
        let wasEmpty = shots.isEmpty
        shots.removeAll()
        motion.resetNodalAnchor()
        camera.setExposureAndWBLock(false)
        regenerateTargets()
        showToast(wasEmpty ? "Recentered" : "Cleared all shots · Ready to start fresh")
    }

    private func regenerateTargets() {
        targets = SphereTarget.generate(
            mode: captureMode,
            startYaw: motion.basis.yaw,
            ultraWide: camera.currentLens == .ultraWide,
            density: settings.targetDensity
        )
    }

    private func loadLatestThumbnail() {
        if let first = GPanoMetadataWriter.listSavedSpheres().first {
            DispatchQueue.global(qos: .userInitiated).async {
                let img = GPanoMetadataWriter.loadEDRUIImage(from: first.url)
                DispatchQueue.main.async { self.lastThumbnail = img }
            }
        }
    }

    private func finishAndStitch() {
        guard !shots.isEmpty else { return }
        let captured = shots
        let startMinimized = settings.backgroundProcessing
        let loc = settings.tagGPSLocation ? locationManager.lastLocation : nil

        jobManager.enqueue(
            shots: captured,
            captureMode: captureMode,
            hdrMode: hdrMode,
            resolution: activeResolution,
            saveRaw: settings.saveRawSessions,
            startMinimized: startMinimized,
            location: loc
        ) { res in
            self.lastThumbnail = res.edrImage
        }

        if startMinimized {
            shots.removeAll()
            motion.resetNodalAnchor()
            camera.setExposureAndWBLock(false)
            regenerateTargets()
        }
    }

    private func showToast(_ text: String) {
        withAnimation(.easeInOut(duration: 0.18)) { toastText = text }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.4) {
            if toastText == text {
                withAnimation(.easeInOut(duration: 0.2)) { toastText = nil }
            }
        }
    }
}

// MARK: - 3D Mini-Radar Coverage Globe (Corner HUD)
private struct MiniRadarGlobe: View {
    let targets: [SphereTarget]
    let basis: CameraBasis
    let accentColor: Color
    let glassColor: Color
    let borderColor: Color

    var body: some View {
        let captured = targets.filter { $0.isCaptured }.count
        VStack(spacing: 3) {
            Canvas { ctx, size in
                let center = CGPoint(x: size.width * 0.5, y: size.height * 0.5)
                let r = min(size.width, size.height) * 0.42

                // Outer wireframe globe circle + equator ring
                let globeRect = CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)
                ctx.stroke(Path(ellipseIn: globeRect), with: .color(accentColor.opacity(0.32)), lineWidth: 1.0)
                let eqRect = CGRect(x: center.x - r, y: center.y - r * 0.32, width: r * 2, height: r * 0.64)
                ctx.stroke(Path(ellipseIn: eqRect), with: .color(accentColor.opacity(0.18)), lineWidth: 0.7)

                // Plot all 3D target dots rotated into current camera viewing frame
                for t in targets {
                    let d = simd_normalize(t.direction)
                    let xCam = simd_dot(d, basis.right)
                    let yCam = simd_dot(d, basis.up)
                    let zCam = simd_dot(d, basis.forward)
                    let px = center.x + CGFloat(xCam) * r
                    let py = center.y - CGFloat(yCam) * r
                    let isFront = zCam >= 0
                    let dotR: CGFloat = t.isCaptured ? (isFront ? 3.2 : 2.1) : (isFront ? 2.4 : 1.5)
                    let rect = CGRect(x: px - dotR, y: py - dotR, width: dotR * 2, height: dotR * 2)

                    if t.isCaptured {
                        ctx.fill(Path(ellipseIn: rect), with: .color(accentColor.opacity(isFront ? 0.95 : 0.35)))
                    } else {
                        ctx.stroke(Path(ellipseIn: rect), with: .color(Color.white.opacity(isFront ? 0.65 : 0.22)), lineWidth: 0.9)
                    }
                }

                // Live forward reticle crosshair at center of globe
                let crossRect = CGRect(x: center.x - 4, y: center.y - 4, width: 8, height: 8)
                ctx.stroke(Path(ellipseIn: crossRect), with: .color(.white.opacity(0.9)), lineWidth: 1.2)
            }
            .frame(width: 58, height: 58)

            Text("\(captured)/\(max(1, targets.count))")
                .font(.system(size: 8.5, weight: .bold).monospacedDigit())
                .foregroundStyle(accentColor)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 5)
        .background(glassColor, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(borderColor, lineWidth: 0.85))
    }
}

// MARK: - AR Stitched Ghost Preview Footprint
private struct GhostFrameFootprint: View {
    let index: Int
    let accentColor: Color
    let rollRad: Float

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(accentColor.opacity(0.11))
                .frame(width: 74, height: 96)
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(accentColor.opacity(0.45), style: StrokeStyle(lineWidth: 1.1, dash: [4, 3]))
                )
            Text("#\(index)")
                .font(.system(size: 9, weight: .bold).monospacedDigit())
                .foregroundStyle(accentColor.opacity(0.85))
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(Color.black.opacity(0.45), in: Capsule())
        }
        .rotationEffect(.radians(Double(rollRad)))
    }
}

private struct MinimalTargetDot: View {
    let isCaptured: Bool
    let isAligned: Bool
    let accentTint: Color
    let accentGold: Color
    let scale: CGFloat

    var body: some View {
        let s = max(0.6, min(2.5, scale))
        ZStack {
            if isCaptured {
                Circle()
                    .fill(accentGold.opacity(0.55))
                    .frame(width: 7 * s, height: 7 * s)
            } else {
                Circle()
                    .fill(isAligned ? accentGold.opacity(0.28) : accentTint.opacity(0.22))
                    .frame(width: (isAligned ? 34 : 26) * s, height: (isAligned ? 34 : 26) * s)
                Circle()
                    .fill(isAligned ? accentGold : accentTint)
                    .frame(width: (isAligned ? 14 : 12) * s, height: (isAligned ? 14 : 12) * s)
                    .overlay(Circle().stroke(.white.opacity(0.92), lineWidth: max(1.4, 1.2 * s)))
            }
        }
    }
}

private struct MinimalReticleView: View {
    let progress: CGFloat
    let isCapturing: Bool
    let isAligned: Bool
    let isShaky: Bool
    let accentGold: Color
    let warnAmber: Color
    let scale: CGFloat

    var body: some View {
        let s = max(0.6, min(2.5, scale))
        let ringColor: Color = isShaky ? warnAmber : (isCapturing || isAligned ? accentGold : Color.white.opacity(0.78))
        ZStack {
            Circle()
                .stroke(ringColor, lineWidth: max(1.5, 1.3 * s))
                .frame(width: 54 * s, height: 54 * s)

            Circle()
                .trim(from: 0, to: progress)
                .stroke(isShaky ? warnAmber : accentGold, style: StrokeStyle(lineWidth: max(2.8, 2.2 * s), lineCap: .round))
                .frame(width: 62 * s, height: 62 * s)
                .rotationEffect(.degrees(-90))

            Circle()
                .fill(ringColor)
                .frame(width: 3.5 * s, height: 3.5 * s)
        }
    }
}

private struct MinimalHorizonBar: View {
    let rollRad: Float
    let accentGold: Color
    let scale: CGFloat

    var body: some View {
        let s = max(0.6, min(2.5, scale))
        let isLevel = abs(rollRad) < 0.035
        HStack(spacing: 68 * s) {
            Capsule()
                .fill(isLevel ? accentGold : Color.white.opacity(0.48))
                .frame(width: 22 * s, height: max(1.5, 1.2 * s))
            Capsule()
                .fill(isLevel ? accentGold : Color.white.opacity(0.48))
                .frame(width: 22 * s, height: max(1.5, 1.2 * s))
        }
        .rotationEffect(.radians(Double(rollRad)))
    }
}

private struct MiniStabilityGraph: View {
    let samples: [CGFloat]
    let style: StabilityGraphStyle

    private var stackAlignment: VerticalAlignment {
        switch style {
        case .mirrored: return .center
        case .bottomUp: return .bottom
        case .topDown:  return .top
        }
    }

    private var frameAlignment: Alignment {
        switch style {
        case .mirrored: return .center
        case .bottomUp: return .bottom
        case .topDown:  return .top
        }
    }

    var body: some View {
        HStack(alignment: stackAlignment, spacing: 1.6) {
            ForEach(Array(samples.enumerated()), id: \.offset) { _, val in
                let barColor: Color = val < 0.30
                    ? Color(red: 0.20, green: 0.83, blue: 0.60)
                    : (val < 0.65 ? Color(red: 1.0, green: 0.78, blue: 0.04) : Color(red: 1.0, green: 0.27, blue: 0.23))
                Capsule()
                    .fill(barColor.opacity(0.92))
                    .frame(maxWidth: .infinity)
                    .frame(height: max(2.6, val * 15.5))
            }
        }
        .frame(height: 16, alignment: frameAlignment)
    }
}
