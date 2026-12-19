import XCTest
@testable import RecorderApp

final class PostCallSpeakerAnalysisTests: XCTestCase {
    func testMicNeedsBothDominanceAndActivity() {
        func track(_ remote: Float, _ mic: Float) -> PostCallMicTrack {
            .init(levels: Array(repeating: .init(remote: remote, mic: mic), count: 50))
        }
        XCTAssertTrue(track(0.0001, 0.01).isMic(start: 0, end: 0.2))
        XCTAssertFalse(track(0, 0.01).isMic(start: 0, end: 0.18))
        XCTAssertFalse(track(0.01, 0.01).isMic(start: 0, end: 1))
        XCTAssertFalse(track(0, 0.000001).isMic(start: 0, end: 1))
        XCTAssertFalse(track(0.02, 0).isMic(start: 0, end: 1))
        XCTAssertFalse(track(0, 0).isMic(start: 0, end: 1))
    }

    func testMicHalfFrameTieDoesNotIncludeNextRemoteTurn() {
        var levels = [PostCallMicTrack.Level](repeating: .init(remote: 0, mic: 0.01), count: 12)
        levels.append(.init(remote: 1, mic: 0))
        let track = PostCallMicTrack(levels: levels)
        XCTAssertTrue(track.isMic(start: 0.01, end: 0.25))
        XCTAssertFalse(track.isMic(start: 0.01, end: 0.26))
    }

    func testRegionsCrossChunksAndDoNotGuessTiesOrSilence() throws {
        let map = try SpeakerRegions([[89, 91, 2], [91, 92, 3], [92, 93, 2]], duration: 99)
        XCTAssertEqual(map.speaker(start: 89.5, end: 90.5), 2)
        XCTAssertEqual(map.speaker(start: 89, end: 93), 2)
        XCTAssertNil(map.speaker(start: 90, end: 92))
        XCTAssertNil(map.speaker(start: 80, end: 90))
        XCTAssertNil(map.speaker(start: 93, end: 99))
        XCTAssertThrowsError(try SpeakerRegions([[0, 1, 0]], duration: 5))
        XCTAssertThrowsError(try SpeakerRegions([[1, 3, 1], [2, 4, 1]], duration: 5))
    }

    func testMicOverridesSpeakerButPreservesTextAndTiming() throws {
        let turn = AstraTurn(startMs: 1200, endMs: 2500, text: "hello")
        let rows = AstraTurn.rows([turn], speakers: [1], offset: 90, microphone: [0])
        XCTAssertEqual(rows.first?.text, "[00:01:31] Mic：hello")
        XCTAssertEqual(rows.first?.start, 1.2)
        XCTAssertEqual(SpeakerLine.renaming(rows[0].text, from: "Mic", to: "Me"), "[00:01:31] Me：hello")
    }

    func testAbsentRuntimeAndInvalidSidecar() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let worker = LocalSpeakerAnalysis(mode: .fast, root: dir)
        XCTAssertFalse(worker.available)
        XCTAssertNil(try PostCallMicTrack.read(folder: dir, duration: 1))
        try FileManager.default.createSymbolicLink(at: dir.appendingPathComponent("speech-tracks.caf"),
                                                   withDestinationURL: URL(fileURLWithPath: "/dev/zero"))
        XCTAssertNil(try PostCallMicTrack.read(folder: dir, duration: 1))
    }
}
