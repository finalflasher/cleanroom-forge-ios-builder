import Foundation
import UIKit
import Photos
import CoreImage
import CoreLocation
import ImageIO
import UniformTypeIdentifiers

enum GPanoMetadataWriter {
    /// Losslessly injects standard EXIF GPS coordinates into JPEG data (preserves Apple ISO HDR Gain Map intact).
    static func embedEXIFGPS(jpegData: Data, location: CLLocation?) -> Data {
        guard let loc = location,
              let src = CGImageSourceCreateWithData(jpegData as CFData, nil) else {
            return jpegData
        }
        let outData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(outData, UTType.jpeg.identifier as CFString, 1, nil) else {
            return jpegData
        }

        let lat = loc.coordinate.latitude
        let lon = loc.coordinate.longitude
        let alt = loc.altitude

        let timeFmt = DateFormatter()
        timeFmt.timeZone = TimeZone(abbreviation: "UTC")
        timeFmt.dateFormat = "HH:mm:ss.SS"

        let dateFmt = DateFormatter()
        dateFmt.timeZone = TimeZone(abbreviation: "UTC")
        dateFmt.dateFormat = "yyyy:MM:dd"

        let gpsDict: [CFString: Any] = [
            kCGImagePropertyGPSLatitude: abs(lat),
            kCGImagePropertyGPSLatitudeRef: lat >= 0 ? "N" : "S",
            kCGImagePropertyGPSLongitude: abs(lon),
            kCGImagePropertyGPSLongitudeRef: lon >= 0 ? "E" : "W",
            kCGImagePropertyGPSAltitude: abs(alt),
            kCGImagePropertyGPSAltitudeRef: alt >= 0 ? 0 : 1,
            kCGImagePropertyGPSTimeStamp: timeFmt.string(from: loc.timestamp),
            kCGImagePropertyGPSDateStamp: dateFmt.string(from: loc.timestamp)
        ]

        let metaProps: [CFString: Any] = [
            kCGImagePropertyGPSDictionary: gpsDict
        ]

        if CGImageDestinationCopyImageSource(dest, src, metaProps as CFDictionary, nil) {
            return outData as Data
        }
        return jpegData
    }

    static func embedGPanoXMP(
        jpegData: Data,
        width: Int,
        height: Int,
        headingDegrees: Double = 0.0,
        pitchDegrees: Double = 0.0,
        rollDegrees: Double = 0.0,
        engineName: String = "SphereHDR iOS",
        location: CLLocation? = nil
    ) -> Data {
        // GPS is already embedded inside CoreImage jpegRepresentation so Apple's ISO HDR Gain Map is 100% preserved!
        let gpsTagged = jpegData
        guard gpsTagged.count > 4, gpsTagged[0] == 0xFF, gpsTagged[1] == 0xD8 else {
            return gpsTagged
        }

        let normHeading = ((headingDegrees.truncatingRemainder(dividingBy: 360.0)) + 360.0).truncatingRemainder(dividingBy: 360.0)
        let xmpXML = """
        <?xpacket begin="\u{FEFF}" id="W5M0MpCehiHzreSzNTczkc9d"?>
        <x:xmpmeta xmlns:x="adobe:ns:meta/">
          <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
            <rdf:Description rdf:about=""
              xmlns:GPano="http://ns.google.com/photos/1.0/panorama/"
              GPano:UsePanoramaViewer="True"
              GPano:ProjectionType="equirectangular"
              GPano:CaptureSoftware="SphereHDR iOS 11.0"
              GPano:StitchingSoftware="SphereHDR \(engineName)"
              GPano:FullPanoWidthPixels="\(width)"
              GPano:FullPanoHeightPixels="\(height)"
              GPano:CroppedAreaImageWidthPixels="\(width)"
              GPano:CroppedAreaImageHeightPixels="\(height)"
              GPano:CroppedAreaLeftPixels="0"
              GPano:CroppedAreaTopPixels="0"
              GPano:PoseHeadingDegrees="\(String(format: "%.1f", normHeading))"
              GPano:PosePitchDegrees="\(String(format: "%.1f", pitchDegrees))"
              GPano:PoseRollDegrees="\(String(format: "%.1f", rollDegrees))"
              GPano:InitialViewHeadingDegrees="0.0"
              GPano:InitialViewPitchDegrees="0.0"/>
          </rdf:RDF>
        </x:xmpmeta>
        <?xpacket end="w"?>
        """

        guard let header = "http://ns.adobe.com/xap/1.0/\0".data(using: .utf8),
              let body = xmpXML.data(using: .utf8) else {
            return gpsTagged
        }

        let payload = header + body
        let segmentLength = payload.count + 2
        guard segmentLength <= 65535 else { return gpsTagged }

        var app1 = Data()
        app1.append(0xFF)
        app1.append(0xE1)
        app1.append(UInt8((segmentLength >> 8) & 0xFF))
        app1.append(UInt8(segmentLength & 0xFF))
        app1.append(payload)

        var output = Data(capacity: gpsTagged.count + app1.count)
        output.append(gpsTagged.prefix(2))
        output.append(app1)
        output.append(gpsTagged.dropFirst(2))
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

    static func saveToPhotosLibrary(jpegData: Data, location: CLLocation? = nil) async -> Bool {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { return false }

        return await withCheckedContinuation { cont in
            PHPhotoLibrary.shared().performChanges({
                let req = PHAssetCreationRequest.forAsset()
                req.addResource(with: .photo, data: jpegData, options: nil)
                if let loc = location {
                    req.location = loc
                }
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

        let knownTags = Set(["AutoStitch", "SuperPoint", "DISK", "VisionEDR", "OpenCV", "Neural", "Hybrid", "Level", "TinyPlanet"])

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
                var tag: String? = nil
                if parts.count >= 5 {
                    let candidate = String(parts[3])
                    if knownTags.contains(candidate) {
                        tag = candidate
                    }
                }
                return SavedSphereItem(id: url.lastPathComponent, url: url, createdAt: date, width: w, height: h, engineTag: tag)
            }
            .sorted { $0.createdAt > $1.createdAt }
    }
}
