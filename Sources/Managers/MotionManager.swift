import CoreMotion

class MotionManager: ObservableObject {
    private let manager = CMMotionManager()
    @Published var attitude: CMAttitude?
    init() {
        if manager.isDeviceMotionAvailable {
            manager.deviceMotionUpdateInterval = 1.0/60.0
            manager.startDeviceMotionUpdates(to: .main) { motion, _ in
                self.attitude = motion?.attitude
            }
        }
    }
}