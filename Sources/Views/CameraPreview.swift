import SwiftUI
import AVFoundation

class PreviewContainerView: UIView {
    var previewLayer: AVCaptureVideoPreviewLayer?
    
    override func layoutSubviews() {
        super.layoutSubviews()
        previewLayer?.frame = bounds
    }
}

struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession
    func makeUIView(context: Context) -> UIView {
        let view = PreviewContainerView(frame: .zero)
        view.backgroundColor = .black
        let previewLayer = AVCaptureVideoPreviewLayer(session: session)
        previewLayer.videoGravity = .resizeAspectFill
        if let connection = previewLayer.connection, connection.isVideoOrientationSupported {
            connection.videoOrientation = .portrait
        }
        view.layer.addSublayer(previewLayer)
        view.previewLayer = previewLayer
        return view
    }
    func updateUIView(_ uiView: UIView, context: Context) {
        if let container = uiView as? PreviewContainerView {
            container.previewLayer?.frame = container.bounds
        }
    }
}