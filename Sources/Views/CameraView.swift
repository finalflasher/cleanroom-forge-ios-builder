import SwiftUI
import AVFoundation

import AVFoundation

struct CameraView: View {
    @StateObject private var cameraManager = CameraManager()
    @StateObject private var motionManager = MotionManager()
    
    var body: some View {
        ZStack {
            CameraPreview(session: cameraManager.session)
                .ignoresSafeArea()
            VStack {
                Text("SpheroCam HDR").foregroundColor(.white)
                Spacer()
                Button(action: { cameraManager.captureHDRSequence() }) {
                    Circle().fill(Color.red).frame(width: 70, height: 70)
                }
            }
        }.onAppear { cameraManager.start() }
    }
}