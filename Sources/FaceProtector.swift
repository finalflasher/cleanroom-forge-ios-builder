import Foundation
import CoreImage
import Vision

/// Uses Apple's built-in Vision face detector to softly preserve natural skin texture over heavy AI upscaling.
final class FaceProtector {
    private let ciContext: CIContext

    init(ciContext: CIContext) {
        self.ciContext = ciContext
    }

    func protectFaces(enhanced: CIImage, naturalReference: CIImage) -> CIImage {
        let extent = enhanced.extent
        guard extent.width > 0, extent.height > 0 else { return enhanced }

        let maxDim = max(extent.width, extent.height)
        let proxyScale = min(1.0, 512.0 / max(1.0, maxDim))
        let detectImg: CIImage = proxyScale < 0.98
            ? naturalReference.transformed(by: CGAffineTransform(scaleX: proxyScale, y: proxyScale))
            : naturalReference

        let faces: [VNFaceObservation] = autoreleasepool {
            let request = VNDetectFaceRectanglesRequest()
            let handler = VNImageRequestHandler(ciImage: detectImg, options: [:])
            try? handler.perform([request])
            return request.results ?? []
        }

        guard !faces.isEmpty else {
            return enhanced
        }

        // Build a soft feathered elliptical mask covering detected faces
        var maskImage = CIImage(color: .black).cropped(to: extent)
        for face in faces.prefix(6) {
            let box = face.boundingBox
            let cx = extent.minX + (box.midX * extent.width)
            let cy = extent.minY + (box.midY * extent.height)
            let radius = max(box.width * extent.width, box.height * extent.height) * 0.55

            if let grad = CIFilter(name: "CIRadialGradient") {
                grad.setValue(CIVector(x: cx, y: cy), forKey: "inputCenter")
                grad.setValue(radius * 0.45, forKey: "inputRadius0")
                grad.setValue(radius * 1.15, forKey: "inputRadius1")
                // 0.38 blend weight preserves natural skin pores without losing overall sharpness
                grad.setValue(CIColor(red: 0.16, green: 0.16, blue: 0.16, alpha: 1.0), forKey: "inputColor0")
                grad.setValue(CIColor(red: 0, green: 0, blue: 0, alpha: 1.0), forKey: "inputColor1")
                if let faceSpot = grad.outputImage?.cropped(to: extent) {
                    maskImage = faceSpot.composited(over: maskImage)
                }
            }
        }

        if let blend = CIFilter(name: "CIBlendWithMask") {
            blend.setValue(naturalReference, forKey: kCIInputImageKey)
            blend.setValue(enhanced, forKey: kCIInputBackgroundImageKey)
            blend.setValue(maskImage, forKey: kCIInputMaskImageKey)
            return blend.outputImage?.cropped(to: extent) ?? enhanced
        }
        return enhanced
    }
}
