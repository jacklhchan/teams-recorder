import XCTest
@testable import RecorderApp

final class AstraTurnTests: XCTestCase {
    func testAbsoluteTimesAndUncertainSpeechRemainReadable() throws {
        let turns = [AstraTurn(startMs: 1500, endMs: 3000, text: "Hello\nworld"),
                     AstraTurn(startMs: 3200, endMs: 3650, text: "收到")]
        let rows = AstraTurn.rows(turns, speakers: [1, nil], offset: 88.8)
        XCTAssertEqual(rows.map(\.text), ["[00:01:30] Speaker A：Hello world", "[00:01:32] Speaker ?：收到"])
        XCTAssertEqual(rows[0].start, 1.5)
        XCTAssertEqual(rows[1].end, 3.65)
        let text = rows.map(\.text).joined(separator: "\n")
        let quality = TranscriptQualityReport(chunks: [
            TranscriptQualityChecker.check(text: text, segments: rows, chunkIndex: 2, start: 88.8, duration: 4)
        ], finalText: text)
        let tl = PlaybackTimeline.make(sidecar: nil, quality: quality, text: text, duration: 93)
        XCTAssertEqual(tl.rows.map(\.speaker), ["Speaker A","Speaker ?"])
        XCTAssertEqual(tl.rows.first?.text, "Hello world")
        XCTAssertEqual(tl.rows[0].seconds, 90.3, accuracy: 0.001)
        let renamed = try XCTUnwrap(SpeakerLine.renaming(text, from: "Speaker A", to: "Jack"))
        let edited = PlaybackTimeline.make(sidecar: nil, quality: quality, text: renamed, duration: 93)
        XCTAssertEqual(edited.rows[0].seconds, 90.3, accuracy: 0.001)
        XCTAssertEqual(edited.rows[0].speaker, "Jack")
        let changed = PlaybackTimeline.make(sidecar: nil, quality: quality,
            text: renamed.replacingOccurrences(of: "Hello", with: "Bye"), duration: 93)
        XCTAssertEqual(changed.rows[0].seconds, 90)
    }

    func testTurnRangesAndSilenceAreValidatedBeforeSpeakerLookup() throws {
        let valid = try AstraTurn.normalized([
            .init(startMs: 500, endMs: 2100, text: "Two"),
            .init(startMs: 0, endMs: 100, text: "One"),
            .init(startMs: 0, endMs: 0, text: "  ")
        ], duration: 2)
        XCTAssertEqual(valid.map(\.text), ["One", "Two"])
        XCTAssertEqual(valid.last?.endMs, 2000)
        XCTAssertThrowsError(try AstraTurn.normalized([.init(startMs: -1, endMs: 100, text: "bad")], duration: 2))
        XCTAssertThrowsError(try AstraTurn.normalized([.init(startMs: 6000, endMs: 7000, text: "bad")], duration: 2))
    }

    func testNoRuntimePreservesAllWordsWithoutGuessingIdentities() async throws {
        var tracker = PostCallSpeakers()
        tracker.helper = nil
        let turns = [AstraTurn(startMs: 0, endMs: 2200, text: "Hi")]
        let labels = try await tracker.identify(turns, wav: Data())
        XCTAssertEqual(labels, [nil])
        XCTAssertEqual(AstraTurn.rows(turns, speakers: labels, offset: 3600).first?.text, "[01:00:00] Speaker ?：Hi")
    }

    func testRenameOnlySpeakerHeadersAndKeepSeeks() throws {
        let text = "[00:00:03] Speaker A：Speaker A：test\n[00:00:08] Speaker B：OK\n[00:10:00] Speaker A：好\nuntimed"
        let draft = try XCTUnwrap(SpeakerLine.renaming(text, from: "Speaker A", to: " Jack "))
        XCTAssertEqual(draft, "[00:00:03] Jack：Speaker A：test\n[00:00:08] Speaker B：OK\n[00:10:00] Jack：好\nuntimed")
        XCTAssertNil(SpeakerLine.renaming(text, from: "Speaker A", to: "Speaker B"))
        XCTAssertNil(SpeakerLine.renaming(text, from: "Speaker A", to: "a\nB"))
        XCTAssertNil(SpeakerLine.renaming("[00:00:01] Speaker ?：好", from: "Speaker ?", to: "Jack"))
        let tl = PlaybackTimeline.make(sidecar: nil, quality: nil, text: draft, duration: 650)
        XCTAssertEqual(tl.rows.map(\.speaker), ["Jack", "Speaker B", "Jack"])
        XCTAssertEqual(tl.rows.map(\.seconds), [3,8,600])
        XCTAssertEqual(tl.plainText, "untimed")
    }
}
