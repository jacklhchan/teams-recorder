import Foundation
import XCTest
@testable import RecorderApp

final class EditableCaptionTurnsTests: XCTestCase {
    let first = CaptionUtterance(id: "20:1", text: "收到", speaker: "對方")
    let earlier = CaptionUtterance(id: "10:0", text: "幾點？", speaker: "我")

    func testSpeakerRenameKeepsEditsPendingCanonicalAndRetryGroupsSeparate() throws {
        var turns = EditableCaptionTurns()
        let generation = UUID()
        let one = CaptionUtterance(id: "one", text: "原文", speaker: "對方 1", speakerId: "remote-1")
        let two = CaptionUtterance(id: "two", text: "第二句", speaker: "對方 1", speakerId: "remote-1")
        turns.replace([one], generation: generation, pending: [two])
        let row = try XCTUnwrap(turns.rows.first)
        XCTAssertTrue(turns.edit(id: row.id, text: "人手"))
        XCTAssertTrue(turns.renameSpeaker("remote-1", to: "Alice"))
        XCTAssertFalse(turns.renameSpeaker("remote-1", to: "Alice：額外"))
        XCTAssertEqual(turns.confirmedText, "Alice：人手")
        XCTAssertEqual(turns.effectivePartial(""), "Alice：第二句")
        XCTAssertEqual(turns.reviewText, "對方 1：人手")
        XCTAssertEqual(turns.rawText(id: row.id), "原文")
        XCTAssertEqual(turns.displayReview("對方 1：已校訂"), "Alice：已校訂")
        turns.replace([one, two], generation: generation)
        turns.freezeForRetry()
        turns.replace([one], generation: UUID())
        XCTAssertEqual(turns.rows.map(\.speaker), ["Alice", "Alice", "對方 2"])
        XCTAssertEqual(turns.rows.last?.speakerId, "remote-2")
        var next = EditableCaptionTurns()
        next.replace([one], generation: UUID())
        XCTAssertEqual(next.rows.first?.speaker, "對方 1")
        XCTAssertEqual(next.speakerNames, [:])
    }

    func testEditSurvivesLateEarlierTurnAndASRTextRevision() throws {
        var turns = EditableCaptionTurns()
        let generation = UUID()
        turns.replace([first], generation: generation)
        let id = try XCTUnwrap(turns.rows.first?.id)
        XCTAssertTrue(turns.edit(id: id, text: "已收到"))
        turns.replace([], generation: generation, pending: [earlier, first])
        XCTAssertTrue(turns.rows.isEmpty)
        XCTAssertTrue(turns.hasEdits)
        XCTAssertEqual(turns.effectivePartial(""), "我：幾點？\n對方：已收到")
        XCTAssertEqual(turns.durableText, "對方：已收到")
        turns.replace([earlier, .init(id: first.id, text: "收到了", speaker: "對方")], generation: generation)
        XCTAssertEqual(turns.rows.last?.id, id)
        XCTAssertEqual(turns.rawText(id: id), "收到了")
        XCTAssertEqual(turns.confirmedText, "我：幾點？\n對方：已收到")
        XCTAssertEqual(turns.protectedRows, [1])
    }

    func testRetriedSessionWithSameSampleIDGetsIndependentRows() throws {
        var turns = EditableCaptionTurns()
        let firstGeneration = UUID()
        turns.replace([first], generation: firstGeneration)
        let oldID = try XCTUnwrap(turns.rows.first?.id)
        XCTAssertTrue(turns.edit(id: oldID, text: "第一句"))
        turns.freezeForRetry(partial: "我：未講完")
        turns.replace([first], generation: UUID())
        XCTAssertEqual(turns.confirmedText, "對方：第一句\n我：未講完\n對方：收到")
        XCTAssertEqual(turns.rows.count, Set(turns.rows.map(\.id)).count)
        XCTAssertEqual(turns.protectedRows, [0])
        XCTAssertNotEqual(turns.rows.last?.id, oldID)
        turns.replace([], generation: firstGeneration)
        XCTAssertEqual(turns.rows.count, 3)
    }

    func testRetryKeepsHiddenHumanEditExactlyOnceWhenBodyIsRepeated() throws {
        var turns = EditableCaptionTurns()
        let g = UUID()
        turns.replace([first], generation: g)
        let originalID = try XCTUnwrap(turns.rows.first?.id)
        XCTAssertTrue(turns.edit(id: originalID, text: "已修改"))
        let duplicate = CaptionUtterance(id: "18:1", text: first.text, speaker: first.speaker)
        turns.replace([], generation: g, pending: [duplicate, first])
        turns.freezeForRetry(partial: "對方：收到\n對方：已修改")
        XCTAssertEqual(turns.confirmedText, "對方：收到\n對方：已修改")
        XCTAssertEqual(turns.rows.last?.id, originalID)
        XCTAssertEqual(turns.protectedRows, [1])
    }

    func testRejectsEditsThatWouldIntroduceOrRemoveRowsAndCanRevert() throws {
        var turns = EditableCaptionTurns()
        turns.replace([first], generation: UUID())
        let id = try XCTUnwrap(turns.rows.first?.id)
        XCTAssertFalse(turns.edit(id: "missing", text: "未知"))
        XCTAssertFalse(turns.edit(id: id, text: "  "))
        XCTAssertFalse(turns.edit(id: id, text: "第一句\n第二句"))
        XCTAssertTrue(turns.edit(id: id, text: "修正"))
        XCTAssertTrue(turns.edit(id: id, text: first.text))
        XCTAssertFalse(turns.hasEdits)
        XCTAssertEqual(turns.confirmedText, "對方：收到")
    }

    func testApplyDeltaAppendsRollsBackAndPreservesHumanEdits() throws {
        var turns = EditableCaptionTurns()
        let generation = UUID()
        turns.applyDelta(keepCommitted: 0, appended: [first], generation: generation)
        let id = try XCTUnwrap(turns.rows.first?.id)
        XCTAssertTrue(turns.edit(id: id, text: "已收到"))

        // Partial-only update keeps committed rows untouched.
        let tail = CaptionUtterance(id: "30:0", text: "下一個", speaker: "我")
        turns.applyDelta(keepCommitted: 1, appended: [], generation: generation, pending: [tail])
        XCTAssertEqual(turns.confirmedText, "對方：已收到")
        XCTAssertEqual(turns.effectivePartial(""), "我：下一個")

        // Out-of-order rollback hides `first`, retains durable edit, then re-commits both.
        turns.applyDelta(keepCommitted: 0, appended: [], generation: generation, pending: [earlier, first])
        XCTAssertTrue(turns.rows.isEmpty)
        XCTAssertEqual(turns.durableText, "對方：已收到")
        XCTAssertEqual(turns.effectivePartial(""), "我：幾點？\n對方：已收到")

        turns.applyDelta(keepCommitted: 0, appended: [earlier, .init(id: first.id, text: "收到了", speaker: "對方")],
                         generation: generation)
        XCTAssertEqual(turns.rows.last?.id, id)
        XCTAssertEqual(turns.rawText(id: id), "收到了")
        XCTAssertEqual(turns.confirmedText, "我：幾點？\n對方：已收到")
        XCTAssertEqual(turns.protectedRows, [1])

        // Fast-path O(1) append after rollback recovers cleanly with no duplicates.
        turns.applyDelta(keepCommitted: 2, appended: [tail], generation: generation)
        XCTAssertEqual(turns.rows.count, 3)
        XCTAssertEqual(turns.confirmedText, "我：幾點？\n對方：已收到\n我：下一個")
        XCTAssertEqual(turns.durableText, turns.confirmedText)
    }
}
