import CoreImage
import UIKit

class ImageProcessor {
    static func generateHDR(images: [CIImage]) -> CIImage? {
        guard !images.isEmpty else { return nil }
        let filter = CIFilter(name: "CIMaximumCompositing")
        var output = images.first
        for img in images.dropFirst() {
            filter?.setValue(output, forKey: kCIInputImageKey)
            filter?.setValue(img, forKey: kCIInputBackgroundImageKey)
            output = filter?.outputImage
        }
        return output
    }
}
