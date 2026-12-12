import AVFoundation
import XCTest
@testable import RecorderApp

final class RecordingProtectionTests: XCTestCase {
    func testBackupKeepsOpeningOffsetAndGapsWithoutDuplicatingOverlappingPackets() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let session = try RecordingPendingStore(root: root).createSession(named: "test-stream")
        let files = ProtectionFiles(session: session)
        files.submit(.silence(startFrame: 0, frameCount: 960), to: .split)
        for start: Int64 in [960, 960, 3840] {
            let signal = [Float](repeating: 0.4, count: 960)
            files.submit(.init(startFrame: start, left: signal, right: signal), to: .spare)
        }
        _ = await files.finish(entries: [])
        let file = try AVAudioFile(forReading: session.displayURL.appendingPathComponent("teams-safety.caf"))
        XCTAssertEqual(file.length, 4800)
    }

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

    func testBackupNoticeDoesNotSuppressSubsequentAudioOrStorageLoss() {
        var cooldown = RecordingAlertCooldown()
        XCTAssertEqual(cooldown.messages(["backup"], previous: [], at: 8), ["backup"])
        XCTAssertEqual(cooldown.messages(["audio","backup","disk"], previous: ["backup"], at: 15), ["audio","disk"])
        XCTAssertEqual(cooldown.messages(["backup"], previous: [], at: 22), [])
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
