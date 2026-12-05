import Foundation
import Combine

class AppState: ObservableObject {
    @Published var isCapturing: Bool = false
    @Published var lastError: String? = nil
    
    func toggleCapture() {
        isCapturing.toggle()
        SpheroLogger.log("Capture status changed: \(isCapturing)")
    }
    
    func reportError(_ error: String) {
        self.lastError = error
        SpheroLogger.error(error)
    }
    
    func reset() {
        isCapturing = false
        lastError = nil
    }
}