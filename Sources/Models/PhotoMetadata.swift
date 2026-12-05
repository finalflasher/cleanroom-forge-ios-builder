import Foundation
import SwiftData

@Model
class PhotoMetadata {
    var id: UUID
    var timestamp: Date
    var yaw: Double
    var pitch: Double
    var roll: Double
    var imagePath: String
    
    init(id: UUID = UUID(), timestamp: Date = Date(), yaw: Double = 0.0, pitch: Double = 0.0, roll: Double = 0.0, imagePath: String = "") {
        self.id = id
        self.timestamp = timestamp
        self.yaw = yaw
        self.pitch = pitch
        self.roll = roll
        self.imagePath = imagePath
    }
    
    func isValid() -> Bool {
        return yaw >= -Double.pi && yaw <= Double.pi && pitch >= -Double.pi/2 && pitch <= Double.pi/2
    }
    
    func exportDictionary() -> [String: Any] {
        return [
            "id": id.uuidString,
            "yaw": yaw,
            "pitch": pitch,
            "roll": roll
        ]
    }
}