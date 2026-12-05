import CoreMotion

class MotionManager: ObservableObject {
    private let manager = CMMotionManager()
    @Published var attitude: CMAttitude?
    private var referenceAttitude: CMAttitude? = nil
    
    init() {
        startMotion()
    }
    
    func startMotion() {
        if manager.isDeviceMotionAvailable {
            manager.deviceMotionUpdateInterval = 1.0/60.0
            manager.startDeviceMotionUpdates(to: .main) { [weak self] motion, _ in
                guard let self = self, let motion = motion else { return }
                if self.referenceAttitude == nil {
                    self.referenceAttitude = motion.attitude
                }
                // Provide attitude relative to starting anchor point for stable 360 sphere navigation (like HDReye/StreetView)
                if let ref = self.referenceAttitude {
                    let current = motion.attitude
                    current.multiply(byInverseOf: ref)
                    self.attitude = current
                } else {
                    self.attitude = motion.attitude
                }
            }
        }
    }
    
    func resetReference() {
        referenceAttitude = nil
    }
}