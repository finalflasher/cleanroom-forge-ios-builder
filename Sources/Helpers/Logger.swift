import Foundation

struct SpheroLogger {
    static func log(_ message: String) {
        let timestamp = Date().description
        print("[SpheroCam] \(timestamp): \(message)")
    }
    
    static func error(_ message: String) {
        print("[SpheroCam ERROR] \(message)")
    }
}