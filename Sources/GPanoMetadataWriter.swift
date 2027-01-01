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
                        return patchContainerLengths(out, delta: out.count - jpegData.count)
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
        return patchContainerLengths(out, delta: out.count - jpegData.count)
    }


    /// v15.7.0: Growing the primary JPEG (GPano XMP) invalidates the MPF primary-length
    /// and GContainer Primary Item:Length that locate the appended ISO gain map.
    /// Patch both by the exact byte delta so Photos/Google find the gain map.
    static func patchContainerLengths(_ data: Data, delta: Int) -> Data {
        guard delta != 0 else { return data }
        var out = [UInt8](data)
        // Patch GContainer Item:Length (largest value = primary) inside XMP text region
        if let text = String(bytes: out.prefix(min(out.count, 65536)), encoding: .isoLatin1),
           let regex = try? NSRegularExpression(pattern: #"Item:Length="(\d+)""#) {
            let ns = text as NSString
            var best: (range: NSRange, value: Int)? = nil
            for m in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                let r = m.range(at: 1); let v = Int(ns.substring(with: r)) ?? 0
                if best == nil || v > best!.value { best = (r, v) }
            }
            if let b = best {
                let newStr = String(b.value + delta)
                let oldStr = ns.substring(with: b.range)
                if newStr.count == oldStr.count {
                    for (i, ch) in newStr.utf8.enumerated() { out[b.range.location + i] = ch }
                }
            }
        }
        // Patch MPF MPEntry[0] length (big/little endian per TIFF header)
        var pos = 2
        while pos + 4 <= out.count, out[pos] == 0xFF {
            let marker = out[pos + 1]
            if marker == 0xDA || marker == 0xD9 { break }
            if marker == 0x01 || (0xD0...0xD7).contains(marker) { pos += 2; continue }
            let segLen = (Int(out[pos + 2]) << 8) | Int(out[pos + 3])
            guard segLen >= 2, pos + 2 + segLen <= out.count else { break }
            if marker == 0xE2, segLen > 10, out[pos+4] == 0x4D, out[pos+5] == 0x50, out[pos+6] == 0x46, out[pos+7] == 0x00 {
                let base = pos + 8 // TIFF header start (MPF offset base)
                let bigEndian = out[base] == 0x4D
                func u16(_ o: Int) -> Int { bigEndian ? (Int(out[o]) << 8) | Int(out[o+1]) : Int(out[o]) | (Int(out[o+1]) << 8) }
                func u32(_ o: Int) -> Int { bigEndian ? (Int(out[o]) << 24) | (Int(out[o+1]) << 16) | (Int(out[o+2]) << 8) | Int(out[o+3]) : Int(out[o]) | (Int(out[o+1]) << 8) | (Int(out[o+2]) << 16) | (Int(out[o+3]) << 24) }
                let ifdOff = u32(base + 4)
                let ifd = base + ifdOff
                if ifd + 2 <= out.count {
                    let n = u16(ifd)
                    for i in 0..<n {
                        let e = ifd + 2 + i * 12
                        guard e + 12 <= out.count else { break }
                        if u16(e) == 0xB002 { // MPEntry array
                            let arrOff = u32(e + 8)
                            let arr = base + arrOff
                            if arr + 16 <= out.count {
                                let lenPos = arr + 4 // entry0: attributes(4) length(4) offset(4)
                                let newLen = u32(lenPos) + delta
                                if bigEndian {
                                    out[lenPos] = UInt8((newLen >> 24) & 0xFF); out[lenPos+1] = UInt8((newLen >> 16) & 0xFF)
                                    out[lenPos+2] = UInt8((newLen >> 8) & 0xFF); out[lenPos+3] = UInt8(newLen & 0xFF)
                                } else {
                                    out[lenPos] = UInt8(newLen & 0xFF); out[lenPos+1] = UInt8((newLen >> 8) & 0xFF)
                                    out[lenPos+2] = UInt8((newLen >> 16) & 0xFF); out[lenPos+3] = UInt8((newLen >> 24) & 0xFF)
                                }
                            }
                        }
                    }
                }
                break
            }
            pos += 2 + segLen
        }
        return Data(out)
    }

    /// Verifies MPF gain-map entry points at a real JPEG SOI and primary length matches it.
    static func gainMapContainerStatus(_ data: Data) -> String {
        let b = [UInt8](data)
        var pos = 2
        while pos + 4 <= b.count, b[pos] == 0xFF {
            let marker = b[pos + 1]
            if marker == 0xDA || marker == 0xD9 { break }
            if marker == 0x01 || (0xD0...0xD7).contains(marker) { pos += 2; continue }
            let segLen = (Int(b[pos + 2]) << 8) | Int(b[pos + 3])
            guard segLen >= 2, pos + 2 + segLen <= b.count else { break }
            if marker == 0xE2, segLen > 10, b[pos+4] == 0x4D, b[pos+5] == 0x50, b[pos+6] == 0x46, b[pos+7] == 0x00 {
                let base = pos + 8
                let bigEndian = b[base] == 0x4D
                func u16(_ o: Int) -> Int { bigEndian ? (Int(b[o]) << 8) | Int(b[o+1]) : Int(b[o]) | (Int(b[o+1]) << 8) }
                func u32(_ o: Int) -> Int { bigEndian ? (Int(b[o]) << 24) | (Int(b[o+1]) << 16) | (Int(b[o+2]) << 8) | Int(b[o+3]) : Int(b[o]) | (Int(b[o+1]) << 8) | (Int(b[o+2]) << 16) | (Int(b[o+3]) << 24) }
                let ifd = base + u32(base + 4)
                guard ifd + 2 <= b.count else { return "gmMPF=badIFD" }
                for i in 0..<u16(ifd) {
                    let e = ifd + 2 + i * 12
                    guard e + 12 <= b.count else { break }
                    if u16(e) == 0xB002 {
                        let arr = base + u32(e + 8)
                        guard arr + 32 <= b.count else { return "gmMPF=badArr" }
                        let primLen = u32(arr + 4)
                        let gmLen = u32(arr + 16 + 4)
                        let gmOff = base + u32(arr + 16 + 8)
                        let soiOK = gmOff + 1 < b.count && b[gmOff] == 0xFF && b[gmOff + 1] == 0xD8
                        let lenOK = primLen == gmOff
                        return String(format: "gmMPF=%@ primLenOK=%@ gmKB=%d", soiOK ? "SOI-OK" : "SOI-BAD", lenOK ? "Y" : "N(\(primLen)vs\(gmOff))", gmLen / 1024)
                    }
                }
                return "gmMPF=noEntry"
            }
            pos += 2 + segLen
        }
        return "gmMPF=none"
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
            let maxW: CGFloat = 6144.0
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
