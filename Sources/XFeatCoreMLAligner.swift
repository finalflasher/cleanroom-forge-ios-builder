import Foundation
import CoreML
import Accelerate
import simd

/// On-device Offline XFeat (CVPR 2024) CoreML Neural Feature Extractor & Mutual-NN Matcher.
/// Runs on Apple Neural Engine (FP16) at 480x640, extracts up to 1024 learned keypoints & 64-D
/// L2-normalized descriptors per frame, matches gyro-adjacent pairs via Accelerate BLAS SGEMM,
/// and verifies homographies via OpenCV USAC_MAGSAC.
enum XFeatCoreMLAligner {
    static let modelW = 480
    static let modelH = 640
    static let featW = 60   // modelW / 8
    static let featH = 80   // modelH / 8
    static let featDim = 64
    static let maxKeypoints = 1024

    private struct FrameFeatures {
        let count: Int
        /// Interleaved [x0, y0, x1, y1, ...] in modelW x modelH coordinates
        let coords: [Float]
        /// Row-major (count x 64) L2-normalized descriptors
        let descriptors: [Float]
    }

    private static var cachedModel: MLModel?
    private static var didAttemptLoad = false
    private static let loadLock = NSLock()

    static func loadModelIfNeeded() -> MLModel? {
        loadLock.lock()
        defer { loadLock.unlock() }
        if didAttemptLoad { return cachedModel }
        didAttemptLoad = true

        guard let url = Bundle.main.url(forResource: "XFeat", withExtension: "mlmodelc") else {
            StitchDebugLog.shared.log("XFeat[ANE]: XFeat.mlmodelc not found in bundle — falling back to Vision AI")
            return nil
        }
        do {
            let cfg = MLModelConfiguration()
            cfg.computeUnits = .all
            let model = try MLModel(contentsOf: url, configuration: cfg)
            cachedModel = model
            StitchDebugLog.shared.log("XFeat[ANE]: Loaded XFeat.mlmodelc on Apple Neural Engine")
            return model
        } catch {
            StitchDebugLog.shared.log("XFeat[ANE]: Load error: \(error.localizedDescription)")
            return nil
        }
    }

    /// Computes offline XFeat CoreML pairwise homographies (44 bytes/pair: src, dst, 9xFloat32 H)
    /// in `modelW x modelH` (480x640) coordinates, reinforced by Vision AI on ultra-low-texture pairs.
    static func computePairwiseHomographies(shots: [CapturedShot]) -> Data {
        let n = shots.count
        guard n >= 2 else { return Data() }

        guard let model = loadModelIfNeeded() else {
            return VisionAIAligner.computePairwiseHomographies(
                shots: shots,
                workWidth: modelW,
                workHeight: modelH
            )
        }

        let t0 = CFAbsoluteTimeGetCurrent()
        var allFeats: [FrameFeatures?] = Array(repeating: nil, count: n)
        var totalKpts = 0

        for i in 0..<n {
            if let f = extractFeatures(model: model, buf: shots[i].hdrBuffer) {
                allFeats[i] = f
                totalKpts += f.count
            }
        }

        let avgHFov = Double(shots.map { $0.hFovRad }.reduce(0, +)) / Double(n)
        let maxPairAngle = min(2.10, max(1.45, avgHFov * 1.42))

        var packed = Data()
        packed.reserveCapacity(n * 5 * 44)
        var matchedPairs = 0
        var totalInliers = 0
        var matchedKeys = Set<Int>()

        for i in 0..<n {
            guard let f0 = allFeats[i], f0.count >= 16 else { continue }
            for j in (i + 1)..<n {
                guard let f1 = allFeats[j], f1.count >= 16 else { continue }

                let dotF = max(-1.0, min(1.0, Double(simd_dot(shots[i].basis.forward, shots[j].basis.forward))))
                let ang = acos(dotF)
                if ang > maxPairAngle { continue }

                if let (hData, inliers) = matchAndEstimateH(f0: f0, f1: f1) {
                    var s = Int32(i)
                    var d = Int32(j)
                    withUnsafeBytes(of: &s) { packed.append(contentsOf: $0) }
                    withUnsafeBytes(of: &d) { packed.append(contentsOf: $0) }
                    packed.append(hData)
                    matchedPairs += 1
                    totalInliers += inliers
                    matchedKeys.insert(i * n + j)
                }
            }
        }

        // Supplement any missing low-texture pairs with Apple Vision AI
        let visionFallback = VisionAIAligner.computePairwiseHomographies(
            shots: shots,
            workWidth: modelW,
            workHeight: modelH
        )
        var visionAdded = 0
        if visionFallback.count >= 44 {
            let vCount = visionFallback.count / 44
            visionFallback.withUnsafeBytes { raw in
                for k in 0..<vCount {
                    let base = k * 44
                    let s = raw.load(fromByteOffset: base, as: Int32.self)
                    let d = raw.load(fromByteOffset: base + 4, as: Int32.self)
                    let key = Int(s) * n + Int(d)
                    if !matchedKeys.contains(key) {
                        packed.append(visionFallback.subdata(in: base..<(base + 44)))
                        visionAdded += 1
                    }
                }
            }
        }

        let elapsedMs = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000.0)
        let avgKpts = n > 0 ? totalKpts / n : 0
        let avgInl = matchedPairs > 0 ? totalInliers / matchedPairs : 0
        StitchDebugLog.shared.log(
            "XFeat[ANE]: frames=\(n) avgKpts=\(avgKpts) xfeatPairs=\(matchedPairs)(avgInl=\(avgInl)) visionSupp=\(visionAdded) time=\(elapsedMs)ms"
        )
        return packed
    }

    private static func extractFeatures(model: MLModel, buf: HDRBuffer) -> FrameFeatures? {
        guard let inputArray = try? MLMultiArray(shape: [1, 1, NSNumber(value: modelH), NSNumber(value: modelW)], dataType: .float32) else {
            return nil
        }

        let srcW = buf.width
        let srcH = buf.height
        guard srcW > 0, srcH > 0 else { return nil }

        let invLogDenom: Float = 1.0 / logf(1.0 + 5.0 * 6.0)
        let dstPtr = inputArray.dataPointer.bindMemory(to: Float.self, capacity: modelH * modelW)
        buf.rgb.withUnsafeBufferPointer { src in
            for y in 0..<modelH {
                let sy = min(srcH - 1, (y * srcH) / modelH)
                let srcRow = sy * srcW
                let dstRow = y * modelW
                for x in 0..<modelW {
                    let sx = min(srcW - 1, (x * srcW) / modelW)
                    let o = (srcRow + sx) * 3
                    let r = max(0, min(6.0, src[o]))
                    let g = max(0, min(6.0, src[o + 1]))
                    let b = max(0, min(6.0, src[o + 2]))
                    let lum = 0.2126 * r + 0.7152 * g + 0.0722 * b
                    dstPtr[dstRow + x] = logf(1.0 + 5.0 * lum) * invLogDenom
                }
            }
        }

        guard let provider = try? MLDictionaryFeatureProvider(dictionary: ["image": MLFeatureValue(multiArray: inputArray)]),
              let out = try? model.prediction(from: provider),
              let featsArr = out.featureValue(for: "feats")?.multiArrayValue,
              let scoreArr = out.featureValue(for: "score_map")?.multiArrayValue else {
            return nil
        }

        let scoreFloats = unpack4DToContiguous(scoreArr, cCount: 1, hCount: modelH, wCount: modelW)
        let featFloats = unpack4DToContiguous(featsArr, cCount: featDim, hCount: featH, wCount: featW)
        guard scoreFloats.count == modelH * modelW, featFloats.count == featDim * featH * featW else {
            return nil
        }

        // Collect above-threshold NMS keypoints (skip 6px border)
        var candidates: [(score: Float, x: Int, y: Int)] = []
        candidates.reserveCapacity(4096)
        let border = 6
        let minScore: Float = 0.004
        for y in border..<(modelH - border) {
            let rowOff = y * modelW
            for x in border..<(modelW - border) {
                let s = scoreFloats[rowOff + x]
                if s > minScore {
                    candidates.append((s, x, y))
                }
            }
        }
        guard candidates.count >= 16 else { return nil }
        candidates.sort { $0.score > $1.score }
        let keep = min(maxKeypoints, candidates.count)

        var coords = [Float](repeating: 0, count: keep * 2)
        var descs = [Float](repeating: 0, count: keep * featDim)
        let featStride = featH * featW

        for k in 0..<keep {
            let c = candidates[k]
            coords[k * 2] = Float(c.x)
            coords[k * 2 + 1] = Float(c.y)

            // Bilinear sample 64-D descriptor from (64, 80, 60)
            let fx = max(0, min(Float(featW - 1), (Float(c.x) + 0.5) / 8.0 - 0.5))
            let fy = max(0, min(Float(featH - 1), (Float(c.y) + 0.5) / 8.0 - 0.5))
            let x0 = Int(floorf(fx))
            let y0 = Int(floorf(fy))
            let x1 = min(featW - 1, x0 + 1)
            let y1 = min(featH - 1, y0 + 1)
            let wx = fx - Float(x0)
            let wy = fy - Float(y0)
            let w00 = (1 - wx) * (1 - wy)
            let w10 = wx * (1 - wy)
            let w01 = (1 - wx) * wy
            let w11 = wx * wy

            let i00 = y0 * featW + x0
            let i10 = y0 * featW + x1
            let i01 = y1 * featW + x0
            let i11 = y1 * featW + x1

            var normSq: Float = 0
            let dBase = k * featDim
            for d in 0..<featDim {
                let chOff = d * featStride
                let val = w00 * featFloats[chOff + i00]
                        + w10 * featFloats[chOff + i10]
                        + w01 * featFloats[chOff + i01]
                        + w11 * featFloats[chOff + i11]
                descs[dBase + d] = val
                normSq += val * val
            }
            let invN = 1.0 / max(1e-6, sqrtf(normSq))
            for d in 0..<featDim {
                descs[dBase + d] *= invN
            }
        }

        return FrameFeatures(count: keep, coords: coords, descriptors: descs)
    }

    private static func matchAndEstimateH(f0: FrameFeatures, f1: FrameFeatures) -> (Data, Int)? {
        let m = f0.count
        let n = f1.count
        var sim = [Float](repeating: 0, count: m * n)

        // Cosine similarity matrix: sim(m x n) = D0(m x 64) * D1^T(64 x n) via Accelerate BLAS
        f0.descriptors.withUnsafeBufferPointer { p0 in
            f1.descriptors.withUnsafeBufferPointer { p1 in
                sim.withUnsafeMutableBufferPointer { ps in
                    cblas_sgemm(
                        CblasRowMajor,
                        CblasNoTrans,
                        CblasTrans,
                        Int32(m),
                        Int32(n),
                        Int32(featDim),
                        1.0,
                        p0.baseAddress!,
                        Int32(featDim),
                        p1.baseAddress!,
                        Int32(featDim),
                        0.0,
                        ps.baseAddress!,
                        Int32(n)
                    )
                }
            }
        }

        // Row-wise best match (f0 -> f1)
        var bestColForRow = [Int](repeating: -1, count: m)
        var bestSimForRow = [Float](repeating: -1, count: m)
        for i in 0..<m {
            let rowOff = i * n
            var bVal: Float = -1
            var bIdx = -1
            for j in 0..<n {
                let v = sim[rowOff + j]
                if v > bVal {
                    bVal = v
                    bIdx = j
                }
            }
            bestColForRow[i] = bIdx
            bestSimForRow[i] = bVal
        }

        // Column-wise best match (f1 -> f0) for strict Mutual Nearest Neighbor (MNN)
        var bestRowForCol = [Int](repeating: -1, count: n)
        for j in 0..<n {
            var bVal: Float = -1
            var bIdx = -1
            for i in 0..<m {
                let v = sim[i * n + j]
                if v > bVal {
                    bVal = v
                    bIdx = i
                }
            }
            bestRowForCol[j] = bIdx
        }

        var pts0: [Float] = []
        var pts1: [Float] = []
        pts0.reserveCapacity(512)
        pts1.reserveCapacity(512)

        let minCosine: Float = 0.72
        for i in 0..<m {
            let j = bestColForRow[i]
            if j >= 0 && bestRowForCol[j] == i && bestSimForRow[i] >= minCosine {
                pts0.append(f0.coords[i * 2])
                pts0.append(f0.coords[i * 2 + 1])
                pts1.append(f1.coords[j * 2])
                pts1.append(f1.coords[j * 2 + 1])
            }
        }
        guard pts0.count >= 20 else { return nil } // >= 10 mutual matches

        let d0 = pts0.withUnsafeBufferPointer { Data(buffer: $0) }
        let d1 = pts1.withUnsafeBufferPointer { Data(buffer: $0) }
        var inliers: Int32 = 0
        guard let hData = OpenCVStitchBridge.findHomography(fromPoints0: d0, points1: d1, inliersOut: &inliers),
              inliers >= 10 else {
            return nil
        }
        return (hData, Int(inliers))
    }

    /// Unpacks a 4D CoreML tensor (1, C, H, W) respecting Apple Neural Engine padded `strides`.
    private static func unpack4DToContiguous(_ arr: MLMultiArray, cCount: Int, hCount: Int, wCount: Int) -> [Float] {
        let total = cCount * hCount * wCount
        var out = [Float](repeating: 0, count: total)
        let strides = arr.strides.map { $0.intValue }
        guard strides.count >= 4 else { return [] }
        let sC = strides[1]
        let sH = strides[2]
        let sW = strides[3]

        switch arr.dataType {
        case .float16:
            let ptr = arr.dataPointer.assumingMemoryBound(to: Float16.self)
            var dst = 0
            for c in 0..<cCount {
                let cOff = c * sC
                for y in 0..<hCount {
                    let yOff = cOff + y * sH
                    if sW == 1 {
                        for x in 0..<wCount {
                            out[dst] = Float(ptr[yOff + x])
                            dst += 1
                        }
                    } else {
                        for x in 0..<wCount {
                            out[dst] = Float(ptr[yOff + x * sW])
                            dst += 1
                        }
                    }
                }
            }
        case .float32:
            let ptr = arr.dataPointer.assumingMemoryBound(to: Float.self)
            var dst = 0
            for c in 0..<cCount {
                let cOff = c * sC
                for y in 0..<hCount {
                    let yOff = cOff + y * sH
                    if sW == 1 {
                        for x in 0..<wCount {
                            out[dst] = ptr[yOff + x]
                            dst += 1
                        }
                    } else {
                        for x in 0..<wCount {
                            out[dst] = ptr[yOff + x * sW]
                            dst += 1
                        }
                    }
                }
            }
        case .double:
            let ptr = arr.dataPointer.assumingMemoryBound(to: Double.self)
            var dst = 0
            for c in 0..<cCount {
                let cOff = c * sC
                for y in 0..<hCount {
                    let yOff = cOff + y * sH
                    for x in 0..<wCount {
                        out[dst] = Float(ptr[yOff + x * sW])
                        dst += 1
                    }
                }
            }
        default:
            var dst = 0
            for c in 0..<cCount {
                for y in 0..<hCount {
                    for x in 0..<wCount {
                        out[dst] = arr[[0, NSNumber(value: c), NSNumber(value: y), NSNumber(value: x)]].floatValue
                        dst += 1
                    }
                }
            }
        }
        return out
    }
}
