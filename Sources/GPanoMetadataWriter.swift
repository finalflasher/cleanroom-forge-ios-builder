import Foundation
import UIKit
import Photos
import CoreImage

enum GPanoMetadataWriter {
    /// Injects Google PhotoSphere GPano XMP metadata into a JPEG Data blob (right after SOI 0xFF 0xD8)
    /// while keeping Apple's trailing ISO HDR Gain Map MPF segment 100% intact!
    static func embedGPanoXMP(
        jpegData: Data,
        width: Int,
        height: Int,
        headingDegrees: Double = 0.0,
        engineName: String = "SphereHDR iOS"
    ) -> Data {
        guard jpegData.count > 4, jpegData[0] == 0xFF, jpegData[1] == 0xD8 else {
            return jpegData
        }

        let xmpXML = """
        <?xpacket begin="\u{FEFF}" id="W5M0MpCehiHzreSzNTczkc9d"?>
        <x:xmpmeta xmlns:x="adobe:ns:meta/">
          <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
            <rdf:Description rdf:about=""
              xmlns:GPano="http://ns.google.com/photos/1.0/panorama/"
              GPano:UsePanoramaViewer="True"
              GPano:ProjectionType="equirectangular"
              GPano:CaptureSoftware="SphereHDR iOS 5.0"
              GPano:StitchingSoftware="SphereHDR \(engineName)"
              GPano:FullPanoWidthPixels="\(width)"
              GPano:FullPanoHeightPixels="\(height)"
              GPano:CroppedAreaImageWidthPixels="\(width)"
              GPano:CroppedAreaImageHeightPixels="\(height)"
              GPano:CroppedAreaLeftPixels="0"
              GPano:CroppedAreaTopPixels="0"
              GPano:PoseHeadingDegrees="\(String(format: "%.1f", headingDegrees))"
              GPano:InitialViewHeadingDegrees="0.0"
              GPano:InitialViewPitchDegrees="0.0"/>
          </rdf:RDF>
        </x:xmpmeta>
        <?xpacket end="w"?>
        """

        guard let header = "http://ns.adobe.com/xap/1.0/\0".data(using: .utf8),
              let body = xmpXML.data(using: .utf8) else {
            return jpegData
        }

        let payload = header + body
        let segmentLength = payload.count + 2
        guard segmentLength <= 65535 else { return jpegData }

        var app1 = Data()
        app1.append(0xFF)
        app1.append(0xE1)
        app1.append(UInt8((segmentLength >> 8) & 0xFF))
        app1.append(UInt8(segmentLength & 0xFF))
        app1.append(payload)

        var output = Data(capacity: jpegData.count + app1.count)
        output.append(jpegData.prefix(2)) // SOI
        output.append(app1)
        output.append(jpegData.dropFirst(2))
        return output
    }

    static var spheresDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("PhotoSpheres", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func saveLocally(jpegData: Data, width: Int, height: Int, engineTag: String? = nil) -> SavedSphereItem? {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        let tagPart = engineTag.map { "_\($0)" } ?? ""
        let filename = "SphereHDR_\(formatter.string(from: Date()))\(tagPart)_\(width)x\(height).jpg"
        let url = spheresDirectory.appendingPathComponent(filename)

        do {
            try jpegData.write(to: url, options: .atomic)
            return SavedSphereItem(id: filename, url: url, createdAt: Date(), width: width, height: height, engineTag: engineTag)
        } catch {
            return nil
        }
    }

    static func loadEDRUIImage(from url: URL) -> UIImage? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        if let ci = CIImage(data: data, options: [.expandToHDR: true]),
           let cg = HDRProcessor.ciContext.createCGImage(ci, from: ci.extent, format: .RGB10, colorSpace: HDRProcessor.hlg2100) {
            return UIImage(cgImage: cg)
        }
        return UIImage(data: data)
    }

    static func saveToPhotosLibrary(jpegData: Data) async -> Bool {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { return false }

        return await withCheckedContinuation { cont in
            PHPhotoLibrary.shared().performChanges({
                let req = PHAssetCreationRequest.forAsset()
                req.addResource(with: .photo, data: jpegData, options: nil)
            }) { success, _ in
                cont.resume(returning: success)
            }
        }
    }

    static func listSavedSpheres() -> [SavedSphereItem] {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: spheresDirectory,
            includingPropertiesForKeys: [.creationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        return urls
            .filter { $0.pathExtension.lowercased() == "jpg" }
            .compactMap { url -> SavedSphereItem? in
                let values = try? url.resourceValues(forKeys: [.creationDateKey])
                let date = values?.creationDate ?? Date()
                let parts = url.deletingPathExtension().lastPathComponent.split(separator: "_")
                var w = 4096, h = 2048
                if let dim = parts.last, dim.contains("x") {
                    let wh = dim.split(separator: "x")
                    if wh.count == 2, let pw = Int(wh[0]), let ph = Int(wh[1]) {
                        w = pw; h = ph
                    }
                }
                // Parse optional engine tag: SphereHDR_YYYYMMDD_HHMMSS_OpenCV_4096x2048
                var tag: String? = nil
                if parts.count >= 5 {
                    let candidate = String(parts[3])
                    if ["OpenCV", "Neural", "Hybrid"].contains(candidate) {
                        tag = candidate
                    }
                }
                return SavedSphereItem(id: url.lastPathComponent, url: url, createdAt: date, width: w, height: h, engineTag: tag)
            }
            .sorted { $0.createdAt > $1.createdAt }
    }
}
