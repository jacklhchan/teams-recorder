import XCTest
@testable import RecorderApp

@MainActor
final class CodexLiveIntegrationTests: XCTestCase {
    /// Both opt-in cases use their own settings and hard-coded synthetic data.
    private func isolatedPolicy() throws -> PrivacyModePolicy {
        guard ProcessInfo.processInfo.environment["RECORDER_CODEX_LIVE_INTEGRATION"] == "1" else {
            throw XCTSkip("Opt in to send a synthetic sentence using the signed-in Codex CLI.")
        }
        let suite = "RecorderTests.CodexLive.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        return PrivacyModePolicy(defaults: defaults)
    }

    func testSignedInCodexCanReviewSyntheticLiveRowAndResolveWordDecisions() async throws {
        let reviewer = try CodexCaptionReviewer.makeReviewer(privacy: isolatedPolicy(), language: .english)
        let review = LiveTranscriptRevision(interval: .milliseconds(50), review: reviewer)
        review.begin(enabled: true)
        defer { review.cancel() }

        let prefix = "[00:02] 我："
        let raw = "I recieved teh blue envlope yesterday."
        let row = prefix + raw
        let start = ContinuousClock.now
        let deadline = start.advanced(by: .seconds(110))
        review.offer(row, rowIDs: ["synthetic-1"])
        while review.reviewedText.isEmpty && !review.status.contains("保留原稿") && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        let changed = try XCTUnwrap(review.reviewLines.first?.parts.first {
            $0.isChange && !$0.original.isEmpty && !$0.text.isEmpty
        }, "No replacement for the synthetic typo. Status: \(review.status)")
        let line = try XCTUnwrap(review.reviewLines.first)
        XCTAssertEqual(line.prefix, prefix)
        XCTAssertEqual(line.parts.map(\.original).joined(), raw)
        let automaticallyAccepted = prefix + line.parts.map(\.text).joined()
        XCTAssertEqual(review.reviewedText, automaticallyAccepted)
        XCTAssertNotEqual(review.reviewedText, row)
        let elapsed = start.duration(to: .now)
        print("Synthetic Codex live review took \(elapsed). Accepted text: \(automaticallyAccepted)")
        await review.finish(row, rowIDs: ["synthetic-1"])
        XCTAssertFalse(review.hasUnreviewedText)

        var persisted: [String] = []
        func applying(_ replacement: String) -> String {
            prefix + line.parts.map { $0.id == changed.id ? replacement : $0.text }.joined()
        }
        try review.resolve(line: line.id, part: changed.id, decision: .edit("custom")) { persisted.append($0) }
        XCTAssertEqual(review.reviewedText, applying("custom"))
        try review.resolve(line: line.id, part: changed.id, decision: .discard) { persisted.append($0) }
        XCTAssertEqual(review.reviewedText, applying(changed.original))
        XCTAssertEqual(persisted, [applying("custom"), applying(changed.original)])
        XCTAssertFalse(review.reviewLines[0].parts[changed.id].isChange)
    }

    func testSignedInCodexPreservesCantoneseAndEnglishInSyntheticMeetingRow() async throws {
        let reviewer = try CodexCaptionReviewer.makeReviewer(privacy: isolatedPolicy(), language: .cantonese)
        let batch = CaptionRevisionBatch(
            preceding: [],
            targets: [.init(id: 7, prefix: "對方：", text: "我哋喺 Microsoft Teems 開 meeting，3 點見啦。")],
            following: [],
            referenceTerms: [.init(term: "Microsoft Teams", aliases: ["Microsoft Teems"])]
        )
        let start = ContinuousClock.now
        let edits = try await reviewer(batch)
        XCTAssertEqual(edits.map(\.id), [7])
        let text = try XCTUnwrap(edits.first?.text)
        XCTAssertTrue(text.contains("Microsoft Teams"))
        XCTAssertTrue(text.contains("meeting"))
        XCTAssertTrue(text.contains("我哋"))
        XCTAssertTrue(text.contains("3") || text.contains("三"))
        print("Synthetic Cantonese Codex review took \(start.duration(to: .now)). Accepted text: \(text)")
    }
}
