import Foundation
import UIKit

/// Stores and reloads full Linear Display P3 EDR capture sequences (Float16 + LZFSE compressed)
/// alongside exact gyro poses & FOVs so the user can re-stitch and compare all 3 engines anytime
/// without re-capturing!
enum RawSessionStore {
    static var rootDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("RawSessions", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func sessionDirectory(id: String) -> URL {
        rootDirectory.appendingPathComponent(id, isDirectory: true)
    }

    static func thumbnailURL(for sessionID: String) -> URL {
        sessionDirectory(id: sessionID).appendingPathComponent("thumb.jpg")
    }

    /// Saves a captured sequence as compressed IEEE-754 Float16 linear EDR files + JSON manifest.
    @discardableResult
    static func saveSession(
        shots: [CapturedShot],
        captureMode: CaptureMode,
        hdrMode: HDRMode,
        resolution: OutputResolution
    ) -> RawCaptureSession? {
        guard !shots.isEmpty else { return nil }
        let fm = FileManager.default
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        let id = "Raw_\(formatter.string(from: Date()))_\(shots.count)f"
        let dir = sessionDirectory(id: id)

        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            return nil
        }

        var frameMetas: [RawFrameMeta] = []
        var totalBytes: Int64 = 0

        for (idx, shot) in shots.enumerated() {
            let fname = String(format: "frame_%02d.edr16", idx)
            let fURL = dir.appendingPathComponent(fname)

            // Convert Float32 RGB -> Float16 RGB (preserves full >1.0 EDR up to 65504.0 at half size!)
            let rgb = shot.hdrBuffer.rgb
            var f16 = [Float16](repeating: 0, count: rgb.count)
            for i in 0..<rgb.count {
                f16[i] = Float16(rgb[i])
            }

            let rawData = f16.withUnsafeBytes { Data($0) }
            let compressed: Data
            if let comp = try? (rawData as NSData).compressed(using: .lzfse) as Data {
                compressed = comp
            } else {
                compressed = rawData
            }

            do {
                try compressed.write(to: fURL, options: .atomic)
                totalBytes += Int64(compressed.count)
            } catch {
                continue
            }

            frameMetas.append(RawFrameMeta(
                index: idx,
                targetID: shot.targetID,
                width: shot.hdrBuffer.width,
                height: shot.hdrBuffer.height,
                isEDR: shot.hdrBuffer.isEDR,
                basis: shot.basis,
                hFovRad: shot.hFovRad,
                vFovRad: shot.vFovRad,
                timestamp: shot.timestamp,
                filename: fname
            ))
        }

        guard !frameMetas.isEmpty else {
            try? fm.removeItem(at: dir)
            return nil
        }

        // Save quick preview thumbnail from first shot
        if let preview = HDRProcessor.quickPreviewUIImage(from: shots[0].hdrBuffer, maxDim: 480),
           let jpg = preview.jpegData(compressionQuality: 0.82) {
            try? jpg.write(to: dir.appendingPathComponent("thumb.jpg"), options: .atomic)
            totalBytes += Int64(jpg.count)
        }

        let session = RawCaptureSession(
            id: id,
            createdAt: Date(),
            captureMode: captureMode.rawValue,
            hdrMode: hdrMode.rawValue,
            defaultResolution: resolution.rawValue,
            frames: frameMetas,
            totalBytes: totalBytes
        )

        let manifestURL = dir.appendingPathComponent("manifest.json")
        if let json = try? JSONEncoder().encode(session) {
            try? json.write(to: manifestURL, options: .atomic)
        }

        return session
    }

    static func listSessions() -> [RawCaptureSession] {
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(
            at: rootDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        var sessions: [RawCaptureSession] = []
        for dir in dirs {
            let manifestURL = dir.appendingPathComponent("manifest.json")
            if let data = try? Data(contentsOf: manifestURL),
               let session = try? JSONDecoder().decode(RawCaptureSession.self, from: data) {
                sessions.append(session)
            }
        }
        return sessions.sorted { $0.createdAt > $1.createdAt }
    }

    /// Reconstructs `[CapturedShot]` (full Float32 linear Display P3 HDRBuffers + poses) from a saved RawCaptureSession.
    static func loadShots(from session: RawCaptureSession) -> [CapturedShot] {
        let dir = sessionDirectory(id: session.id)
        var out: [CapturedShot] = []

        for meta in session.frames.sorted(by: { $0.index < $1.index }) {
            let fURL = dir.appendingPathComponent(meta.filename)
            guard let diskData = try? Data(contentsOf: fURL) else { continue }

            let expectedFloats = meta.width * meta.height * 3
            let expectedBytes = expectedFloats * MemoryLayout<Float16>.size

            let rawData: Data
            if diskData.count == expectedBytes {
                rawData = diskData
            } else if let decomp = try? (diskData as NSData).decompressed(using: .lzfse) as Data,
                      decomp.count == expectedBytes {
                rawData = decomp
            } else {
                continue
            }

            var rgb = [Float](repeating: 0, count: expectedFloats)
            rawData.withUnsafeBytes { ptr in
                let f16Ptr = ptr.bindMemory(to: Float16.self)
                for i in 0..<expectedFloats {
                    rgb[i] = Float(f16Ptr[i])
                }
            }

            let buffer = HDRBuffer(width: meta.width, height: meta.height, rgb: rgb, isEDR: meta.isEDR)
            out.append(CapturedShot(
                targetID: meta.targetID,
                hdrBuffer: buffer,
                basis: meta.basis,
                hFovRad: meta.hFovRad,
                vFovRad: meta.vFovRad,
                isHDR: meta.isEDR,
                timestamp: meta.timestamp
            ))
        }
        return out
    }

    static func deleteSession(_ session: RawCaptureSession) {
        try? FileManager.default.removeItem(at: sessionDirectory(id: session.id))
    }

    static func clearAllSessions() {
        let fm = FileManager.default
        if let dirs = try? fm.contentsOfDirectory(at: rootDirectory, includingPropertiesForKeys: nil) {
            for d in dirs { try? fm.removeItem(at: d) }
        }
    }

    static func totalStorageBytes() -> Int64 {
        listSessions().reduce(0) { $0 + $1.totalBytes }
    }
}
