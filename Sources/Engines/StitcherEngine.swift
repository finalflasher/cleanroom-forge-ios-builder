import Foundation
import Metal
import CoreImage

class StitcherEngine {
    private let device: MTLDevice?
    private let commandQueue: MTLCommandQueue?
    private let computePipelineState: MTLComputePipelineState?
    
    init() {
        self.device = MTLCreateSystemDefaultDevice()
        self.commandQueue = device?.makeCommandQueue()
        
        guard let device = self.device, let library = device.makeDefaultLibrary() else {
            self.computePipelineState = nil
            return
        }
        
        do {
            let function = library.makeFunction(name: "equirectangular_map")
            self.computePipelineState = try function.map { try device.makeComputePipelineState(function: $0) }
        } catch {
            SpheroLogger.error("Failed to create Metal compute pipeline state: \(error)")
            self.computePipelineState = nil
        }
    }
    
    func process(frame: CIImage, completion: @escaping (CIImage?) -> Void) {
        guard let device = device, let commandQueue = commandQueue, let pipelineState = computePipelineState else {
            completion(nil)
            return
        }
        
        let width = Int(frame.extent.width)
        let height = Int(frame.extent.height)
        
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        descriptor.usage = [.shaderRead, .shaderWrite]
        
        guard let inputTexture = device.makeTexture(descriptor: descriptor),
              let outputTexture = device.makeTexture(descriptor: descriptor) else {
            completion(nil)
            return
        }
        
        let context = CIContext(mtlDevice: device)
        context.render(frame, to: inputTexture, commandBuffer: commandQueue.makeCommandBuffer()!, bounds: frame.extent, colorSpace: CGColorSpaceCreateDeviceRGB())
        
        guard let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = commandBuffer.makeComputeCommandEncoder() else {
            completion(nil)
            return
        }
        
        encoder.setComputePipelineState(pipelineState)
        encoder.setTexture(inputTexture, index: 0)
        encoder.setTexture(outputTexture, index: 1)
        
        let threadGroupSize = MTLSize(width: 16, height: 16, depth: 1)
        let threadGroups = MTLSize(width: (width + 15) / 16, height: (height + 15) / 16, depth: 1)
        
        encoder.dispatchThreadgroups(threadGroups, threadsPerThreadgroup: threadGroupSize)
        encoder.endEncoding()
        
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        
        let ciImage = CIImage(mtlTexture: outputTexture, options: nil)
        completion(ciImage)
    }
}
