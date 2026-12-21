import AVFoundation
import Foundation

/// Real-time Far-Field Voice DSP:
/// 1. 85Hz high-pass filter (removes AC/fan/table rumble)
/// 2. Adaptive Far-Field AGC (+18dB to +24dB boost for voices 2-4 meters away)
/// 3. Soft tanh limiter (prevents clipping on sudden loud laughs)
/// 4. Clean 16kHz mono Float32 downsampler for Offline Whisper AI
final class FarFieldAudioProcessor {
    private var prevInput: Float = 0.0
    private var prevOutput: Float = 0.0
    private var currentGain: Float = 2.5
    private var noiseFloor: Float = 0.008

    private let targetRMS: Float = 0.14
    private let maxGain: Float = 14.0   // ~+23 dB far-field boost!
    private let minGain: Float = 1.0

    struct ProcessedChunk {
        let samples16k: [Float]
        let boostedRMS: Float
        let rawRMS: Float
        let isSpeechLikely: Bool
    }

    func reset() {
        prevInput = 0
        prevOutput = 0
        currentGain = 2.5
        noiseFloor = 0.008
    }

    func process(buffer: AVAudioPCMBuffer, farFieldBoostEnabled: Bool) -> ProcessedChunk {
        guard let channelData = buffer.floatChannelData?[0] else {
            return ProcessedChunk(samples16k: [], boostedRMS: 0, rawRMS: 0, isSpeechLikely: false)
        }
        let n = Int(buffer.frameLength)
        guard n > 0 else {
            return ProcessedChunk(samples16k: [], boostedRMS: 0, rawRMS: 0, isSpeechLikely: false)
        }

        let sr = max(8000.0, buffer.format.sampleRate)
        // 1st-order high-pass filter at ~85 Hz
        let rc = 1.0 / (2.0 * Double.pi * 85.0)
        let dt = 1.0 / sr
        let alpha = Float(rc / (rc + dt))

        var hp = [Float](repeating: 0, count: n)
        var rawSumSq: Float = 0
        for i in 0..<n {
            let x = channelData[i]
            let y = alpha * (prevOutput + x - prevInput)
            prevInput = x
            prevOutput = y
            hp[i] = y
            rawSumSq += y * y
        }

        let rawRMS = sqrt(rawSumSq / Float(n))

        // Slowly track background room noise floor
        if rawRMS < noiseFloor * 1.4 {
            noiseFloor = noiseFloor * 0.96 + rawRMS * 0.04
        } else {
            noiseFloor = noiseFloor * 0.997 + rawRMS * 0.003
        }
        noiseFloor = max(0.002, min(0.05, noiseFloor))

        let isSpeechLikely = rawRMS > max(0.009, noiseFloor * 2.15)

        // Smooth Automatic Gain Control for far-field voices
        if farFieldBoostEnabled {
            if isSpeechLikely && rawRMS > 0.003 {
                let desired = min(maxGain, max(minGain, targetRMS / rawRMS))
                let attack: Float = desired < currentGain ? 0.35 : 0.14
                currentGain = currentGain * (1.0 - attack) + desired * attack
            } else {
                // Gently relax gain during silence so room hiss doesn't pump
                currentGain = currentGain * 0.94 + 2.2 * 0.06
            }
        } else {
            currentGain = 1.0
        }

        var boostedSumSq: Float = 0
        for i in 0..<n {
            let amplified = hp[i] * currentGain
            // Soft saturating limiter to protect Whisper from clipped shouts
            let limited = tanh(amplified)
            hp[i] = limited
            boostedSumSq += limited * limited
        }
        let boostedRMS = sqrt(boostedSumSq / Float(n))

        // Resample to 16,000 Hz mono for WhisperKit
        let samples16k = downsampleTo16k(samples: hp, sourceRate: sr)
        return ProcessedChunk(
            samples16k: samples16k,
            boostedRMS: boostedRMS,
            rawRMS: rawRMS,
            isSpeechLikely: isSpeechLikely
        )
    }

    private func downsampleTo16k(samples: [Float], sourceRate: Double) -> [Float] {
        let targetRate = 16000.0
        if abs(sourceRate - targetRate) < 100.0 {
            return samples
        }
        let ratio = sourceRate / targetRate
        let outCount = Int(Double(samples.count) / ratio)
        guard outCount > 0 else { return [] }
        var out = [Float](repeating: 0, count: outCount)
        for i in 0..<outCount {
            let pos = Double(i) * ratio
            let idx = Int(pos)
            let frac = Float(pos - Double(idx))
            let s0 = samples[min(idx, samples.count - 1)]
            let s1 = samples[min(idx + 1, samples.count - 1)]
            out[i] = s0 + (s1 - s0) * frac
        }
        return out
    }
}
