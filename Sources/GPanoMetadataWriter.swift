import Foundation
import UIKit
import Photos
import CoreImage
import CoreLocation
import ImageIO
import UniformTypeIdentifiers

enum GPanoMetadataWriter {
    /// Injects Google PhotoSphere GPano 360° XMP metadata WITHOUT breaking Apple's iOS 18 ISO HDR Gain Map!
    /// Merges GPano directly into CoreImage's existing APP1 XMP packet (preserving hdrgm + GContainer + MPF offsets).
    static func embedGPanoXMP(
        jpegData: Data,
        width: Int,
        height: Int,
        headingDegrees: Double = 0.0,
        pitchDegrees: Double = 0.0,
        rollDegrees: Double = 0.0,
        engineName: String = "Orbis EDR",
        location: CLLocation? = nil
    ) -> Data {
        guard jpegData.count > 4, jpegData[0] == 0xFF, jpegData[1] == 0xD8 else {
            return jpegData
        }

        let normHeading = ((headingDegrees.truncatingRemainder(dividingBy: 360.0)) + 360.0).truncatingRemainder(dividingBy: 360.0)
        let gpanoDescription = """
            <rdf:Description rdf:about=""
              xmlns:GPano="http://ns.google.com/photos/1.0/panorama/"
              GPano:UsePanoramaViewer="True"
              GPano:ProjectionType="equirectangular"
              GPano:CaptureSoftware="Orbis iOS 13.0"
              GPano:StitchingSoftware="Orbis \(engineName)"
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
        """

        let xmpSig = Data("http://ns.adobe.com/xap/1.0/\0".utf8)
        let mpfSig = Data("MPF\0".utf8)

        // Walk JPEG APP segments before SOS (0xDA) to find existing CoreImage XMP and check MPF position
        var pos = 2
        var xmpSegStart: Int? = nil
        var xmpSegEnd: Int? = nil
        var mpfSegStart: Int? = nil
        var insertBeforePos: Int = 2

        while pos + 4 <= jpegData.count {
            guard jpegData[pos] == 0xFF else { break }
            let marker = jpegData[pos + 1]
            if marker == 0xDA || marker == 0xD9 { break } // Start of Scan or End of Image
            if marker == 0x01 || (marker >= 0xD0 && marker <= 0xD7) {
                pos += 2
                continue
            }
            let segLen = (Int(jpegData[pos + 2]) << 8) | Int(jpegData[pos + 3])
            guard segLen >= 2, pos + 2 + segLen <= jpegData.count else { break }
            let payloadStart = pos + 4
            let segEnd = pos + 2 + segLen

            if marker == 0xE0 || marker == 0xE1 {
                if marker == 0xE1,
                   segEnd - payloadStart >= xmpSig.count,
                   jpegData[payloadStart..<(payloadStart + xmpSig.count)] == xmpSig {
                    xmpSegStart = pos
                    xmpSegEnd = segEnd
                }
                insertBeforePos = segEnd
            } else if marker == 0xE2,
                      segEnd - payloadStart >= mpfSig.count,
                      jpegData[payloadStart..<(payloadStart + mpfSig.count)] == mpfSig {
                mpfSegStart = pos
                break
            } else if marker < 0xE0 || marker > 0xEF {
                break
            }
            pos = segEnd
        }

        // Case 1: Merge GPano directly into CoreImage's existing APP1 XMP packet (keeps Apple hdrgm + GContainer 100% intact!)
        if let xStart = xmpSegStart, let xEnd = xmpSegEnd {
            let xmlStart = xStart + 4 + xmpSig.count
            if let existingXML = String(data: jpegData[xmlStart..<xEnd], encoding: .utf8),
               let closeRange = existingXML.range(of: "</rdf:RDF>", options: .backwards) {
                var mergedXML = existingXML
                mergedXML.insert(contentsOf: "\n\(gpanoDescription)\n", at: closeRange.lowerBound)
                if let mergedBody = mergedXML.data(using: .utf8) {
                    let newPayload = xmpSig + mergedBody
                    let newSegLen = newPayload.count + 2
                    if newSegLen <= 65535 {
                        var out = Data(capacity: jpegData.count + gpanoDescription.utf8.count + 16)
                        out.append(jpegData[0..<xStart])
                        out.append(0xFF)
                        out.append(0xE1)
                        out.append(UInt8((newSegLen >> 8) & 0xFF))
                        out.append(UInt8(newSegLen & 0xFF))
                        out.append(newPayload)
                        out.append(jpegData[xEnd..<jpegData.count])
                        return out
                    }
                }
            }
        }

        // Case 2: No existing XMP packet (e.g. SDR mode) — insert clean standalone GPano APP1 right after EXIF & BEFORE MPF
        let standaloneXML = """
        <?xpacket begin="\u{FEFF}" id="W5M0MpCehiHzreSzNTczkc9d"?>
        <x:xmpmeta xmlns:x="adobe:ns:meta/">
          <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
        \(gpanoDescription)
          </rdf:RDF>
        </x:xmpmeta>
        <?xpacket end="w"?>
        """
        guard let body = standaloneXML.data(using: .utf8) else { return jpegData }
        let payload = xmpSig + body
        let segLen = payload.count + 2
        guard segLen <= 65535 else { return jpegData }

        var app1 = Data(capacity: segLen + 2)
        app1.append(0xFF)
        app1.append(0xE1)
        app1.append(UInt8((segLen >> 8) & 0xFF))
        app1.append(UInt8(segLen & 0xFF))
        app1.append(payload)

        // Ensure we always insert BEFORE APP2 MPF so relative MPF offsets never shift!
        let safeInsert = min(insertBeforePos, mpfSegStart ?? insertBeforePos)
        var out = Data(capacity: jpegData.count + app1.count)
        out.append(jpegData[0..<safeInsert])
        out.append(app1)
        out.append(jpegData[safeInsert..<jpegData.count])
        return out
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
        let tag = engineTag.map { "_\($0)" } ?? ""
        let filename = "Orbis_\(formatter.string(from: Date()))\(tag)_\(width)x\(height).jpg"
        let fileURL = spheresDirectory.appendingPathComponent(filename)
        do {
            try jpegData.write(to: fileURL, options: .atomic)
            return SavedSphereItem(
                id: filename,
                url: fileURL,
                createdAt: Date(),
                width: width,
                height: height,
                engineTag: engineTag
            )
        } catch {
            return nil
        }
    }

    static func listSavedSpheres() -> [SavedSphereItem] {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: spheresDirectory,
            includingPropertiesForKeys: [.creationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        return files
            .filter { $0.pathExtension.lowercased() == "jpg" || $0.pathExtension.lowercased() == "jpeg" }
            .compactMap { url -> SavedSphereItem? in
                let vals = try? url.resourceValues(forKeys: [.creationDateKey])
                let date = vals?.creationDate ?? Date()
                var imgW = 8192
                var imgH = 4096
                if let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                   let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
                   let pw = props[kCGImagePropertyPixelWidth] as? Int,
                   let ph = props[kCGImagePropertyPixelHeight] as? Int,
                   pw > 0, ph > 0 {
                    imgW = pw
                    imgH = ph
                }
                let stem = url.deletingPathExtension().lastPathComponent
                let parts = stem.split(separator: "_").map(String.init)
                let parsedTag: String? = (parts.count >= 5) ? parts[3] : nil
                return SavedSphereItem(
                    id: url.lastPathComponent,
                    url: url,
                    createdAt: date,
                    width: imgW,
                    height: imgH,
                    engineTag: parsedTag
                )
            }
            .sorted { $0.createdAt > $1.createdAt }
    }

    /// Loads a saved JPEG back with full Apple ISO HDR Gain Map expanded into 16-bit float extendedLinearDisplayP3 (capped 4K for lean Metal EDR)!
    static func loadEDRUIImage(from url: URL) -> UIImage? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        if let ci = CIImage(data: data, options: [.applyOrientationProperty: true, .expandToHDR: true]) {
            let maxW: CGFloat = 4096.0
            let scaledCI: CIImage
            if ci.extent.width > maxW {
                let s = maxW / ci.extent.width
                scaledCI = ci.transformed(by: CGAffineTransform(scaleX: s, y: s))
            } else {
                scaledCI = ci
            }
            let rect = scaledCI.extent.integral
            if let cg = HDRProcessor.ciContext.createCGImage(
                scaledCI,
                from: rect,
                format: .RGBAh,
                colorSpace: HDRProcessor.extendedLinearP3
            ) {
                return UIImage(cgImage: cg)
            }
        }
        return UIImage(data: data)
    }

    static func deleteSavedSphere(_ item: SavedSphereItem) {
        try? FileManager.default.removeItem(at: item.url)
    }

    static func saveToPhotosLibrary(jpegData: Data, location: CLLocation? = nil) async -> Bool {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { return false }

        return await withCheckedContinuation { cont in
            PHPhotoLibrary.shared().performChanges({
                let req = PHAssetCreationRequest.forAsset()
                let opts = PHAssetResourceCreationOptions()
                opts.uniformTypeIdentifier = UTType.jpeg.identifier
                req.addResource(with: .photo, data: jpegData, options: opts)
                if let loc = location {
                    req.location = loc
                }
            }) { success, _ in
                cont.resume(returning: success)
            }
        }
    }
}
