import XCTest
@testable import RecorderApp

final class RecordingProtectionTests: XCTestCase {
    func testSpareOnlyTakesOverWhenPrimaryStopsAndReturnsOnSignal() {
        var route = TeamsAudioRoute()
        XCTAssertTrue(route.accept(spare: false, signal: true, at: 0))
        XCTAssertFalse(route.accept(spare: true, signal: true, at: 0.02))
        XCTAssertTrue(route.accept(spare: false, signal: false, at: 2))
        XCTAssertFalse(route.accept(spare: true, signal: false, at: 2))
        XCTAssertTrue(route.accept(spare: true, signal: true, at: 2.1))
        XCTAssertTrue(route.usingSpare)
        XCTAssertFalse(route.accept(spare: false, signal: false, at: 2.15))
        XCTAssertTrue(route.accept(spare: true, signal: false, at: 2.16))
        XCTAssertTrue(route.accept(spare: false, signal: true, at: 2.18))
        XCTAssertFalse(route.usingSpare)
        XCTAssertFalse(route.accept(spare: true, signal: true, at: 2.19))
        XCTAssertTrue(route.accept(spare: true, signal: true, at: 6))
        XCTAssertTrue(route.accept(spare: false, signal: false, at: 7))
    }

    func testWatchdogDistinguishesStalledDiskFromNormalSilence() {
        var growth = RecordingGrowth()
        XCTAssertFalse(growth.stalled(bytes: 0, at: 0))
        XCTAssertFalse(growth.stalled(bytes: 256, at: 12))
        XCTAssertFalse(growth.stalled(bytes: 256, at: 26))
        XCTAssertTrue(growth.stalled(bytes: 256, at: 27))
        XCTAssertFalse(growth.stalled(bytes: 512, at: 28))
    }
}
