import SwiftUI
import AVFoundation
import CoreMotion

struct CameraView: View {
    @StateObject private var cameraManager = CameraManager()
    @StateObject private var motionManager = MotionManager()
    @StateObject private var appState = AppState()
    
    var body: some View {
        ZStack {
            CameraPreview(session: cameraManager.session)
                .ignoresSafeArea()
            
            // Google Street View / Photo Sphere Gyroscope Target Guides Overlay
            VStack {
                // Top Status & Instruction Bar
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("SPHEROCAM HDR")
                            .font(.headline)
                            .fontWeight(.bold)
                            .foregroundColor(.white)
                        Text(appState.isCapturing ? "Capturing Bracketed HDR..." : "Align dot with circle guide")
                            .font(.caption)
                            .foregroundColor(appState.isCapturing ? .yellow : .white.opacity(0.8))
                    }
                    Spacer()
                    Button(action: {
                        appState.reset()
                        motionManager.resetReference()
                    }) {
                        Image(systemName: "arrow.counterclockwise.circle.fill")
                        .font(.title2)
                        .foregroundColor(.white)
                    }
                }
                .padding()
                .background(.black.opacity(0.4))
                .cornerRadius(12)
                .padding(.horizontal)
                .padding(.top, 40)
                
                Spacer()
                
                // Center Gyroscope Target Reticle (Google Camera Photosphere Style)
                ZStack {
                    // Outer target ring
                    Circle()
                        .stroke(Color.white.opacity(0.6), lineWidth: 3)
                        .frame(width: 120, height: 120)
                    
                    // Center crosshair dot
                    Circle()
                        .fill(Color.orange)
                        .frame(width: 16, height: 16)
                    
                    // Dynamic Gyro Target guided by motion attitude (Google Camera Photosphere 360 mapping)
                    Group {
                        if let attitude = motionManager.attitude {
                            // Map radians to 360 degree viewport movement (multiplier scales sensitivity for full sphere navigation)
                            let yawOffset = CGFloat(attitude.yaw * 80)
                            let pitchOffset = CGFloat(-attitude.pitch * 80)
                            
                            Circle()
                                .stroke(Color.cyan, lineWidth: 3)
                                .frame(width: 48, height: 48)
                                .offset(x: yawOffset, y: pitchOffset)
                                .animation(.linear(duration: 0.05), value: yawOffset)
                                .animation(.linear(duration: 0.05), value: pitchOffset)
                        } else {
                            Circle()
                                .stroke(Color.cyan.opacity(0.5), lineWidth: 3)
                                .frame(width: 48, height: 48)
                        }
                    }
                }
                .frame(height: 220)
                
                Spacer()
                
                // Bottom Controls
                HStack(spacing: 40) {
                    VStack {
                        Text("PITCH")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundColor(.white.opacity(0.7))
                        Text(String(format: "%.1f°", (motionManager.attitude?.pitch ?? 0) * 180 / .pi))
                            .font(.system(size: 14, weight: .semibold, design: .monospaced))
                            .foregroundColor(.white)
                    }
                    
                    Button(action: {
                        appState.toggleCapture()
                        cameraManager.captureHDRSequence()
                    }) {
                        ZStack {
                            Circle()
                                .fill(Color.white)
                                .frame(width: 80, height: 80)
                            Circle()
                                .stroke(Color.red, lineWidth: 4)
                                .frame(width: 72, height: 72)
                            if cameraManager.isCapturingHDR {
                                ProgressView()
                            }
                        }
                    }
                    
                    VStack {
                        Text("YAW")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundColor(.white.opacity(0.7))
                        Text(String(format: "%.1f°", (motionManager.attitude?.yaw ?? 0) * 180 / .pi))
                            .font(.system(size: 14, weight: .semibold, design: .monospaced))
                            .foregroundColor(.white)
                    }
                }
                .padding(.bottom, 40)
            }
        }
        .onAppear {
            cameraManager.start()
        }
    }
}
