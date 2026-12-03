import XCTest
import CoreVideo
import CoreMedia
@testable import RecorderApp

final class ScreenThumbnailTests: XCTestCase {
    func testRendererDownscalesAndInvalidatesCompletedGeneration() async throws {
        let renderer = ScreenThumbnailRenderer()
        let revision = CaptureFilterRevision(sessionGeneration: 1, revision: 1)
        renderer.configure(revision: revision)
        var buffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 1920, 1080, kCVPixelFormatType_32BGRA, nil, &buffer), kCVReturnSuccess)
        let ready = expectation(description: "Thumbnail rendered")
        renderer.submit(ScreenVideoFrame(pixelBuffer: try XCTUnwrap(buffer), sourcePTS: .zero,
                                         status: .complete, filterRevision: revision)) { image, token in
            XCTAssertEqual(image.width, 240)
            XCTAssertEqual(image.height, 135)
            XCTAssertTrue(renderer.isCurrent(token))
            renderer.configure(revision: nil)
            XCTAssertFalse(renderer.isCurrent(token))
            ready.fulfill()
        }
        await fulfillment(of: [ready], timeout: 3)
    }

    func testDisabledAndOldRevisionNeverProducePreview() {
        var gate = ScreenThumbnailGate()
        XCTAssertFalse(gate.admit(revision: 1, now: 0))
        gate.reset(revision: 2)
        XCTAssertFalse(gate.admit(revision: 1, now: 0))
        XCTAssertTrue(gate.admit(revision: 2, now: 0))
        gate.reset(revision: nil)
        XCTAssertFalse(gate.admit(revision: 2, now: 10))
    }

    func testThrottleAndNewTargetCanRefreshImmediately() {
        var gate = ScreenThumbnailGate()
        gate.reset(revision: 1)
        XCTAssertTrue(gate.admit(revision: 1, now: 0))
        XCTAssertFalse(gate.admit(revision: 1, now: 2.9))
        XCTAssertTrue(gate.admit(revision: 1, now: 3))
        gate.reset(revision: 2)
        XCTAssertTrue(gate.admit(revision: 2, now: 3.1))
    }
}
