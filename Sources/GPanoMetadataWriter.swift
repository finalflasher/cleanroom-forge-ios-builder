import Foundation
import UIKit
import Photos

enum GPanoMetadataWriter {
    /// Injects Google PhotoSphere GPano XMP metadata into a JPEG Data blob so Google Photos,
    /// Facebook, and 360° viewers recognize it natively as an interactive 360° PhotoSphere.
    static func embedGPanoXMP(jpegData: Data, width: Int, height: Int, headingDegrees: Double = 0.0) -> Data {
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
              GPano:CaptureSoftware="SphereHDR iOS"
              GPano:StitchingSoftware="SphereHDR iOS"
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
        output.append(jpegData.prefix(2)) // SOI (0xFF 0xD8)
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

    static func saveLocally(image: UIImage, headingDegrees: Double = 0.0) -> (SavedSphereItem, Data)? {
        guard let rawJPEG = image.jpegData(compressionQuality: 0.92),
              let cg = image.cgImage else { return nil }

        let xmpJPEG = embedGPanoXMP(jpegData: rawJPEG, width: cg.width, height: cg.height, headingDegrees: headingDegrees)
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        let filename = "SphereHDR_\(formatter.string(from: Date()))_\(cg.width)x\(cg.height).jpg"
        let url = spheresDirectory.appendingPathComponent(filename)

        do {
            try xmpJPEG.write(to: url, options: .atomic)
            let item = SavedSphereItem(
                id: filename,
                url: url,
                createdAt: Date(),
                width: cg.width,
                height: cg.height
            )
            return (item, xmpJPEG)
        } catch {
            return nil
        }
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
                // Parse WxH from filename if present
                let parts = url.deletingPathExtension().lastPathComponent.split(separator: "_")
                var w = 4096, h = 2048
                if let dim = parts.last, dim.contains("x") {
                    let wh = dim.split(separator: "x")
                    if wh.count == 2, let pw = Int(wh[0]), let ph = Int(wh[1]) {
                        w = pw; h = ph
                    }
                }
                return SavedSphereItem(id: url.lastPathComponent, url: url, createdAt: date, width: w, height: h)
            }
            .sorted { $0.createdAt > $1.createdAt }
    }
}
