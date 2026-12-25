import Darwin
import Foundation
import AVFoundation
import CoreMedia

/// Real-time CoreMedia MTAudioProcessingTap providing:
/// 1. Lock-free Ring-Buffer Audio Delay (0ms to +1000ms)
/// 2. Night Mode Dialogue Boost (soft-knee dynamic range compression + clarity makeup gain)
final class AudioProcessorTapContext {
    var delayMs: Int = 0
    var nightModeEnabled: Bool = false

    private var sampleRate: Double = 48000
    private var channelCount: Int = 2
    private var ringBuffers: [[Float]] = []
    private var writeIndices: [Int] = []
    private var maxDelayFrames: Int = 48000 * 2 // 2 seconds capacity

    func configure(sampleRate: Double, channels: Int) {
        self.sampleRate = max(sampleRate, 8000)
        self.channelCount = max(channels, 1)
        self.maxDelayFrames = Int(self.sampleRate * 1.5) + 4096
        self.ringBuffers = (0..<self.channelCount).map { _ in
            [Float](repeating: 0, count: self.maxDelayFrames)
        }
        self.writeIndices = [Int](repeating: 0, count: self.channelCount)
    }

    func process(bufferList: UnsafeMutablePointer<AudioBufferList>, frameCount: Int) {
        let abl = UnsafeMutableAudioBufferListPointer(bufferList)
        let activeDelayMs = max(0, min(delayMs, 1000))
        let delayFrames = Int((Double(activeDelayMs) / 1000.0) * sampleRate)
        let applyNight = nightModeEnabled

        guard delayFrames > 0 || applyNight else { return }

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
                    if applyNight {
                        outSample = Self.compressNightSample(outSample)
                    }
                    samples[i] = outSample
                    w += 1
                    if w >= cap { w = 0 }
                }
                writeIndices[chIdx] = w
            } else if applyNight {
                for i in 0..<count {
                    samples[i] = Self.compressNightSample(samples[i])
                }
            }
        }
    }

    @inline(__always)
    private static func compressNightSample(_ x: Float) -> Float {
        // Dialogue boost (+5 dB makeup) + soft-knee tanh limiter to tame loud peaks
        let boosted = x * 1.78
        return tanhf(boosted * 0.92)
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
