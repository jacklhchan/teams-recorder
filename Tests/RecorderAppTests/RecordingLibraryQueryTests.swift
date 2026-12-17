import Foundation
import XCTest
@testable import RecorderApp

final class RecordingLibraryQueryTests: XCTestCase {
    func testEmptyQueryReturnsAllThirteenSessionsInStableInputOrder() {
        let sessions = (0..<13).map { index in
            makeSession(
                name: "meeting-\(index)",
                searchDocument: .init(
                    metadataText: "meeting \(index)",
                    transcriptText: ""
                )
            )
        }

        let filtered = RecordingLibraryQuery(
            text: "",
            favoritesOnly: false
        ).filter(sessions)

        XCTAssertEqual(filtered.count, 13)
        XCTAssertEqual(filtered.map(\.id), sessions.map(\.id))
    }

    func testQueryMatchesTranscriptParticipantDateSourceAndMeetingType() {
        let session = makeSession(
            name: "meeting-2026-07-29-090000",
            createdAt: Date(timeIntervalSince1970: 1_785_274_200),
            metadata: RecordingSessionMetadata(
                title: "Customer session",
                tags: ["network"],
                source: .teamsAutomatic,
                meetingType: "Technical Workshop",
                participants: ["Alex Chan"]
            ),
            searchDocument: .init(
                metadataText:
                    "Customer session network 2026-07-29 "
                    + "Teams Automatic Technical Workshop Alex Chan",
                transcriptText: "Discuss ClearPass migration and next steps."
            )
        )

        for term in [
            "ClearPass",
            "Alex",
            "2026-07-29",
            "Teams",
            "Workshop"
        ] {
            XCTAssertEqual(
                RecordingLibraryQuery(text: term).filter([session]).map(\.id),
                [session.id],
                "Expected search term \(term) to match"
            )
        }
    }

    func testFavoritesFilterComposesWithTextSearch() {
        let favorite = makeSession(
            name: "favorite",
            metadata: .init(isFavorite: true),
            searchDocument: .init(
                metadataText: "roadmap",
                transcriptText: ""
            )
        )
        let ordinary = makeSession(
            name: "ordinary",
            searchDocument: .init(
                metadataText: "roadmap",
                transcriptText: ""
            )
        )

        XCTAssertEqual(
            RecordingLibraryQuery(
                text: "roadmap",
                favoritesOnly: true
            ).filter([favorite, ordinary]).map(\.id),
            [favorite.id]
        )
    }

    func testTranscriptSnippetIsBoundedAndHighlightsNearbyText() {
        let session = makeSession(
            name: "snippet",
            searchDocument: .init(
                metadataText: "",
                transcriptText:
                    String(repeating: "before ", count: 30)
                    + "ClearPass migration decision"
                    + String(repeating: " after", count: 30)
            )
        )

        let snippet = RecordingLibraryQuery(text: "ClearPass")
            .transcriptSnippet(for: session)

        XCTAssertNotNil(snippet)
        XCTAssertTrue(snippet?.contains("ClearPass") == true)
        XCTAssertLessThanOrEqual(snippet?.count ?? .max, 220)
    }

    func testLibrarySearchUsesFinalLiveOnlyUntilPostCallIsAvailable() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func load() -> String {
            RecordingLibrarySearchDocument.load(folderURL: folder, displayName: "Meeting",
                                                createdAt: .now, metadata: .init()).transcriptText
        }
        try Data("Raw text".utf8).write(to: folder.appendingPathComponent("Live Transcript.txt"))
        XCTAssertEqual(load(), "")
        try Data("Live text".utf8).write(to: folder.appendingPathComponent("Live Transcript - Final.txt"))
        XCTAssertEqual(load(), "Live text")
        try TranscriptDocumentStore.save("Post-call text", in: folder)
        XCTAssertEqual(load(), "Post-call text")
    }

    func testSearchDocumentReadsAtMostFourMiBOfTranscript() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "library-search-\(UUID().uuidString)",
                isDirectory: true
            )
        try FileManager.default.createDirectory(
            at: folder,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: folder) }
        let transcript = Data(
            repeating: Character("a").asciiValue!,
            count:
                RecordingLibrarySearchDocument.maximumTranscriptBytes
                + 32
        )
        try transcript.write(
            to: folder.appendingPathComponent(
                TranscriptDocumentStore.editableFileName
            )
        )

        let document = RecordingLibrarySearchDocument.load(
            folderURL: folder,
            displayName: "Large transcript",
            createdAt: Date(timeIntervalSince1970: 0),
            metadata: .init()
        )

        XCTAssertEqual(
            document.transcriptText.utf8.count,
            RecordingLibrarySearchDocument.maximumTranscriptBytes
        )
    }

    func testRelatedSearchFindsConceptsAcrossMeetingsWithOriginalExcerpts() {
        let first = makeSession(name: "A", searchDocument: .init(metadataText: "HKJC", transcriptText: "Plan the cutover in July."))
        let second = makeSession(name: "B", searchDocument: .init(metadataText: "HKJC", transcriptText: "確認遷移安排。"))
        let unrelated = makeSession(name: "C", searchDocument: .init(metadataText: "Other", transcriptText: "確認遷移安排。"))
        let query = RecordingLibraryQuery(text: "HKJC migration").includingRelatedTerms { _ in [] }
        XCTAssertEqual(query.filter([first, second, unrelated]).map(\.id), [first.id, second.id])
        XCTAssertEqual(query.transcriptSnippet(for: second), "確認遷移安排。")
        XCTAssertTrue(RecordingLibraryQuery(text: "HKJC migration").filter([first, second]).isEmpty)
    }

    func testRelatedSearchExpandsWithLocalEmbeddingsAndRespectsFavorites() {
        let hit = makeSession(name: "A", metadata: .init(isFavorite: true),
            searchDocument: .init(metadataText: "HKJC", transcriptText: "Manufacturer negotiations"))
        let other = makeSession(name: "B", searchDocument: hit.searchDocument)
        let query = RecordingLibraryQuery(text: "factory", favoritesOnly: true)
            .includingRelatedTerms { $0 == "factory" ? ["manufacturer"] : [] }
        XCTAssertEqual(query.filter([hit, other]).map(\.id), [hit.id])
        XCTAssertEqual(query.transcriptSnippet(for: hit), "Manufacturer negotiations")
    }

    func testRelatedPhraseKeepsCommonBilingualTermsTogether() {
        let session = makeSession(name: "A", searchDocument: .init(metadataText: "", transcriptText: "下星期跟進。"))
        let query = RecordingLibraryQuery(text: "follow up").includingRelatedTerms { _ in [] }
        XCTAssertEqual(query.filter([session]).map(\.id), [session.id])
    }

    private func makeSession(
        name: String,
        createdAt: Date = Date(timeIntervalSince1970: 0),
        metadata: RecordingSessionMetadata = .init(),
        searchDocument: RecordingLibrarySearchDocument
    ) -> RecordingSession {
        let folder = URL(fileURLWithPath: "/tmp/\(name)", isDirectory: true)
        return RecordingSession(
            id: folder,
            folderURL: folder,
            recordingURL: folder.appendingPathComponent("recording.m4a"),
            createdAt: createdAt,
            duration: 0,
            fileSize: 0,
            metadata: metadata,
            searchDocument: searchDocument
        )
    }
}
