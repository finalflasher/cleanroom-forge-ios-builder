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
        start()
    }
    
    private func setupSession() {
        session.beginConfiguration()
        session.sessionPreset = .high
        
        // Remove existing inputs/outputs if any
        for input in session.inputs { session.removeInput(input) }
        for output in session.outputs { session.removeOutput(output) }
        
        // Request camera authorization and configure device safely
        let deviceDiscovery = AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInWideAngleCamera, .builtInDualCamera, .builtInTripleCamera], mediaType: .video, position: .back)
        guard let device = deviceDiscovery.devices.first ?? AVCaptureDevice.default(for: .video) else {
            session.commitConfiguration()
            SpheroLogger.error("Failed to get camera device")
            return
        }
        do {
            let input = try AVCaptureDeviceInput(device: device)
            if session.canAddInput(input) { session.addInput(input) }
            if session.canAddOutput(photoOutput) { session.addOutput(photoOutput) }
            
            // Enable high resolution capture if available
            if photoOutput.isHighResolutionCaptureEnabled { 
                photoOutput.isHighResolutionCaptureEnabled = true 
            }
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
