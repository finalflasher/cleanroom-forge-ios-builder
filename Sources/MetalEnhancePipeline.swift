import Foundation
import CoreImage
import CoreML
import Metal
import Vision
import VideoToolbox

struct FrameEnhanceTiming {
    let upscaleMs: Double
    let faceMs: Double
    let tilesUsed: Int
}

final class MetalEnhancePipeline {
    let device: MTLDevice?
    let ciContext: CIContext
    let faceProtector: FaceProtector

    private var upscalerModel: MLModel?
    private var upscalerInputName: String?
    private var upscalerInputIsImage: Bool = true
    private var upscalerTileSize: Int = 256
    private var reusableTileBuffer: CVPixelBuffer?
    private var reusableTileDim: Int = 0

    private var rifeModel: MLModel?

    init(preserveHDR: Bool) {
        self.device = MTLCreateSystemDefaultDevice()
        var opts: [CIContextOption: Any] = [.cacheIntermediates: false]
        if preserveHDR {
            opts[.workingColorSpace] = CGColorSpace(name: CGColorSpace.extendedLinearITUR_2020) ?? CGColorSpaceCreateDeviceRGB()
            opts[.workingFormat] = CIFormat.RGBAh
        }
        if let dev = device {
            self.ciContext = CIContext(mtlDevice: dev, options: opts)
        } else {
            self.ciContext = CIContext(options: opts)
        }
        self.faceProtector = FaceProtector(ciContext: self.ciContext)
    }

    func loadUpscalerIfAvailable(compiledURL: URL?) {
        guard let url = compiledURL, FileManager.default.fileExists(atPath: url.path) else {
            upscalerModel = nil
            return
        }
        let cfg = MLModelConfiguration()
        cfg.computeUnits = .all
        guard let model = try? MLModel(contentsOf: url, configuration: cfg) else {
            DiagnosticsLogger.shared.log("ML", "Failed to load upscaler at \(url.lastPathComponent)")
            upscalerModel = nil
            return
        }
        upscalerModel = model
        if let (name, desc) = model.modelDescription.inputDescriptionsByName.first {
            upscalerInputName = name
            if let imgConstraint = desc.imageConstraint {
                upscalerInputIsImage = true
                upscalerTileSize = max(128, min(512, imgConstraint.pixelsWide))
            } else if let arrConstraint = desc.multiArrayConstraint {
                upscalerInputIsImage = false
                let shape = arrConstraint.shape.map { $0.intValue }
                if let last = shape.last, last >= 64 && last <= 512 {
                    upscalerTileSize = last
                }
            }
        }
        DiagnosticsLogger.shared.log("ML", "Loaded Core ML upscaler (\(upscalerInputName ?? "?"), tile=\(upscalerTileSize)px, image=\(upscalerInputIsImage))")
    }

    func loadRIFEIfAvailable(compiledURL: URL?) {
        guard let url = compiledURL, FileManager.default.fileExists(atPath: url.path) else {
            rifeModel = nil
            return
        }
        let cfg = MLModelConfiguration()
        cfg.computeUnits = .all
        rifeModel = try? MLModel(contentsOf: url, configuration: cfg)
        if rifeModel != nil {
            DiagnosticsLogger.shared.log("ML", "Loaded Core ML RIFE interpolator")
        }
    }

    // MARK: - Frame Upscaling & Fake-HD De-Blur Restoration

    func enhanceFrame(
        _ input: CIImage,
        targetSize: CGSize,
        settings: RenderSettings,
        preDownscaleFactor: CGFloat = 1.0
    ) -> (image: CIImage, timing: FrameEnhanceTiming) {
        let srcExtent = input.extent
        guard srcExtent.width > 0, srcExtent.height > 0 else {
            return (input, FrameEnhanceTiming(upscaleMs: 0, faceMs: 0, tilesUsed: 0))
        }

        let t0 = CFAbsoluteTimeGetCurrent()
        var working = input.transformed(by: CGAffineTransform(translationX: -srcExtent.minX, y: -srcExtent.minY))

        // 1. Optional Metal Noise Reduction
        if settings.denoiseStrength > 0.02, let nr = CIFilter(name: "CINoiseReduction") {
            nr.setValue(working, forKey: kCIInputImageKey)
            nr.setValue(0.01 + settings.denoiseStrength * 0.04, forKey: "inputNoiseLevel")
            nr.setValue(0.35, forKey: "inputSharpness")
            if let out = nr.outputImage?.cropped(to: CGRect(origin: .zero, size: srcExtent.size)) {
                working = out
            }
        }

        // Natural high-quality Lanczos reference at targetSize (for instant mode + Face Protection blend)
        let naturalUpscaled = lanczosScale(
            working,
            scaleX: targetSize.width / srcExtent.width,
            scaleY: targetSize.height / srcExtent.height,
            targetSize: targetSize
        )

        var enhanced = naturalUpscaled
        var tilesUsed = 0

        // 2. Fake-HD De-Blur Pre-Downscale: collapses soft 3-4px pre-upscaled blur back into crisp 1px edges before AI upscaling
        var aiInput = working
        let clampedPreDown = max(0.45, min(1.0, preDownscaleFactor))
        if clampedPreDown < 0.98 {
            let downW = max(128, (srcExtent.width * clampedPreDown).rounded())
            let downH = max(128, (srcExtent.height * clampedPreDown).rounded())
            aiInput = lanczosScale(working, scaleX: downW / srcExtent.width, scaleY: downH / srcExtent.height, targetSize: CGSize(width: downW, height: downH))
        }

        // 3. Tiled Core ML Neural Upscaling (runs if scaling up OR if Fake-HD De-Blur pre-downscale is active)
        let shouldRunNeural = (settings.scale != .none || clampedPreDown < 0.98)
        if shouldRunNeural, let model = upscalerModel, let inputName = upscalerInputName, upscalerInputIsImage {
            let neuralRes = runTiledCoreMLUpscale(
                image: aiInput,
                model: model,
                inputName: inputName,
                tileSize: upscalerTileSize,
                targetSize: targetSize
            )
            if let neuralOut = neuralRes.image {
                enhanced = neuralOut
                tilesUsed = neuralRes.tiles
            }
        }

        // 4. Contrast-Adaptive Sharpening
        if settings.sharpenStrength > 0.02, let sharp = CIFilter(name: "CISharpenLuminance") {
            sharp.setValue(enhanced, forKey: kCIInputImageKey)
            sharp.setValue(settings.sharpenStrength * 0.85, forKey: kCIInputSharpnessKey)
            if let out = sharp.outputImage?.cropped(to: CGRect(origin: .zero, size: targetSize)) {
                enhanced = out
            }
        }
        let upscaleMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0

        // 5. AI Face Protection (Built-in Apple Vision)
        var faceMs = 0.0
        if settings.faceProtection && shouldRunNeural {
            let tf = CFAbsoluteTimeGetCurrent()
            enhanced = faceProtector.protectFaces(enhanced: enhanced, naturalReference: naturalUpscaled)
            faceMs = (CFAbsoluteTimeGetCurrent() - tf) * 1000.0
        }

        return (
            enhanced.cropped(to: CGRect(origin: .zero, size: targetSize)),
            FrameEnhanceTiming(upscaleMs: upscaleMs, faceMs: faceMs, tilesUsed: tilesUsed)
        )
    }

    // MARK: - Scene-Cut Detection & Fast Proxy Optical Flow Interpolation

    func isSceneCut(frameA: CIImage, frameB: CIImage) -> Bool {
        let thumbSize = CGSize(width: 48, height: 48)
        let aSmall = lanczosScale(frameA, scaleX: thumbSize.width / max(1, frameA.extent.width), scaleY: thumbSize.height / max(1, frameA.extent.height), targetSize: thumbSize)
        let bSmall = lanczosScale(frameB, scaleX: thumbSize.width / max(1, frameB.extent.width), scaleY: thumbSize.height / max(1, frameB.extent.height), targetSize: thumbSize)

        guard let diffFilter = CIFilter(name: "CIDifferenceBlendMode") else { return false }
        diffFilter.setValue(aSmall, forKey: kCIInputImageKey)
        diffFilter.setValue(bSmall, forKey: kCIInputBackgroundImageKey)
        guard let diffImg = diffFilter.outputImage,
              let avgFilter = CIFilter(name: "CIAreaAverage") else { return false }
        avgFilter.setValue(diffImg, forKey: kCIInputImageKey)
        avgFilter.setValue(CIVector(cgRect: diffImg.extent), forKey: kCIInputExtentKey)
        guard let avgOut = avgFilter.outputImage else { return false }

        var pixel = [UInt8](repeating: 0, count: 4)
        ciContext.render(
            avgOut,
            toBitmap: &pixel,
            rowBytes: 4,
            bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
            format: .RGBA8,
            colorSpace: CGColorSpaceCreateDeviceRGB()
        )
        let meanDiff = (Double(pixel[0]) + Double(pixel[1]) + Double(pixel[2])) / (3.0 * 255.0)
        return meanDiff > 0.24
    }

    func interpolateFrame(frameA: CIImage, frameB: CIImage, t: Float, size: CGSize) -> CIImage {
        let targetRect = CGRect(origin: .zero, size: size)

        // Compute Optical Flow on a fast 512px proxy (~6x faster than running Vision Optical Flow at full 4K)
        let proxyMax: CGFloat = 512
        let pScale = min(1.0, proxyMax / max(1, max(size.width, size.height)))
        let pSize = CGSize(width: max(64, (size.width * pScale).rounded()), height: max(64, (size.height * pScale).rounded()))
        let aProxy = lanczosScale(frameA, scaleX: pSize.width / max(1, frameA.extent.width), scaleY: pSize.height / max(1, frameA.extent.height), targetSize: pSize)
        let bProxy = lanczosScale(frameB, scaleX: pSize.width / max(1, frameB.extent.width), scaleY: pSize.height / max(1, frameB.extent.height), targetSize: pSize)

        if let flowBuffer = computeOpticalFlow(from: aProxy, to: bProxy) {
            let warpedA = applyOpticalFlowWarp(image: frameA, flow: flowBuffer, strength: t, targetRect: targetRect)
            let warpedB = applyOpticalFlowWarp(image: frameB, flow: flowBuffer, strength: -(1.0 - t), targetRect: targetRect)
            if let dissolve = CIFilter(name: "CIDissolveTransition") {
                dissolve.setValue(warpedA, forKey: kCIInputImageKey)
                dissolve.setValue(warpedB, forKey: kCIInputTargetImageKey)
                dissolve.setValue(t, forKey: kCIInputTimeKey)
                if let out = dissolve.outputImage?.cropped(to: targetRect) {
                    return out
                }
            }
        }

        if let dissolve = CIFilter(name: "CIDissolveTransition") {
            dissolve.setValue(frameA, forKey: kCIInputImageKey)
            dissolve.setValue(frameB, forKey: kCIInputTargetImageKey)
            dissolve.setValue(t, forKey: kCIInputTimeKey)
            if let out = dissolve.outputImage?.cropped(to: targetRect) {
                return out
            }
        }
        return t < 0.5 ? frameA : frameB
    }

    // MARK: - Helpers

    private func lanczosScale(_ image: CIImage, scaleX: CGFloat, scaleY: CGFloat, targetSize: CGSize) -> CIImage {
        let shifted = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
        if abs(scaleX - 1.0) < 0.002 && abs(scaleY - 1.0) < 0.002 {
            return shifted.cropped(to: CGRect(origin: .zero, size: targetSize))
        }
        if let filter = CIFilter(name: "CILanczosScaleTransform") {
            filter.setValue(shifted, forKey: kCIInputImageKey)
            filter.setValue(scaleY, forKey: kCIInputScaleKey)
            filter.setValue(scaleX / max(0.0001, scaleY), forKey: kCIInputAspectRatioKey)
            if let out = filter.outputImage {
                return out.cropped(to: CGRect(origin: .zero, size: targetSize))
            }
        }
        return shifted.transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))
            .cropped(to: CGRect(origin: .zero, size: targetSize))
    }

    private func runTiledCoreMLUpscale(
        image: CIImage,
        model: MLModel,
        inputName: String,
        tileSize: Int,
        targetSize: CGSize
    ) -> (image: CIImage?, tiles: Int) {
        let shifted = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
        let srcW = Int(shifted.extent.width)
        let srcH = Int(shifted.extent.height)
        guard srcW > 0, srcH > 0 else { return (nil, 0) }

        let step = max(64, tileSize - 16)
        let cols = max(1, Int(ceil(Double(srcW) / Double(step))))
        let rows = max(1, Int(ceil(Double(srcH) / Double(step))))

        // Heavy 512px models (e.g. Real-ESRGAN x4 Full -> 2048px output) run single-pass aspect-fitted (2x-4x faster & half RAM).
        // Lightweight 256px FP16 models cap at <=6 tiles per frame for fast 8-15fps video rendering.
        let maxTiles = tileSize >= 512 ? 1 : 6
        if cols * rows > maxTiles {
            let maxSrc: CGFloat = tileSize >= 512 ? CGFloat(tileSize) : CGFloat(step * 2)
            let downScale = min(maxSrc / CGFloat(srcW), maxSrc / CGFloat(srcH))
            let compactSize = CGSize(width: max(64, (CGFloat(srcW) * downScale).rounded()), height: max(64, (CGFloat(srcH) * downScale).rounded()))
            let compact = lanczosScale(shifted, scaleX: downScale, scaleY: downScale, targetSize: compactSize)
            return runTiledCoreMLUpscale(image: compact, model: model, inputName: inputName, tileSize: tileSize, targetSize: targetSize)
        }

        var canvas: CIImage?
        var outScaleRatio: CGFloat = 1.0
        var tilesRun = 0

        for r in 0..<rows {
            for c in 0..<cols {
                autoreleasepool {
                    let x = min(c * step, max(0, srcW - tileSize))
                    let y = min(r * step, max(0, srcH - tileSize))
                    let tileRect = CGRect(x: x, y: y, width: min(tileSize, srcW - x), height: min(tileSize, srcH - y))

                    let cropped = shifted.cropped(to: tileRect)
                        .transformed(by: CGAffineTransform(translationX: -tileRect.minX, y: -tileRect.minY))

                    guard let pb = renderToReusableTileBuffer(from: cropped, dim: tileSize),
                          let provider = try? MLDictionaryFeatureProvider(dictionary: [inputName: MLFeatureValue(pixelBuffer: pb)]),
                          let pred = try? model.prediction(from: provider),
                          let outName = pred.featureNames.first,
                          let outPB = pred.featureValue(for: outName)?.imageBufferValue else {
                        return
                    }

                    tilesRun += 1
                    let outTile = CIImage(cvPixelBuffer: outPB)
                    let ratio = outTile.extent.width / CGFloat(tileSize)
                    outScaleRatio = ratio

                    let validW = tileRect.width * ratio
                    let validH = tileRect.height * ratio
                    let placed = outTile
                        .cropped(to: CGRect(x: 0, y: 0, width: validW, height: validH))
                        .transformed(by: CGAffineTransform(translationX: tileRect.minX * ratio, y: tileRect.minY * ratio))

                    canvas = canvas.map { placed.composited(over: $0) } ?? placed
                }
            }
        }

        guard let stitched = canvas else { return (nil, tilesRun) }
        let stitchedW = CGFloat(srcW) * outScaleRatio
        let stitchedH = CGFloat(srcH) * outScaleRatio
        let finalImg = lanczosScale(
            stitched.cropped(to: CGRect(origin: .zero, size: CGSize(width: stitchedW, height: stitchedH))),
            scaleX: targetSize.width / max(1, stitchedW),
            scaleY: targetSize.height / max(1, stitchedH),
            targetSize: targetSize
        )
        return (finalImg, tilesRun)
    }

    private func renderToReusableTileBuffer(from image: CIImage, dim: Int) -> CVPixelBuffer? {
        if reusableTileBuffer == nil || reusableTileDim != dim {
            var pb: CVPixelBuffer?
            let attrs: [CFString: Any] = [
                kCVPixelBufferCGImageCompatibilityKey: true,
                kCVPixelBufferCGBitmapContextCompatibilityKey: true,
                kCVPixelBufferMetalCompatibilityKey: true
            ]
            guard CVPixelBufferCreate(kCFAllocatorDefault, dim, dim, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb) == kCVReturnSuccess else {
                return nil
            }
            reusableTileBuffer = pb
            reusableTileDim = dim
        }
        guard let buffer = reusableTileBuffer else { return nil }
        ciContext.render(image, to: buffer, bounds: CGRect(x: 0, y: 0, width: dim, height: dim), colorSpace: CGColorSpaceCreateDeviceRGB())
        return buffer
    }

    private func computeOpticalFlow(from a: CIImage, to b: CIImage) -> CVPixelBuffer? {
        let req = VNGenerateOpticalFlowRequest(targetedCIImage: b, options: [:])
        req.computationAccuracy = .medium
        let handler = VNImageRequestHandler(ciImage: a, options: [:])
        do {
            try handler.perform([req])
            return req.results?.first?.pixelBuffer
        } catch {
            return nil
        }
    }

    private func applyOpticalFlowWarp(image: CIImage, flow: CVPixelBuffer, strength: Float, targetRect: CGRect) -> CIImage {
        let flowCI = CIImage(cvPixelBuffer: flow)
        let sx = targetRect.width / max(1, flowCI.extent.width)
        let sy = targetRect.height / max(1, flowCI.extent.height)
        let scaledFlow = flowCI.transformed(by: CGAffineTransform(scaleX: sx, y: sy))

        if let disp = CIFilter(name: "CIDisplacementDistortion") {
            disp.setValue(image, forKey: kCIInputImageKey)
            disp.setValue(scaledFlow, forKey: "inputDisplacementImage")
            disp.setValue(abs(strength) * 6.0, forKey: kCIInputScaleKey)
            if let out = disp.outputImage?.cropped(to: targetRect) {
                return out
            }
        }
        return image
    }
}
