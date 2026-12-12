import XCTest
@testable import RecorderApp

final class PlaybackTimelineTests: XCTestCase {
    func testSavedTimelineLoadsOnlyFromTheCurrentRecordingFolder() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = RecordingSession(id: folder, folderURL: folder,
            recordingURL: folder.appendingPathComponent("recording.mp4"), createdAt: Date(),
            duration: 100, fileSize: 0, metadata: .init())
        let file = folder.appendingPathComponent("caption-timeline.json")
        let json = """
        {"version":1,"cues":[{"seconds":4,"speaker":"講者一","text":"進度"}],"bookmarks":[]}
        """
        try Data(json.utf8).write(to: file)
        let timeline = await PlaybackTimeline.load(session: session, duration: session.duration)
        XCTAssertEqual(timeline.rows.first?.speaker, "講者一")
        XCTAssertEqual(timeline.rows.first?.seconds, 4)
        try FileManager.default.moveItem(at: file, to: folder.appendingPathComponent("other.json"))
        try FileManager.default.createSymbolicLink(atPath: file.path, withDestinationPath: "other.json")
        let invalid = await PlaybackTimeline.load(session: session, duration: session.duration)
        XCTAssertTrue(invalid.rows.isEmpty)
    }

    func testSortedTimelineKeepsBookmarksWithoutInterruptingActiveSpeech() throws {
        let json = """
        {"version":1,"cues":[
           {"seconds":15.5,"speaker":"Me","text":"Later"},
           {"seconds":2.0,"speaker":"Remote","text":"First"},
           {"seconds":-1,"speaker":"Ignored","text":"Invalid"},
           {"seconds":30.1,"speaker":"Ignored","text":"Outside media"}
        ],"bookmarks":[{"seconds":3.5,"title":"Follow up"}]}
        """
        let timeline = PlaybackTimeline.make(sidecar: Data(json.utf8), quality: nil, text: "", duration: 30)
        XCTAssertEqual(timeline.rows.map(\.seconds), [2,3.5,15.5])
        XCTAssertEqual(timeline.rows.map(\.text), ["First","Follow up","Later"])
        XCTAssertNil(timeline.active(at: 1.99))
        XCTAssertEqual(timeline.active(at: 2), 0)
        XCTAssertEqual(timeline.active(at: 10), 0)
        XCTAssertEqual(timeline.active(at: 15.5), 2)
        XCTAssertEqual(timeline.active(at: 4), 0)
    }

    func testProviderTimeIsRelativeToChunkAndGapsAreNotSpeech() {
        let chunk = TranscriptQualityChunk(chunkIndex: 1, start: 120, duration: 60,
            text: "Follow up", segments: [.init(text: "Follow up", start: 5, end: 10)],
            segmentsWithConfidence: 0, warnings: [])
        let quality = TranscriptQualityReport(chunks: [chunk], finalText: "Follow up")
        let timeline = PlaybackTimeline.make(sidecar: nil, quality: quality, text: "Follow up", duration: 180)
        XCTAssertEqual(timeline.rows.map(\.seconds), [125])
        XCTAssertEqual(timeline.active(at: 125), 0)
        XCTAssertNil(timeline.active(at: 130))
        XCTAssertTrue(PlaybackTimeline.make(sidecar: nil, quality: quality, text: "Edited text", duration: 180).rows.isEmpty)
    }

    func testOldTimestampsAllowSeekingButUntimedTextDoesNotInventOffsets() {
        let text = "[00:07] Leading text\n[01:02:03.5] Hi\n[10:68] invalid"
        let timeline = PlaybackTimeline.make(sidecar: Data("bad".utf8), quality: nil, text: text, duration: 4200)
        XCTAssertEqual(timeline.rows.map(\.seconds), [7,3723.5])
        XCTAssertTrue(PlaybackTimeline.make(sidecar: nil, quality: nil, text: "No timestamps", duration: 25).rows.isEmpty)
    }
}
