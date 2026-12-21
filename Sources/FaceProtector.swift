import Foundation
import CoreImage
import CoreML
import Vision

/// Hybrid Face AI:
/// - When GFPGAN Core ML is downloaded, runs real StyleGAN2 generative face restoration (512x512)
///   on every detected face to reconstruct crisp eyes, eyelashes, skin texture, nose & teeth.
/// - Otherwise falls back to subtle Apple Vision natural-skin protection without blurring eyes/hair.
final class FaceProtector {
    private let ciContext: CIContext
    private var gfpganModel: MLModel?
    private var gfpganInputName: String?
    private var gfpganDim: Int = 512
    private var reusableFacePB: CVPixelBuffer?

    var isGFPGANLoaded: Bool { gfpganModel != nil }

    init(ciContext: CIContext) {
        self.ciContext = ciContext
    }

    func loadGFPGANIfAvailable(compiledURL: URL?) {
        guard let url = compiledURL, FileManager.default.fileExists(atPath: url.path) else {
            gfpganModel = nil
            return
        }
        let cfg = MLModelConfiguration()
        cfg.computeUnits = .all
        guard let model = try? MLModel(contentsOf: url, configuration: cfg) else {
            DiagnosticsLogger.shared.log("ML", "Failed to load GFPGAN at \(url.lastPathComponent)")
            gfpganModel = nil
            return
        }
        if let (name, desc) = model.modelDescription.inputDescriptionsByName.first,
           let imgConstraint = desc.imageConstraint {
            gfpganModel = model
            gfpganInputName = name
            gfpganDim = max(256, min(512, imgConstraint.pixelsWide))
            DiagnosticsLogger.shared.log("ML", "Loaded GFPGAN Generative Face AI (\(name), \(gfpganDim)px)")
        } else {
            DiagnosticsLogger.shared.log("ML", "GFPGAN model input is not ImageType — skipping")
            gfpganModel = nil
        }
    }

    func protectOrRestoreFaces(
        enhanced: CIImage,
        naturalReference: CIImage,
        colorSpace: CGColorSpace
    ) -> (image: CIImage, facesTouched: Int, usedGFPGAN: Bool) {
        let extent = enhanced.extent
        guard extent.width > 0, extent.height > 0 else { return (enhanced, 0, false) }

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
            return (enhanced, 0, false)
        }

        // Path A: Real Generative GFPGAN Face Reconstruction!
        if let model = gfpganModel, let inputName = gfpganInputName {
            var working = enhanced
            var restoredCount = 0

            for face in faces.prefix(4) {
                let box = face.boundingBox
                let cx = extent.minX + box.midX * extent.width
                let cy = extent.minY + box.midY * extent.height
                let side = max(box.width * extent.width, box.height * extent.height) * 1.60
                let clampedSide = min(max(64, side), min(extent.width, extent.height))
                var cropX = cx - clampedSide * 0.5
                var cropY = cy - clampedSide * 0.5
                cropX = max(extent.minX, min(extent.maxX - clampedSide, cropX))
                cropY = max(extent.minY, min(extent.maxY - clampedSide, cropY))
                let cropRect = CGRect(x: cropX, y: cropY, width: clampedSide, height: clampedSide)

                guard let restoredFace = runGFPGANCrop(
                    from: working,
                    cropRect: cropRect,
                    model: model,
                    inputName: inputName,
                    colorSpace: colorSpace
                ) else { continue }

                // Smooth feathered elliptical mask so GFPGAN blends invisibly into hair/neck/background
                let rad = clampedSide * 0.48
                var maskImg = CIImage(color: .black).cropped(to: extent)
                if let grad = CIFilter(name: "CIRadialGradient") {
                    grad.setValue(CIVector(x: cropRect.midX, y: cropRect.midY), forKey: "inputCenter")
                    grad.setValue(rad * 0.52, forKey: "inputRadius0")
                    grad.setValue(rad * 1.02, forKey: "inputRadius1")
                    grad.setValue(CIColor(red: 0.88, green: 0.88, blue: 0.88, alpha: 1.0), forKey: "inputColor0")
                    grad.setValue(CIColor(red: 0, green: 0, blue: 0, alpha: 1.0), forKey: "inputColor1")
                    if let spot = grad.outputImage?.cropped(to: extent) {
                        maskImg = spot
                    }
                }

                if let blend = CIFilter(name: "CIBlendWithMask") {
                    blend.setValue(restoredFace, forKey: kCIInputImageKey)
                    blend.setValue(working, forKey: kCIInputBackgroundImageKey)
                    blend.setValue(maskImg, forKey: kCIInputMaskImageKey)
                    if let out = blend.outputImage?.cropped(to: extent) {
                        working = out
                        restoredCount += 1
                    }
                }
            }

            if restoredCount > 0 {
                return (working, restoredCount, true)
            }
        }

        // Path B: Subtle Vision Skin Protection fallback (light 14% blend so eyes/hair stay sharp)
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
                grad.setValue(CIColor(red: 0.14, green: 0.14, blue: 0.14, alpha: 1.0), forKey: "inputColor0")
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
            return (blend.outputImage?.cropped(to: extent) ?? enhanced, faces.count, false)
        }
        return (enhanced, 0, false)
    }

    private func runGFPGANCrop(
        from image: CIImage,
        cropRect: CGRect,
        model: MLModel,
        inputName: String,
        colorSpace: CGColorSpace
    ) -> CIImage? {
        let dim = gfpganDim
        if reusableFacePB == nil {
            var pb: CVPixelBuffer?
            let attrs: [CFString: Any] = [
                kCVPixelBufferCGImageCompatibilityKey: true,
                kCVPixelBufferCGBitmapContextCompatibilityKey: true,
                kCVPixelBufferMetalCompatibilityKey: true
            ]
            if CVPixelBufferCreate(kCFAllocatorDefault, dim, dim, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb) == kCVReturnSuccess {
                reusableFacePB = pb
            }
        }
        guard let inPB = reusableFacePB else { return nil }

        let shifted = image.cropped(to: cropRect)
            .transformed(by: CGAffineTransform(translationX: -cropRect.minX, y: -cropRect.minY))
        let scale = CGFloat(dim) / max(1, cropRect.width)
        let scaledIn = shifted.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        ciContext.render(scaledIn, to: inPB, bounds: CGRect(x: 0, y: 0, width: dim, height: dim), colorSpace: colorSpace)

        guard let provider = try? MLDictionaryFeatureProvider(dictionary: [inputName: MLFeatureValue(pixelBuffer: inPB)]),
              let pred = try? model.prediction(from: provider),
              let outName = pred.featureNames.first,
              let outPB = pred.featureValue(for: outName)?.imageBufferValue else {
            return nil
        }

        let outCI = CIImage(cvPixelBuffer: outPB, options: [.colorSpace: colorSpace])
        let invScaleX = cropRect.width / max(1, outCI.extent.width)
        let invScaleY = cropRect.height / max(1, outCI.extent.height)
        return outCI
            .transformed(by: CGAffineTransform(scaleX: invScaleX, y: invScaleY))
            .transformed(by: CGAffineTransform(translationX: cropRect.minX, y: cropRect.minY))
    }
}
