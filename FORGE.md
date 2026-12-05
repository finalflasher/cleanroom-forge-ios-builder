# FORGE.md — Project Memory

- **Platform**: iOS App (.ipa)
- **Original Goal**: still no camera  preview and gyro behaving abnormally, do a deep research on HDReye ios app maybe

## Live File & Symbol Map
- project.yml: (config/view file)
- .github/workflows/build_ipa.yml: (config/view file)
- Sources/App.swift: (config/view file)
- Sources/Engines/StitcherEngine.swift: class StitcherEngine, func process(frame
- Sources/Helpers/CoordinateTransformer.swift: struct CoordinateTransformer
- Sources/Helpers/Extensions.swift: func standardCardStyle() -> some View
- Sources/Helpers/ImageProcessor.swift: class ImageProcessor
- Sources/Helpers/Logger.swift: struct SpheroLogger
- Sources/Managers/AppState.swift: class AppState, func toggleCapture(), func reportError(_ error, func reset()
- Sources/Managers/CameraManager.swift: class CameraManager, private func setupSession(), func start(), func stop(), func captureHDRSequence(), func photoOutput(_ output
- Sources/Managers/MotionManager.swift: class MotionManager
- Sources/Models/PhotoMetadata.swift: class PhotoMetadata, func isValid() -> Bool, func exportDictionary() -> [String
- Sources/Tests/AppTests.swift: final class AppTests, func testAppState(), func testMetadata()
- Sources/Views/CameraPreview.swift: struct CameraPreview, func makeUIView(context, func updateUIView(_ uiView
- Sources/Views/CameraView.swift: struct CameraView
- preview/index.html: (config/view file)

## Fix & Build History
- [2026-12-05 16:01] Build verified -> project.yml
- [2026-12-05 17:54] Fix requested: app is crashing immediately after tapping on it
- [2026-12-05 17:57] Fix requested: all i can see is black screen with capture button, no camera view and no gyroscope circle guides
- [2026-12-05 18:00] Fix requested: still same situation, please do deep research and fix it
- [2026-12-05 18:05] Fix requested: i can see the viewport ui but not camera view, also the gyro guide isnt moving properly like it should do for 360 degree
- [2026-12-05 18:08] Fix requested: still no camera  preview and gyro behaving abnormally, do a deep research on HDReye ios app maybe
