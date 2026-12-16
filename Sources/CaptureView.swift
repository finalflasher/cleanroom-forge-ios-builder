import Combine
import SwiftUI
import UIKit

struct CaptureView: View {
    @StateObject private var camera = CameraManager()
    @StateObject private var motion = MotionManager()

    @State private var captureMode: CaptureMode = .fullSphere
    @State private var hdrMode: HDRMode = .bracket3
    @State private var resolution: OutputResolution = .res4K
    @State private var autoLockExposure = true

    @State private var targets: [SphereTarget] = []
    @State private var shots: [CapturedShot] = []
    @State private var hasInitializedTargets = false

    // Auto-capture alignment hold timer (Google Camera PhotoSphere feel)
    @State private var lockedTargetID: Int?
    @State private var holdProgress: CGFloat = 0
    @State private var lastTickDate = Date()
    @State private var flashOpacity: Double = 0

    // Stitching & Viewer state
    @State private var isStitching = false
    @State private var stitchProgress: Double = 0
    @State private var viewerImage: UIImage?
    @State private var viewerURL: URL?
    @State private var showViewer = false
    @State private var showGallery = false
    @State private var toastText: String?

    private let alignmentTimer = Timer.publish(every: 1.0 / 30.0, on: .main, in: .common).autoconnect()
    private let hapticLight = UIImpactFeedbackGenerator(style: .light)
    private let hapticHeavy = UIImpactFeedbackGenerator(style: .medium)

    var capturedCount: Int { shots.count }
    var totalTargets: Int { max(1, targets.count) }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if camera.isAuthorized {
                CameraPreviewView(session: camera.session)
                    .ignoresSafeArea()
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "camera.viewfinder")
                        .font(.system(size: 48))
                        .foregroundStyle(.cyan)
                    Text(camera.statusError ?? "Requesting Camera Access…")
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 32)
                }
            }

            // Live 3D PhotoSphere Guidance Overlay
            GeometryReader { geo in
                ZStack {
                    // Floating 3D-projected target dots
                    ForEach(targets) { target in
                        let proj = motion.project(
                            direction: target.direction,
                            hFovRad: camera.hFovRad,
                            vFovRad: camera.vFovRad
                        )
                        if proj.visible {
                            let px = proj.x * geo.size.width
                            let py = proj.y * geo.size.height
                            let isNearest = (target.id == lockedTargetID) && !target.isCaptured

                            TargetDotView(
                                isCaptured: target.isCaptured,
                                isAligned: isNearest && proj.angleDeg < 4.5,
                                angleDeg: proj.angleDeg
                            )
                            .position(x: px, y: py)
                        }
                    }

                    // Horizon level tilt indicator
                    HorizonLevelIndicator(rollRad: motion.basis.roll)
                        .position(x: geo.size.width * 0.5, y: geo.size.height * 0.5)

                    // Center Google-PhotoSphere alignment reticle + hold progress ring
                    CenterReticleView(
                        progress: holdProgress,
                        isCapturing: camera.isCapturing,
                        isAligned: lockedTargetID != nil && holdProgress > 0.05
                    )
                    .position(x: geo.size.width * 0.5, y: geo.size.height * 0.5)
                }
            }
            .ignoresSafeArea()
            .allowsHitTesting(false)

            // Subtle shutter flash feedback
            Color.white
                .opacity(flashOpacity)
                .ignoresSafeArea()
                .allowsHitTesting(false)

            // HUD Controls
            VStack(spacing: 0) {
                topBar
                    .padding(.top, 8)
                    .padding(.horizontal, 14)

                // Status & Mini Radar row
                HStack(alignment: .top) {
                    MiniSphereRadar(targets: targets, currentBasis: motion.basis)
                        .padding(.leading, 16)
                        .padding(.top, 12)

                    Spacer()

                    VStack(alignment: .trailing, spacing: 6) {
                        Text("\(capturedCount) / \(totalTargets)")
                            .font(.system(.caption, design: .monospaced).bold())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(.black.opacity(0.55), in: Capsule())

                        if camera.isCapturing {
                            Label(hdrMode == .bracket3 ? "HDR 3×" : "Capturing", systemImage: "sparkles")
                                .font(.caption2.bold())
                                .foregroundStyle(.black)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(.yellow, in: Capsule())
                        } else if camera.isExposureLocked {
                            Label("AE/AWB Lock", systemImage: "lock.fill")
                                .font(.caption2.bold())
                                .foregroundStyle(.cyan)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(.black.opacity(0.55), in: Capsule())
                        }
                    }
                    .padding(.trailing, 16)
                    .padding(.top, 12)
                }

                if let toast = toastText {
                    Text(toast)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(.black.opacity(0.75), in: Capsule())
                        .padding(.top, 8)
                        .transition(.opacity)
                }

                Spacer()

                // Guidance hint pill
                Text(guidanceHint)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.white.opacity(0.9))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(.black.opacity(0.55), in: Capsule())
                    .padding(.bottom, 12)

                // Mode selector strip
                HStack(spacing: 8) {
                    ForEach(CaptureMode.allCases) { mode in
                        Button {
                            guard shots.isEmpty else {
                                showToast("Reset session to change mode")
                                return
                            }
                            captureMode = mode
                            regenerateTargets()
                        } label: {
                            Text(mode.rawValue)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(captureMode == mode ? .black : .white.opacity(0.85))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(
                                    captureMode == mode ? Color.cyan : Color.black.opacity(0.45),
                                    in: Capsule()
                                )
                        }
                    }
                }
                .padding(.bottom, 16)

                bottomBar
                    .padding(.horizontal, 24)
                    .padding(.bottom, 22)
            }

            if isStitching {
                stitchingOverlay
            }
        }
        .statusBarHidden(false)
        .onAppear {
            camera.checkPermissionsAndStart()
            motion.start()
            hapticLight.prepare()
            hapticHeavy.prepare()
        }
        .onDisappear {
            camera.stop()
            motion.stop()
        }
        .onReceive(alignmentTimer) { now in
            let dt = CGFloat(min(0.1, now.timeIntervalSince(lastTickDate)))
            lastTickDate = now
            handleAlignmentTick(dt: dt)
        }
        .fullScreenCover(isPresented: $showViewer) {
            if let img = viewerImage {
                SphereViewer360Sheet(image: img, fileURL: viewerURL)
            }
        }
        .sheet(isPresented: $showGallery) {
            GalleryView()
        }
    }

    private var guidanceHint: String {
        if camera.isCapturing {
            return hdrMode == .bracket3 ? "Hold steady — capturing -2 / 0 / +2 EV HDR…" : "Capturing frame…"
        }
        if shots.isEmpty {
            return "Align the center ring over any blue dot to start"
        }
        let remaining = targets.filter { !$0.isCaptured }.count
        if remaining == 0 {
            return "All targets captured! Tap ✓ to stitch your 360° HDR PhotoSphere"
        }
        return "Center on the next blue dot • \(remaining) remaining"
    }

    private var topBar: some View {
        HStack(spacing: 8) {
            // HDR Mode cycle button
            Button {
                let all = HDRMode.allCases
                if let idx = all.firstIndex(of: hdrMode) {
                    hdrMode = all[(idx + 1) % all.count]
                    showToast("\(hdrMode.rawValue): \(hdrMode.subtitle)")
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: hdrMode == .standard ? "camera" : "sparkles")
                    Text(hdrMode.badgeText)
                }
                .font(.caption.bold())
                .foregroundStyle(hdrMode == .bracket3 ? .black : .white)
                .padding(.horizontal, 11)
                .padding(.vertical, 7)
                .background(hdrMode == .bracket3 ? Color.yellow : Color.black.opacity(0.55), in: Capsule())
            }

            // Lens toggle (0.5x Ultra-Wide vs 1x Wide)
            Button {
                guard shots.isEmpty else {
                    showToast("Reset session to switch lens")
                    return
                }
                let next: LensOption = (camera.currentLens == .ultraWide) ? .wide : .ultraWide
                camera.switchLens(next)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    regenerateTargets()
                }
                showToast("Lens: \(next.rawValue)")
            } label: {
                Text(camera.currentLens.rawValue)
                    .font(.caption.bold())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 7)
                    .background(.black.opacity(0.55), in: Capsule())
            }

            // Resolution toggle (4K vs 6K)
            Button {
                resolution = (resolution == .res4K) ? .res6K : .res4K
                showToast("Output: \(resolution.width)×\(resolution.height)")
            } label: {
                Text(resolution.rawValue)
                    .font(.caption.bold())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 7)
                    .background(.black.opacity(0.55), in: Capsule())
            }

            Spacer()

            // AE/AWB Lock toggle
            Button {
                autoLockExposure.toggle()
                if !autoLockExposure {
                    camera.setExposureAndWBLock(false)
                } else if !shots.isEmpty {
                    camera.setExposureAndWBLock(true)
                }
                showToast(autoLockExposure ? "Auto AE/AWB Lock On" : "AE/AWB Lock Off")
            } label: {
                Image(systemName: autoLockExposure ? "lock.circle.fill" : "lock.open.fill")
                    .font(.system(size: 16))
                    .foregroundStyle(autoLockExposure ? .cyan : .white.opacity(0.75))
                    .frame(width: 34, height: 34)
                    .background(.black.opacity(0.55), in: Circle())
            }

            // Reset session button
            if !shots.isEmpty {
                Button {
                    resetSession()
                } label: {
                    Image(systemName: "arrow.counterclockwise")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 34)
                        .background(.red.opacity(0.75), in: Circle())
                }
            }
        }
    }

    private var bottomBar: some View {
        HStack {
            // Gallery Button
            Button {
                showGallery = true
            } label: {
                Image(systemName: "photo.stack.fill")
                    .font(.system(size: 20))
                    .foregroundStyle(.white)
                    .frame(width: 52, height: 52)
                    .background(.ultraThinMaterial, in: Circle())
            }

            Spacer()

            // Manual Shutter OR Finish/Stitch Button
            HStack(spacing: 18) {
                // Manual capture button
                Button {
                    captureCurrentFrame(targetID: nil)
                } label: {
                    ZStack {
                        Circle()
                            .strokeBorder(.white, lineWidth: 3.5)
                            .frame(width: 68, height: 68)
                        Circle()
                            .fill(camera.isCapturing ? Color.yellow : Color.white)
                            .frame(width: 54, height: 54)
                    }
                }
                .disabled(camera.isCapturing || isStitching)

                // Finish & Stitch button (enabled once at least 2 shots taken)
                if shots.count >= 2 {
                    Button {
                        finishAndStitch()
                    } label: {
                        Image(systemName: "checkmark")
                            .font(.system(size: 24, weight: .bold))
                            .foregroundStyle(.black)
                            .frame(width: 56, height: 56)
                            .background(.cyan, in: Circle())
                            .shadow(color: .cyan.opacity(0.5), radius: 10)
                    }
                    .disabled(camera.isCapturing || isStitching)
                }
            }

            Spacer()

            // Undo Last Shot Button
            Button {
                undoLastShot()
            } label: {
                Image(systemName: "arrow.uturn.backward")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(shots.isEmpty ? .white.opacity(0.3) : .white)
                    .frame(width: 52, height: 52)
                    .background(.ultraThinMaterial, in: Circle())
            }
            .disabled(shots.isEmpty || camera.isCapturing)
        }
    }

    private var stitchingOverlay: some View {
        ZStack {
            Color.black.opacity(0.84).ignoresSafeArea()
            VStack(spacing: 18) {
                ProgressView(value: stitchProgress)
                    .progressViewStyle(.linear)
                    .tint(.cyan)
                    .frame(width: 240)

                Text("Stitching 360° HDR PhotoSphere…")
                    .font(.headline)
                    .foregroundStyle(.white)

                Text("\(Int(stitchProgress * 100))% • \(resolution.width)×\(resolution.height) Equirectangular")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.7))
            }
            .padding(28)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20))
        }
    }

    private func handleAlignmentTick(dt: CGFloat) {
        if !hasInitializedTargets && motion.isAvailable {
            hasInitializedTargets = true
            regenerateTargets()
            return
        }

        guard !camera.isCapturing, !isStitching, !targets.isEmpty else {
            holdProgress = 0
            return
        }

        // Find closest uncaptured target
        var bestID: Int?
        var bestAngle: Float = 999

        for t in targets where !t.isCaptured {
            let p = motion.project(direction: t.direction, hFovRad: camera.hFovRad, vFovRad: camera.vFovRad)
            if p.angleDeg < bestAngle {
                bestAngle = p.angleDeg
                bestID = t.id
            }
        }

        // Auto-capture when centered within 3.6° and steady
        let isAligned = bestAngle < 3.6 && motion.angularSpeed < 0.45
        if isAligned, let tid = bestID {
            if lockedTargetID != tid {
                lockedTargetID = tid
                holdProgress = 0
                hapticLight.impactOccurred()
            }
            holdProgress = min(1.0, holdProgress + dt / 0.38)
            if holdProgress >= 1.0 {
                holdProgress = 0
                captureCurrentFrame(targetID: tid)
            }
        } else {
            lockedTargetID = bestAngle < 10.0 ? bestID : nil
            holdProgress = max(0, holdProgress - dt * 3.0)
        }
    }

    private func captureCurrentFrame(targetID: Int?) {
        guard !camera.isCapturing else { return }

        let snapshotBasis = motion.basis
        let hFov = camera.hFovRad
        let vFov = camera.vFovRad
        let mode = hdrMode

        hapticHeavy.impactOccurred()
        withAnimation(.easeOut(duration: 0.08)) { flashOpacity = 0.35 }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.09) {
            withAnimation(.easeOut(duration: 0.18)) { flashOpacity = 0 }
        }

        camera.capturePhoto(hdrMode: mode) { image in
            guard let img = image else { return }

            let shot = CapturedShot(
                targetID: targetID,
                image: img,
                basis: snapshotBasis,
                hFovRad: hFov,
                vFovRad: vFov,
                isHDR: mode != .standard,
                timestamp: Date()
            )
            shots.append(shot)

            if let tid = targetID, let idx = targets.firstIndex(where: { $0.id == tid }) {
                targets[idx].isCaptured = true
            }

            // Lock exposure & WB after first shot for consistent stitching seams
            if shots.count == 1 && autoLockExposure {
                camera.setExposureAndWBLock(true)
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
        showToast("Last shot removed")
    }

    private func resetSession() {
        shots.removeAll()
        camera.setExposureAndWBLock(false)
        regenerateTargets()
        showToast("Session reset")
    }

    private func regenerateTargets() {
        targets = SphereTarget.generate(
            mode: captureMode,
            startYaw: motion.basis.yaw,
            ultraWide: camera.currentLens == .ultraWide
        )
    }

    private func finishAndStitch() {
        guard !shots.isEmpty else { return }
        isStitching = true
        stitchProgress = 0

        let captured = shots
        let w = resolution.width
        let h = resolution.height

        Task {
            let stitched = await SphereStitcher.stitch(
                shots: captured,
                outputWidth: w,
                outputHeight: h
            ) { pct in
                stitchProgress = pct
            }

            if let img = stitched {
                let saved = GPanoMetadataWriter.saveLocally(image: img)
                if let (_, xmpData) = saved {
                    _ = await GPanoMetadataWriter.saveToPhotosLibrary(jpegData: xmpData)
                }
                await MainActor.run {
                    isStitching = false
                    viewerImage = img
                    viewerURL = saved?.0.url
                    showViewer = true
                }
            } else {
                await MainActor.run {
                    isStitching = false
                    showToast("Stitching failed. Try again.")
                }
            }
        }
    }

    private func showToast(_ text: String) {
        withAnimation { toastText = text }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            if toastText == text {
                withAnimation { toastText = nil }
            }
        }
    }
}

private struct TargetDotView: View {
    let isCaptured: Bool
    let isAligned: Bool
    let angleDeg: Float

    var body: some View {
        ZStack {
            if isCaptured {
                Circle()
                    .fill(Color.green.opacity(0.65))
                    .frame(width: 14, height: 14)
                    .overlay(
                        Image(systemName: "checkmark")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundStyle(.white)
                    )
            } else {
                if isAligned {
                    Circle()
                        .fill(Color.cyan.opacity(0.3))
                        .frame(width: 42, height: 42)
                }
                Circle()
                    .fill(isAligned ? Color.cyan : Color(red: 0.16, green: 0.68, blue: 1.0))
                    .frame(width: isAligned ? 24 : 20, height: isAligned ? 24 : 20)
                    .overlay(Circle().stroke(.white, lineWidth: 2))
                    .shadow(color: .cyan.opacity(0.7), radius: 6)
            }
        }
    }
}

private struct CenterReticleView: View {
    let progress: CGFloat
    let isCapturing: Bool
    let isAligned: Bool

    var body: some View {
        ZStack {
            Circle()
                .stroke(
                    isCapturing ? Color.yellow : (isAligned ? Color.cyan : Color.white.opacity(0.85)),
                    lineWidth: 2.5
                )
                .frame(width: 58, height: 58)

            Circle()
                .trim(from: 0, to: progress)
                .stroke(Color.cyan, style: StrokeStyle(lineWidth: 4.5, lineCap: .round))
                .frame(width: 68, height: 68)
                .rotationEffect(.degrees(-90))

            Circle()
                .fill(isAligned ? Color.cyan : Color.white.opacity(0.75))
                .frame(width: 5, height: 5)
        }
    }
}

private struct HorizonLevelIndicator: View {
    let rollRad: Float

    var body: some View {
        let isLevel = abs(rollRad) < 0.05
        HStack(spacing: 74) {
            Capsule()
                .fill(isLevel ? Color.cyan : Color.white.opacity(0.45))
                .frame(width: 26, height: 2)
            Capsule()
                .fill(isLevel ? Color.cyan : Color.white.opacity(0.45))
                .frame(width: 26, height: 2)
        }
        .rotationEffect(.radians(Double(rollRad)))
    }
}

private struct MiniSphereRadar: View {
    let targets: [SphereTarget]
    let currentBasis: CameraBasis

    var body: some View {
        ZStack {
            Circle()
                .fill(.black.opacity(0.5))
                .frame(width: 64, height: 64)
                .overlay(Circle().stroke(.white.opacity(0.25), lineWidth: 1))

            // Plot targets in top-down polar projection
            ForEach(targets) { t in
                let yaw = atan2(t.direction.x, t.direction.y) - currentBasis.yaw
                let pitch = asin(max(-1, min(1, t.direction.z)))
                let r = CGFloat(cos(pitch)) * 24.0
                let x = CGFloat(sin(yaw)) * r
                let y = -CGFloat(cos(yaw)) * r

                Circle()
                    .fill(t.isCaptured ? Color.green : Color.cyan.opacity(0.75))
                    .frame(width: 4.5, height: 4.5)
                    .offset(x: x, y: y)
            }

            // Forward arrow
            Image(systemName: "arrowtriangle.up.fill")
                .font(.system(size: 8))
                .foregroundStyle(.yellow)
                .offset(y: -26)
        }
    }
}
