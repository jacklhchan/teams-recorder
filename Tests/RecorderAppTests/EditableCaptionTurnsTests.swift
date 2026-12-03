import Foundation
import XCTest
@testable import RecorderApp

final class EditableCaptionTurnsTests: XCTestCase {
    let first = CaptionUtterance(id: "20:1", text: "收到", speaker: "對方")
    let earlier = CaptionUtterance(id: "10:0", text: "幾點？", speaker: "我")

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
}
