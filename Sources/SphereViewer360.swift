import simd
import SwiftUI
import SceneKit
import CoreMotion
import QuartzCore

struct SphereViewer360Sheet: View {
    let edrImage: UIImage
    let fileURL: URL?
    let initialPitchRad: Float
    let hdrBuffer: HDRBuffer?
    let bounds: CaptureBounds?
    let isPartialSphere: Bool
    let isEDR: Bool

    @Environment(\.dismiss) private var dismiss

    @State private var viewMode: Int = 0 // 0 = 360° Sphere, 1 = Flat HDR (Cropped)
    @State private var useGyro = false
    @State private var showShareSheet = false
    @State private var savedBanner: String?
    @State private var croppedEDRImage: UIImage?
    @State private var croppedJPEGData: Data?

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
            Color.black.ignoresSafeArea()

            if viewMode == 0 {
                SceneKitSphereView(
                    image: edrImage,
                    initialPitchRad: initialPitchRad,
                    useGyro: $useGyro
                )
                .ignoresSafeArea()
            } else {
                ZoomableFlatHDRView(image: croppedEDRImage ?? edrImage)
                    .ignoresSafeArea()
            }

            VStack {
                HStack(spacing: 10) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 38, height: 38)
                            .background(.ultraThinMaterial, in: Circle())
                    }

                    Spacer()

                    // 360° Sphere vs Flat HDR Toggle
                    HStack(spacing: 2) {
                        Button {
                            withAnimation(.easeInOut(duration: 0.2)) { viewMode = 0 }
                        } label: {
                            Text("360°")
                                .font(.caption.bold())
                                .foregroundStyle(viewMode == 0 ? .black : .white.opacity(0.8))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(viewMode == 0 ? accentGold : Color.clear, in: Capsule())
                        }
                        Button {
                            prepareCroppedIfNeeded()
                            withAnimation(.easeInOut(duration: 0.2)) { viewMode = 1 }
                        } label: {
                            Text(isPartialSphere ? "Flat Crop" : "Flat HDR")
                                .font(.caption.bold())
                                .foregroundStyle(viewMode == 1 ? .black : .white.opacity(0.8))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(viewMode == 1 ? accentGold : Color.clear, in: Capsule())
                        }
                    }
                    .padding(3)
                    .background(.ultraThinMaterial, in: Capsule())

                    if isEDR {
                        Text("EDR")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 4)
                            .background(accentGold, in: Capsule())
                    }

                    Spacer()

                    if viewMode == 0 {
                        Button {
                            useGyro.toggle()
                        } label: {
                            Image(systemName: useGyro ? "gyroscope" : "hand.draw")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(useGyro ? accentGold : .white)
                                .frame(width: 38, height: 38)
                                .background(.ultraThinMaterial, in: Circle())
                        }
                    } else {
                        Color.clear.frame(width: 38, height: 38)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)

                if let msg = savedBanner {
                    Text(msg)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(accentGold, in: Capsule())
                        .padding(.top, 8)
                        .transition(.opacity)
                }

                Spacer()

                HStack(spacing: 12) {
                    if let url = fileURL {
                        Button {
                            showShareSheet = true
                        } label: {
                            Label("Share", systemImage: "square.and.arrow.up")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 11)
                                .background(.ultraThinMaterial, in: Capsule())
                        }
                        .sheet(isPresented: $showShareSheet) {
                            ActivityShareView(items: [url])
                        }
                    }

                    if isPartialSphere && hdrBuffer != nil && bounds != nil {
                        Button {
                            saveCroppedFlatHDR()
                        } label: {
                            Label("Save Cropped HDR", systemImage: "crop")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.black)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 11)
                                .background(accentGold, in: Capsule())
                        }
                    } else {
                        Button {
                            save360ToPhotos()
                        } label: {
                            Label("Save 360° HDR", systemImage: "photo.badge.arrow.down")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.black)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 11)
                                .background(accentGold, in: Capsule())
                        }
                    }
                }
                .padding(.bottom, 26)
            }
        }
        .onAppear {
            if isPartialSphere {
                prepareCroppedIfNeeded()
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

/// True EDR Flat HDR viewer with pinch-to-zoom & pan using SwiftUI .allowedDynamicRange(.high)!
private struct ZoomableFlatHDRView: View {
    let image: UIImage
    @State private var scale: CGFloat = 1.0
    @State private var offset: CGSize = .zero
    @State private var lastScale: CGFloat = 1.0
    @State private var lastOffset: CGSize = .zero

    var body: some View {
        GeometryReader { geo in
            Image(uiImage: image)
                .resizable()
                .allowedDynamicRange(.high)
                .scaledToFit()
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

    func makeCoordinator() -> Coordinator {
        Coordinator(initialPitch: initialPitchRad)
    }

    func makeUIView(context: Context) -> SCNView {
        let scnView = SCNView()
        scnView.backgroundColor = .black
        scnView.antialiasingMode = .multisampling4X

        // Enable true Extended Dynamic Range (EDR > 1.0) on iPhone 16 Pro Metal layer!
        if let metalLayer = scnView.layer as? CAMetalLayer {
            metalLayer.wantsExtendedDynamicRangeContent = true
            metalLayer.pixelFormat = .rgba16Float
        }

        let scene = SCNScene()
        scnView.scene = scene

        let sphere = SCNSphere(radius: 10.0)
        sphere.segmentCount = 96
        let mat = SCNMaterial()
        mat.diffuse.contents = image
        mat.isDoubleSided = true
        mat.cullMode = .front
        mat.lightingModel = .constant
        // Mirror horizontally for inside-out viewing AND shift u by +0.5 so u=0.5 (captured center)
        // faces directly down -Z (straight in front of the camera on launch — never behind you!)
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
        cam.wantsHDR = true
        cam.wantsExposureAdaptation = false
        cameraNode.camera = cam
        cameraNode.position = SCNVector3(0, 0, 0)
        cameraNode.eulerAngles = SCNVector3(initialPitchRad, 0, 0)
        scene.rootNode.addChildNode(cameraNode)
        scnView.pointOfView = cameraNode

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
    }

    static func dismantleUIView(_ uiView: SCNView, coordinator: Coordinator) {
        coordinator.setGyroEnabled(false)
    }

    final class Coordinator: NSObject {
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
