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
    let aiInputW: Int
    let aiInputH: Int
    let didCapDownscale: Bool
    let usedGFPGAN: Bool
}

struct InterpTiming {
    let flowComputeMs: Double
    let warpMs: Double
    let meanMotionPx: Double
    let usedMetalFlow: Bool
}

struct QualityAuditSample {
    let beforeLuma: Double
    let afterLuma: Double
    let lumaDeltaPct: Double
    let sharpnessGain: Double
}

final class MetalEnhancePipeline {
    let device: MTLDevice?
    let commandQueue: MTLCommandQueue?
    let ciContext: CIContext
    let faceProtector: FaceProtector
    let preserveHDR: Bool

    private var upscalerModel: MLModel?
    private var upscalerInputName: String?
    private var upscalerInputIsImage: Bool = true
    private var upscalerTileSize: Int = 256
    private var reusableTileBuffer: CVPixelBuffer?
    private var reusableTileDim: Int = 0

    private var rifeModel: MLModel?

    // Real GPU Bidirectional Optical Flow Metal Compute Pipeline
    private var flowWarpPipeline: MTLComputePipelineState?
    private var textureCache: CVMetalTextureCache?
    private var flowOutBuffer: CVPixelBuffer?
    private var flowOutSize: CGSize = .zero

    private struct FlowWarpUniforms {
        var t: Float
        var flowScaleX: Float
        var flowScaleY: Float
        var width: UInt32
        var height: UInt32
    }

    private static let flowWarpMSL = """
    #include <metal_stdlib>
    using namespace metal;

    struct FlowUniforms {
        float t;
        float flowScaleX;
        float flowScaleY;
        uint width;
        uint height;
    };

    kernel void bidirectionalFlowWarp(
        texture2d<float, access::sample> texA [[texture(0)]],
        texture2d<float, access::sample> texB [[texture(1)]],
        texture2d<float, access::sample> flowAB [[texture(2)]],
        texture2d<float, access::sample> flowBA [[texture(3)]],
        texture2d<float, access::write> outTex [[texture(4)]],
        constant FlowUniforms &u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= u.width || gid.y >= u.height) { return; }

        constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
        float2 invSize = float2(1.0 / float(u.width), 1.0 / float(u.height));
        float2 uv = (float2(gid) + 0.5) * invSize;

        // Vision Optical Flow outputs signed RG32F pixel displacements in proxy pixel coordinates
        float2 fAB = flowAB.sample(s, uv).rg * float2(u.flowScaleX, u.flowScaleY);
        float2 fBA = flowBA.sample(s, uv).rg * float2(u.flowScaleX, u.flowScaleY);

        // Clamp extreme outlier vectors to avoid tearing on rapid motion
        float maxDisp = float(max(u.width, u.height)) * 0.12;
        float lenAB = length(fAB);
        if (lenAB > maxDisp && lenAB > 0.001) { fAB *= (maxDisp / lenAB); }
        float lenBA = length(fBA);
        if (lenBA > maxDisp && lenBA > 0.001) { fBA *= (maxDisp / lenBA); }

        float t = u.t;
        float2 uvA = clamp(uv - (t * fAB) * invSize, float2(0.0), float2(1.0));
        float2 uvB = clamp(uv - ((1.0 - t) * fBA) * invSize, float2(0.0), float2(1.0));

        float4 colA = texA.sample(s, uvA);
        float4 colB = texB.sample(s, uvB);

        // Occlusion / forward-backward consistency check
        float inconsistency = length(fAB + fBA);
        float wB = t;
        if (inconsistency > 6.0) {
            // Softly bias toward temporally closer frame in disoccluded regions
            float bias = clamp((inconsistency - 6.0) / 18.0, 0.0, 0.35);
            wB = (t < 0.5) ? max(0.0, t - bias) : min(1.0, t + bias);
        }

        float4 blended = mix(colA, colB, wB);
        outTex.write(blended, gid);
    }
    """

    init(preserveHDR: Bool) {
        self.preserveHDR = preserveHDR
        self.device = MTLCreateSystemDefaultDevice()
        self.commandQueue = self.device?.makeCommandQueue()

        var opts: [CIContextOption: Any] = [.cacheIntermediates: false]
        if preserveHDR {
            opts[.workingColorSpace] = CGColorSpace(name: CGColorSpace.extendedLinearITUR_2020) ?? CGColorSpaceCreateDeviceRGB()
            opts[.workingFormat] = CIFormat.RGBAh
        } else {
            opts[.workingColorSpace] = CGColorSpace(name: CGColorSpace.itur_709) ?? CGColorSpaceCreateDeviceRGB()
        }
        if let dev = device {
            self.ciContext = CIContext(mtlDevice: dev, options: opts)
            var cache: CVMetalTextureCache?
            if CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, dev, nil, &cache) == kCVReturnSuccess {
                self.textureCache = cache
            }
            if let lib = try? dev.makeLibrary(source: Self.flowWarpMSL, options: nil),
               let fn = lib.makeFunction(name: "bidirectionalFlowWarp") {
                self.flowWarpPipeline = try? dev.makeComputePipelineState(function: fn)
            }
        } else {
            self.ciContext = CIContext(options: opts)
        }
        self.faceProtector = FaceProtector(ciContext: self.ciContext)
    }

    var isMetalFlowReady: Bool {
        flowWarpPipeline != nil && commandQueue != nil && textureCache != nil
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
        DiagnosticsLogger.shared.log("ML", "Loaded Core ML upscaler (\(upscalerInputName ?? "?"), tile=\(upscalerTileSize)px, image=\(upscalerInputIsImage), metalFlow=\(isMetalFlowReady))")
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

    func loadFaceRestorerIfAvailable(compiledURL: URL?) {
        faceProtector.loadGFPGANIfAvailable(compiledURL: compiledURL)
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
            return (input, FrameEnhanceTiming(upscaleMs: 0, faceMs: 0, tilesUsed: 0, aiInputW: 0, aiInputH: 0, didCapDownscale: false, usedGFPGAN: false))
        }

        let t0 = CFAbsoluteTimeGetCurrent()
        var working = input.transformed(by: CGAffineTransform(translationX: -srcExtent.minX, y: -srcExtent.minY))

        // 1. Optional Metal Noise Reduction
        if settings.denoiseStrength > 0.02, let nr = CIFilter(name: "CINoiseReduction") {
            nr.setValue(working, forKey: kCIInputImageKey)
            nr.setValue(0.008 + settings.denoiseStrength * 0.032, forKey: "inputNoiseLevel")
            nr.setValue(0.40, forKey: "inputSharpness")
            if let out = nr.outputImage?.cropped(to: CGRect(origin: .zero, size: srcExtent.size)) {
                working = out
            }
        }

        // Natural high-quality Lanczos reference at targetSize (for instant mode + subtle Face Protection)
        let naturalUpscaled = lanczosScale(
            working,
            scaleX: targetSize.width / srcExtent.width,
            scaleY: targetSize.height / srcExtent.height,
            targetSize: targetSize
        )

        var enhanced = naturalUpscaled
        var tilesUsed = 0
        var aiInputW = Int(srcExtent.width)
        var aiInputH = Int(srcExtent.height)
        var didCapDownscale = false

        // 2. Fake-HD De-Blur Pre-Downscale: collapses soft 3-4px pre-upscaled blur back into crisp 1px edges before AI upscaling
        var aiInput = working
        let clampedPreDown = max(0.45, min(1.0, preDownscaleFactor))
        if clampedPreDown < 0.98 {
            let downW = max(128, (srcExtent.width * clampedPreDown).rounded())
            let downH = max(128, (srcExtent.height * clampedPreDown).rounded())
            aiInputW = Int(downW)
            aiInputH = Int(downH)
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
                aiInputW = neuralRes.effectiveW
                aiInputH = neuralRes.effectiveH
                didCapDownscale = neuralRes.didCap
            }
        }

        // 4. Gentle optional micro-clarity (generative GANs synthesize organic detail without artificial sharpen halos)
        if settings.sharpenStrength > 0.02, let sharp = CIFilter(name: "CISharpenLuminance") {
            sharp.setValue(enhanced, forKey: kCIInputImageKey)
            sharp.setValue(settings.sharpenStrength * 0.40, forKey: kCIInputSharpnessKey)
            if let out = sharp.outputImage?.cropped(to: CGRect(origin: .zero, size: targetSize)) {
                enhanced = out
            }
        }
        let upscaleMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0

        // 5. Generative Face Restoration (GFPGAN StyleGAN2 if downloaded) or subtle Apple Vision protection
        var faceMs = 0.0
        var usedGFPGAN = false
        if settings.faceProtection && (shouldRunNeural || faceProtector.isGFPGANLoaded) {
            let tf = CFAbsoluteTimeGetCurrent()
            let cs = preserveHDR
                ? (CGColorSpace(name: CGColorSpace.itur_2100_HLG) ?? CGColorSpaceCreateDeviceRGB())
                : (CGColorSpace(name: CGColorSpace.itur_709) ?? CGColorSpaceCreateDeviceRGB())
            let faceRes = faceProtector.protectOrRestoreFaces(enhanced: enhanced, naturalReference: naturalUpscaled, colorSpace: cs)
            enhanced = faceRes.image
            usedGFPGAN = faceRes.usedGFPGAN
            faceMs = (CFAbsoluteTimeGetCurrent() - tf) * 1000.0
        }

        return (
            enhanced.cropped(to: CGRect(origin: .zero, size: targetSize)),
            FrameEnhanceTiming(
                upscaleMs: upscaleMs,
                faceMs: faceMs,
                tilesUsed: tilesUsed,
                aiInputW: aiInputW,
                aiInputH: aiInputH,
                didCapDownscale: didCapDownscale,
                usedGFPGAN: usedGFPGAN
            )
        )
    }

    // MARK: - Scene-Cut Detection & True GPU Bidirectional Optical Flow Interpolation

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
            colorSpace: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        )
        let meanDiff = (Double(pixel[0]) + Double(pixel[1]) + Double(pixel[2])) / (3.0 * 255.0)
        return meanDiff > 0.24
    }

    func computeBidirectionalFlow(
        pbA: CVPixelBuffer,
        pbB: CVPixelBuffer,
        colorSpace: CGColorSpace,
        size: CGSize
    ) -> (flowAB: CVPixelBuffer, flowBA: CVPixelBuffer, proxySize: CGSize, meanMotionPx: Double, flowMs: Double)? {
        let t0 = CFAbsoluteTimeGetCurrent()
        let proxyMax: CGFloat = 512
        let pScale = min(1.0, proxyMax / max(1, max(size.width, size.height)))
        let pSize = CGSize(width: max(64, (size.width * pScale).rounded()), height: max(64, (size.height * pScale).rounded()))

        let imgA = CIImage(cvPixelBuffer: pbA, options: [.colorSpace: colorSpace])
        let imgB = CIImage(cvPixelBuffer: pbB, options: [.colorSpace: colorSpace])
        let aProxy = lanczosScale(imgA, scaleX: pSize.width / max(1, imgA.extent.width), scaleY: pSize.height / max(1, imgA.extent.height), targetSize: pSize)
        let bProxy = lanczosScale(imgB, scaleX: pSize.width / max(1, imgB.extent.width), scaleY: pSize.height / max(1, imgB.extent.height), targetSize: pSize)

        guard let flowAB = computeOpticalFlow(from: aProxy, to: bProxy),
              let flowBA = computeOpticalFlow(from: bProxy, to: aProxy) else {
            return nil
        }

        let meanMotion = sampleMeanFlowMagnitude(flowAB, scaleToFull: Double(size.width / max(1, pSize.width)))
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
        return (flowAB, flowBA, pSize, meanMotion, elapsedMs)
    }

    func warpBidirectionalMetal(
        pbA: CVPixelBuffer,
        pbB: CVPixelBuffer,
        flowAB: CVPixelBuffer,
        flowBA: CVPixelBuffer,
        proxySize: CGSize,
        t: Float,
        size: CGSize,
        colorSpace: CGColorSpace
    ) -> (image: CIImage, warpMs: Double, usedMetal: Bool) {
        let tw0 = CFAbsoluteTimeGetCurrent()
        let width = Int(size.width)
        let height = Int(size.height)

        if let pipe = flowWarpPipeline,
           let queue = commandQueue,
           let cache = textureCache,
           let outPB = reusableFlowOutputBuffer(width: width, height: height, pixelFormat: CVPixelBufferGetPixelFormatType(pbA)) {
            let mtlFmt: MTLPixelFormat = (CVPixelBufferGetPixelFormatType(pbA) == kCVPixelFormatType_64RGBAHalf) ? .rgba16Float : .bgra8Unorm

            if let texA = makeMTLTexture(from: pbA, cache: cache, format: mtlFmt),
               let texB = makeMTLTexture(from: pbB, cache: cache, format: mtlFmt),
               let texFAB = makeMTLTexture(from: flowAB, cache: cache, format: .rg32Float),
               let texFBA = makeMTLTexture(from: flowBA, cache: cache, format: .rg32Float),
               let texOut = makeMTLTexture(from: outPB, cache: cache, format: mtlFmt),
               let cmd = queue.makeCommandBuffer(),
               let enc = cmd.makeComputeCommandEncoder() {

                var uniforms = FlowWarpUniforms(
                    t: t,
                    flowScaleX: Float(size.width / max(1, proxySize.width)),
                    flowScaleY: Float(size.height / max(1, proxySize.height)),
                    width: UInt32(width),
                    height: UInt32(height)
                )

                enc.setComputePipelineState(pipe)
                enc.setTexture(texA, index: 0)
                enc.setTexture(texB, index: 1)
                enc.setTexture(texFAB, index: 2)
                enc.setTexture(texFBA, index: 3)
                enc.setTexture(texOut, index: 4)
                enc.setBytes(&uniforms, length: MemoryLayout<FlowWarpUniforms>.stride, index: 0)

                let tgW = min(16, pipe.threadExecutionWidth)
                let tgH = max(1, min(16, pipe.maxTotalThreadsPerThreadgroup / tgW))
                let grid = MTLSize(width: width, height: height, depth: 1)
                let tg = MTLSize(width: tgW, height: tgH, depth: 1)
                enc.dispatchThreads(grid, threadsPerThreadgroup: tg)
                enc.endEncoding()
                cmd.commit()
                cmd.waitUntilCompleted()

                let warpMs = (CFAbsoluteTimeGetCurrent() - tw0) * 1000.0
                let outCI = CIImage(cvPixelBuffer: outPB, options: [.colorSpace: colorSpace])
                return (outCI, warpMs, true)
            }
        }

        // Safe fallback if Metal texture binding unavailable
        let imgA = CIImage(cvPixelBuffer: pbA, options: [.colorSpace: colorSpace])
        let imgB = CIImage(cvPixelBuffer: pbB, options: [.colorSpace: colorSpace])
        let targetRect = CGRect(origin: .zero, size: size)
        if let dissolve = CIFilter(name: "CIDissolveTransition") {
            dissolve.setValue(imgA, forKey: kCIInputImageKey)
            dissolve.setValue(imgB, forKey: kCIInputTargetImageKey)
            dissolve.setValue(t, forKey: kCIInputTimeKey)
            if let out = dissolve.outputImage?.cropped(to: targetRect) {
                return (out, (CFAbsoluteTimeGetCurrent() - tw0) * 1000.0, false)
            }
        }
        return (t < 0.5 ? imgA : imgB, (CFAbsoluteTimeGetCurrent() - tw0) * 1000.0, false)
    }

    // MARK: - Quality & Color Audit (Detects Brightness Washout & Sharpness Gain)

    func measureQualityAudit(before: CIImage, after: CIImage) -> QualityAuditSample {
        let srgb = CGColorSpace(name: CGColorSpace.itur_709) ?? CGColorSpaceCreateDeviceRGB()
        let bStats = sampleLumaAndEdge(before, colorSpace: srgb)
        let aStats = sampleLumaAndEdge(after, colorSpace: srgb)
        let deltaPct = (aStats.luma - bStats.luma) * 100.0
        let gain = bStats.edge > 0.001 ? (aStats.edge / bStats.edge) : 1.0
        return QualityAuditSample(
            beforeLuma: bStats.luma,
            afterLuma: aStats.luma,
            lumaDeltaPct: deltaPct,
            sharpnessGain: gain
        )
    }

    private func sampleLumaAndEdge(_ img: CIImage, colorSpace: CGColorSpace) -> (luma: Double, edge: Double) {
        let w = 128
        let h = 128
        let scaled = lanczosScale(img, scaleX: CGFloat(w) / max(1, img.extent.width), scaleY: CGFloat(h) / max(1, img.extent.height), targetSize: CGSize(width: w, height: h))
        var buf = [UInt8](repeating: 0, count: w * h * 4)
        ciContext.render(scaled, toBitmap: &buf, rowBytes: w * 4, bounds: CGRect(x: 0, y: 0, width: w, height: h), format: .RGBA8, colorSpace: colorSpace)
        var lumaSum = 0.0
        var edgeSum = 0.0
        let count = w * h
        for y in 0..<h {
            for x in 0..<w {
                let idx = (y * w + x) * 4
                let l = (0.299 * Double(buf[idx]) + 0.587 * Double(buf[idx + 1]) + 0.114 * Double(buf[idx + 2])) / 255.0
                lumaSum += l
                if x + 1 < w && y + 1 < h {
                    let rx = (y * w + (x + 1)) * 4
                    let dy = ((y + 1) * w + x) * 4
                    let lr = (0.299 * Double(buf[rx]) + 0.587 * Double(buf[rx + 1]) + 0.114 * Double(buf[rx + 2])) / 255.0
                    let ld = (0.299 * Double(buf[dy]) + 0.587 * Double(buf[dy + 1]) + 0.114 * Double(buf[dy + 2])) / 255.0
                    edgeSum += abs(l - lr) + abs(l - ld)
                }
            }
        }
        return (lumaSum / Double(max(1, count)), edgeSum / Double(max(1, (w - 1) * (h - 1))))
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
    ) -> (image: CIImage?, tiles: Int, effectiveW: Int, effectiveH: Int, didCap: Bool) {
        let shifted = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
        let srcW = Int(shifted.extent.width)
        let srcH = Int(shifted.extent.height)
        guard srcW > 0, srcH > 0 else { return (nil, 0, 0, 0, false) }

        let step = max(64, tileSize - 16)
        let cols = max(1, Int(ceil(Double(srcW) / Double(step))))
        let rows = max(1, Int(ceil(Double(srcH) / Double(step))))

        // Support full generative detail across 128px ANE RRDBNet (up to 36 tiles), 256px (16 tiles), 512px (4 tiles)
        let maxTiles = tileSize <= 128 ? 36 : (tileSize >= 512 ? 4 : 16)
        if cols * rows > maxTiles {
            let maxSrc: CGFloat = tileSize <= 128 ? CGFloat(step * 6) : (tileSize >= 512 ? CGFloat(step * 2) : CGFloat(step * 4))
            let downScale = min(maxSrc / CGFloat(srcW), maxSrc / CGFloat(srcH))
            let compactSize = CGSize(width: max(64, (CGFloat(srcW) * downScale).rounded()), height: max(64, (CGFloat(srcH) * downScale).rounded()))
            let compact = lanczosScale(shifted, scaleX: downScale, scaleY: downScale, targetSize: compactSize)
            let res = runTiledCoreMLUpscale(image: compact, model: model, inputName: inputName, tileSize: tileSize, targetSize: targetSize)
            return (res.image, res.tiles, res.effectiveW, res.effectiveH, true)
        }

        var canvas: CIImage?
        var outScaleRatio: CGFloat = 1.0
        var tilesRun = 0
        let srgb = CGColorSpace(name: CGColorSpace.itur_709) ?? CGColorSpaceCreateDeviceRGB()

        for r in 0..<rows {
            for c in 0..<cols {
                autoreleasepool {
                    let x = min(c * step, max(0, srcW - tileSize))
                    let y = min(r * step, max(0, srcH - tileSize))
                    let tileRect = CGRect(x: x, y: y, width: min(tileSize, srcW - x), height: min(tileSize, srcH - y))

                    let cropped = shifted.cropped(to: tileRect)
                        .transformed(by: CGAffineTransform(translationX: -tileRect.minX, y: -tileRect.minY))

                    guard let pb = renderToReusableTileBuffer(from: cropped, dim: tileSize, colorSpace: srgb),
                          let provider = try? MLDictionaryFeatureProvider(dictionary: [inputName: MLFeatureValue(pixelBuffer: pb)]),
                          let pred = try? model.prediction(from: provider),
                          let outName = pred.featureNames.first,
                          let outPB = pred.featureValue(for: outName)?.imageBufferValue else {
                        return
                    }

                    tilesRun += 1
                    let outTile = CIImage(cvPixelBuffer: outPB, options: [.colorSpace: srgb])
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

        guard let stitched = canvas else { return (nil, tilesRun, srcW, srcH, false) }
        let stitchedW = CGFloat(srcW) * outScaleRatio
        let stitchedH = CGFloat(srcH) * outScaleRatio
        let finalImg = lanczosScale(
            stitched.cropped(to: CGRect(origin: .zero, size: CGSize(width: stitchedW, height: stitchedH))),
            scaleX: targetSize.width / max(1, stitchedW),
            scaleY: targetSize.height / max(1, stitchedH),
            targetSize: targetSize
        )
        return (finalImg, tilesRun, srcW, srcH, false)
    }

    private func renderToReusableTileBuffer(from image: CIImage, dim: Int, colorSpace: CGColorSpace) -> CVPixelBuffer? {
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
        ciContext.render(image, to: buffer, bounds: CGRect(x: 0, y: 0, width: dim, height: dim), colorSpace: colorSpace)
        return buffer
    }

    private func reusableFlowOutputBuffer(width: Int, height: Int, pixelFormat: OSType) -> CVPixelBuffer? {
        let target = CGSize(width: width, height: height)
        if let existing = flowOutBuffer,
           flowOutSize == target,
           CVPixelBufferGetPixelFormatType(existing) == pixelFormat {
            return existing
        }
        var pb: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:]
        ]
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, pixelFormat, attrs as CFDictionary, &pb) == kCVReturnSuccess else {
            return nil
        }
        flowOutBuffer = pb
        flowOutSize = target
        return pb
    }

    private func makeMTLTexture(from pb: CVPixelBuffer, cache: CVMetalTextureCache, format: MTLPixelFormat) -> MTLTexture? {
        let w = CVPixelBufferGetWidth(pb)
        let h = CVPixelBufferGetHeight(pb)
        var cvTex: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, pb, nil, format, w, h, 0, &cvTex)
        guard status == kCVReturnSuccess, let unwrapped = cvTex else { return nil }
        return CVMetalTextureGetTexture(unwrapped)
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

    private func sampleMeanFlowMagnitude(_ flowPB: CVPixelBuffer, scaleToFull: Double) -> Double {
        CVPixelBufferLockBaseAddress(flowPB, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(flowPB, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(flowPB) else { return 0 }
        let w = CVPixelBufferGetWidth(flowPB)
        let h = CVPixelBufferGetHeight(flowPB)
        let bpr = CVPixelBufferGetBytesPerRow(flowPB)
        let strideY = max(1, h / 16)
        let strideX = max(1, w / 16)
        var sum = 0.0
        var count = 0
        for y in stride(from: 0, to: h, by: strideY) {
            let row = base.advanced(by: y * bpr).assumingMemoryBound(to: Float.self)
            for x in stride(from: 0, to: w, by: strideX) {
                let dx = Double(row[x * 2])
                let dy = Double(row[x * 2 + 1])
                if dx.isFinite && dy.isFinite {
                    sum += hypot(dx, dy) * scaleToFull
                    count += 1
                }
            }
        }
        return count > 0 ? (sum / Double(count)) : 0
    }
}
