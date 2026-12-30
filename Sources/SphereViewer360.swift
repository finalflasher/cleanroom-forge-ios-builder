import simd
import SwiftUI
import SceneKit
import CoreMotion
import QuartzCore
import Metal
import MetalKit

struct SphereViewer360Sheet: View {
    let edrImage: UIImage
    let fileURL: URL?
    let initialPitchRad: Float
    let hdrBuffer: HDRBuffer?
    let bounds: CaptureBounds?
    let isPartialSphere: Bool
    let isEDR: Bool

    @Environment(\.dismiss) private var dismiss

    @State private var viewMode: Int = 0 // 0 = 360° Sphere, 1 = Flat HDR
    @State private var useGyro = false
    @State private var showShareSheet = false
    @State private var savedBanner: String?
    @State private var croppedEDRImage: UIImage?
    @State private var croppedJPEGData: Data?

    // Straighten & Set Front View (Roll / Pitch / Yaw)
    @State private var showStraightenPanel = false
    @State private var straightenRollDeg: Double = 0
    @State private var straightenPitchDeg: Double = 0
    @State private var straightenYawDeg: Double = 0
    @State private var isExportingTransform = false

    @ObservedObject private var settings = AppSettings.shared
    private var accentGold: Color { settings.accentColor }

    init(
        edrImage: UIImage,
        fileURL: URL?,
        initialPitchRad: Float = 0,
        hdrBuffer: HDRBuffer? = nil,
        bounds: CaptureBounds? = nil,
        isPartialSphere: Bool = false,
        isEDR: Bool = true
    ) {
        self.edrImage = edrImage
        self.fileURL = fileURL
        self.initialPitchRad = initialPitchRad
        self.hdrBuffer = hdrBuffer
        self.bounds = bounds
        self.isPartialSphere = isPartialSphere
        self.isEDR = isEDR
    }

    var body: some View {
        ZStack {
            settings.surfaceBackground.ignoresSafeArea()

            if viewMode == 0 {
                SceneKitSphereView(
                    image: edrImage,
                    initialPitchRad: initialPitchRad,
                    useGyro: $useGyro,
                    rollOffsetDeg: straightenRollDeg,
                    pitchOffsetDeg: straightenPitchDeg,
                    yawOffsetDeg: straightenYawDeg
                )
                .ignoresSafeArea()
            } else {
                ZoomableFlatHDRView(image: croppedEDRImage ?? edrImage)
                    .ignoresSafeArea()
            }

            VStack {
                // Top Bar
                HStack(spacing: 8) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(settings.primaryText)
                            .frame(width: 38, height: 38)
                            .smokedGlassBackground(Circle(), darkness: 0.36)
                            .overlay(Circle().stroke(Color.white.opacity(0.16), lineWidth: 0.5))
                    }

                    Spacer()

                    // 360° | Flat HDR Switcher
                    HStack(spacing: 2) {
                        modeChip(title: "360°", index: 0)
                        modeChip(title: isPartialSphere ? "Flat Crop" : "Flat HDR", index: 1)
                    }
                    .padding(3)
                    .smokedGlassBackground(Capsule(), darkness: 0.36)
                    .overlay(Capsule().stroke(Color.white.opacity(0.16), lineWidth: 0.5))

                    Spacer()

                    if viewMode == 0 {
                        HStack(spacing: 6) {
                            Button {
                                withAnimation(.spring(response: 0.3, dampingFraction: 0.82)) {
                                    showStraightenPanel.toggle()
                                }
                            } label: {
                                Image(systemName: "level")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(showStraightenPanel ? settings.accentForeground : settings.primaryText)
                                    .frame(width: 36, height: 36)
                                    .background {
                                        if showStraightenPanel {
                                            Circle().fill(accentGold)
                                        } else {
                                            ZStack { Circle().fill(.ultraThinMaterial); Circle().fill(Color.black.opacity(0.36)) }
                                        }
                                    }
                                    .overlay(Circle().stroke(Color.white.opacity(0.16), lineWidth: 0.5))
                            }

                            Button {
                                useGyro.toggle()
                            } label: {
                                Image(systemName: useGyro ? "gyroscope" : "hand.draw")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(useGyro ? settings.accentForeground : settings.primaryText)
                                    .frame(width: 36, height: 36)
                                    .background {
                                        if useGyro {
                                            Circle().fill(accentGold)
                                        } else {
                                            ZStack { Circle().fill(.ultraThinMaterial); Circle().fill(Color.black.opacity(0.36)) }
                                        }
                                    }
                                    .overlay(Circle().stroke(Color.white.opacity(0.16), lineWidth: 0.5))
                            }
                        }
                    } else {
                        Color.clear.frame(width: 38, height: 38)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.top, 12)

                if let msg = savedBanner {
                    Text(msg)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(settings.accentForeground)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(accentGold, in: Capsule())
                        .padding(.top, 8)
                        .transition(.opacity)
                }

                Spacer()

                // Straighten & Set Front View Panel (360° mode)
                if viewMode == 0 && showStraightenPanel {
                    straightenControlPanel
                        .padding(.horizontal, 16)
                        .padding(.bottom, 10)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }

                // Bottom Action Bar
                HStack(spacing: 12) {
                    if let url = fileURL {
                        Button {
                            showShareSheet = true
                        } label: {
                            Label("Share", systemImage: "square.and.arrow.up")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(settings.primaryText)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 11)
                                .smokedGlassBackground(Capsule(), darkness: 0.36)
                                .overlay(Capsule().stroke(Color.white.opacity(0.16), lineWidth: 0.5))
                        }
                        .sheet(isPresented: $showShareSheet) {
                            ActivityShareView(items: [url])
                        }
                    }

                    if isPartialSphere && hdrBuffer != nil && bounds != nil && viewMode == 1 {
                        Button {
                            saveCroppedFlatHDR()
                        } label: {
                            Label("Save Cropped HDR", systemImage: "crop")
                                .font(.subheadline.weight(.bold))
                                .foregroundStyle(settings.accentForeground)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 11)
                                .background(accentGold, in: Capsule())
                        }
                    } else {
                        Button {
                            save360ToPhotos()
                        } label: {
                            Label("Save 360° HDR", systemImage: "photo.badge.arrow.down")
                                .font(.subheadline.weight(.bold))
                                .foregroundStyle(settings.accentForeground)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 11)
                                .background(accentGold, in: Capsule())
                        }
                    }
                }
                .padding(.bottom, 24)
            }
        }
        .fontDesign(settings.fontStyle.design)
        .onAppear {
            if isPartialSphere {
                prepareCroppedIfNeeded()
            }
        }
    }

    @ViewBuilder
    private func modeChip(title: String, index: Int) -> some View {
        Button {
            if index == 1 { prepareCroppedIfNeeded() }
            withAnimation(.easeInOut(duration: 0.2)) { viewMode = index }
        } label: {
            Text(title)
                .font(.caption.bold())
                .foregroundStyle(viewMode == index ? settings.accentForeground : settings.primaryText.opacity(0.82))
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(viewMode == index ? accentGold : Color.clear, in: Capsule())
        }
    }

    // MARK: - Straighten & Set Front View Panel
    private var straightenControlPanel: some View {
        VStack(spacing: 10) {
            HStack {
                Text("STRAIGHTEN & FRONT VIEW")
                    .font(.system(size: 10, weight: .bold).monospacedDigit())
                    .foregroundStyle(settings.secondaryText)
                Spacer()
                Button("Reset") {
                    straightenRollDeg = 0
                    straightenPitchDeg = 0
                    straightenYawDeg = 0
                }
                .font(.caption2.weight(.bold))
                .foregroundStyle(accentGold)

                Button {
                    applyStraightenAndSave()
                } label: {
                    Text(isExportingTransform ? "Saving…" : "Apply & Save")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(settings.accentForeground)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(accentGold, in: Capsule())
                }
                .disabled(isExportingTransform || (abs(straightenRollDeg) < 0.2 && abs(straightenPitchDeg) < 0.2 && abs(straightenYawDeg) < 0.2))
            }

            sliderRow(title: "Roll", value: $straightenRollDeg, range: -30...30, suffix: "°")
            sliderRow(title: "Pitch", value: $straightenPitchDeg, range: -30...30, suffix: "°")
            sliderRow(title: "Front Yaw", value: $straightenYawDeg, range: -180...180, suffix: "°")
        }
        .padding(14)
        .smokedGlassBackground(RoundedRectangle(cornerRadius: 18, style: .continuous), darkness: 0.36)
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(Color.white.opacity(0.16), lineWidth: 0.5))
    }

    private func sliderRow(
        title: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        suffix: String
    ) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(settings.primaryText)
                .frame(width: 60, alignment: .leading)
            Slider(value: value, in: range)
                .tint(accentGold)
            Text(String(format: "%.1f%@", value.wrappedValue, suffix))
                .font(.system(size: 10, weight: .bold).monospacedDigit())
                .foregroundStyle(accentGold)
                .frame(width: 48, alignment: .trailing)
        }
    }

    private func applyStraightenAndSave() {
        guard !isExportingTransform else { return }
        isExportingTransform = true
        let img = edrImage
        let roll = Float(straightenRollDeg)
        let pitch = Float(straightenPitchDeg)
        let yaw = Float(straightenYawDeg)

        Task {
            let result: (Data, Int, Int)? = await Task.detached(priority: .userInitiated) {
                guard let rotated = SphereTransformEngine.rotateEquirectangular(
                    image: img,
                    rollDeg: roll,
                    pitchDeg: pitch,
                    yawDeg: yaw
                ), let rawJPEG = rotated.jpegData(compressionQuality: 0.94) else {
                    return nil
                }
                let w = Int(rotated.size.width * rotated.scale)
                let h = Int(rotated.size.height * rotated.scale)
                let gpano = GPanoMetadataWriter.embedGPanoXMP(
                    jpegData: rawJPEG,
                    width: w,
                    height: h,
                    engineName: "Orbis Level"
                )
                return (gpano, w, h)
            }.value

            await MainActor.run { isExportingTransform = false }
            if let (gpano, w, h) = result {
                _ = GPanoMetadataWriter.saveLocally(jpegData: gpano, width: w, height: h, engineTag: "Level")
                let ok = await GPanoMetadataWriter.saveToPhotosLibrary(jpegData: gpano)
                showBanner(ok ? "Saved Straightened 360° to Photos!" : "Saved locally")
            }
        }
    }

    private func prepareCroppedIfNeeded() {
        guard croppedEDRImage == nil, let buf = hdrBuffer, let b = bounds else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            let cropped = HDRProcessor.crop(buf, bounds: b)
            if let bundle = HDRProcessor.exportHDRBundle(from: cropped) {
                DispatchQueue.main.async {
                    self.croppedEDRImage = bundle.edr
                    self.croppedJPEGData = bundle.gainMapJPEG
                }
            }
        }
    }

    private func saveCroppedFlatHDR() {
        Task {
            if croppedJPEGData == nil, let buf = hdrBuffer, let b = bounds {
                let cropped = HDRProcessor.crop(buf, bounds: b)
                if let bundle = HDRProcessor.exportHDRBundle(from: cropped) {
                    croppedJPEGData = bundle.gainMapJPEG
                    croppedEDRImage = bundle.edr
                }
            }
            if let data = croppedJPEGData {
                let ok = await GPanoMetadataWriter.saveToPhotosLibrary(jpegData: data)
                showBanner(ok ? "Saved Cropped EDR HDR to Photos" : "Photos permission needed")
            }
        }
    }

    private func save360ToPhotos() {
        Task {
            if let url = fileURL, let data = try? Data(contentsOf: url) {
                let ok = await GPanoMetadataWriter.saveToPhotosLibrary(jpegData: data)
                showBanner(ok ? "Saved 360° EDR HDR to Photos" : "Photos permission needed")
            }
        }
    }

    private func showBanner(_ text: String) {
        withAnimation { savedBanner = text }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.4) {
            withAnimation { savedBanner = nil }
        }
    }
}

// MARK: - 3D Equirectangular Straighten Engine
private enum SphereTransformEngine {
    static func rotateEquirectangular(image: UIImage, rollDeg: Float, pitchDeg: Float, yawDeg: Float) -> UIImage? {
        guard let (srcBytes, srcW, srcH) = extractRGBA(image) else { return nil }
        let outW = min(srcW, 8192)
        let outH = outW / 2
        var dst = [UInt8](repeating: 255, count: outW * outH * 4)

        let qYaw = simd_quatf(angle: yawDeg * .pi / 180.0, axis: SIMD3<Float>(0, 1, 0))
        let qPitch = simd_quatf(angle: pitchDeg * .pi / 180.0, axis: SIMD3<Float>(1, 0, 0))
        let qRoll = simd_quatf(angle: rollDeg * .pi / 180.0, axis: SIMD3<Float>(0, 0, 1))
        let q = (qYaw * qPitch * qRoll).inverse

        for y in 0..<outH {
            let v = (Float(y) + 0.5) / Float(outH)
            let lat = (0.5 - v) * .pi
            let cosLat = cosf(lat)
            let sinLat = sinf(lat)
            let row = y * outW

            for x in 0..<outW {
                let u = (Float(x) + 0.5) / Float(outW)
                let lon = (u - 0.5) * 2.0 * .pi
                let dir = SIMD3<Float>(sinf(lon) * cosLat, sinLat, cosf(lon) * cosLat)
                let rdir = q.act(dir)

                let rLon = atan2f(rdir.x, rdir.z)
                let rLat = asinf(max(-1.0, min(1.0, rdir.y)))
                var su = (rLon / (2.0 * .pi)) + 0.5
                su = su - floorf(su)
                let sv = max(0.0, min(0.9999, 0.5 - (rLat / .pi)))

                sampleBilinear(src: srcBytes, srcW: srcW, srcH: srcH, u: su, v: sv, dst: &dst, dstOffset: (row + x) * 4)
            }
        }
        return makeUIImage(fromRGBA: dst, width: outW, height: outH)
    }

    private static func extractRGBA(_ image: UIImage) -> ([UInt8], Int, Int)? {
        guard let cg = image.cgImage else { return nil }
        let w = min(cg.width, 8192)
        let h = max(2, Int(round(Double(cg.height) * Double(w) / Double(max(1, cg.width)))))
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &bytes,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        return (bytes, w, h)
    }

    private static func sampleBilinear(src: [UInt8], srcW: Int, srcH: Int, u: Float, v: Float, dst: inout [UInt8], dstOffset: Int) {
        let fx = u * Float(srcW - 1)
        let fy = v * Float(srcH - 1)
        let x0 = Int(fx)
        let y0 = Int(fy)
        let x1 = (x0 + 1) % srcW
        let y1 = min(srcH - 1, y0 + 1)
        let tx = fx - Float(x0)
        let ty = fy - Float(y0)

        let i00 = (y0 * srcW + x0) * 4
        let i10 = (y0 * srcW + x1) * 4
        let i01 = (y1 * srcW + x0) * 4
        let i11 = (y1 * srcW + x1) * 4
        let w00 = (1 - tx) * (1 - ty), w10 = tx * (1 - ty)
        let w01 = (1 - tx) * ty,       w11 = tx * ty

        dst[dstOffset]     = UInt8(min(255, Float(src[i00]) * w00 + Float(src[i10]) * w10 + Float(src[i01]) * w01 + Float(src[i11]) * w11))
        dst[dstOffset + 1] = UInt8(min(255, Float(src[i00 + 1]) * w00 + Float(src[i10 + 1]) * w10 + Float(src[i01 + 1]) * w01 + Float(src[i11 + 1]) * w11))
        dst[dstOffset + 2] = UInt8(min(255, Float(src[i00 + 2]) * w00 + Float(src[i10 + 2]) * w10 + Float(src[i01 + 2]) * w01 + Float(src[i11 + 2]) * w11))
        dst[dstOffset + 3] = 255
    }

    private static func makeUIImage(fromRGBA bytes: [UInt8], width: Int, height: Int) -> UIImage? {
        var copy = bytes
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &copy,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let cg = ctx.makeImage() else { return nil }
        return UIImage(cgImage: cg)
    }
}

/// True EDR UIImageView wrapper guaranteeing iOS 17+ preferredImageDynamicRange = .high for >1.0 XDR highlights
private struct FlatHDRImageView: UIViewRepresentable {
    let image: UIImage

    func makeUIView(context: Context) -> UIImageView {
        let iv = UIImageView(image: image)
        iv.contentMode = .scaleAspectFit
        iv.clipsToBounds = true
        iv.backgroundColor = .clear
        iv.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        iv.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        iv.setContentHuggingPriority(.defaultLow, for: .horizontal)
        iv.setContentHuggingPriority(.defaultLow, for: .vertical)
        if #available(iOS 17.0, *) {
            iv.preferredImageDynamicRange = .high
        }
        return iv
    }

    func updateUIView(_ uiView: UIImageView, context: Context) {
        if uiView.image !== image {
            uiView.image = image
        }
        if #available(iOS 17.0, *) {
            uiView.preferredImageDynamicRange = .high
        }
    }
}

/// True EDR Flat HDR viewer with pinch-to-zoom, double-tap & clamped pan using UIImageView.preferredImageDynamicRange = .high!
private struct ZoomableFlatHDRView: View {
    let image: UIImage
    @State private var scale: CGFloat = 1.0
    @State private var offset: CGSize = .zero
    @State private var lastScale: CGFloat = 1.0
    @State private var lastOffset: CGSize = .zero

    var body: some View {
        GeometryReader { geo in
            FlatHDRImageView(image: image)
                .frame(width: geo.size.width, height: geo.size.height)
                .scaleEffect(scale)
                .offset(offset)
                .contentShape(Rectangle())
                .onTapGesture(count: 2) {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                        if scale > 1.05 {
                            scale = 1.0; lastScale = 1.0
                            offset = .zero; lastOffset = .zero
                        } else {
                            scale = 2.5; lastScale = 2.5
                        }
                    }
                }
                .gesture(
                    MagnificationGesture()
                        .onChanged { val in
                            scale = max(1.0, min(6.0, lastScale * val))
                        }
                        .onEnded { _ in
                            lastScale = scale
                            if scale <= 1.02 {
                                withAnimation(.spring()) {
                                    scale = 1.0; lastScale = 1.0
                                    offset = .zero; lastOffset = .zero
                                }
                            }
                        }
                )
                .simultaneousGesture(
                    DragGesture()
                        .onChanged { val in
                            guard scale > 1.02 else { return }
                            let maxX = geo.size.width * (scale - 1.0) * 0.5
                            let maxY = geo.size.height * (scale - 1.0) * 0.5
                            let nx = max(-maxX, min(maxX, lastOffset.width + val.translation.width))
                            let ny = max(-maxY, min(maxY, lastOffset.height + val.translation.height))
                            offset = CGSize(width: nx, height: ny)
                        }
                        .onEnded { _ in
                            lastOffset = offset
                        }
                )
        }
        .clipped()
    }
}

/// v14.2.2 Native 120fps Metal (MTKView) Ray-Casted 360° True EDR Sphere Renderer:
/// Direct RGBA16Float extendedLinearDisplayP3 pipeline with zero SceneKit gamma/tonemap corruption!
/// Deep rich blacks + real >1.0..8.0x XDR highlights + zero polygon faceting.
struct SceneKitSphereView: UIViewRepresentable {
    let image: UIImage
    let initialPitchRad: Float
    @Binding var useGyro: Bool
    var rollOffsetDeg: Double = 0
    var pitchOffsetDeg: Double = 0
    var yawOffsetDeg: Double = 0

    func makeCoordinator() -> Coordinator {
        Coordinator(image: image, initialPitch: initialPitchRad)
    }

    func makeUIView(context: Context) -> MTKView {
        let mtkView = MTKView()
        mtkView.device = MTLCreateSystemDefaultDevice()
        mtkView.colorPixelFormat = .rgba16Float
        mtkView.framebufferOnly = true
        mtkView.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        mtkView.preferredFramesPerSecond = 120
        mtkView.enableSetNeedsDisplay = false
        mtkView.isPaused = false
        mtkView.backgroundColor = .black

        var layerCSName = "default"
        if let metalLayer = mtkView.layer as? CAMetalLayer {
            metalLayer.wantsExtendedDynamicRangeContent = true
            metalLayer.pixelFormat = .rgba16Float
            if let extP3 = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3) {
                metalLayer.colorspace = extP3
                layerCSName = "extendedLinearDisplayP3"
            }
        }

        context.coordinator.setupMetal(view: mtkView, layerCSName: layerCSName)
        mtkView.delegate = context.coordinator

        let pan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handlePan(_:)))
        let pinch = UIPinchGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handlePinch(_:)))
        mtkView.addGestureRecognizer(pan)
        mtkView.addGestureRecognizer(pinch)

        return mtkView
    }

    func updateUIView(_ uiView: MTKView, context: Context) {
        context.coordinator.setGyroEnabled(useGyro)
        context.coordinator.rollOffsetRad = Float(rollOffsetDeg * .pi / 180.0)
        context.coordinator.pitchOffsetRad = Float(pitchOffsetDeg * .pi / 180.0)
        context.coordinator.yawOffsetRad = Float(yawOffsetDeg * .pi / 180.0)
    }

    static func dismantleUIView(_ uiView: MTKView, coordinator: Coordinator) {
        coordinator.setGyroEnabled(false)
        uiView.isPaused = true
    }

    final class Coordinator: NSObject, MTKViewDelegate {
        private let image: UIImage
        private var device: MTLDevice?
        private var commandQueue: MTLCommandQueue?
        private var pipelineState: MTLRenderPipelineState?
        private var texture: MTLTexture?
        private var isLinearTexture: Float = 1.0
        private var drawFrameCount: Int = 0

        private var yaw: Float = 0
        private var pitch: Float
        private var fovDeg: Float = 75
        private var gyroActive = false
        private let motion = CMMotionManager()
        private var gyroMatrix: simd_float3x3 = matrix_identity_float3x3
        private var hasGyroMatrix = false

        var rollOffsetRad: Float = 0
        var pitchOffsetRad: Float = 0
        var yawOffsetRad: Float = 0

        private struct SphereUniforms {
            var rotCol0: SIMD4<Float>
            var rotCol1: SIMD4<Float>
            var rotCol2: SIMD4<Float>
            var params: SIMD4<Float> // x=tanHalfFovY, y=aspect, z=isLinear, w=0
        }

        init(image: UIImage, initialPitch: Float) {
            self.image = image
            self.pitch = max(-.pi * 0.45, min(.pi * 0.45, initialPitch))
        }

        func setupMetal(view: MTKView, layerCSName: String) {
            guard let dev = view.device else { return }
            self.device = dev
            self.commandQueue = dev.makeCommandQueue()

            let shaderSrc = """
            #include <metal_stdlib>
            using namespace metal;

            struct Uniforms {
                float4 rotCol0;
                float4 rotCol1;
                float4 rotCol2;
                float4 params; // x=tanHalfFovY, y=aspect, z=isLinear
            };

            struct VSOut {
                float4 pos [[position]];
                float2 ndc;
            };

            vertex VSOut sphereVS(uint vid [[vertex_id]]) {
                float2 p;
                if (vid == 0) p = float2(-1.0, -1.0);
                else if (vid == 1) p = float2(3.0, -1.0);
                else p = float2(-1.0, 3.0);
                VSOut o;
                o.pos = float4(p, 0.0, 1.0);
                o.ndc = p;
                return o;
            }

            inline float srgbToLinear(float c) {
                return (c <= 0.04045) ? (c / 12.92) : pow((c + 0.055) / 1.055, 2.4);
            }

            fragment float4 sphereFS(VSOut in [[stage_in]],
                                     constant Uniforms &u [[buffer(0)]],
                                     texture2d<float> panoTex [[texture(0)]]) {
                constexpr sampler s(mag_filter::linear, min_filter::linear, address::repeat, address::clamp_to_edge);
                float tanHalfY = u.params.x;
                float aspect = u.params.y;
                float3 rayCam = normalize(float3(in.ndc.x * aspect * tanHalfY, in.ndc.y * tanHalfY, -1.0));
                float3x3 R = float3x3(u.rotCol0.xyz, u.rotCol1.xyz, u.rotCol2.xyz);
                float3 dir = normalize(R * rayCam);

                float lon = atan2(dir.x, -dir.z);
                float lat = asin(clamp(dir.y, -1.0, 1.0));
                float uCoord = fract(lon / (2.0 * M_PI_F) + 0.5);
                float vCoord = clamp(0.5 - lat / M_PI_F, 0.0005, 0.9995);

                float4 col = panoTex.sample(s, float2(uCoord, vCoord));
                if (u.params.z < 0.5) {
                    col.r = srgbToLinear(col.r);
                    col.g = srgbToLinear(col.g);
                    col.b = srgbToLinear(col.b);
                }
                return float4(max(col.rgb, float3(0.0)), 1.0);
            }
            """

            do {
                let lib = try dev.makeLibrary(source: shaderSrc, options: nil)
                let desc = MTLRenderPipelineDescriptor()
                desc.vertexFunction = lib.makeFunction(name: "sphereVS")
                desc.fragmentFunction = lib.makeFunction(name: "sphereFS")
                desc.colorAttachments[0].pixelFormat = .rgba16Float
                self.pipelineState = try dev.makeRenderPipelineState(descriptor: desc)
            } catch {
                StitchDebugLog.shared.log("Viewer360[Metal] shader error: \(error.localizedDescription)")
            }

            // Upload true RGBA16Float texture from extendedLinearP3 CGImage (or RGBA8 SDR fallback)
            var texTag = "none"
            var maxTexSample: Float = 0.0
            if let cg = image.cgImage {
                if cg.bitsPerComponent == 16 && cg.bitsPerPixel == 64 && cg.bitmapInfo.contains(.floatComponents),
                   let rawCF = cg.dataProvider?.data,
                   let ptr = CFDataGetBytePtr(rawCF) {
                    let td = MTLTextureDescriptor.texture2DDescriptor(
                        pixelFormat: .rgba16Float,
                        width: cg.width,
                        height: cg.height,
                        mipmapped: false
                    )
                    td.usage = [.shaderRead]
                    td.storageMode = .shared
                    if let tex = dev.makeTexture(descriptor: td) {
                        tex.replace(region: MTLRegionMake2D(0, 0, cg.width, cg.height),
                                    mipmapLevel: 0,
                                    withBytes: ptr,
                                    bytesPerRow: cg.bytesPerRow)
                        self.texture = tex
                        self.isLinearTexture = 1.0
                        texTag = "RGBA16F(\(cg.width)x\(cg.height))"
                        let f16Ptr = UnsafeRawPointer(ptr).assumingMemoryBound(to: Float16.self)
                        let totalF16 = (cg.bytesPerRow / 2) * cg.height
                        let step = 16 // Dense 1-in-4 pixel scan so narrow sunlit windows/bulbs are never missed!
                        var i = 0
                        while i + 2 < totalF16 {
                            let pk = max(Float(f16Ptr[i]), max(Float(f16Ptr[i + 1]), Float(f16Ptr[i + 2])))
                            if pk.isFinite && pk > maxTexSample { maxTexSample = pk }
                            i += step
                        }
                    }
                } else {
                    let w = cg.width, h = cg.height
                    var rgba = [UInt8](repeating: 255, count: w * h * 4)
                    let cs = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
                    if let ctx = CGContext(data: &rgba, width: w, height: h, bitsPerComponent: 8,
                                           bytesPerRow: w * 4, space: cs,
                                           bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
                        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
                        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: w, height: h, mipmapped: false)
                        td.usage = [.shaderRead]
                        if let tex = dev.makeTexture(descriptor: td) {
                            tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: rgba, bytesPerRow: w * 4)
                            self.texture = tex
                            self.isLinearTexture = 0.0
                            texTag = "RGBA8(\(w)x\(h))"
                            maxTexSample = 1.0
                        }
                    }
                }
            }
            let scr = UIScreen.main
            StitchDebugLog.shared.log(String(format: "Viewer360[Metal]: tex=%@ linear=%.0f layerCS=%@ maxTex=%.2f screenEDR=%.2fx/%.2fx",
                texTag, isLinearTexture, layerCSName, maxTexSample, scr.currentEDRHeadroom, scr.potentialEDRHeadroom))
        }

        private func rotX(_ a: Float) -> simd_float3x3 {
            let c = cos(a), s = sin(a)
            return simd_float3x3(columns: (
                SIMD3<Float>(1, 0, 0),
                SIMD3<Float>(0, c, s),
                SIMD3<Float>(0, -s, c)
            ))
        }

        private func rotY(_ a: Float) -> simd_float3x3 {
            let c = cos(a), s = sin(a)
            return simd_float3x3(columns: (
                SIMD3<Float>(c, 0, -s),
                SIMD3<Float>(0, 1, 0),
                SIMD3<Float>(s, 0, c)
            ))
        }

        private func rotZ(_ a: Float) -> simd_float3x3 {
            let c = cos(a), s = sin(a)
            return simd_float3x3(columns: (
                SIMD3<Float>(c, s, 0),
                SIMD3<Float>(-s, c, 0),
                SIMD3<Float>(0, 0, 1)
            ))
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

        func draw(in view: MTKView) {
            guard let queue = commandQueue,
                  let pipe = pipelineState,
                  let tex = texture,
                  let rpd = view.currentRenderPassDescriptor,
                  let drawable = view.currentDrawable,
                  let cmd = queue.makeCommandBuffer(),
                  let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else { return }

            let ds = view.drawableSize
            let aspect = Float(max(1.0, ds.width) / max(1.0, ds.height))
            let tanHalfY = tan(fovDeg * 0.5 * .pi / 180.0)

            let camR: simd_float3x3
            if gyroActive && hasGyroMatrix {
                camR = gyroMatrix
            } else {
                camR = rotY(-yaw) * rotX(pitch)
            }
            let straightenInv = rotZ(-rollOffsetRad) * rotX(-pitchOffsetRad) * rotY(-yawOffsetRad)
            let R = straightenInv * camR

            var uniforms = SphereUniforms(
                rotCol0: SIMD4<Float>(R.columns.0, 0),
                rotCol1: SIMD4<Float>(R.columns.1, 0),
                rotCol2: SIMD4<Float>(R.columns.2, 0),
                params: SIMD4<Float>(tanHalfY, aspect, isLinearTexture, 0)
            )

            enc.setRenderPipelineState(pipe)
            enc.setFragmentBytes(&uniforms, length: MemoryLayout<SphereUniforms>.stride, index: 0)
            enc.setFragmentTexture(tex, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            enc.endEncoding()
            cmd.present(drawable)
            cmd.commit()
            drawFrameCount += 1
            if drawFrameCount == 30 {
                let scr = UIScreen.main
                StitchDebugLog.shared.log(String(format: "Viewer360[Metal-Live@30f]: screenEDR=%.2fx/%.2fx",
                    scr.currentEDRHeadroom, scr.potentialEDRHeadroom))
            }
        }

        @objc func handlePan(_ gesture: UIPanGestureRecognizer) {
            guard !gyroActive else { return }
            let t = gesture.translation(in: gesture.view)
            gesture.setTranslation(.zero, in: gesture.view)
            // Dragging right moves the 360° scene right (natural pan direction)
            yaw -= Float(t.x) * 0.0045
            pitch = max(-.pi * 0.48, min(.pi * 0.48, pitch + Float(t.y) * 0.0045))
        }

        @objc func handlePinch(_ gesture: UIPinchGestureRecognizer) {
            let scale = Float(gesture.scale)
            gesture.scale = 1.0
            fovDeg = max(35, min(105, fovDeg / max(0.5, min(2.0, scale))))
        }

        func setGyroEnabled(_ enabled: Bool) {
            guard enabled != gyroActive else { return }
            gyroActive = enabled
            if enabled {
                guard motion.isDeviceMotionAvailable else { return }
                motion.deviceMotionUpdateInterval = 1.0 / 60.0
                motion.startDeviceMotionUpdates(using: .xArbitraryZVertical, to: .main) { [weak self] data, _ in
                    guard let self = self, let m = data?.attitude.rotationMatrix else { return }
                    let r = SIMD3<Float>(Float(m.m11), Float(m.m31), Float(-m.m21))
                    let u = SIMD3<Float>(Float(m.m12), Float(m.m32), Float(-m.m22))
                    let b = SIMD3<Float>(Float(m.m13), Float(m.m33), Float(-m.m23))
                    self.gyroMatrix = simd_float3x3(columns: (r, u, b))
                    self.hasGyroMatrix = true
                }
            } else {
                motion.stopDeviceMotionUpdates()
                hasGyroMatrix = false
            }
        }
    }
}

struct ActivityShareView: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
