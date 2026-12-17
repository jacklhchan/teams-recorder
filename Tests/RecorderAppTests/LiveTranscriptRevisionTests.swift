import XCTest
@testable import RecorderApp

@MainActor
final class LiveTranscriptRevisionTests: XCTestCase {
    func testCodexLoginFailureCanRetryCurrentRecordingAfterLogin() async {
        actor Login {
            var signedIn = false
            func signIn() { signedIn = true }
            func review(_ batch: CaptionRevisionBatch) throws -> [CaptionRevisionBatch.Edit] {
                guard signedIn else { throw CodexCaptionReviewError.loginRequired }
                return batch.targets.map { .init(id: $0.id, text: $0.text + "。") }
            }
        }
        let login = Login()
        let revision = LiveTranscriptRevision(interval: .milliseconds(10)) { try await login.review($0) }
        revision.begin(enabled: true)
        revision.offer("我：開會")
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !revision.canRetryFailedReview && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(revision.status.contains("登入 Codex"))
        await login.signIn()
        revision.retryFailedReview()
        await revision.finish("我：開會")
        XCTAssertEqual(revision.reviewedText, "我：開會。")
        XCTAssertFalse(revision.canRetryFailedReview)
    }

    func testRebuildsReorderedConfirmedRowsWithLocalSpeakerAndTimestamp() async {
        let sut = LiveTranscriptRevision(interval: .milliseconds(10)) { batch in
            batch.targets.map { .init(id: $0.id, text: $0.text + "。") }
        }
        sut.begin(enabled: true)
        sut.offer("[00:03] 對方：多謝")
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while sut.reviewedText != "[00:03] 對方：多謝。", ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(sut.reviewedText, "[00:03] 對方：多謝。")
        await sut.finish("[00:01] 我：早晨\n[00:03] 對方：多謝")
        XCTAssertEqual(sut.reviewedText, "[00:01] 我：早晨。\n[00:03] 對方：多謝。")
        sut.cancel()
        XCTAssertTrue(sut.reviewedText.contains("早晨。"))
        sut.begin(enabled: false)
        await sut.finish("我：唔送")
        XCTAssertTrue(sut.reviewedText.isEmpty)
    }

    func testRejectsReorderedResultsAndKeepsPreviouslyAcceptedRows() async throws {
        let sut = LiveTranscriptRevision(interval: .milliseconds(15)) { batch in
            batch.targets.reversed().map { .init(id: $0.id, text: $0.text + "。") }
        }
        sut.begin(enabled: true)
        sut.offer("我：之前")
        // Let the first edit publish before adding the rows that the stub will reorder.
        let deadline = ContinuousClock.now + .seconds(10)
        while sut.reviewedText != "我：之前。", ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard sut.reviewedText == "我：之前。" else {
            XCTFail("First review was not published: \(sut.status)")
            sut.cancel()
            return
        }
        await sut.finish("我：之前\n對方：一\n我：二")
        XCTAssertEqual(sut.reviewedText, "我：之前。\n對方：一\n我：二")
        XCTAssertTrue(sut.status.contains("原稿"))
    }

    func testResumeKeepsPreviousEditsAndRetriesOnlyUnfinishedRows() async {
        actor Attempts {
            var calls = [[String]]()
            func review(_ batch: CaptionRevisionBatch) -> [CaptionRevisionBatch.Edit] {
                calls.append(batch.targets.map(\.text))
                guard calls.count != 2 else { return [] }
                return batch.targets.map { .init(id: $0.id, text: $0.text + "。") }
            }
        }
        let requests = Attempts()
        let sut = LiveTranscriptRevision(interval: .milliseconds(10)) { await requests.review($0) }
        sut.begin(enabled: true)
        sut.offer("我：開會")
        try? await Task.sleep(for: .milliseconds(80))
        await sut.finish("我：開會\n對方：收到")
        XCTAssertTrue(sut.hasUnreviewedText)
        sut.resume()
        await sut.finish("我：開會\n對方：收到")
        let calls = await requests.calls
        XCTAssertEqual(calls, [["開會"], ["收到"], ["收到"]])
        XCTAssertEqual(sut.reviewedText, "我：開會。\n對方：收到。")
        XCTAssertFalse(sut.hasUnreviewedText)
    }

    func testLocalReconciliationWhilePausedPublishesRawTailWithoutReviewingIt() async {
        let sut = LiveTranscriptRevision(interval: .milliseconds(10)) { batch in
            batch.targets.map { .init(id: $0.id, text: $0.text + "。") }
        }
        sut.begin(enabled: true)
        await sut.finish("我：得")
        sut.reconcileLocally("我：得\n對方：好")
        try? await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(sut.reviewedText, "我：得。\n對方：好")
        XCTAssertTrue(sut.hasUnreviewedText)
    }

    func testProtectedDuplicateOnlyAppearsAsExactContextAndCanMoveWithoutTextChanging() async {
        actor Requests {
            var batches = [CaptionRevisionBatch]()
            func review(_ batch: CaptionRevisionBatch) -> [CaptionRevisionBatch.Edit] {
                batches.append(batch)
                return batch.targets.map { .init(id: $0.id, text: $0.text + "。") }
            }
        }
        let calls = Requests()
        let sut = LiveTranscriptRevision { await calls.review($0) }
        let wording = "我：" + String(repeating: "人手措辭", count: 100)
        let raw = wording + "\n" + wording
        sut.begin(enabled: true)
        await sut.finish(raw, protectedRows: [0])
        XCTAssertEqual(sut.reviewedText, wording + "\n" + wording + "。")
        sut.reconcileLocally(raw, protectedRows: [1])
        XCTAssertEqual(sut.reviewedText, raw)
        XCTAssertTrue(sut.hasUnreviewedText)
        sut.resume()
        await sut.finish(raw, protectedRows: [1])
        let batches = await calls.batches
        XCTAssertEqual(batches.map { $0.targets.map(\.id) }, [[1], [0]])
        XCTAssertEqual(batches.first?.preceding, [wording])
        XCTAssertEqual(batches.last?.following, [wording])
        XCTAssertEqual(batches.first?.userEditedPreceding, [0])
        XCTAssertEqual(batches.last?.userEditedFollowing, [0])
        XCTAssertEqual(sut.reviewedText, wording + "。\n" + wording)
        XCTAssertFalse(sut.hasUnreviewedText)
    }

    func testEditingFirstOfTwoIdenticalReviewedRowsNeverReusesItsEditForSecond() async {
        // The second copy is tested both adjacent to and outside the human context window.
        for gap in [0, 10] {
            let sut = LiveTranscriptRevision { batch in
                batch.targets.map { target in
                    let body = target.text == "相同" ? (target.id == 0 ? "第一句" : "第二句") : target.text
                    return .init(id: target.id, text: body)
                }
            }
            let intervening = (0..<gap).map { "對方：第\($0)句" }
            var lines = ["我：相同"] + intervening + ["我：相同"]
            sut.begin(enabled: true)
            await sut.finish(lines.joined(separator: "\n"))
            XCTAssertEqual(sut.reviewedText.components(separatedBy: "\n"),
                           ["我：第一句"] + intervening + ["我：第二句"])
            lines[0] = "我：手動更正"
            sut.reconcileLocally(lines.joined(separator: "\n"), protectedRows: [0])
            XCTAssertEqual(sut.reviewedText.components(separatedBy: "\n"), lines)
            sut.resume()
            await sut.finish(lines.joined(separator: "\n"), protectedRows: [0])
            XCTAssertEqual(sut.reviewedText.components(separatedBy: "\n"),
                           ["我：手動更正"] + intervening + ["我：第二句"])
        }
    }

    func testAmendingHumanContextRevisitsOnlyNearbyReviewedRows() async {
        actor Requests {
            var batches = [CaptionRevisionBatch]()
            func review(_ batch: CaptionRevisionBatch) -> [CaptionRevisionBatch.Edit] {
                batches.append(batch)
                return batch.targets.map { .init(id: $0.id, text: $0.text + "。") }
            }
        }
        let calls = Requests()
        let sut = LiveTranscriptRevision { await calls.review($0) }
        var lines = (0..<20).map { "我：第\($0)句" }
        lines[8] = "我：原有人手用詞"
        sut.begin(enabled: true)
        await sut.finish(lines.joined(separator: "\n"), protectedRows: [8])
        let originalCalls = await calls.batches.count
        lines[8] = "我：更正人手用詞"
        sut.resume()
        await sut.finish(lines.joined(separator: "\n"), protectedRows: [8])
        let retried = Array((await calls.batches).dropFirst(originalCalls))
        XCTAssertEqual(retried.flatMap { $0.targets.map(\.id) }, [5, 6, 7, 9, 10, 11, 12, 13, 14])
        XCTAssertTrue(retried.allSatisfy { ($0.preceding + $0.following).contains("我：更正人手用詞") })
        XCTAssertFalse(sut.hasUnreviewedText)
    }

    func testChangingHumanWordingAndOrderInvalidatesUncooperativeInFlightResult() async {
        actor Requests {
            var batches = [CaptionRevisionBatch]()
            var first: CheckedContinuation<Void, Never>?
            func review(_ batch: CaptionRevisionBatch, started: XCTestExpectation) async -> [CaptionRevisionBatch.Edit] {
                batches.append(batch)
                let stale = batches.count == 1
                if stale {
                    await withCheckedContinuation {
                        first = $0
                        started.fulfill()
                    }
                }
                return batch.targets.map { .init(id: $0.id, text: stale ? "舊回答" : $0.text + "。") }
            }
            func releaseStale() { first?.resume(); first = nil }
        }
        let calls = Requests()
        let started = expectation(description: "first request")
        let sut = LiveTranscriptRevision(interval: .milliseconds(10)) { await calls.review($0, started: started) }
        sut.begin(enabled: true)
        sut.offer("我：舊詞\n對方：好", protectedRows: [0])
        await fulfillment(of: [started], timeout: 2)
        let current = "對方：好\n我：人手新詞\n對方：好"
        sut.offer(current, protectedRows: [1])
        XCTAssertFalse(sut.status.contains("正在校訂"))
        await calls.releaseStale()
        await sut.finish(current, protectedRows: [1])
        let batches = await calls.batches
        XCTAssertEqual(batches.map { $0.targets.map(\.id) }, [[1], [0], [2]])
        XCTAssertEqual(batches.last?.preceding, ["對方：好", "我：人手新詞"])
        XCTAssertEqual(sut.reviewedText, "對方：好。\n我：人手新詞\n對方：好。")
        XCTAssertFalse(sut.hasUnreviewedText)
    }

    func testOnlyProtectedContentIsCompleteWithoutAnyCloudRequest() async {
        let sut = LiveTranscriptRevision { _ in
            XCTFail("Human wording must never be submitted as a target")
            return []
        }
        sut.begin(enabled: true)
        await sut.finish("我：OpenAI", protectedRows: [0])
        XCTAssertEqual(sut.reviewedText, "我：OpenAI")
        XCTAssertFalse(sut.hasUnreviewedText)
        sut.reconcileLocally("我：OpenAI\n對方：得", protectedRows: [0])
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(sut.hasUnreviewedText)
    }

    func testFinishHasDeadlineAndOldResponseCannotPublishIntoNewSession() async {
        let sut = LiveTranscriptRevision(interval: .seconds(30), finishBudget: .milliseconds(35)) { batch in
            try? await Task.sleep(for: .seconds(2))
            return batch.targets.map { .init(id: $0.id, text: "舊回覆") }
        }
        sut.begin(enabled: true)
        let start = ContinuousClock.now
        await sut.finish("我：舊")
        XCTAssertLessThan(start.duration(to: .now), .seconds(1))
        XCTAssertTrue(sut.status.contains("原稿"))
        sut.begin(enabled: false)
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(sut.reviewedText.isEmpty)
    }
}
