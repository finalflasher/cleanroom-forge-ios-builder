import Foundation
import AVFoundation
import UIKit

class CameraManager: NSObject, ObservableObject {
    let session = AVCaptureSession()
    let photoOutput = AVCapturePhotoOutput()
    @Published var isCapturingHDR = false
    
    override init() {
        super.init()
        setupSession()
    }
    
    private func setupSession() {
        session.beginConfiguration()
        session.sessionPreset = .photo
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) else {
            session.commitConfiguration()
            return
        }
        do {
            let input = try AVCaptureDeviceInput(device: device)
            if session.canAddInput(input) { session.addInput(input) }
            if session.canAddOutput(photoOutput) { session.addOutput(photoOutput) }
        } catch {
            SpheroLogger.error("Camera init error: \(error.localizedDescription)")
        }
        session.commitConfiguration()
    }
    
    func start() {
        guard !session.isRunning else { return }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.session.startRunning()
        }
    }
    
    func stop() {
        if session.isRunning {
            session.stopRunning()
        }
    }
    
    func captureHDRSequence() {
        guard !isCapturingHDR else { return }
        isCapturingHDR = true
        SpheroLogger.log("Starting HDR bracketed capture sequence...")
        
        let settings = AVCapturePhotoSettings()
        if photoOutput.isAutoStillImageStabilizationSupported {
            settings.isAutoStillImageStabilizationEnabled = true
        }
        photoOutput.capturePhoto(with: settings, delegate: self)
    }
}

extension CameraManager: AVCapturePhotoCaptureDelegate {
    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        DispatchQueue.main.async {
            self.isCapturingHDR = false
        }
        if let error = error {
            SpheroLogger.error("Photo capture failed: \(error.localizedDescription)")
            return
        }
        guard let data = photo.fileDataRepresentation() else {
            SpheroLogger.error("Failed to extract photo data representation")
            return
        }
        SpheroLogger.log("Successfully captured HDR frame! Size: \(data.count) bytes")
    }
}
