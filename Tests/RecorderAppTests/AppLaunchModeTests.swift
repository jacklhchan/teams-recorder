@testable import RecorderApp
import XCTest
import AppKit

final class AppLaunchModeTests: XCTestCase {
    @MainActor
    func testClosingLastWindowKeepsRecordingAndPublicationProcessAlive() {
        XCTAssertFalse(AppDelegate().applicationShouldTerminateAfterLastWindowClosed(NSApplication.shared))
    }

    func testNormalArgumentsSelectInteractiveLaunch() {
        XCTAssertEqual(AppLaunchMode(arguments: ["LocalMeetingRecorder"]), .interactive)
    }

    func testBackgroundControlFlagSelectsBackgroundLaunch() {
        XCTAssertEqual(
            AppLaunchMode(arguments: ["LocalMeetingRecorder", "--background-control"]),
            .backgroundControl
        )
    }
}
