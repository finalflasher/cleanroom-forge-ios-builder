import simd
import SwiftUI
import SceneKit
import CoreMotion

struct SphereViewer360Sheet: View {
    let image: UIImage
    let fileURL: URL?
    @Environment(\.dismiss) private var dismiss

    @State private var useGyro = false
    @State private var showShareSheet = false
    @State private var savedBanner: String?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            SceneKitSphereView(image: image, useGyro: $useGyro)
                .ignoresSafeArea()

            VStack {
                HStack(spacing: 12) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 40, height: 40)
                            .background(.ultraThinMaterial, in: Circle())
                    }

                    Spacer()

                    Text("360° PhotoSphere")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: Capsule())

                    Spacer()

                    Button {
                        useGyro.toggle()
                    } label: {
                        Image(systemName: useGyro ? "gyroscope" : "hand.draw")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(useGyro ? .cyan : .white)
                            .frame(width: 40, height: 40)
                            .background(.ultraThinMaterial, in: Circle())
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
                        .background(.cyan, in: Capsule())
                        .padding(.top, 8)
                        .transition(.opacity)
                }

                Spacer()

                HStack(spacing: 14) {
                    if let url = fileURL {
                        Button {
                            showShareSheet = true
                        } label: {
                            Label("Share 360°", systemImage: "square.and.arrow.up")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 18)
                                .padding(.vertical, 12)
                                .background(.ultraThinMaterial, in: Capsule())
                        }
                        .sheet(isPresented: $showShareSheet) {
                            ActivityShareView(items: [url])
                        }
                    }

                    Button {
                        Task {
                            if let url = fileURL, let data = try? Data(contentsOf: url) {
                                let ok = await GPanoMetadataWriter.saveToPhotosLibrary(jpegData: data)
                                await MainActor.run {
                                    withAnimation {
                                        savedBanner = ok ? "Saved with GPano 360° to Photos" : "Photos permission needed"
                                    }
                                }
                            } else if let raw = image.jpegData(compressionQuality: 0.92), let cg = image.cgImage {
                                let xmp = GPanoMetadataWriter.embedGPanoXMP(jpegData: raw, width: cg.width, height: cg.height)
                                let ok = await GPanoMetadataWriter.saveToPhotosLibrary(jpegData: xmp)
                                await MainActor.run {
                                    withAnimation {
                                        savedBanner = ok ? "Saved with GPano 360° to Photos" : "Photos permission needed"
                                    }
                                }
                            }
                            try? await Task.sleep(nanoseconds: 2_500_000_000)
                            await MainActor.run { withAnimation { savedBanner = nil } }
                        }
                    } label: {
                        Label("Save to Photos", systemImage: "photo.badge.arrow.down")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 12)
                            .background(.cyan, in: Capsule())
                    }
                }
                .padding(.bottom, 28)
            }
        }
    }
}

struct SceneKitSphereView: UIViewRepresentable {
    let image: UIImage
    @Binding var useGyro: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> SCNView {
        let scnView = SCNView()
        scnView.backgroundColor = .black
        scnView.antialiasingMode = .multisampling4X

        let scene = SCNScene()
        scnView.scene = scene

        // Inside-out textured sphere
        let sphere = SCNSphere(radius: 10.0)
        sphere.segmentCount = 96
        let mat = SCNMaterial()
        mat.diffuse.contents = image
        mat.isDoubleSided = true
        mat.cullMode = .front
        mat.lightingModel = .constant
        // Mirror horizontally for inside-out viewing
        mat.diffuse.contentsTransform = SCNMatrix4Translate(SCNMatrix4MakeScale(-1, 1, 1), 1, 0, 0)
        mat.diffuse.wrapS = .repeat
        sphere.materials = [mat]

        let sphereNode = SCNNode(geometry: sphere)
        scene.rootNode.addChildNode(sphereNode)

        let cameraNode = SCNNode()
        let cam = SCNCamera()
        cam.fieldOfView = 75
        cam.zNear = 0.1
        cam.zFar = 50
        cameraNode.camera = cam
        cameraNode.position = SCNVector3(0, 0, 0)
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
        private var pitch: Float = 0
        private var gyroActive = false
        private let motion = CMMotionManager()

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
                    let finalQ = rotX * gq
                    node.simdOrientation = finalQ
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
