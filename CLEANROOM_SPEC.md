# CLEANROOM_SPEC.md

## Architecture Overview
- **Capture Engine**: `CameraManager` (AVFoundation) handles AVCaptureSession with manual exposure/focus lock.
- **Stitching Engine**: `StitcherEngine` (Metal) performs real-time equirectangular projection mapping.
- **Motion Engine**: `MotionManager` (CoreMotion) tracks device orientation for stitching alignment.
- **Storage**: `PhotoManager` (SwiftData) saves spherical metadata and HDR assets.

## File Plan
- `Sources/App.swift`: Root entry point.
- `Sources/Managers/CameraManager.swift`: AVCaptureSession configuration.
- `Sources/Managers/MotionManager.swift`: Device attitude tracking (CMAttitude).
- `Sources/Engines/StitcherEngine.swift`: Metal kernel for warping frames.
- `Sources/Views/CameraView.swift`: UIViewRepresentable wrapper for AVCaptureVideoPreviewLayer.
- `Sources/Models/PhotoMetadata.swift`: SwiftData schema for photospheres.

## Build & Verification
1. `project.yml`: XcodeGen config specifying iOS 16.0 target, camera/motion plist keys.
2. `.github/workflows/build_ipa.yml`: Automates build via macOS runner.
3. Test Oracle: Verify stitch quality via Gaussian blur variance check in unit tests.