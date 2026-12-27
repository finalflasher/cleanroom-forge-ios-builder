import Darwin
import Foundation
import AVFoundation
import CoreMedia

/// Real-time CoreMedia MTAudioProcessingTap providing:
/// 1. Lock-free Ring-Buffer Audio Delay (0ms to +1000ms)
/// 2. Smart Volume Stabilizer (Broadcast RMS Envelope-Following Dynamic Range Compressor + Soft-Knee Limiter)
///    Smoothly boosts quiet dialogue and tames sudden loud action scenes to a consistent listening level.
final class AudioProcessorTapContext {
    var delayMs: Int = 0
    var nightModeEnabled: Bool = true

    private var sampleRate: Double = 48000
    private var channelCount: Int = 2
    private var ringBuffers: [[Float]] = []
    private var writeIndices: [Int] = []
    private var maxDelayFrames: Int = 48000 * 2 // 2 seconds capacity

    // Per-channel envelope followers for lock-free real-time RMS loudness leveling
    private var envRMS: [Float] = []
    private var smoothedGain: [Float] = []
    private var attackCoeff: Float = 0.0026   // ~8ms fast attack to catch explosions immediately
    private var releaseCoeff: Float = 0.000074 // ~280ms smooth release to avoid volume pumping

    func configure(sampleRate: Double, channels: Int) {
        self.sampleRate = max(sampleRate, 8000)
        self.channelCount = max(channels, 1)
        self.maxDelayFrames = Int(self.sampleRate * 1.5) + 4096
        self.ringBuffers = (0..<self.channelCount).map { _ in
            [Float](repeating: 0, count: self.maxDelayFrames)
        }
        self.writeIndices = [Int](repeating: 0, count: self.channelCount)
        self.envRMS = [Float](repeating: 0.08, count: self.channelCount)
        self.smoothedGain = [Float](repeating: 1.0, count: self.channelCount)

        // Exact exponential smoothing coefficients for current stream sample rate
        let sr = Float(self.sampleRate)
        self.attackCoeff = 1.0 - expf(-1.0 / (0.008 * sr))
        self.releaseCoeff = 1.0 - expf(-1.0 / (0.280 * sr))
    }

    func process(bufferList: UnsafeMutablePointer<AudioBufferList>, frameCount: Int) {
        let abl = UnsafeMutableAudioBufferListPointer(bufferList)
        let activeDelayMs = max(0, min(delayMs, 1000))
        let delayFrames = Int((Double(activeDelayMs) / 1000.0) * sampleRate)
        let applyStabilizer = nightModeEnabled

        guard delayFrames > 0 || applyStabilizer else { return }

        for (idx, buffer) in abl.enumerated() {
            guard let mData = buffer.mData else { continue }
            let count = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size
            guard count > 0 else { continue }
            let samples = mData.assumingMemoryBound(to: Float.self)

            let chIdx = idx < ringBuffers.count ? idx : 0

            if delayFrames > 0 && chIdx < ringBuffers.count {
                let cap = maxDelayFrames
                let clampedDelay = min(delayFrames, cap - 1)
                var w = writeIndices[chIdx]
                for i in 0..<count {
                    let inputSample = samples[i]
                    ringBuffers[chIdx][w] = inputSample
                    var r = w - clampedDelay
                    if r < 0 { r += cap }
                    var outSample = ringBuffers[chIdx][r]
                    if applyStabilizer {
                        outSample = stabilizeSample(outSample, channel: chIdx)
                    }
                    samples[i] = outSample
                    w += 1
                    if w >= cap { w = 0 }
                }
                writeIndices[chIdx] = w
            } else if applyStabilizer {
                for i in 0..<count {
                    samples[i] = stabilizeSample(samples[i], channel: chIdx)
                }
            }
        }
    }

    /// Real-time RMS envelope-following loudness stabilizer + soft-knee limiter.
    /// - Keeps quiet dialogue clear around -18 dBFS target RMS (up to +7 dB gentle lift above noise floor)
    /// - Immediately compresses sudden loud explosions/action peaks back down to dialogue level
    /// - Zero clipping via smooth soft-knee ceiling limiter
    @inline(__always)
    private func stabilizeSample(_ x: Float, channel: Int) -> Float {
        let absX = fabsf(x)
        var env = channel < envRMS.count ? envRMS[channel] : 0.08
        let coeff = absX > env ? attackCoeff : releaseCoeff
        env += coeff * (absX - env)
        if channel < envRMS.count { envRMS[channel] = env }

        let targetLevel: Float = 0.125   // ~-18 dBFS comfortable dialogue target
        let noiseFloor: Float = 0.005    // ~-46 dBFS gate so silent pauses don't amplify hiss
        let desiredGain: Float
        if env < noiseFloor {
            desiredGain = 1.0
        } else if env > targetLevel {
            // Strong 4.5:1 dynamic compression above dialogue level to tame loud action scenes
            let ratio: Float = 4.5
            let compressed = targetLevel * powf(env / targetLevel, 1.0 / ratio)
            desiredGain = max(0.16, min(1.0, compressed / env))
        } else {
            // Gentle upward leveling for quiet dialogue (capped at +7 dB = 2.24x)
            let lift = powf(targetLevel / env, 0.45)
            desiredGain = min(2.24, max(1.0, lift))
        }

        var g = channel < smoothedGain.count ? smoothedGain[channel] : 1.0
        let gainCoeff = desiredGain < g ? attackCoeff * 1.4 : releaseCoeff
        g += gainCoeff * (desiredGain - g)
        if channel < smoothedGain.count { smoothedGain[channel] = g }

        let leveled = x * g
        // Transparent soft-knee peak ceiling above 0.78 to guarantee zero digital clipping
        let absL = fabsf(leveled)
        if absL <= 0.78 {
            return leveled
        }
        let excess = absL - 0.78
        let limited = 0.78 + 0.18 * tanhf(excess / 0.18)
        return leveled >= 0 ? limited : -limited
    }
}

enum AudioProcessorTapFactory {
    static func makeAudioMix(for item: AVPlayerItem, context: AudioProcessorTapContext) async -> AVAudioMix? {
        guard let audioTracks = try? await item.asset.loadTracks(withMediaType: .audio),
              let firstTrack = audioTracks.first else {
            return nil
        }

        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: Unmanaged.passRetained(context).toOpaque(),
            init: { tap, clientInfo, tapStorageOut in
                tapStorageOut.pointee = clientInfo
            },
            finalize: { tap in
                let storage = MTAudioProcessingTapGetStorage(tap)
                Unmanaged<AudioProcessorTapContext>.fromOpaque(storage).release()
            },
            prepare: { tap, _, processingFormat in
                let storage = MTAudioProcessingTapGetStorage(tap)
                let ctx = Unmanaged<AudioProcessorTapContext>.fromOpaque(storage).takeUnretainedValue()
                let asbd = processingFormat.pointee
                ctx.configure(sampleRate: asbd.mSampleRate, channels: Int(asbd.mChannelsPerFrame))
            },
            unprepare: { _ in },
            process: { tap, numberFrames, _, bufferListInOut, numberFramesOut, flagsOut in
                var timeRange = CMTimeRange.zero
                let status = MTAudioProcessingTapGetSourceAudio(
                    tap,
                    numberFrames,
                    bufferListInOut,
                    flagsOut,
                    &timeRange,
                    numberFramesOut
                )
                guard status == noErr else { return }
                let storage = MTAudioProcessingTapGetStorage(tap)
                let ctx = Unmanaged<AudioProcessorTapContext>.fromOpaque(storage).takeUnretainedValue()
                ctx.process(bufferList: bufferListInOut, frameCount: Int(numberFramesOut.pointee))
            }
        )

        var unmanagedTap: Unmanaged<MTAudioProcessingTap>?
        let err = MTAudioProcessingTapCreate(
            kCFAllocatorDefault,
            &callbacks,
            kMTAudioProcessingTapCreationFlag_PostEffects,
            &unmanagedTap
        )
        guard err == noErr, let tap = unmanagedTap?.takeRetainedValue() else {
            return nil
        }

        let params = AVMutableAudioMixInputParameters(track: firstTrack)
        params.audioTapProcessor = tap
        let mix = AVMutableAudioMix()
        mix.inputParameters = [params]
        return mix
    }
}
