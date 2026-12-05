import XCTest
@testable import SpheroCam

final class AppTests: XCTestCase {
    func testAppState() {
        let state = AppState()
        state.toggleCapture()
        XCTAssertTrue(state.isCapturing)
    }
    
    func testMetadata() {
        let meta = PhotoMetadata(yaw: 0.5, pitch: 0.1)
        XCTAssertTrue(meta.isValid())
    }
}
