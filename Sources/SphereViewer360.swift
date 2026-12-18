import simd
import SwiftUI
import SceneKit
import CoreMotion
import QuartzCore
import Metal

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
        iv.backgroundColor = .clear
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

/// True EDR Flat HDR viewer with pinch-to-zoom & pan using UIImageView.preferredImageDynamicRange = .high!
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
                            offset = CGSize(
                                width: lastOffset.width + val.translation.width,
                                height: lastOffset.height + val.translation.height
                            )
                        }
                        .onEnded { _ in
                            lastOffset = offset
                        }
                )
        }
    }
}

struct SceneKitSphereView: UIViewRepresentable {
    let image: UIImage
    let initialPitchRad: Float
    @Binding var useGyro: Bool
    var rollOffsetDeg: Double = 0
    var pitchOffsetDeg: Double = 0
    var yawOffsetDeg: Double = 0

    func makeCoordinator() -> Coordinator {
        Coordinator(initialPitch: initialPitchRad)
    }

    func makeUIView(context: Context) -> SCNView {
        let scnView = SCNView()
        scnView.backgroundColor = .black
        scnView.antialiasingMode = .multisampling4X

        var layerCSName = "default"
        if let metalLayer = scnView.layer as? CAMetalLayer {
            metalLayer.wantsExtendedDynamicRangeContent = true
            metalLayer.pixelFormat = .rgba16Float
            if let extP3 = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3) {
                metalLayer.colorspace = extP3
                layerCSName = "extendedLinearDisplayP3"
            }
        }

        let scene = SCNScene()
        scnView.scene = scene

        // v14.2.1: Upload true 16-bit float RGBA16Float MTLTexture directly from extendedLinearP3 CGImage
        // so real >1.0..6.0 XDR highlights reach the iPhone XDR display without SceneKit clamping to 1.0 SDR!
        var uploadedMTLTex: MTLTexture? = nil
        if let device = scnView.device,
           let cg = image.cgImage,
           cg.bitsPerComponent == 16,
           cg.bitsPerPixel == 64,
           cg.bitmapInfo.contains(.floatComponents),
           let rawCF = cg.dataProvider?.data {
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba16Float,
                width: cg.width,
                height: cg.height,
                mipmapped: false
            )
            desc.usage = [.shaderRead]
            desc.storageMode = .shared
            if let tex = device.makeTexture(descriptor: desc),
               let ptr = CFDataGetBytePtr(rawCF) {
                tex.replace(
                    region: MTLRegionMake2D(0, 0, cg.width, cg.height),
                    mipmapLevel: 0,
                    withBytes: ptr,
                    bytesPerRow: cg.bytesPerRow
                )
                uploadedMTLTex = tex
            }
        }

        let scr = UIScreen.main
        if let tex = uploadedMTLTex {
            StitchDebugLog.shared.log(String(format: "Viewer360: tex=MTL_RGBA16F(%dx%d) layerCS=%@ camWantsHDR=false screenEDR=%.2fx/%.2fx",
                tex.width, tex.height, layerCSName, scr.currentEDRHeadroom, scr.potentialEDRHeadroom))
        } else {
            let bpc = image.cgImage?.bitsPerComponent ?? 0
            StitchDebugLog.shared.log(String(format: "Viewer360: tex=UIImage(bpc=%d) layerCS=%@ camWantsHDR=false screenEDR=%.2fx/%.2fx",
                bpc, layerCSName, scr.currentEDRHeadroom, scr.potentialEDRHeadroom))
        }

        let sphere = SCNSphere(radius: 10.0)
        sphere.segmentCount = 96
        let mat = SCNMaterial()
        mat.diffuse.contents = uploadedMTLTex ?? image
        mat.isDoubleSided = true
        mat.cullMode = .front
        mat.lightingModel = .constant
        mat.diffuse.contentsTransform = SCNMatrix4Translate(SCNMatrix4MakeScale(-1, 1, 1), 0.5, 0, 0)
        mat.diffuse.wrapS = .repeat
        sphere.materials = [mat]

        let sphereNode = SCNNode(geometry: sphere)
        scene.rootNode.addChildNode(sphereNode)

        let cameraNode = SCNNode()
        let cam = SCNCamera()
        cam.fieldOfView = 75
        cam.zNear = 0.1
        cam.zFar = 50
        // CRITICAL: cam.wantsHDR = false disables SceneKit's SDR filmic tonemapper so >1.0 linear floats
        // pass straight through the extendedLinearDisplayP3 rgba16Float CAMetalLayer to the XDR screen!
        cam.wantsHDR = false
        cam.wantsExposureAdaptation = false
        cameraNode.camera = cam
        cameraNode.position = SCNVector3(0, 0, 0)
        cameraNode.eulerAngles = SCNVector3(initialPitchRad, 0, 0)
        scene.rootNode.addChildNode(cameraNode)
        scnView.pointOfView = cameraNode

        context.coordinator.sphereNode = sphereNode
        context.coordinator.cameraNode = cameraNode
        context.coordinator.camera = cam

        let pan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handlePan(_:)))
        let pinch = UIPinchGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handlePinch(_:)))
        scnView.addGestureRecognizer(pan)
        scnView.addGestureRecognizer(pinch)

        return scnView
    }

    func updateUIView(_ uiView: SCNView, context: Context) {
        context.coordinator.setGyroEnabled(useGyro)
        context.coordinator.sphereNode?.eulerAngles = SCNVector3(
            Float(pitchOffsetDeg * .pi / 180.0),
            Float(yawOffsetDeg * .pi / 180.0),
            Float(rollOffsetDeg * .pi / 180.0)
        )
    }

    static func dismantleUIView(_ uiView: SCNView, coordinator: Coordinator) {
        coordinator.setGyroEnabled(false)
    }

    final class Coordinator: NSObject {
        weak var sphereNode: SCNNode?
        weak var cameraNode: SCNNode?
        weak var camera: SCNCamera?
        private var yaw: Float = 0
        private var pitch: Float
        private var gyroActive = false
        private let motion = CMMotionManager()

        init(initialPitch: Float) {
            self.pitch = max(-.pi * 0.45, min(.pi * 0.45, initialPitch))
        }

        @objc func handlePan(_ gesture: UIPanGestureRecognizer) {
            guard !gyroActive else { return }
            let t = gesture.translation(in: gesture.view)
            gesture.setTranslation(.zero, in: gesture.view)

            yaw += Float(t.x) * 0.0045
            pitch = max(-.pi * 0.48, min(.pi * 0.48, pitch + Float(t.y) * 0.0045))
            cameraNode?.eulerAngles = SCNVector3(pitch, yaw, 0)
        }

        @objc func handlePinch(_ gesture: UIPinchGestureRecognizer) {
            guard let cam = camera else { return }
            if gesture.state == .changed {
                let nextFov = cam.fieldOfView / CGFloat(gesture.scale)
                cam.fieldOfView = max(35, min(105, nextFov))
                gesture.scale = 1.0
            }
        }

        func setGyroEnabled(_ enabled: Bool) {
            guard enabled != gyroActive else { return }
            gyroActive = enabled
            if enabled {
                guard motion.isDeviceMotionAvailable else { return }
                motion.deviceMotionUpdateInterval = 1.0 / 60.0
                motion.startDeviceMotionUpdates(using: .xArbitraryZVertical, to: .main) { [weak self] data, _ in
                    guard let q = data?.attitude.quaternion, let node = self?.cameraNode else { return }
                    let gq = simd_quatf(ix: Float(q.x), iy: Float(q.y), iz: Float(q.z), r: Float(q.w))
                    let rotX = simd_quatf(angle: -.pi / 2, axis: SIMD3<Float>(1, 0, 0))
                    node.simdOrientation = rotX * gq
                }
            } else {
                motion.stopDeviceMotionUpdates()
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
