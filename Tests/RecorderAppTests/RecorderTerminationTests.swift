import XCTest
@testable import RecorderApp

final class RecorderTerminationTests: XCTestCase {
    func testFinalizationTakesPriorityOverRecording() {
        XCTAssertEqual(RecorderTerminationState.make(isRecording: true, isFinalizing: true,
            isStarting: false), .finalizing)
    }
    func testRecordingOrStartCannotQuitButCompletedLocalCopiesCan() {
        XCTAssertEqual(RecorderTerminationState.make(isRecording: true, isFinalizing: false,
            isStarting: false), .recording)
        XCTAssertEqual(RecorderTerminationState.make(isRecording: false, isFinalizing: false,
            isStarting: true), .starting)
        XCTAssertEqual(RecorderTerminationState.make(isRecording: false, isFinalizing: false,
            isStarting: false), .ready)
    }
}
