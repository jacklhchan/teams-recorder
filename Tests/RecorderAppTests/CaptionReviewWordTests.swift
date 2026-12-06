import XCTest
@testable import RecorderApp

@MainActor
final class CaptionReviewWordTests: XCTestCase {
    func testPendingRowIdentitySurvivesAppendAndReorderAndWordSheetTargetsAreDistinct() throws {
        let review = LiveTranscriptRevision()
        review.begin(enabled: true)
        defer { review.cancel() }
        review.offer("我：甲", rowIDs: ["a"])
        let initial = try XCTUnwrap(review.reviewLines.first)
        review.offer("對方：乙\n我：甲", rowIDs: ["b", "a"])
        XCTAssertEqual(review.reviewLines.last?.id, initial.id)
        let one = CaptionWordEditTarget(lineID: initial.id, part: .init(id: 1, original: "a", text: "A"))
        let two = CaptionWordEditTarget(lineID: initial.id, part: .init(id: 2, original: "b", text: "B"))
        XCTAssertNotEqual(one.id, two.id)
    }

    func testEachChangeDefaultsToAIAndCanBeEditedOrDiscardedIndependently() async throws {
        let review = LiveTranscriptRevision { batch in
            batch.targets.map { .init(id: $0.id, text: "Use FortiGate and Aruba.") }
        }
        review.begin(enabled: true)
        await review.finish("我：Use forty and aruba.", rowIDs: ["turn"])
        var line = try XCTUnwrap(review.reviewLines.first)
        let changes = line.parts.filter(\.isChange)
        XCTAssertEqual(changes.map(\.original), ["forty", "aruba"])
        XCTAssertEqual(review.reviewedText, "我：Use FortiGate and Aruba.")
        try review.resolve(line: line.id, part: changes[0].id, decision: .edit("Fortinet")) { _ in }
        enum SaveFailure: Error { case full }
        XCTAssertThrowsError(try review.resolve(line: line.id, part: changes[1].id, decision: .discard) { _ in throw SaveFailure.full })
        XCTAssertEqual(review.reviewedText, "我：Use Fortinet and Aruba.")
        try review.resolve(line: line.id, part: changes[1].id, decision: .discard) { _ in }
        XCTAssertEqual(review.reviewedText, "我：Use Fortinet and aruba.")
        review.reconcileLocally("我：Other", rowIDs: ["other"])
        review.reconcileLocally("我：Other\n我：Use forty and aruba.", rowIDs: ["other", "turn"])
        XCTAssertEqual(review.reviewedText, "我：Other\n我：Use Fortinet and aruba.")
        line = try XCTUnwrap(review.reviewLines.last)
        XCTAssertFalse(line.parts.contains { $0.isChange && $0.original == "aruba" })
    }

    func testCantonesePunctuationInsertionDeletionAndEmojiAreLossless() {
        for (raw, ai) in [("我用微訊", "我用微信。"), ("請 hold 住 👩🏽‍💻", "請 hold 👩🏽‍💻"), ("係", "係呀"), ("會議 🎧 OK", "會議 🎙️ OK！")] {
            let parts = CaptionReviewPart.diff(original: raw, corrected: ai)
            XCTAssertEqual(parts.map(\.original).joined(), raw)
            XCTAssertEqual(parts.map(\.text).joined(), ai)
            XCTAssertTrue(parts.contains(where: \.isChange))
        }
    }

    func testInsertedWordsCanBeDiscardedIndependently() {
        let parts = CaptionReviewPart.diff(original: "Mac", corrected: "Mac mini Pro")
        XCTAssertEqual(parts.filter(\.isChange).map(\.text), [" mini", " Pro"])
    }

    func testHiddenTurnKeepsHumanWordingAndRecognizedSuffix() async throws {
        let review = LiveTranscriptRevision { batch in batch.targets.map { .init(id: $0.id, text: "forty fixed") } }
        review.begin(enabled: true)
        await review.finish("我：forty raw", rowIDs: ["a/0"])
        let row = try XCTUnwrap(review.reviewLines.first)
        let word = try XCTUnwrap(row.parts.first(where: \.isChange))
        try review.resolve(line: row.id, part: word.id, decision: .edit("manual")) { _ in }
        review.reconcileLocally("", rowIDs: [])
        let late = CaptionUtterance(id: "b", text: "先講", speaker: "對方")
        let prior = CaptionUtterance(id: "a", text: "forty raw!", speaker: "我")
        XCTAssertEqual(review.pendingReview([late, prior]), "對方：先講\n我：forty manual!")
        review.reconcileLocally("對方：先講\n我：forty raw!", rowIDs: ["b/0", "a/0"])
        XCTAssertEqual(review.reviewedText, "對方：先講\n我：forty manual!")
    }

    func testDecisionCannotMoveBetweenIdenticalTurnsOrMeetings() async throws {
        let review = LiveTranscriptRevision { batch in batch.targets.map { .init(id: $0.id, text: "right") } }
        review.begin(enabled: true)
        await review.finish("我：write\n我：write", rowIDs: ["a", "b"])
        let b = try XCTUnwrap(review.reviewLines.last)
        let part = try XCTUnwrap(b.parts.first(where: \.isChange))
        try review.resolve(line: b.id, part: part.id, decision: .discard) { _ in }
        review.reconcileLocally("我：write", rowIDs: ["a"])
        XCTAssertEqual(review.reviewedText, "我：right")
        review.begin(enabled: true)
        await review.finish("我：write", rowIDs: ["b"])
        XCTAssertThrowsError(try review.resolve(line: b.id, part: part.id, decision: .edit("obsolete")) { _ in })
        XCTAssertEqual(review.reviewedText, "我：right")
    }
}
