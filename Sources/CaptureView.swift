import simd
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
    @State private var lastThumbnail: UIImage?

    // Auto-capture alignment hold state
    @State private var lockedTargetID: Int?
    @State private var holdProgress: CGFloat = 0
    @State private var lastTickDate = Date()
    @State private var flashOpacity: Double = 0

    // Stitching & Viewer state
    @State private var isStitching = false
    @State private var stitchProgress: Double = 0
    @State private var stitchStageText: String = "Preparing HDR frames…"
    @State private var stitchedResult: StitchedResult?
    @State private var showViewer = false
    @State private var showGallery = false
    @State private var toastText: String?

    private let alignmentTimer = Timer.publish(every: 1.0 / 60.0, on: .main, in: .common).autoconnect()
    private let hapticLight = UIImpactFeedbackGenerator(style: .light)
    private let hapticMedium = UIImpactFeedbackGenerator(style: .medium)
    private let hapticNotify = UINotificationFeedbackGenerator()

    private let accentGold = Color(red: 1.0, green: 0.84, blue: 0.04)
    private let targetBlue = Color(red: 0.35, green: 0.78, blue: 0.98)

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
                LinearGradient(colors: [.black.opacity(0.52), .clear], startPoint: .top, endPoint: .bottom)
                    .frame(height: 128)
                Spacer()
                LinearGradient(colors: [.clear, .black.opacity(0.68)], startPoint: .top, endPoint: .bottom)
                    .frame(height: 215)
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
                                accentGold: accentGold
                            )
                            .position(proj.point)
                        }
                    }

                    MinimalHorizonBar(rollRad: motion.basis.roll, accentGold: accentGold)
                        .position(x: geo.size.width * 0.5, y: geo.size.height * 0.5)

                    MinimalReticleView(
                        progress: holdProgress,
                        isCapturing: camera.isCapturing,
                        isAligned: lockedTargetID != nil && holdProgress > 0.04,
                        accentGold: accentGold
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
                    .padding(.horizontal, 16)

                if let toast = toastText {
                    Text(toast)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .background(.black.opacity(0.6), in: Capsule())
                        .padding(.top, 10)
                        .transition(.opacity)
                }

                Spacer()

                Text(statusLine)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.white.opacity(0.88))
                    .shadow(color: .black.opacity(0.65), radius: 4, y: 1)
                    .padding(.bottom, 12)

                lensSwitcherPill
                    .padding(.bottom, 16)

                modeStrip
                    .padding(.bottom, 18)

                bottomDeck
                    .padding(.horizontal, 28)
                    .padding(.bottom, 20)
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
            hapticMedium.prepare()
            hapticNotify.prepare()
            loadLatestThumbnail()
        }
        .onDisappear {
            camera.stop()
            motion.stop()
        }
        .onReceive(alignmentTimer) { now in
            let dt = CGFloat(min(0.05, now.timeIntervalSince(lastTickDate)))
            lastTickDate = now
            handleAlignmentTick(dt: dt)
        }
        .fullScreenCover(isPresented: $showViewer) {
            if let res = stitchedResult {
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
        }
        .sheet(isPresented: $showGallery, onDismiss: { loadLatestThumbnail() }) {
            GalleryView()
        }
    }

    private var statusLine: String {
        if camera.isCapturing {
            return hdrMode == .bracket3 ? "HOLD STEADY · CAPTURING EDR BRACKET" : "CAPTURING EDR FRAME"
        }
        let remaining = targets.filter { !$0.isCaptured }.count
        if shots.isEmpty {
            return "Align center ring with a dot"
        }
        if remaining == 0 {
            return "Sphere complete · Tap ✓ to stitch"
        }
        return "\(capturedCount) of \(totalTargets) captured · Tap ✓ anytime to finish"
    }

    private var topGlassBar: some View {
        HStack(spacing: 0) {
            Button {
                let all = HDRMode.allCases
                if let idx = all.firstIndex(of: hdrMode) {
                    hdrMode = all[(idx + 1) % all.count]
                    showToast("\(hdrMode.rawValue) · \(hdrMode.subtitle)")
                }
            } label: {
                HStack(spacing: 5) {
                    Circle()
                        .fill(hdrMode == .standard ? Color.white.opacity(0.35) : accentGold)
                        .frame(width: 6, height: 6)
                    Text(hdrMode.rawValue)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(hdrMode == .standard ? .white.opacity(0.65) : .white)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
            }

            Divider()
                .frame(height: 14)
                .overlay(Color.white.opacity(0.2))

            Button {
                resolution = (resolution == .res4K) ? .res6K : .res4K
                showToast("Output · \(resolution.width)×\(resolution.height)")
            } label: {
                Text(resolution.rawValue)
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.9))
                    .padding(.horizontal, 11)
                    .padding(.vertical, 7)
            }

            Spacer()

            Text("\(capturedCount)/\(totalTargets)")
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .foregroundStyle(.white.opacity(0.9))
                .padding(.horizontal, 10)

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
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(autoLockExposure ? accentGold : .white.opacity(0.55))
                    .frame(width: 30, height: 30)
            }

            Button {
                resetSession()
            } label: {
                Image(systemName: shots.isEmpty ? "scope" : "arrow.counterclockwise")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.85))
                    .frame(width: 30, height: 30)
            }
            .padding(.trailing, 4)
        }
        .background(.ultraThinMaterial.opacity(0.85), in: Capsule())
        .overlay(Capsule().stroke(Color.white.opacity(0.14), lineWidth: 0.75))
    }

    private var lensSwitcherPill: some View {
        HStack(spacing: 4) {
            ForEach(LensOption.allCases) { lens in
                let selected = camera.currentLens == lens
                Button {
                    guard shots.isEmpty else {
                        showToast("Reset to switch lens")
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
                        showToast("Reset to change mode")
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

            Spacer()

            // Center Shutter with subtle gold coverage ring
            Button {
                captureCurrentFrame(targetID: nil)
            } label: {
                ZStack {
                    Circle()
                        .strokeBorder(.white.opacity(0.35), lineWidth: 3)
                        .frame(width: 72, height: 72)
                    Circle()
                        .trim(from: 0, to: max(0.001, captureFraction))
                        .stroke(accentGold, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                        .frame(width: 72, height: 72)
                        .rotationEffect(.degrees(-90))
                    Circle()
                        .fill(camera.isCapturing ? accentGold : .white)
                        .frame(width: 58, height: 58)
                        .scaleEffect(camera.isCapturing ? 0.90 : 1.0)
                        .animation(.easeOut(duration: 0.12), value: camera.isCapturing)
                }
            }
            .disabled(camera.isCapturing || isStitching)

            Spacer()

            if shots.count >= 2 {
                HStack(spacing: 10) {
                    Button {
                        undoLastShot()
                    } label: {
                        Image(systemName: "arrow.uturn.backward")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.85))
                            .frame(width: 38, height: 38)
                            .background(.white.opacity(0.14), in: Circle())
                    }
                    .disabled(camera.isCapturing)

                    Button {
                        finishAndStitch()
                    } label: {
                        Image(systemName: "checkmark")
                            .font(.system(size: 18, weight: .bold))
                            .foregroundStyle(.black)
                            .frame(width: 46, height: 46)
                            .background(accentGold, in: Circle())
                    }
                    .disabled(camera.isCapturing || isStitching)
                }
            } else {
                Button {
                    undoLastShot()
                } label: {
                    Image(systemName: "arrow.uturn.backward")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(shots.isEmpty ? .white.opacity(0.22) : .white.opacity(0.9))
                        .frame(width: 46, height: 46)
                        .background(.white.opacity(shots.isEmpty ? 0.06 : 0.14), in: Circle())
                }
                .disabled(shots.isEmpty || camera.isCapturing)
            }
        }
    }

    private var stitchingOverlay: some View {
        ZStack {
            Color.black.opacity(0.88).ignoresSafeArea()
            VStack(spacing: 14) {
                ProgressView(value: stitchProgress)
                    .progressViewStyle(.linear)
                    .tint(accentGold)
                    .frame(width: 230)

                Text(stitchStageText)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)

                Text("\(Int(stitchProgress * 100))% · \(resolution.width)×\(resolution.height) Linear EDR")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.6))
            }
            .padding(26)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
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

        let isAligned = bestAngle < 3.6 && motion.angularSpeed < 0.45
        if isAligned, let tid = bestID {
            if lockedTargetID != tid {
                lockedTargetID = tid
                holdProgress = 0
                hapticLight.impactOccurred()
            }
            holdProgress = min(1.0, holdProgress + dt / 0.36)
            if holdProgress >= 1.0 {
                holdProgress = 0
                captureCurrentFrame(targetID: tid)
            }
        } else {
            lockedTargetID = bestAngle < 10.0 ? bestID : nil
            holdProgress = max(0, holdProgress - dt * 3.5)
        }
    }

    private func captureCurrentFrame(targetID: Int?) {
        guard !camera.isCapturing else { return }

        let snapshotBasis = motion.basis
        let hFov = camera.hFovRad
        let vFov = camera.vFovRad
        let mode = hdrMode

        hapticMedium.impactOccurred()
        withAnimation(.easeOut(duration: 0.07)) { flashOpacity = 0.28 }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            withAnimation(.easeOut(duration: 0.16)) { flashOpacity = 0 }
        }

        camera.capturePhoto(hdrMode: mode) { buffer in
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

            if let tid = targetID, let idx = targets.firstIndex(where: { $0.id == tid }) {
                targets[idx].isCaptured = true
            }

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
        showToast("Removed last frame")
    }

    private func resetSession() {
        let wasEmpty = shots.isEmpty
        shots.removeAll()
        camera.setExposureAndWBLock(false)
        regenerateTargets()
        showToast(wasEmpty ? "Recentered" : "Session reset")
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
        isStitching = true
        stitchProgress = 0
        stitchStageText = "1/4 Aligning frames…"

        let captured = shots
        let w = resolution.width
        let h = resolution.height

        Task {
            let result = await SphereStitcher.stitch(
                shots: captured,
                outputWidth: w,
                outputHeight: h
            ) { pct, stage in
                stitchProgress = pct
                stitchStageText = stage
            }

            await MainActor.run {
                isStitching = false
                if let res = result {
                    lastThumbnail = res.edrImage
                    stitchedResult = res
                    showViewer = true
                } else {
                    showToast("Stitching failed")
                }
            }
        }
    }

    private func showToast(_ text: String) {
        withAnimation(.easeInOut(duration: 0.18)) { toastText = text }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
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

    var body: some View {
        ZStack {
            if isCaptured {
                Circle()
                    .fill(Color.white.opacity(0.45))
                    .frame(width: 7, height: 7)
            } else {
                Circle()
                    .fill(isAligned ? accentGold.opacity(0.24) : accentBlue.opacity(0.20))
                    .frame(width: isAligned ? 34 : 26, height: isAligned ? 34 : 26)
                Circle()
                    .fill(isAligned ? accentGold : accentBlue)
                    .frame(width: isAligned ? 14 : 12, height: isAligned ? 14 : 12)
                    .overlay(Circle().stroke(.white.opacity(0.9), lineWidth: 1.5))
            }
        }
    }
}

private struct MinimalReticleView: View {
    let progress: CGFloat
    let isCapturing: Bool
    let isAligned: Bool
    let accentGold: Color

    var body: some View {
        ZStack {
            Circle()
                .stroke(
                    isCapturing ? accentGold : (isAligned ? accentGold : Color.white.opacity(0.75)),
                    lineWidth: 1.5
                )
                .frame(width: 54, height: 54)

            Circle()
                .trim(from: 0, to: progress)
                .stroke(accentGold, style: StrokeStyle(lineWidth: 2.8, lineCap: .round))
                .frame(width: 62, height: 62)
                .rotationEffect(.degrees(-90))

            Circle()
                .fill(isAligned ? accentGold : Color.white.opacity(0.8))
                .frame(width: 3.5, height: 3.5)
        }
    }
}

private struct MinimalHorizonBar: View {
    let rollRad: Float
    let accentGold: Color

    var body: some View {
        let isLevel = abs(rollRad) < 0.035
        HStack(spacing: 68) {
            Capsule()
                .fill(isLevel ? accentGold : Color.white.opacity(0.45))
                .frame(width: 22, height: 1.5)
            Capsule()
                .fill(isLevel ? accentGold : Color.white.opacity(0.45))
                .frame(width: 22, height: 1.5)
        }
        .rotationEffect(.radians(Double(rollRad)))
    }
}
