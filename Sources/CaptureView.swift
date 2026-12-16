import simd
import Combine
import SwiftUI
import UIKit

struct CaptureView: View {
    @StateObject private var camera = CameraManager()
    @StateObject private var motion = MotionManager()
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var jobManager = StitchJobManager.shared

    @State private var captureMode: CaptureMode = .fullSphere
    @State private var hdrMode: HDRMode = .bracket3
    @State private var resolution: OutputResolution = .res4K
    @State private var autoLockExposure = true

    @State private var targets: [SphereTarget] = []
    @State private var shots: [CapturedShot] = []
    @State private var hasInitializedTargets = false
    @State private var lastThumbnail: UIImage?

    // Pure Auto-Capture alignment & adaptive stability state
    @State private var lockedTargetID: Int?
    @State private var holdProgress: CGFloat = 0
    @State private var isTooShakyWarning = false
    @State private var smoothedShake: Float = 0
    @State private var shakeHistory: [CGFloat] = Array(repeating: 0.08, count: 18)
    @State private var graphTickCounter: Int = 0
    @State private var lastTickDate = Date()
    @State private var flashOpacity: Double = 0

    // Sheets & Toast
    @State private var showGallery = false
    @State private var showSettings = false
    @State private var toastText: String?

    private let alignmentTimer = Timer.publish(every: 1.0 / 60.0, on: .main, in: .common).autoconnect()
    private let hapticLight = UIImpactFeedbackGenerator(style: .light)
    private let hapticMedium = UIImpactFeedbackGenerator(style: .medium)
    private let hapticNotify = UINotificationFeedbackGenerator()

    private var accentGold: Color { settings.accentColor }
    private let targetBlue = Color(red: 0.35, green: 0.78, blue: 0.98)
    private let warnAmber = Color(red: 1.0, green: 0.62, blue: 0.04)

    var capturedCount: Int { shots.count }
    var totalTargets: Int { max(1, targets.count) }
    var captureFraction: CGFloat {
        min(1.0, CGFloat(capturedCount) / CGFloat(totalTargets))
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if camera.isAuthorized {
                CameraPreviewView(session: camera.session)
                    .ignoresSafeArea()
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "camera.viewfinder")
                        .font(.system(size: 40, weight: .light))
                        .foregroundStyle(.white.opacity(0.75))
                    Text(camera.statusError ?? "Requesting Camera Access…")
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.8))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 36)
                }
            }

            // Subtle top & bottom vignette
            VStack(spacing: 0) {
                LinearGradient(colors: [.black.opacity(0.55), .clear], startPoint: .top, endPoint: .bottom)
                    .frame(height: 150)
                Spacer()
                LinearGradient(colors: [.clear, .black.opacity(0.72)], startPoint: .top, endPoint: .bottom)
                    .frame(height: 220)
            }
            .ignoresSafeArea()
            .allowsHitTesting(false)

            // 1:1 World-Locked 3D PhotoSphere Guidance Overlay
            GeometryReader { geo in
                ZStack {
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
                                accentBlue: targetBlue,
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
                        isAligned: lockedTargetID != nil && holdProgress > 0.04,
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

            // Ultra-Minimal Pro Camera HUD
            VStack(spacing: 0) {
                topGlassBar
                    .padding(.top, 10)
                    .padding(.horizontal, 14)

                if settings.showTelemetryPill {
                    smartTelemetryPill
                        .padding(.top, 10)
                }

                // Non-Blocking Minimized Background Stitch Status Pill (when Dynamic Island pill is off)
                if let job = jobManager.currentJob, job.isMinimized, !settings.dynamicIslandEnabled {
                    backgroundStitchPill(job: job)
                        .padding(.top, 8)
                        .padding(.horizontal, 18)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }

                if let toast = toastText {
                    Text(toast)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .background(.black.opacity(0.72), in: Capsule())
                        .padding(.horizontal, 16)
                        .padding(.top, 8)
                        .transition(.opacity)
                }

                Spacer()

                Text(statusLine)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(isTooShakyWarning ? warnAmber : .white.opacity(0.9))
                    .shadow(color: .black.opacity(0.75), radius: 4, y: 1)
                    .padding(.bottom, 12)

                lensSwitcherPill
                    .padding(.bottom, 16)

                modeStrip
                    .padding(.bottom, 18)

                bottomDeck
                    .padding(.horizontal, 22)
                    .padding(.bottom, 22)
            }

            // In-App Dynamic Island Expansion Pill (merges cleanly around the physical Dynamic Island while app is open!)
            if let job = jobManager.currentJob, job.isMinimized, settings.dynamicIslandEnabled {
                VStack(spacing: 0) {
                    inAppDynamicIslandPill(job: job)
                        .padding(.top, 11)
                        .padding(.horizontal, 16)
                    Spacer()
                }
                .ignoresSafeArea(edges: .top)
                .transition(.scale(scale: 0.75, anchor: .top).combined(with: .opacity))
                .animation(.spring(response: 0.36, dampingFraction: 0.82), value: job.progress)
            }

            // Foreground Stitching Overlay (ONLY when Background Stitching is OFF & not minimized!)
            if let job = jobManager.currentJob, !job.isMinimized {
                foregroundStitchOverlay(job: job)
            }
        }
        .statusBarHidden(false)
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            camera.checkPermissionsAndStart()
            motion.start()
            hapticLight.prepare()
            hapticMedium.prepare()
            hapticNotify.prepare()
            loadLatestThumbnail()
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            camera.stop()
            motion.stop()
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
    }

    // MARK: - Ultra-Compact Apple Timer-Style In-App Dynamic Island Pill
    @ViewBuilder
    private func inAppDynamicIslandPill(job: StitchJob) -> some View {
        let clamped = max(0.03, min(1.0, job.progress))
        let hasErr = (job.errorMessage != nil)
        let isDone = job.isCompleted

        Button {
            if isDone && job.result != nil {
                jobManager.openCompletedJob()
            } else if hasErr {
                jobManager.dismissCurrentJob()
            }
        } label: {
            HStack(spacing: 0) {
                // Left wing: tiny SphereHDR app icon (just like iPhone Timer)
                Image(systemName: hasErr ? "exclamationmark.triangle.fill" : "globe.americas.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(hasErr ? .red : accentGold)
                    .frame(width: 28, height: 28)

                // Center bridge seamlessly aligned behind the physical Dynamic Island camera pill
                Spacer(minLength: 126)

                // Right wing: tiny circular completion ring (just like iPhone Timer)
                ZStack {
                    Circle()
                        .stroke((hasErr ? Color.red : accentGold).opacity(0.28), lineWidth: 2.3)
                    Circle()
                        .trim(from: 0, to: isDone ? 1.0 : clamped)
                        .stroke(
                            hasErr ? Color.red : accentGold,
                            style: StrokeStyle(lineWidth: 2.3, lineCap: .round)
                        )
                        .rotationEffect(.degrees(-90))

                    if isDone {
                        Image(systemName: hasErr ? "xmark" : "checkmark")
                            .font(.system(size: 8.5, weight: .black))
                            .foregroundStyle(hasErr ? .red : accentGold)
                    }
                }
                .frame(width: 17, height: 17)
                .frame(width: 28, height: 28)
            }
            .padding(.horizontal, 6)
            .frame(width: 204, height: 37)
            .background(Color.black, in: Capsule())
            .overlay(
                Capsule().stroke((hasErr ? Color.red : accentGold).opacity(isDone ? 0.65 : 0.30), lineWidth: 0.8)
            )
            .shadow(color: .black.opacity(0.5), radius: 8, y: 2)
        }
        .buttonStyle(.plain)
    }

    // MARK: - Floating Non-Blocking Background Stitch Pill
    @ViewBuilder
    private func backgroundStitchPill(job: StitchJob) -> some View {
        if let err = job.errorMessage {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                Text(err)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                Spacer(minLength: 4)
                Button {
                    jobManager.dismissCurrentJob()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white.opacity(0.8))
                        .padding(6)
                        .background(Color.white.opacity(0.14), in: Circle())
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().stroke(Color.red.opacity(0.65), lineWidth: 1))
        } else if job.isCompleted && job.result != nil {
            HStack(spacing: 10) {
                Button {
                    jobManager.openCompletedJob()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.black)
                        Text("PhotoSphere Ready · Tap to View")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.black)
                    }
                }
                Button {
                    jobManager.dismissCurrentJob()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.black.opacity(0.75))
                        .padding(5)
                        .background(Color.black.opacity(0.14), in: Circle())
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(accentGold, in: Capsule())
            .shadow(color: .black.opacity(0.35), radius: 8, y: 3)
        } else {
            VStack(spacing: 5) {
                HStack(spacing: 8) {
                    ProgressView()
                        .tint(accentGold)
                        .scaleEffect(0.72)
                    Text("BG Stitch \(Int(job.progress * 100))% · \(job.stageText)")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
                ProgressView(value: job.progress)
                    .progressViewStyle(.linear)
                    .tint(accentGold)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(accentGold.opacity(0.45), lineWidth: 0.9)
            )
        }
    }

    // MARK: - Foreground Stitch Overlay (with Minimize to Background button!)
    private func foregroundStitchOverlay(job: StitchJob) -> some View {
        ZStack {
            Color.black.opacity(0.86).ignoresSafeArea()
            VStack(spacing: 14) {
                ProgressView(value: job.progress)
                    .progressViewStyle(.linear)
                    .tint(accentGold)
                    .frame(width: 230)

                Text(job.stageText)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)

                Text("\(Int(job.progress * 100))% · OpenCV AutoStitch · \(job.resolutionLabel)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.6))

                if let err = job.errorMessage {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                    Button("Close") {
                        jobManager.dismissCurrentJob()
                    }
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.black)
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
                        .background(accentGold.opacity(0.16), in: Capsule())
                        .overlay(Capsule().stroke(accentGold.opacity(0.5), lineWidth: 0.9))
                    }
                    .padding(.top, 4)
                }
            }
            .padding(26)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
    }

    private var stabilityColor: Color {
        if smoothedShake <= 0.075 { return Color(red: 0.20, green: 0.83, blue: 0.60) } // Vivid Emerald Green
        if smoothedShake <= 0.175 { return Color(red: 1.0, green: 0.78, blue: 0.04) }  // Warm Amber
        return Color(red: 1.0, green: 0.27, blue: 0.23)                                // Alert Red
    }

    private var smartTelemetryPill: some View {
        HStack(spacing: 8) {
            if motion.isNodalDrifting && !shots.isEmpty {
                Image(systemName: "scope")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(warnAmber)
                Text("PIVOT DRIFT · KEEP CENTERED")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(warnAmber)
            } else {
                Circle()
                    .fill(stabilityColor)
                    .frame(width: 6, height: 6)
                Text("\(camera.shutterLabel) · \(camera.activeFPS)fps")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.9))

                if settings.showStabilityGraph {
                    Divider()
                        .frame(height: 11)
                        .overlay(Color.white.opacity(0.22))
                    MiniStabilityGraph(samples: shakeHistory, style: settings.stabilityGraphStyle)
                        .frame(width: 60, height: 16)
                }
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 5)
        .background(Color.black.opacity(0.48), in: Capsule())
        .overlay(
            Capsule().stroke(
                settings.showStabilityGraph ? stabilityColor.opacity(0.42) : Color.white.opacity(0.14),
                lineWidth: 0.8
            )
        )
        .animation(.easeInOut(duration: 0.22), value: stabilityColor)
    }

    private var statusLine: String {
        if camera.isCapturing {
            return settings.adaptiveNightFusion ? "HOLD STILL · MULTI-FRAME FUSION" : "HOLD STILL · CAPTURING"
        }
        if isTooShakyWarning {
            return "Camera shaking · Using fast shutter to prevent blur"
        }
        let remaining = targets.filter { !$0.isCaptured }.count
        if shots.isEmpty {
            return "Tap shutter button for 1st shot · Auto-capture starts after"
        }
        if shots.count == 1 {
            return "1 of \(totalTargets) captured · Align blue dots (Auto-capture ON)"
        }
        if remaining == 0 {
            return "All targets captured · Tap ✓ to stitch"
        }
        return "\(capturedCount) of \(totalTargets) captured · Tap ✓ to stitch or ✕ to clear"
    }

    private var topGlassBar: some View {
        let s = CGFloat(max(0.8, min(2.0, settings.controlBarScale)))
        let isTwoRow = s > 1.35
        let textSize = isTwoRow ? (12.0 + (s - 1.35) * 6.0) : (11.0 * s)
        let iconSize = isTwoRow ? (13.0 + (s - 1.35) * 6.0) : (11.5 * s)
        let padV = isTwoRow ? (8.0 + (s - 1.35) * 5.0) : (7.0 * s)

        return Group {
            if isTwoRow {
                VStack(spacing: 0) {
                    // Row 1: HDR | 4K/6K | FPS (Big, thumb-friendly buttons)
                    HStack(spacing: 0) {
                        Button {
                            let all = HDRMode.allCases
                            if let idx = all.firstIndex(of: hdrMode) {
                                hdrMode = all[(idx + 1) % all.count]
                                showToast("\(hdrMode.rawValue) · \(hdrMode.subtitle)")
                            }
                        } label: {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(hdrMode == .standard ? Color.white.opacity(0.35) : accentGold)
                                    .frame(width: 7, height: 7)
                                Text(hdrMode.rawValue)
                                    .font(.system(size: textSize, weight: .bold))
                                    .foregroundStyle(hdrMode == .standard ? .white.opacity(0.65) : .white)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, padV)
                        }

                        Divider().frame(height: textSize + 6).overlay(Color.white.opacity(0.20))

                        Button {
                            resolution = (resolution == .res4K) ? .res6K : .res4K
                            showToast("Output · \(resolution.width)×\(resolution.height)")
                        } label: {
                            Text(resolution.rawValue)
                                .font(.system(size: textSize, weight: .bold, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.95))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, padV)
                        }

                        Divider().frame(height: textSize + 6).overlay(Color.white.opacity(0.20))

                        Button {
                            let all = FPSMode.allCases
                            if let idx = all.firstIndex(of: camera.fpsMode) {
                                let next = all[(idx + 1) % all.count]
                                camera.setFPSMode(next)
                                showToast("Preview · \(next.label)")
                            }
                        } label: {
                            Text(camera.fpsMode == .auto ? "AUTO" : "\(camera.fpsMode.rawValue)p")
                                .font(.system(size: textSize, weight: .bold, design: .monospaced))
                                .foregroundStyle(camera.fpsMode == .fps60 ? accentGold : .white.opacity(0.95))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, padV)
                        }
                    }

                    Divider().overlay(Color.white.opacity(0.14))

                    // Row 2: AE/AWB Lock | Recenter | Settings
                    HStack(spacing: 0) {
                        Button {
                            autoLockExposure.toggle()
                            if !autoLockExposure {
                                camera.setExposureAndWBLock(false)
                            } else if !shots.isEmpty {
                                camera.setExposureAndWBLock(true)
                            }
                            showToast(autoLockExposure ? "AE/AWB Lock On" : "AE/AWB Lock Off")
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: autoLockExposure ? "lock.fill" : "lock.open")
                                    .font(.system(size: iconSize, weight: .semibold))
                                Text(autoLockExposure ? "AE Lock" : "AE Auto")
                                    .font(.system(size: max(11, textSize - 2), weight: .semibold))
                            }
                            .foregroundStyle(autoLockExposure ? accentGold : .white.opacity(0.7))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, max(7, padV - 2))
                        }

                        Divider().frame(height: iconSize + 4).overlay(Color.white.opacity(0.18))

                        Button {
                            resetSession()
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "scope")
                                    .font(.system(size: iconSize, weight: .semibold))
                                Text("Center")
                                    .font(.system(size: max(11, textSize - 2), weight: .semibold))
                            }
                            .foregroundStyle(.white.opacity(0.88))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, max(7, padV - 2))
                        }

                        Divider().frame(height: iconSize + 4).overlay(Color.white.opacity(0.18))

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
                .background(.ultraThinMaterial.opacity(0.88), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(Color.white.opacity(0.16), lineWidth: 0.9))
            } else {
                HStack(spacing: 0) {
                    Button {
                        let all = HDRMode.allCases
                        if let idx = all.firstIndex(of: hdrMode) {
                            hdrMode = all[(idx + 1) % all.count]
                            showToast("\(hdrMode.rawValue) · \(hdrMode.subtitle)")
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(hdrMode == .standard ? Color.white.opacity(0.35) : accentGold)
                                .frame(width: 5.5 * s, height: 5.5 * s)
                            Text(hdrMode.rawValue)
                                .font(.system(size: textSize, weight: .semibold))
                                .foregroundStyle(hdrMode == .standard ? .white.opacity(0.6) : .white)
                        }
                        .padding(.horizontal, 10 * s)
                        .padding(.vertical, padV)
                    }

                    Divider().frame(height: 13 * s).overlay(Color.white.opacity(0.18))

                    Button {
                        resolution = (resolution == .res4K) ? .res6K : .res4K
                        showToast("Output · \(resolution.width)×\(resolution.height)")
                    } label: {
                        Text(resolution.rawValue)
                            .font(.system(size: textSize, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.9))
                            .padding(.horizontal, 9 * s)
                            .padding(.vertical, padV)
                    }

                    Divider().frame(height: 13 * s).overlay(Color.white.opacity(0.18))

                    Button {
                        let all = FPSMode.allCases
                        if let idx = all.firstIndex(of: camera.fpsMode) {
                            let next = all[(idx + 1) % all.count]
                            camera.setFPSMode(next)
                            showToast("Preview · \(next.label)")
                        }
                    } label: {
                        Text(camera.fpsMode == .auto ? "AUTO" : "\(camera.fpsMode.rawValue)p")
                            .font(.system(size: textSize, weight: .semibold, design: .monospaced))
                            .foregroundStyle(camera.fpsMode == .fps60 ? accentGold : .white.opacity(0.9))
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
                        showToast(autoLockExposure ? "AE/AWB Lock On" : "AE/AWB Lock Off")
                    } label: {
                        Image(systemName: autoLockExposure ? "lock.fill" : "lock.open")
                            .font(.system(size: iconSize, weight: .semibold))
                            .foregroundStyle(autoLockExposure ? accentGold : .white.opacity(0.55))
                            .frame(width: 28 * s, height: 28 * s)
                    }

                    Button {
                        resetSession()
                    } label: {
                        Image(systemName: "scope")
                            .font(.system(size: iconSize, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.85))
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
                .background(.ultraThinMaterial.opacity(0.85), in: Capsule())
                .overlay(Capsule().stroke(Color.white.opacity(0.14), lineWidth: 0.75))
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
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(selected ? accentGold : .white.opacity(0.75))
                        .frame(width: 38, height: 30)
                        .background(selected ? Color.white.opacity(0.16) : Color.clear, in: Circle())
                }
            }
        }
        .padding(3)
        .background(.black.opacity(0.42), in: Capsule())
        .overlay(Capsule().stroke(Color.white.opacity(0.12), lineWidth: 0.75))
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
                        .foregroundStyle(selected ? accentGold : .white.opacity(0.55))
                }
            }
        }
    }

    private var bottomDeck: some View {
        HStack(spacing: 0) {
            // Left: Library thumbnail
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
                                Color.white.opacity(0.12)
                                Image(systemName: "photo.on.rectangle")
                                    .font(.system(size: 17, weight: .medium))
                                    .foregroundStyle(.white.opacity(0.85))
                            }
                        }
                    }
                    .frame(width: 46, height: 46)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .stroke(Color.white.opacity(0.28), lineWidth: 1)
                    )
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity)

            // Center: Manual 1st-Shot Shutter -> Auto-Capture Ring -> Gold Checkmark to Stitch
            if shots.isEmpty {
                Button {
                    captureManualFirstShot()
                } label: {
                    ZStack {
                        Circle()
                            .strokeBorder(accentGold, lineWidth: 3.2)
                            .frame(width: 74, height: 74)
                        Circle()
                            .fill(.white)
                            .frame(width: 60, height: 60)
                        VStack(spacing: 1) {
                            Image(systemName: "camera.fill")
                                .font(.system(size: 18, weight: .bold))
                                .foregroundStyle(.black)
                            Text("START")
                                .font(.system(size: 8.5, weight: .heavy, design: .monospaced))
                                .foregroundStyle(.black.opacity(0.8))
                        }
                    }
                }
                .disabled(camera.isCapturing || !camera.isAuthorized)
            } else if shots.count >= 2 {
                Button {
                    finishAndStitch()
                } label: {
                    ZStack {
                        Circle()
                            .strokeBorder(.white.opacity(0.25), lineWidth: 2.5)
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
                            .foregroundStyle(.black)
                    }
                }
                .disabled(camera.isCapturing)
            } else {
                ZStack {
                    Circle()
                        .strokeBorder(.white.opacity(0.22), lineWidth: 2.5)
                        .frame(width: 72, height: 72)
                    Circle()
                        .trim(from: 0, to: max(0.04, captureFraction))
                        .stroke(accentGold, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                        .frame(width: 72, height: 72)
                        .rotationEffect(.degrees(-90))
                    VStack(spacing: 1) {
                        Text("\(capturedCount)/\(totalTargets)")
                            .font(.system(size: 13, weight: .bold, design: .monospaced))
                            .foregroundStyle(.white)
                        Text("AUTO")
                            .font(.system(size: 9, weight: .semibold))
                            .tracking(0.8)
                            .foregroundStyle(accentGold.opacity(0.9))
                    }
                }
            }

            // Right of Capture Button: Red Clear-All Cross (✕) + Undo Last Shot
            HStack(spacing: 10) {
                Spacer(minLength: 0)

                // Red Cross Button: Clears ALL captured shots & restarts from 0!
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

                // Undo Last Shot
                Button {
                    undoLastShot()
                } label: {
                    Image(systemName: "arrow.uturn.backward")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(shots.isEmpty ? .white.opacity(0.22) : .white.opacity(0.9))
                        .frame(width: 38, height: 38)
                        .background(.white.opacity(shots.isEmpty ? 0.06 : 0.14), in: Circle())
                }
                .disabled(shots.isEmpty || camera.isCapturing)
            }
            .frame(maxWidth: .infinity)
        }
    }

    private func handleAlignmentTick(dt: CGFloat) {
        if !hasInitializedTargets && motion.isAvailable {
            hasInitializedTargets = true
            regenerateTargets()
            return
        }

        // Smooth EMA filter eliminates rapid text/color flicker
        smoothedShake = smoothedShake * 0.82 + motion.angularSpeed * 0.18
        graphTickCounter += 1
        if graphTickCounter >= 3 {
            graphTickCounter = 0
            let norm = CGFloat(min(1.0, max(0.08, smoothedShake / 0.28)))
            shakeHistory.removeFirst()
            shakeHistory.append(norm)
        }
        let plan = settings.adaptiveCapturePlan(angularSpeed: smoothedShake)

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

        // Require manual 1st shot before auto-capture activates!
        if shots.isEmpty {
            holdProgress = 0
            isTooShakyWarning = false
            lockedTargetID = bestAngle < 10.0 ? bestID : nil
            return
        }

        let inTargetZone = bestAngle < 3.6
        if inTargetZone, let tid = bestID {
            // If hand is wildly moving (> 0.42 rad/s), pause briefly; otherwise adapt shutter/burst automatically!
            if motion.angularSpeed > 0.42 {
                isTooShakyWarning = true
                holdProgress = max(0, holdProgress - dt * 2.0)
                lockedTargetID = tid
            } else {
                isTooShakyWarning = plan.isShaky
                if lockedTargetID != tid {
                    lockedTargetID = tid
                    holdProgress = 0
                    hapticLight.impactOccurred()
                }
                holdProgress = min(1.0, holdProgress + dt / plan.holdSeconds)
                if holdProgress >= 1.0 {
                    holdProgress = 0
                    captureCurrentFrame(
                        targetID: tid,
                        burstFrames: plan.burstFrames,
                        isShaky: plan.isShaky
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
        guard !camera.isCapturing, shots.isEmpty else { return }

        // If user isn't already aiming close to a target dot, recenter the sphere grid on their current heading!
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

        if bestAngle > 14.0 || targets.isEmpty {
            regenerateTargets()
            bestID = nil
            bestAngle = 999
            for t in targets where !t.isCaptured {
                let dotVal = max(-1.0, min(1.0, simd_dot(simd_normalize(t.direction), motion.basis.forward)))
                let angleDeg = acos(dotVal) * 180.0 / .pi
                if angleDeg < bestAngle {
                    bestAngle = angleDeg
                    bestID = t.id
                }
            }
        }

        let plan = settings.adaptiveCapturePlan(angularSpeed: smoothedShake)
        captureCurrentFrame(
            targetID: bestID ?? 0,
            burstFrames: plan.burstFrames,
            isShaky: plan.isShaky
        )
        showToast("1st shot captured · Auto-capture active")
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
            ultraWide: camera.currentLens == .ultraWide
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

        jobManager.enqueue(
            shots: captured,
            captureMode: captureMode,
            hdrMode: hdrMode,
            resolution: resolution,
            saveRaw: settings.saveRawSessions,
            startMinimized: startMinimized
        ) { res in
            self.lastThumbnail = res.edrImage
        }

        if startMinimized {
            // Immediately free the camera so user can start a new PhotoSphere while stitching runs in background!
            shots.removeAll()
            motion.resetNodalAnchor()
            camera.setExposureAndWBLock(false)
            regenerateTargets()
            showToast("Stitching in background · Camera ready")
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

private struct MinimalTargetDot: View {
    let isCaptured: Bool
    let isAligned: Bool
    let accentBlue: Color
    let accentGold: Color
    let scale: CGFloat

    var body: some View {
        let s = max(0.6, min(2.5, scale))
        ZStack {
            if isCaptured {
                Circle()
                    .fill(Color.white.opacity(0.48))
                    .frame(width: 7 * s, height: 7 * s)
            } else {
                Circle()
                    .fill(isAligned ? accentGold.opacity(0.24) : accentBlue.opacity(0.20))
                    .frame(width: (isAligned ? 34 : 26) * s, height: (isAligned ? 34 : 26) * s)
                Circle()
                    .fill(isAligned ? accentGold : accentBlue)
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
