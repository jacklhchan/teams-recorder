import XCTest
@testable import RecorderApp

final class TranscriptReviewTests: XCTestCase {
    func testUnquotedAndAmbiguousSuspicionsAreRejected() throws {
        let sources = TranscriptReviewSource.make(text: "Marly checks DIA. Marly checks DIA.")
        let bad = TranscriptReviewAnalysis(topic: "Network", keywords: ["ExampleISP"], questions: [], issues: [
            .init(sourceID: 0, quote: "invented", candidates: ["Marny"], reason: "name")
        ])
        XCTAssertThrowsError(try bad.validated(sources: sources))
        let repeated = TranscriptReviewAnalysis(topic: "Network", keywords: [], questions: [], issues: [
            .init(sourceID: 0, quote: "Marly", candidates: ["Marny"], reason: "name")
        ])
        XCTAssertThrowsError(try repeated.validated(sources: sources))
    }

    func testSourcePartitionPreservesEveryCharacterAndHasNoInventedTimes() {
        let text = String(repeating: "廣東話 English 👩🏽‍💻\n", count: 200)
        let sources = TranscriptReviewSource.make(text: text, maximumCharacters: 300)
        XCTAssertEqual(sources.map(\.text).joined(), text)
        XCTAssertTrue(sources.allSatisfy { $0.end == nil && $0.start == nil })
        XCTAssertEqual(sources.map(\.id), Array(sources.indices))
    }

    func testOnlyExplicitlyConfirmedTermsEnterPrompt() throws {
        let prompt = try TranscriptReviewPrompt.make(context: "DIA meeting", confirmedTerms: ["Marny", "ExampleISP DNS"])
        XCTAssertTrue(prompt.contains("Marny"))
        XCTAssertTrue(prompt.contains("ExampleISP DNS"))
        XCTAssertThrowsError(try TranscriptReviewPrompt.make(context: String(repeating: "a", count: 9_000), confirmedTerms: []))
    }

    func testReplacingOneAnchoredSpanPreservesEverythingElseAndRejectsStaleDraft() throws {
        let source = "before👩🏽‍💻 Marly checks DIA.\nafter"
        let range = (source as NSString).range(of: "Marly")
        let patch = TranscriptReviewPatch(location: range.location, length: range.length, original: "Marly", replacement: "Marny")
        XCTAssertEqual(try TranscriptReviewPatch.applying([patch], to: source, baseline: source), "before👩🏽‍💻 Marny checks DIA.\nafter")
        XCTAssertThrowsError(try TranscriptReviewPatch.applying([patch], to: source + "edited", baseline: source))
        XCTAssertThrowsError(try TranscriptReviewPatch.applying([patch, patch], to: source, baseline: source))
    }

    func testSecondPassRangeMustBeExplicitBoundedAndInsideRecording() throws {
        XCTAssertThrowsError(try TranscriptReviewAudioRange.validated(start: .nan, end: 4, duration: 20))
        XCTAssertThrowsError(try TranscriptReviewAudioRange.validated(start: 0, end: 500, duration: 600))
        XCTAssertThrowsError(try TranscriptReviewAudioRange.validated(start: 19, end: 30, duration: 20))
        XCTAssertEqual(try TranscriptReviewAudioRange.validated(start: 2, end: 12, duration: 20).start, 2)
    }

    func testReviewCommitKeepsOriginalAuditAndRefusesChangedCanonical() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try TranscriptDocumentStore.save("Marly", in: folder)
        let base = try SecureTranscriptDocumentReader().readCanonical(in: folder, allowLegacy: true).revision
        let commit = TranscriptReviewCommit(baseRevision: base, original: "Marly", revised: "Marny", context: "DIA", confirmedTerms: ["Marny"], llmModel: "llm", asrModel: "asr", candidates: [])
        try TranscriptReviewStore.commit(commit, in: folder)
        XCTAssertEqual(try TranscriptDocumentStore.read(in: folder), "Marny")
        let history = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).filter { $0.lastPathComponent.hasPrefix("transcript-review-revision-") }
        XCTAssertEqual(history.count, 1)
        XCTAssertTrue(try String(contentsOf: history[0]).contains("Marly"))
        XCTAssertThrowsError(try TranscriptReviewStore.commit(commit, in: folder))
        XCTAssertEqual(try TranscriptDocumentStore.read(in: folder), "Marny")
    }
}

extension TranscriptReviewTests {
    func testCriticalSignalsAreReviewHintsAndVocabularyMatchesRemainUnconfirmed() throws {
        let sources = TranscriptReviewSource.make(text: "Marly says do not change 10Gbps or 192.0.2.3.")
        let signals = TranscriptReviewSignals.find(sources: sources, quality: nil)
        XCTAssertFalse(signals.isEmpty)
        XCTAssertTrue(signals.allSatisfy { $0.origin == "重要內容覆核" })
        XCTAssertTrue(signals.allSatisfy { $0.issue.candidates.isEmpty })
        XCTAssertTrue(TranscriptReviewVocabulary.suggestions(quote: "Marly", reference: "Marny\nExampleISP DNS\nMarlo").contains("Marny"))
    }

    func testQualitySignalRequiresCurrentHashAndRealQuote() {
        let text = "Marly checks DIA."
        let chunk = TranscriptQualityChunk(chunkIndex: 1, start: 0, duration: 10, text: text, segments: [], segmentsWithConfidence: 0,
            warnings: [.init(reason: .lowConfidence, segmentIndex: nil, start: 0, end: 10, excerpt: text)])
        let report = TranscriptQualityReport(chunks: [chunk], finalText: text)
        let sources = TranscriptReviewSource.make(text: text, quality: report)
        XCTAssertEqual(sources[0].start, 0)
        XCTAssertEqual(sources[0].end, 10)
        XCTAssertTrue(TranscriptReviewSignals.find(sources: sources, quality: report).contains { $0.origin == "ASR 品質警告" })
        let changed = TranscriptReviewSource.make(text: text + "edited", quality: report)
        XCTAssertNil(changed[0].start)
        XCTAssertFalse(TranscriptReviewSignals.find(sources: changed, quality: report).contains { $0.origin == "ASR 品質警告" })
    }
}

extension TranscriptReviewTests {
    func testSidecarWriteRejectsSymlinkAndUsesOwnerOnlyPermissions() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let target = folder.appendingPathComponent("target")
        try Data("untouched".utf8).write(to: target)
        let sidecar = folder.appendingPathComponent(TranscriptReviewStore.draftName)
        try FileManager.default.createSymbolicLink(at: sidecar, withDestinationURL: target)
        XCTAssertThrowsError(try TranscriptReviewStore.load(in: folder))
        XCTAssertEqual(try String(contentsOf: target), "untouched")
        try FileManager.default.removeItem(at: sidecar)
        try TranscriptDocumentStore.save("old", in: folder)
        let revision = try SecureTranscriptDocumentReader().readCanonical(in: folder, allowLegacy: true).revision
        let commit = TranscriptReviewCommit(baseRevision: revision, original: "old", revised: "new", context: "", confirmedTerms: [], llmModel: "llm", asrModel: "asr", candidates: [])
        try TranscriptReviewStore.commit(commit, in: folder)
        let file = folder.appendingPathComponent("transcript-review-revision-\(commit.id.uuidString).json")
        let permissions = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual((permissions?.intValue ?? 0) & 0o777, 0o600)
    }
}


extension TranscriptReviewTests {
    func testCoarseChunkDoesNotBecomeExactIssueTime() {
        let source = TranscriptReviewSource(id: 4, text: "其實係 Testkin 啊，", location: 0, start: 240, end: 360)
        let decision = TranscriptReviewDecision(issue: .init(sourceID: 4, quote: source.text, candidates: ["Testkin", "Testkit"], reason: "name"), source: source)
        XCTAssertFalse(decision.hasUsableAudioRange)
        XCTAssertNil(decision.start)
        XCTAssertNil(decision.end)
    }
    func testAdoptCandidateChangesOnlyUniqueTermAndPreservesSentence() {
        let issue = TranscriptReviewIssue(sourceID: 4, quote: "其實係 Testkin 啊，", candidates: ["Testkin", "Testkit"], reason: "name")
        XCTAssertEqual(issue.recommendedCandidate, "Testkit")
        XCTAssertEqual(issue.replacement(adopting: "Testkit"), "其實係 Testkit 啊，")
        let casing = TranscriptReviewIssue(sourceID: 4, quote: "我哋提供 TeSt dot AI 服務，", candidates: ["teSt dot AI", "Test dot AI"], reason: "case")
        XCTAssertEqual(casing.replacement(adopting: "Test dot AI"), "我哋提供 Test dot AI 服務，")
        let ambiguous = TranscriptReviewIssue(sourceID: 4, quote: "Marly and Marly join", candidates: ["Marny"], reason: "name")
        XCTAssertNil(ambiguous.replacement(adopting: "Marny"))
    }
    func testQwenAlignmentMapsRepeatedWordsByOriginalLocationAndAddsClipOffset() throws {
        let source = TranscriptReviewSource(id: 4, text: "Testkin 啊 Testkin", location: 0, start: 240, end: 360)
        let words = [TranscriptReviewAlignedWord(text: "Testkin", start: 1, end: 2), .init(text: "啊", start: 2, end: 2.2), .init(text: "Testkin", start: 4, end: 5)]
        let issue = TranscriptReviewIssue(sourceID: 4, quote: "啊 Testkin", candidates: [], reason: "name")
        let result = try TranscriptReviewAlignmentMapping.map(sourceGroup: [source], words: words, issues: [issue], clipStart: 240, clipEnd: 360)
        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result[0].start, 242, accuracy: 0.001)
        XCTAssertEqual(result[0].end, 245, accuracy: 0.001)
        XCTAssertThrowsError(try TranscriptReviewAlignmentMapping.map(sourceGroup: [source], words: [.init(text: "fabricated", start: 1, end: 2)], issues: [issue], clipStart: 240, clipEnd: 360))
        XCTAssertThrowsError(try TranscriptReviewAlignmentMapping.map(sourceGroup: [source], words: [.init(text: "Testkin 啊 Testkin", start: 130, end: 140)], issues: [issue], clipStart: 240, clipEnd: 360))
    }
}


extension TranscriptReviewTests {
    func testOutOfClipTailDoesNotInvalidateEarlierVerifiedAlignment() throws {
        let source = TranscriptReviewSource(id: 0, text: "good tail", location: 0, start: 240, end: 360)
        let words: [TranscriptReviewAlignedWord] = [.init(text: "good", start: 1, end: 2), .init(text: "tail", start: 121, end: 122)]
        let issues: [TranscriptReviewIssue] = [.init(sourceID: 0, quote: "good", candidates: [], reason: "check"), .init(sourceID: 0, quote: "tail", candidates: [], reason: "check")]
        let result = try TranscriptReviewAlignmentMapping.map(sourceGroup: [source], words: words, issues: issues, clipStart: 240, clipEnd: 360)
        XCTAssertEqual(result.map(\.quote), ["good"])
    }
}


extension TranscriptReviewTests {
    func testAdoptingCandidatePreservesExistingManualSentenceEdits() {
        let issue = TranscriptReviewIssue(sourceID: 0, quote: "Marly checks DIA.", candidates: ["Marny"], reason: "name", originalTerm: "Marly")
        XCTAssertEqual(issue.replacement(adopting: "Marny", in: "Marly checks SD-WAN."), "Marny checks SD-WAN.")
        XCTAssertNil(issue.replacement(adopting: "Marny", in: "Drew checks SD-WAN."))
    }
}


extension TranscriptReviewTests {
    func testModelCannotCallWholeSentenceAnOriginalTermAndDeleteContext() {
        let text = "其實係 Testkin 啊，"
        let issue = TranscriptReviewIssue(sourceID: 0, quote: text, candidates: ["Testkit"], reason: "name", originalTerm: text)
        XCTAssertNil(issue.replacement(adopting: "Testkit"))
        let english = TranscriptReviewIssue(sourceID: 0, quote: "Marly checks DIA", candidates: ["Marny"], reason: "name", originalTerm: "Marly checks DIA")
        XCTAssertNil(english.replacement(adopting: "Marny"))
    }
}


extension TranscriptReviewTests {
    func testAdoptingSpacedInitialismOnlyChangesThatTerm() {
        let text = "咁我哋 U A T 嚟嘅 challenge 係流程。"
        let issue = TranscriptReviewIssue(sourceID: 0, quote: text, candidates: ["UAT"], reason: "spacing", originalTerm: "U A T")
        XCTAssertEqual(issue.replacement(adopting: "UAT"), "咁我哋 UAT 嚟嘅 challenge 係流程。")
        XCTAssertEqual(issue.replacement(adopting: "UAT", in: text + "待確認。"), "咁我哋 UAT 嚟嘅 challenge 係流程。待確認。")
        let entire = TranscriptReviewIssue(sourceID: 0, quote: "U A T", candidates: ["UAT"], reason: "spacing", originalTerm: "U A T")
        XCTAssertEqual(entire.replacement(adopting: "UAT"), "UAT")
        let unsafe = TranscriptReviewIssue(sourceID: 0, quote: text, candidates: ["UAT"], reason: "spacing", originalTerm: "U A T 嚟嘅 challenge")
        XCTAssertNil(unsafe.replacement(adopting: "UAT"))
    }
}
