import SwiftUI
import AVKit

private struct RawVideoLayerView: UIViewRepresentable {
    let player: AVPlayer

    func makeUIView(context: Context) -> PlayerContainerView {
        let v = PlayerContainerView()
        v.playerLayer.player = player
        v.playerLayer.videoGravity = .resizeAspect
        return v
    }

    func updateUIView(_ uiView: PlayerContainerView, context: Context) {
        uiView.playerLayer.player = player
    }

    final class PlayerContainerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }
}

/// Feature #3: Synchronized dual-video live split-screen Before/After comparison player.
struct SplitVideoCompareView: View {
    let beforeURL: URL
    let afterURL: URL
    @Environment(\.dismiss) private var dismiss

    @State private var beforePlayer: AVPlayer
    @State private var afterPlayer: AVPlayer
    @State private var isPlaying: Bool = true
    @State private var splitRatio: CGFloat = 0.5
    @State private var progress: Double = 0
    @State private var duration: Double = 1

    init(beforeURL: URL, afterURL: URL) {
        self.beforeURL = beforeURL
        self.afterURL = afterURL
        let bp = AVPlayer(url: beforeURL)
        bp.isMuted = true
        let ap = AVPlayer(url: afterURL)
        _beforePlayer = State(initialValue: bp)
        _afterPlayer = State(initialValue: ap)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                GeometryReader { geo in
                    let w = geo.size.width
                    let splitX = max(24, min(w - 24, w * splitRatio))

                    ZStack {
                        // Full-width AFTER (Enhanced) video underneath
                        RawVideoLayerView(player: afterPlayer)

                        // Clipped BEFORE (Original) video on the left side of the divider
                        RawVideoLayerView(player: beforePlayer)
                            .mask(
                                HStack(spacing: 0) {
                                    Rectangle().frame(width: splitX)
                                    Spacer(minLength: 0)
                                }
                            )

                        // Vertical frosted glass divider + draggable handle
                        Rectangle()
                            .fill(Color.white.opacity(0.9))
                            .frame(width: 2)
                            .position(x: splitX, y: geo.size.height / 2)

                        Circle()
                            .fill(.ultraThinMaterial)
                            .overlay(Circle().stroke(Color.white.opacity(0.75), lineWidth: 1.5))
                            .overlay(
                                Image(systemName: "arrow.left.and.right")
                                    .font(.system(size: 13, weight: .bold))
                                    .foregroundStyle(.white)
                            )
                            .frame(width: 38, height: 38)
                            .position(x: splitX, y: geo.size.height / 2)
                            .gesture(
                                DragGesture(minimumDistance: 0)
                                    .onChanged { val in
                                        splitRatio = max(0.05, min(0.95, val.location.x / max(1, w)))
                                    }
                            )

                        // Corner labels
                        VStack {
                            HStack {
                                Text("BEFORE")
                                    .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 4)
                                    .background(Capsule().fill(.ultraThinMaterial))
                                Spacer()
                                Text("AFTER · FLUXA AI")
                                    .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                                    .foregroundStyle(.black)
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 4)
                                    .background(Capsule().fill(Color.white))
                            }
                            .padding(12)
                            Spacer()
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .stroke(Color.white.opacity(0.18), lineWidth: 0.75)
                    )
                }
                .padding(.horizontal, 16)

                // Synchronized playback controls
                VStack(spacing: 10) {
                    Slider(value: $progress, in: 0...max(0.1, duration)) { editing in
                        if !editing {
                            let t = CMTime(seconds: progress, preferredTimescale: 600)
                            beforePlayer.seek(to: t, toleranceBefore: .zero, toleranceAfter: .zero)
                            afterPlayer.seek(to: t, toleranceBefore: .zero, toleranceAfter: .zero)
                        }
                    }
                    .tint(.white)

                    HStack {
                        Button {
                            togglePlay()
                        } label: {
                            Label(isPlaying ? "Pause" : "Play", systemImage: isPlaying ? "pause.fill" : "play.fill")
                                .font(.system(size: 14, weight: .semibold, design: .rounded))
                                .foregroundStyle(.black)
                                .padding(.horizontal, 18)
                                .padding(.vertical, 9)
                                .background(Capsule().fill(Color.white))
                        }

                        Spacer()

                        Text(String(format: "%.1fs / %.1fs", progress, duration))
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.7))
                    }
                }
                .padding(14)
                .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(.ultraThinMaterial))
                .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(Color.white.opacity(0.14), lineWidth: 0.75))
                .padding(.horizontal, 16)
                .padding(.bottom, 12)
            }
            .background(Color(red: 0.04, green: 0.045, blue: 0.06).ignoresSafeArea())
            .navigationTitle("Live Split Compare")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .foregroundStyle(.white)
                }
            }
        }
        .preferredColorScheme(.dark)
        .onAppear {
            startSyncedPlayback()
        }
        .onDisappear {
            beforePlayer.pause()
            afterPlayer.pause()
        }
    }

    private func startSyncedPlayback() {
        Task {
            if let dur = try? await afterPlayer.currentItem?.asset.load(.duration) {
                let s = CMTimeGetSeconds(dur)
                if s.isFinite && s > 0 { duration = s }
            }
        }
        let interval = CMTime(seconds: 0.1, preferredTimescale: 600)
        afterPlayer.addPeriodicTimeObserver(forInterval: interval, queue: .main) { t in
            let sec = CMTimeGetSeconds(t)
            if sec.isFinite {
                progress = min(duration, max(0, sec))
            }
        }
        NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: afterPlayer.currentItem, queue: .main) { _ in
            beforePlayer.seek(to: .zero)
            afterPlayer.seek(to: .zero)
            if isPlaying {
                beforePlayer.play()
                afterPlayer.play()
            }
        }
        beforePlayer.play()
        afterPlayer.play()
        isPlaying = true
    }

    private func togglePlay() {
        if isPlaying {
            beforePlayer.pause()
            afterPlayer.pause()
            isPlaying = false
        } else {
            let t = afterPlayer.currentTime()
            beforePlayer.seek(to: t, toleranceBefore: .zero, toleranceAfter: .zero)
            beforePlayer.play()
            afterPlayer.play()
            isPlaying = true
        }
    }
}
