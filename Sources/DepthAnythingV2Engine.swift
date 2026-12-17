import Foundation
import CoreML
import CoreVideo
import CoreImage
import UIKit

// MARK: - In-App Stitch Debug Logger (1-Tap Copy in Settings & Failure Pill)
final class StitchDebugLog {
    static let shared = StitchDebugLog()

    private let lock = NSLock()
    private var entries: [String] = []
    private var lastRunLog: String = "No stitch run recorded yet."

    private init() {}

    func beginRun(engine: StitchingEngine, frameCount: Int, width: Int, height: Int, density: SphereTargetDensity, depthAIActive: Bool) {
        lock.lock()
        entries.removeAll(keepingCapacity: true)
        let ts = ISO8601DateFormatter().string(from: Date())
        entries.append("=== SphereHDR Stitch Log (\(ts)) ===")
        entries.append("Engine: \(engine.title) | Frames: \(frameCount) | Target: \(width)×\(height) | Dots: \(density.title) | DepthAI: \(depthAIActive ? "ON" : "OFF")")
        lock.unlock()
    }

    func log(_ message: String) {
        lock.lock()
        entries.append(message)
        lock.unlock()
    }

    func finishRun(success: Bool, summary: String) {
        lock.lock()
        entries.append("Result: \(success ? "SUCCESS" : "FAILED") — \(summary)")
        lastRunLog = entries.joined(separator: "\n")
        lock.unlock()
    }

    var latestLog: String {
        lock.lock()
        defer { lock.unlock() }
        return lastRunLog
    }

    func copyToClipboard() {
        UIPasteboard.general.string = latestLog
    }
}

// MARK: - On-Demand CoreML Depth Anything V2 Small Downloader & Manager
final class DepthModelManager: NSObject, ObservableObject, URLSessionDownloadDelegate {
    static let shared = DepthModelManager()

    static let bundleDownloadURL = URL(
        string: "https://github.com/finalflasher/cleanroom-forge-ios-builder/releases/download/ai-models-v2/DepthAnythingV2_CoreML.zip"
    )!

    @Published var isInstalled: Bool = false
    @Published var isDownloading: Bool = false
    @Published var isCompiling: Bool = false
    @Published var downloadProgress: Double = 0
    @Published var statusMessage: String = "Not downloaded (~44 MB)"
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

    var depthCompiledURL: URL {
        modelsDirectory.appendingPathComponent("DepthAnythingV2SmallF16.mlmodelc", isDirectory: true)
    }

    func refreshInstalledState() {
        let ok = FileManager.default.fileExists(atPath: depthCompiledURL.path)
        DispatchQueue.main.async {
            self.isInstalled = ok
            if ok {
                self.statusMessage = "Installed · Active on Neural Engine"
            } else if !self.isDownloading && !self.isCompiling {
                self.statusMessage = "Not downloaded (~44 MB)"
            }
        }
    }

    func startDownload() {
        guard !isDownloading && !isCompiling else { return }
        DispatchQueue.main.async {
            self.errorMessage = nil
            self.isDownloading = true
            self.downloadProgress = 0
            self.statusMessage = "Downloading Depth AI (~44 MB)…"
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

    func deleteModel() {
        try? FileManager.default.removeItem(at: depthCompiledURL)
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
        let mbTotal = totalBytesExpectedToWrite > 0 ? Double(totalBytesExpectedToWrite) / (1024.0 * 1024.0) : 43.7
        DispatchQueue.main.async {
            self.downloadProgress = max(0, min(1, pct))
            self.statusMessage = String(format: "Downloading %.1f / %.1f MB…", mbDone, mbTotal)
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("depth_v2_\(UUID().uuidString)", isDirectory: true)
        let zipCopy = tempDir.appendingPathComponent("depth.zip")

        do {
            if let http = downloadTask.response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                throw NSError(domain: "DepthModelManager", code: http.statusCode, userInfo: [
                    NSLocalizedDescriptionKey: "Download failed (HTTP \(http.statusCode))."
                ])
            }
            try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
            try fm.moveItem(at: location, to: zipCopy)

            DispatchQueue.main.async {
                self.isDownloading = false
                self.isCompiling = true
                self.statusMessage = "Compiling for Apple Neural Engine…"
            }

            let extractDir = tempDir.appendingPathComponent("extracted", isDirectory: true)
            try MinimalZipExtractor.unzip(fileAt: zipCopy, to: extractDir)

            let pkgURL = extractDir.appendingPathComponent("DepthAnythingV2SmallF16.mlpackage")
            guard fm.fileExists(atPath: pkgURL.path) else {
                throw NSError(domain: "DepthModelManager", code: -2, userInfo: [
                    NSLocalizedDescriptionKey: "Archive missing DepthAnythingV2SmallF16.mlpackage."
                ])
            }

            try fm.createDirectory(at: modelsDirectory, withIntermediateDirectories: true)
            let compiledTemp = try MLModel.compileModel(at: pkgURL)
            if fm.fileExists(atPath: depthCompiledURL.path) {
                try fm.removeItem(at: depthCompiledURL)
            }
            try fm.moveItem(at: compiledTemp, to: depthCompiledURL)
            try? fm.removeItem(at: tempDir)

            DispatchQueue.main.async {
                self.isCompiling = false
                self.downloadProgress = 1.0
                self.errorMessage = nil
                self.isInstalled = true
                self.statusMessage = "Installed · Active on Neural Engine"
            }
        } catch {
            try? fm.removeItem(at: tempDir)
            DispatchQueue.main.async {
                self.isDownloading = false
                self.isCompiling = false
                self.downloadProgress = 0
                self.errorMessage = error.localizedDescription
                self.statusMessage = "Install failed"
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let err = error else { return }
        if (err as NSError).code == NSURLErrorCancelled { return }
        DispatchQueue.main.async {
            self.isDownloading = false
            self.isCompiling = false
            self.errorMessage = err.localizedDescription
            self.statusMessage = "Download failed"
        }
    }
}

// MARK: - On-Device Depth Anything V2 CoreML Runner
enum DepthAnythingV2Runner {
    static var isReady: Bool {
        FileManager.default.fileExists(atPath: DepthModelManager.shared.depthCompiledURL.path)
    }

    /// Computes normalized UInt8 depth maps (255 = closest foreground, 0 = farthest background) for each shot.
    static func computeDepthMaps(
        rgbaFrames: [Data],
        widths: [Int],
        heights: [Int],
        outDepthWidth: Int = 256,
        outDepthHeight: Int = 192
    ) -> [Data]? {
        let modelURL = DepthModelManager.shared.depthCompiledURL
        guard FileManager.default.fileExists(atPath: modelURL.path) else { return nil }

        let cfg = MLModelConfiguration()
        cfg.computeUnits = .all
        guard let model = try? MLModel(contentsOf: modelURL, configuration: cfg) else {
            StitchDebugLog.shared.log("DepthAI: Failed to load compiled MLModel")
            return nil
        }

        // Dynamically read expected input size from Apple's CoreML model description
        let inputDesc = model.modelDescription.inputDescriptionsByName["image"]
        let inW = inputDesc?.imageConstraint?.pixelsWide ?? 518
        let inH = inputDesc?.imageConstraint?.pixelsHigh ?? 392
        StitchDebugLog.shared.log("DepthAI: Loaded DepthAnythingV2SmallF16 (input \(inW)×\(inH))")

        var results: [Data] = []
        results.reserveCapacity(rgbaFrames.count)

        for idx in 0..<rgbaFrames.count {
            autoreleasepool {
                guard let pb = makeRGBAPixelBuffer(from: rgbaFrames[idx], srcW: widths[idx], srcH: heights[idx], dstW: inW, dstH: inH),
                      let provider = try? MLDictionaryFeatureProvider(dictionary: ["image": MLFeatureValue(pixelBuffer: pb)]),
                      let out = try? model.prediction(from: provider),
                      let depthFeature = out.featureValue(for: "depth"),
                      let map = extractNormalizedDepthU8(from: depthFeature, dstW: outDepthWidth, dstH: outDepthHeight) else {
                    results.append(Data(repeating: 128, count: outDepthWidth * outDepthHeight))
                    return
                }
                results.append(map)
            }
        }
        StitchDebugLog.shared.log("DepthAI: Generated \(results.count) depth maps (\(outDepthWidth)×\(outDepthHeight))")
        return results
    }

    private static func makeRGBAPixelBuffer(from rgba: Data, srcW: Int, srcH: Int, dstW: Int, dstH: Int) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true
        ]
        guard CVPixelBufferCreate(kCFAllocatorDefault, dstW, dstH, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb) == kCVReturnSuccess,
              let pixelBuffer = pb else {
            return nil
        }

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }

        guard let dstBase = CVPixelBufferGetBaseAddress(pixelBuffer)?.assumingMemoryBound(to: UInt8.self) else {
            return nil
        }
        let dstRowBytes = CVPixelBufferGetBytesPerRow(pixelBuffer)

        rgba.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Void in
            guard let src = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            let scaleX = Float(srcW) / Float(dstW)
            let scaleY = Float(srcH) / Float(dstH)
            for y in 0..<dstH {
                let sy = min(srcH - 1, Int(Float(y) * scaleY))
                let srcRow = sy * srcW * 4
                let dstRow = y * dstRowBytes
                for x in 0..<dstW {
                    let sx = min(srcW - 1, Int(Float(x) * scaleX))
                    let si = srcRow + sx * 4
                    let di = dstRow + x * 4
                    // Convert RGBA -> BGRA
                    dstBase[di + 0] = src[si + 2]
                    dstBase[di + 1] = src[si + 1]
                    dstBase[di + 2] = src[si + 0]
                    dstBase[di + 3] = 255
                }
            }
        }
        return pixelBuffer
    }

    private static func extractNormalizedDepthU8(from feature: MLFeatureValue, dstW: Int, dstH: Int) -> Data? {
        if let pb = feature.imageBufferValue {
            CVPixelBufferLockBaseAddress(pb, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
            let w = CVPixelBufferGetWidth(pb)
            let h = CVPixelBufferGetHeight(pb)
            let fmt = CVPixelBufferGetPixelFormatType(pb)
            let bpr = CVPixelBufferGetBytesPerRow(pb)
            guard w > 0, h > 0, let base = CVPixelBufferGetBaseAddress(pb) else { return nil }

            var floats = [Float](repeating: 0, count: dstW * dstH)
            let sxScale = Float(w) / Float(dstW)
            let syScale = Float(h) / Float(dstH)

            var minV: Float = .greatestFiniteMagnitude
            var maxV: Float = -.greatestFiniteMagnitude

            if fmt == kCVPixelFormatType_OneComponent16Half {
                let ptr = base.assumingMemoryBound(to: UInt16.self)
                let stride = bpr / 2
                for y in 0..<dstH {
                    let sy = min(h - 1, Int(Float(y) * syScale))
                    for x in 0..<dstW {
                        let sx = min(w - 1, Int(Float(x) * sxScale))
                        let val = Float(Float16(bitPattern: ptr[sy * stride + sx]))
                        let v = val.isFinite ? val : 0
                        floats[y * dstW + x] = v
                        if v < minV { minV = v }
                        if v > maxV { maxV = v }
                    }
                }
            } else if fmt == kCVPixelFormatType_OneComponent32Float {
                let ptr = base.assumingMemoryBound(to: Float.self)
                let stride = bpr / 4
                for y in 0..<dstH {
                    let sy = min(h - 1, Int(Float(y) * syScale))
                    for x in 0..<dstW {
                        let sx = min(w - 1, Int(Float(x) * sxScale))
                        let val = ptr[sy * stride + sx]
                        let v = val.isFinite ? val : 0
                        floats[y * dstW + x] = v
                        if v < minV { minV = v }
                        if v > maxV { maxV = v }
                    }
                }
            } else if fmt == kCVPixelFormatType_OneComponent8 {
                let ptr = base.assumingMemoryBound(to: UInt8.self)
                for y in 0..<dstH {
                    let sy = min(h - 1, Int(Float(y) * syScale))
                    for x in 0..<dstW {
                        let sx = min(w - 1, Int(Float(x) * sxScale))
                        let v = Float(ptr[sy * bpr + sx])
                        floats[y * dstW + x] = v
                        if v < minV { minV = v }
                        if v > maxV { maxV = v }
                    }
                }
            } else {
                return nil
            }

            let span = max(1e-5, maxV - minV)
            var out = Data(count: dstW * dstH)
            out.withUnsafeMutableBytes { raw in
                guard let dst = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                for i in 0..<(dstW * dstH) {
                    let norm = max(0, min(1, (floats[i] - minV) / span))
                    dst[i] = UInt8(norm * 255.0)
                }
            }
            return out
        }
        return nil
    }
}
