import Foundation
import CoreML
import Compression
import simd

// MARK: - Minimal Pure-Swift ZIP Extractor (Apple Compression / Deflate + Store)
private enum MinimalZipExtractor {
    enum ZipError: Error {
        case invalidArchive
        case unsupportedCompression
        case decompressionFailed
    }

    static func unzip(fileAt zipURL: URL, to destinationURL: URL) throws {
        let data = try Data(contentsOf: zipURL)
        let bytes = [UInt8](data)
        let count = bytes.count
        guard count >= 22 else { throw ZipError.invalidArchive }

        // Locate End of Central Directory (EOCD) signature 0x06054b50
        var eocdOffset = -1
        let minOffset = max(0, count - 65557)
        for i in stride(from: count - 22, through: minOffset, by: -1) {
            if bytes[i] == 0x50 && bytes[i + 1] == 0x4B && bytes[i + 2] == 0x05 && bytes[i + 3] == 0x06 {
                eocdOffset = i
                break
            }
        }
        guard eocdOffset >= 0 else { throw ZipError.invalidArchive }

        func u16(_ o: Int) -> UInt16 {
            UInt16(bytes[o]) | (UInt16(bytes[o + 1]) << 8)
        }
        func u32(_ o: Int) -> UInt32 {
            UInt32(bytes[o]) | (UInt32(bytes[o + 1]) << 8) | (UInt32(bytes[o + 2]) << 16) | (UInt32(bytes[o + 3]) << 24)
        }

        let cdEntries = Int(u16(eocdOffset + 10))
        var cdOffset = Int(u32(eocdOffset + 16))
        let fm = FileManager.default
        try fm.createDirectory(at: destinationURL, withIntermediateDirectories: true)

        for _ in 0..<cdEntries {
            guard cdOffset + 46 <= count,
                  bytes[cdOffset] == 0x50, bytes[cdOffset + 1] == 0x4B,
                  bytes[cdOffset + 2] == 0x01, bytes[cdOffset + 3] == 0x02 else {
                throw ZipError.invalidArchive
            }
            let method = u16(cdOffset + 10)
            let compSize = Int(u32(cdOffset + 20))
            let uncompSize = Int(u32(cdOffset + 24))
            let nameLen = Int(u16(cdOffset + 28))
            let extraLen = Int(u16(cdOffset + 30))
            let commentLen = Int(u16(cdOffset + 32))
            let localHeaderOffset = Int(u32(cdOffset + 42))

            let nameStart = cdOffset + 46
            guard nameStart + nameLen <= count else { throw ZipError.invalidArchive }
            let name = String(bytes: bytes[nameStart..<(nameStart + nameLen)], encoding: .utf8) ?? ""
            cdOffset = nameStart + nameLen + extraLen + commentLen

            if name.isEmpty || name.contains("..") || name.hasPrefix("__MACOSX") {
                continue
            }

            let outURL = destinationURL.appendingPathComponent(name)
            if name.hasSuffix("/") {
                try fm.createDirectory(at: outURL, withIntermediateDirectories: true)
                continue
            }

            try fm.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)

            guard localHeaderOffset + 30 <= count,
                  bytes[localHeaderOffset] == 0x50, bytes[localHeaderOffset + 1] == 0x4B,
                  bytes[localHeaderOffset + 2] == 0x03, bytes[localHeaderOffset + 3] == 0x04 else {
                throw ZipError.invalidArchive
            }
            let lNameLen = Int(u16(localHeaderOffset + 26))
            let lExtraLen = Int(u16(localHeaderOffset + 28))
            let dataStart = localHeaderOffset + 30 + lNameLen + lExtraLen
            guard dataStart + compSize <= count else { throw ZipError.invalidArchive }

            if method == 0 {
                // Stored (uncompressed)
                let slice = Data(bytes[dataStart..<(dataStart + compSize)])
                try slice.write(to: outURL)
            } else if method == 8 {
                // Raw Deflate via Apple Compression (COMPRESSION_ZLIB expects raw deflate)
                if uncompSize == 0 {
                    try Data().write(to: outURL)
                } else {
                    var dst = Data(count: uncompSize)
                    let decoded = dst.withUnsafeMutableBytes { dstPtr in
                        data.withUnsafeBytes { srcPtr -> Int in
                            guard let dstBase = dstPtr.baseAddress?.assumingMemoryBound(to: UInt8.self),
                                  let srcBase = srcPtr.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                                return 0
                            }
                            return compression_decode_buffer(
                                dstBase,
                                uncompSize,
                                srcBase.advanced(by: dataStart),
                                compSize,
                                nil,
                                COMPRESSION_ZLIB
                            )
                        }
                    }
                    guard decoded == uncompSize else { throw ZipError.decompressionFailed }
                    try dst.write(to: outURL)
                }
            } else {
                throw ZipError.unsupportedCompression
            }
        }
    }
}

// MARK: - On-Demand CoreML AI Model Downloader & Manager
final class AIModelManager: NSObject, ObservableObject, URLSessionDownloadDelegate {
    static let shared = AIModelManager()

    static let bundleDownloadURL = URL(
        string: "https://github.com/finalflasher/cleanroom-forge-ios-builder/releases/download/ai-models-v1/SuperPointLightGlue_CoreML.zip"
    )!

    @Published var isInstalled: Bool = false
    @Published var isDownloading: Bool = false
    @Published var isCompiling: Bool = false
    @Published var downloadProgress: Double = 0
    @Published var statusMessage: String = "Not downloaded (~27 MB)"
    @Published var errorMessage: String? = nil

    private var downloadTask: URLSessionDownloadTask?
    private lazy var urlSession: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.waitsForConnectivity = true
        cfg.timeoutIntervalForResource = 600
        return URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
    }()

    private override init() {
        super.init()
        refreshInstalledState()
    }

    var modelsDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return base.appendingPathComponent("SphereHDR_AIModels", isDirectory: true)
    }

    var superPointCompiledURL: URL {
        modelsDirectory.appendingPathComponent("SuperPoint.mlmodelc", isDirectory: true)
    }

    var lightGlueCompiledURL: URL {
        modelsDirectory.appendingPathComponent("LightGlue.mlmodelc", isDirectory: true)
    }

    func refreshInstalledState() {
        let fm = FileManager.default
        let ok = fm.fileExists(atPath: superPointCompiledURL.path) &&
                 fm.fileExists(atPath: lightGlueCompiledURL.path)
        DispatchQueue.main.async {
            self.isInstalled = ok
            if ok {
                self.statusMessage = "Installed · Ready on Neural Engine"
            } else if !self.isDownloading && !self.isCompiling {
                self.statusMessage = "Not downloaded (~27 MB)"
            }
        }
    }

    func startDownload() {
        guard !isDownloading && !isCompiling else { return }
        DispatchQueue.main.async {
            self.errorMessage = nil
            self.isDownloading = true
            self.downloadProgress = 0
            self.statusMessage = "Downloading CoreML weights…"
        }
        let task = urlSession.downloadTask(with: Self.bundleDownloadURL)
        self.downloadTask = task
        task.resume()
    }

    func cancelDownload() {
        downloadTask?.cancel()
        downloadTask = nil
        DispatchQueue.main.async {
            self.isDownloading = false
            self.isCompiling = false
            self.downloadProgress = 0
            self.statusMessage = "Download cancelled"
        }
    }

    func deleteModels() {
        let fm = FileManager.default
        try? fm.removeItem(at: superPointCompiledURL)
        try? fm.removeItem(at: lightGlueCompiledURL)
        refreshInstalledState()
    }

    // MARK: URLSessionDownloadDelegate
    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let pct = totalBytesExpectedToWrite > 0
            ? Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
            : 0.0
        let mbDone = Double(totalBytesWritten) / (1024.0 * 1024.0)
        let mbTotal = totalBytesExpectedToWrite > 0 ? Double(totalBytesExpectedToWrite) / (1024.0 * 1024.0) : 27.0
        DispatchQueue.main.async {
            self.downloadProgress = max(0, min(1, pct))
            self.statusMessage = String(format: "Downloading %.1f / %.1f MB…", mbDone, mbTotal)
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("sp_lg_\(UUID().uuidString)", isDirectory: true)
        let zipCopy = tempDir.appendingPathComponent("bundle.zip")

        do {
            if let http = downloadTask.response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                throw NSError(domain: "AIModelManager", code: http.statusCode, userInfo: [
                    NSLocalizedDescriptionKey: "Download failed (HTTP \(http.statusCode))."
                ])
            }
            try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
            try fm.moveItem(at: location, to: zipCopy)

            DispatchQueue.main.async {
                self.isDownloading = false
                self.isCompiling = true
                self.statusMessage = "Extracting & compiling for Neural Engine…"
            }

            let extractDir = tempDir.appendingPathComponent("extracted", isDirectory: true)
            try MinimalZipExtractor.unzip(fileAt: zipCopy, to: extractDir)

            let spPkg = extractDir.appendingPathComponent("SuperPoint.mlpackage")
            let lgPkg = extractDir.appendingPathComponent("LightGlue.mlpackage")
            guard fm.fileExists(atPath: spPkg.path), fm.fileExists(atPath: lgPkg.path) else {
                throw NSError(domain: "AIModelManager", code: -2, userInfo: [
                    NSLocalizedDescriptionKey: "Downloaded archive is missing CoreML packages."
                ])
            }

            let compiledSP = try MLModel.compileModel(at: spPkg)
            let compiledLG = try MLModel.compileModel(at: lgPkg)

            try fm.createDirectory(at: modelsDirectory, withIntermediateDirectories: true)
            if fm.fileExists(atPath: superPointCompiledURL.path) {
                try fm.removeItem(at: superPointCompiledURL)
            }
            if fm.fileExists(atPath: lightGlueCompiledURL.path) {
                try fm.removeItem(at: lightGlueCompiledURL)
            }
            try fm.moveItem(at: compiledSP, to: superPointCompiledURL)
            try fm.moveItem(at: compiledLG, to: lightGlueCompiledURL)
            try? fm.removeItem(at: tempDir)

            DispatchQueue.main.async {
                self.isCompiling = false
                self.downloadProgress = 1.0
                self.errorMessage = nil
                self.refreshInstalledState()
            }
        } catch {
            try? fm.removeItem(at: tempDir)
            DispatchQueue.main.async {
                self.isDownloading = false
                self.isCompiling = false
                self.errorMessage = error.localizedDescription
                self.statusMessage = "Install failed"
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error = error else { return }
        if (error as NSError).code == NSURLErrorCancelled { return }
        DispatchQueue.main.async {
            self.isDownloading = false
            self.isCompiling = false
            self.errorMessage = error.localizedDescription
            self.statusMessage = "Download failed"
        }
    }
}

// MARK: - On-Device SuperPoint + LightGlue CoreML Neural Aligner
enum SuperPointLightGlueAligner {
    static let workWidth: Int = 480
    static let workHeight: Int = 640
    static let numKeypoints: Int = 512

    private struct ExtractedFeatures {
        let keypoints: [Float]          // 512 * 2 (pixel x, y in 480x640)
        let normKeypoints: MLMultiArray // (1, 512, 2) in [-1, 1]
        let descriptors: MLMultiArray   // (1, 512, 256)
    }

    static var isModelReady: Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: AIModelManager.shared.superPointCompiledURL.path) &&
               fm.fileExists(atPath: AIModelManager.shared.lightGlueCompiledURL.path)
    }

    /// Runs SuperPoint + LightGlue CoreML on Apple Neural Engine to compute pairwise homographies
    /// in (480x640) work coordinates, returning the exact packed binary payload expected by OpenCVStitchBridge.
    static func computePairwiseHomographies(shots: [CapturedShot]) -> Data? {
        let n = shots.count
        guard n >= 2, isModelReady else { return nil }

        let cfg = MLModelConfiguration()
        cfg.computeUnits = .all

        guard let spModel = try? MLModel(contentsOf: AIModelManager.shared.superPointCompiledURL, configuration: cfg),
              let lgModel = try? MLModel(contentsOf: AIModelManager.shared.lightGlueCompiledURL, configuration: cfg) else {
            return nil
        }

        // 1. Extract SuperPoint features once per shot
        var features: [ExtractedFeatures?] = Array(repeating: nil, count: n)
        for i in 0..<n {
            features[i] = extractSuperPoint(model: spModel, buffer: shots[i].hdrBuffer)
        }

        // 2. Match overlapping neighbor pairs with LightGlue Transformer + OpenCV USAC_MAGSAC homography
        var pairsPayload = Data()
        var pairCount: Int32 = 0

        for i in 0..<n {
            guard let f0 = features[i] else { continue }
            for j in (i + 1)..<n {
                guard let f1 = features[j] else { continue }

                // Gyro pre-filter: only match frames within 95°
                let dotVal = max(-1.0, min(1.0, simd_dot(shots[i].basis.forward, shots[j].basis.forward)))
                let angleDeg = acos(dotVal) * 180.0 / .pi
                if angleDeg > 95.0 { continue }

                guard let matches = matchLightGlue(model: lgModel, f0: f0, f1: f1, minScore: 0.25),
                      matches.count >= 12 else {
                    continue
                }

                var pts0: [Float] = []
                var pts1: [Float] = []
                pts0.reserveCapacity(matches.count * 2)
                pts1.reserveCapacity(matches.count * 2)
                for (a, b) in matches {
                    pts0.append(f0.keypoints[a * 2])
                    pts0.append(f0.keypoints[a * 2 + 1])
                    pts1.append(f1.keypoints[b * 2])
                    pts1.append(f1.keypoints[b * 2 + 1])
                }

                let d0 = pts0.withUnsafeBufferPointer { Data(buffer: $0) }
                let d1 = pts1.withUnsafeBufferPointer { Data(buffer: $0) }
                var inliers: Int32 = 0

                guard let hData = OpenCVStitchBridge.findHomography(fromPoints0: d0, points1: d1, inliersOut: &inliers),
                      hData.count == 9 * MemoryLayout<Float>.size,
                      inliers >= 10 else {
                    continue
                }

                // Exact 44-byte record (2 x Int32 + 9 x Float32) matching OpenCVStitchBridge visionHomographiesData
                var ii = Int32(i)
                var jj = Int32(j)
                withUnsafeBytes(of: &ii) { pairsPayload.append(contentsOf: $0) }
                withUnsafeBytes(of: &jj) { pairsPayload.append(contentsOf: $0) }
                pairsPayload.append(hData)
                pairCount += 1
            }
        }

        guard pairCount > 0 else { return nil }
        return pairsPayload
    }

    private static func extractSuperPoint(model: MLModel, buffer: HDRBuffer) -> ExtractedFeatures? {
        guard let imgArr = try? MLMultiArray(shape: [1, 1, NSNumber(value: workHeight), NSNumber(value: workWidth)], dataType: .float32) else {
            return nil
        }

        let sw = buffer.width
        let sh = buffer.height
        let dstPtr = imgArr.dataPointer.assumingMemoryBound(to: Float.self)
        let logDenom: Float = logf(1.0 + 5.0 * 6.0)

        buffer.rgb.withUnsafeBufferPointer { src in
            for y in 0..<workHeight {
                let sy = min(sh - 1, Int((Float(y) + 0.5) * Float(sh) / Float(workHeight)))
                let srcRow = sy * sw
                let dstRow = y * workWidth
                for x in 0..<workWidth {
                    let sx = min(sw - 1, Int((Float(x) + 0.5) * Float(sw) / Float(workWidth)))
                    let o = (srcRow + sx) * 3
                    let r = logf(1.0 + 5.0 * max(0, min(6.0, src[o]))) / logDenom
                    let g = logf(1.0 + 5.0 * max(0, min(6.0, src[o + 1]))) / logDenom
                    let b = logf(1.0 + 5.0 * max(0, min(6.0, src[o + 2]))) / logDenom
                    dstPtr[dstRow + x] = 0.299 * r + 0.587 * g + 0.114 * b
                }
            }
        }

        guard let input = try? MLDictionaryFeatureProvider(dictionary: ["image": imgArr]),
              let output = try? model.prediction(from: input),
              let kptsArr = output.featureValue(for: "keypoints")?.multiArrayValue,
              let descArr = output.featureValue(for: "descriptors")?.multiArrayValue else {
            return nil
        }

        var kpts = [Float](repeating: 0, count: numKeypoints * 2)
        guard let normKpts = try? MLMultiArray(shape: [1, NSNumber(value: numKeypoints), 2], dataType: .float32) else {
            return nil
        }

        let halfW = Float(workWidth) * 0.5
        let halfH = Float(workHeight) * 0.5
        let scale = max(halfW, halfH)
        let normPtr = normKpts.dataPointer.assumingMemoryBound(to: Float.self)

        for k in 0..<numKeypoints {
            let x = kptsArr[[0, k, 0] as [NSNumber]].floatValue
            let y = kptsArr[[0, k, 1] as [NSNumber]].floatValue
            kpts[k * 2] = x
            kpts[k * 2 + 1] = y
            normPtr[k * 2] = (x - halfW) / scale
            normPtr[k * 2 + 1] = (y - halfH) / scale
        }

        // Copy descriptors into contiguous Float32 (1, 512, 256)
        guard let descF32 = try? MLMultiArray(shape: [1, NSNumber(value: numKeypoints), 256], dataType: .float32) else {
            return nil
        }
        let dOut = descF32.dataPointer.assumingMemoryBound(to: Float.self)
        if descArr.dataType == .float32 {
            let dIn = descArr.dataPointer.assumingMemoryBound(to: Float.self)
            dOut.initialize(from: dIn, count: numKeypoints * 256)
        } else {
            for k in 0..<numKeypoints {
                for c in 0..<256 {
                    dOut[k * 256 + c] = descArr[[0, k, c] as [NSNumber]].floatValue
                }
            }
        }

        return ExtractedFeatures(keypoints: kpts, normKeypoints: normKpts, descriptors: descF32)
    }

    private static func matchLightGlue(
        model: MLModel,
        f0: ExtractedFeatures,
        f1: ExtractedFeatures,
        minScore: Float
    ) -> [(Int, Int)]? {
        guard let input = try? MLDictionaryFeatureProvider(dictionary: [
            "kpts0": f0.normKeypoints,
            "kpts1": f1.normKeypoints,
            "desc0": f0.descriptors,
            "desc1": f1.descriptors
        ]),
        let output = try? model.prediction(from: input),
        let scoresArr = output.featureValue(for: "scores")?.multiArrayValue else {
            return nil
        }

        let K = numKeypoints
        let logThresh = logf(minScore)

        // Read score matrix into flat Float array for fast mutual-nearest-neighbor extraction
        var mat = [Float](repeating: -100, count: K * K)
        if scoresArr.dataType == .float32 && scoresArr.count >= K * K {
            let p = scoresArr.dataPointer.assumingMemoryBound(to: Float.self)
            mat.withUnsafeMutableBufferPointer { dst in
                dst.baseAddress?.initialize(from: p, count: K * K)
            }
        } else {
            for r in 0..<K {
                for c in 0..<K {
                    mat[r * K + c] = scoresArr[[0, r, c] as [NSNumber]].floatValue
                }
            }
        }

        var bestColForRow = [Int](repeating: -1, count: K)
        var bestScoreForRow = [Float](repeating: -100, count: K)
        for r in 0..<K {
            var bestC = -1
            var bestV: Float = -100
            let rowOff = r * K
            for c in 0..<K {
                let v = mat[rowOff + c]
                if v > bestV {
                    bestV = v
                    bestC = c
                }
            }
            bestColForRow[r] = bestC
            bestScoreForRow[r] = bestV
        }

        var bestRowForCol = [Int](repeating: -1, count: K)
        for c in 0..<K {
            var bestR = -1
            var bestV: Float = -100
            for r in 0..<K {
                let v = mat[r * K + c]
                if v > bestV {
                    bestV = v
                    bestR = r
                }
            }
            bestRowForCol[c] = bestR
        }

        var result: [(Int, Int)] = []
        for r in 0..<K {
            let c = bestColForRow[r]
            if c >= 0 && bestRowForCol[c] == r && bestScoreForRow[r] >= logThresh {
                result.append((r, c))
            }
        }
        return result
    }
}
