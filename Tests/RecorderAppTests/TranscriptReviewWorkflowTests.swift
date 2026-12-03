import AVFoundation
import AppKit
import SwiftUI
import XCTest
@testable import RecorderApp

@MainActor
final class TranscriptReviewWorkflowTests: XCTestCase {
    func testWorkflowKeepsCandidateSeparateAndBuildsOnlyUserAcceptedPatch() async throws {
        let fixture = try ReviewFixture()
        defer { fixture.remove() }
        let analyzer = ReviewAnalyzer()
        let clips = ReviewClipStub()
        let service = TranscriptReviewService(repository: ReviewRepository(), privacy: fixture.privacy, analyzer: analyzer, clips: clips)
        let model = TranscriptReviewModel(service: service, session: fixture.session, draft: "Marly checks DIA.")
        await model.prepare()
        await model.analyze()
        XCTAssertEqual(model.decisions.count, 1)
        XCTAssertEqual(model.confirmedTerms, [])
        let id = try XCTUnwrap(model.decisions.first?.id)
        model.updateDecision(id) { $0.confirmedTerm = "Marny"; $0.start = 0; $0.end = 5 }
        await model.retranscribe(id)
        XCTAssertEqual(model.candidates.count, 1)
        XCTAssertEqual(try model.revised(current: "Marly checks DIA."), "Marly checks DIA.")
        model.updateDecision(id) { $0.replacement = "Marny"; $0.accepted = true }
        XCTAssertEqual(try model.revised(current: "Marly checks DIA."), "Marny checks DIA.")
        XCTAssertEqual(clips.prompts.count, 1)
        XCTAssertTrue(clips.prompts[0].contains("Marny"))
        XCTAssertFalse(clips.prompts[0].contains("UNCONFIRMED"))
        await model.retranscribe(id)
        XCTAssertEqual(clips.prompts.count, 1, "Same unchanged request should reuse saved candidate")
        try model.saveProgress()
        let resumed = TranscriptReviewModel(service: service, session: fixture.session, draft: "Marly checks DIA.")
        await resumed.prepare()
        XCTAssertEqual(resumed.candidates.count, 1)
        XCTAssertEqual(resumed.decisions.first?.confirmedTerm, "Marny")
    }

    func testPrivacyBlocksBothStagesAndChangedAudioBlocksSecondPass() async throws {
        let fixture = try ReviewFixture()
        defer { fixture.remove() }
        let clips = ReviewClipStub()
        let model = TranscriptReviewModel(service: .init(repository: ReviewRepository(), privacy: fixture.privacy, analyzer: ReviewAnalyzer(), clips: clips), session: fixture.session, draft: "Marly checks DIA.")
        await model.prepare()
        fixture.privacy.setEnabled(true)
        await model.analyze()
        XCTAssertTrue(model.decisions.isEmpty)
        fixture.privacy.setEnabled(false)
        await model.analyze()
        let id = try XCTUnwrap(model.decisions.first?.id)
        model.updateDecision(id) { $0.start = 0; $0.end = 5 }
        try Data("changed audio identity".utf8).write(to: fixture.session.recordingURL)
        await model.retranscribe(id)
        XCTAssertTrue(clips.prompts.isEmpty)
        XCTAssertTrue(model.candidates.isEmpty)
    }

    func testClipExporterExportsOnlySelectedRange() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let input = folder.appendingPathComponent("input.caf")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        do {
            let file = try AVAudioFile(forWriting: input, settings: format.settings)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48_000))
            buffer.frameLength = 48_000
            buffer.floatChannelData![0].initialize(repeating: 0.01, count: 48_000)
            try file.write(from: buffer)
        }
        let output = folder.appendingPathComponent("clip.m4a")
        try await TranscriptReviewClipTranscriber.export(source: input, output: output, range: .validated(start: 0.2, end: 0.5, duration: 1))
        let duration = CMTimeGetSeconds(try await AVURLAsset(url: output).load(.duration))
        XCTAssertGreaterThan(duration, 0.2)
        XCTAssertLessThan(duration, 0.45)
    }
}

private struct ReviewAnalyzer: TranscriptReviewAnalyzing {
    func analyze(sources: [TranscriptReviewSource], context: String, snapshot: OpenAICompatibleProviderSnapshot, progress: @escaping @Sendable (String) async -> Void) async throws -> TranscriptReviewAnalysis {
        .init(topic: "DIA", keywords: ["UNCONFIRMED"], questions: ["Name?"], issues: [.init(sourceID: 0, quote: "Marly", candidates: ["Marny"], reason: "name")])
    }
}
private final class ReviewClipStub: TranscriptReviewClipTranscribing, @unchecked Sendable {
    var prompts: [String] = []
    var ranges: [TranscriptReviewAudioRange] = []
    func transcribe(source: URL, range: TranscriptReviewAudioRange, prompt: String, snapshot: OpenAICompatibleProviderSnapshot) async throws -> String {
        prompts.append(prompt); ranges.append(range); return "Marny checks DIA."
    }
}
private final class ReviewRepository: OpenAICompatibleProviderManaging {
    var llmName = "llm"
    var language = "yue"
    var baseURLText = "http://127.0.0.1:9999"
    func loadProfile() throws -> OpenAICompatibleProviderProfile? { try profile() }
    func save(profile: OpenAICompatibleProviderProfile, replacementAPIKey: String?) throws {}
    func snapshot() throws -> OpenAICompatibleProviderSnapshot { try .validated(profile: profile(), apiKey: nil) }
    func snapshot(overriding profile: OpenAICompatibleProviderProfile) throws -> OpenAICompatibleProviderSnapshot { try .validated(profile: profile, apiKey: nil) }
    func hasAPIKey() throws -> Bool { false }
    func removeAPIKey() throws {}
    func migrateLegacyIfNeeded(settingsURL: URL) throws -> LegacyProviderMigrationOutcome { .notFound }
    private func profile() throws -> OpenAICompatibleProviderProfile {
        try .validated(baseURLText: baseURLText, asrModel: "asr", llmModel: llmName, language: language, prompt: "")
    }
}
private struct ReviewFixture {
    let session: RecordingSession
    let privacy: PrivacyModePolicy
    @MainActor init() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let audio = folder.appendingPathComponent("recording.m4a")
        try Data("fixture".utf8).write(to: audio)
        try TranscriptDocumentStore.save("Marly checks DIA.", in: folder)
        session = .init(id: folder, folderURL: folder, recordingURL: audio, createdAt: Date(), duration: 20, fileSize: 7, metadata: .init())
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        defaults.set(false, forKey: PrivacyModePolicy.defaultsKey)
        privacy = PrivacyModePolicy(defaults: defaults)
    }
    func remove() { try? FileManager.default.removeItem(at: session.folderURL) }
}

extension TranscriptReviewWorkflowTests {
    func testLibraryReviewCommitPublishesOnlyAfterSaveAndRejectsOldRevision() async throws {
        let fixture = try ReviewFixture()
        defer { fixture.remove() }
        let session = fixture.session
        let feature = LibraryFeatureModel(sessionLoader: { _ in [session] }, sessionReloader: { $0 },
            searchDocumentLoader: { .init(metadataText: $0.displayName, transcriptText: (try? TranscriptDocumentStore.read(in: $0.folderURL)) ?? "") },
            recovery: { _ in }, trashHandler: { _ in true })
        let loaded = expectation(description: "loaded")
        feature.onSessionsLoaded = { _ in loaded.fulfill() }
        feature.refresh(workspace: session.folderURL.deletingLastPathComponent(), fence: .initial)
        await fulfillment(of: [loaded], timeout: 2)
        feature.onSessionsLoaded = nil
        var edits = 0
        feature.onTranscriptEdited = { _ in edits += 1 }
        let revision = try SecureTranscriptDocumentReader().readCanonical(in: session.folderURL, allowLegacy: true).revision
        let commit = TranscriptReviewCommit(baseRevision: revision, original: "Marly checks DIA.", revised: "Marny checks DIA.", context: "DIA", confirmedTerms: ["Marny"], llmModel: "llm", asrModel: "asr", candidates: [])
        let success = await feature.saveTranscript(commit.revised, for: session, fence: .initial, review: commit)
        XCTAssertEqual(success, .saved(sessionID: session.id, .transcript))
        XCTAssertEqual(edits, 1)
        XCTAssertEqual(feature.sessions.first?.searchDocument.transcriptText, "Marny checks DIA.")
        let stale = await feature.saveTranscript(commit.revised, for: session, fence: .initial, review: commit)
        XCTAssertTrue(stale.savedArtifacts.isEmpty)
        XCTAssertEqual(edits, 1)
        XCTAssertEqual(try TranscriptDocumentStore.read(in: session.folderURL), "Marny checks DIA.")
    }
}

extension TranscriptReviewWorkflowTests {
    func testPrivacyCancellationRejectsLateAnalyzerCompletion() async throws {
        let fixture = try ReviewFixture()
        defer { fixture.remove() }
        let started = expectation(description: "analyzer started")
        let finished = expectation(description: "analyzer resumed")
        let delayed = DelayedReviewAnalyzer(started: started, finished: finished)
        let model = TranscriptReviewModel(service: .init(repository: ReviewRepository(), privacy: fixture.privacy, analyzer: delayed, clips: ReviewClipStub()), session: fixture.session, draft: "Marly checks DIA.")
        await model.prepare()
        model.startAnalysis()
        await fulfillment(of: [started], timeout: 2)
        fixture.privacy.setEnabled(true)
        XCTAssertFalse(model.isWorking)
        await delayed.release()
        await fulfillment(of: [finished], timeout: 2)
        for _ in 0..<10 { await Task.yield() }
        XCTAssertNil(model.analysis)
        XCTAssertTrue(model.decisions.isEmpty)
    }
}
private actor DelayedReviewAnalyzer: TranscriptReviewAnalyzing {
    let started: XCTestExpectation
    let finished: XCTestExpectation
    var continuation: CheckedContinuation<Void, Never>?
    init(started: XCTestExpectation, finished: XCTestExpectation) { self.started = started; self.finished = finished }
    func analyze(sources: [TranscriptReviewSource], context: String, snapshot: OpenAICompatibleProviderSnapshot, progress: @escaping @Sendable (String) async -> Void) async throws -> TranscriptReviewAnalysis {
        await withCheckedContinuation { continuation in self.continuation = continuation; started.fulfill() }
        finished.fulfill()
        return .init(topic: "late result", keywords: [], questions: [], issues: [])
    }
    func release() { continuation?.resume(); continuation = nil }
}

extension TranscriptReviewWorkflowTests {
    func testIncompleteConflictingProgressCanBeReopenedForCorrection() async throws {
        let fixture = try ReviewFixture()
        defer { fixture.remove() }
        let service = TranscriptReviewService(repository: ReviewRepository(), privacy: fixture.privacy, analyzer: ReviewAnalyzer(), clips: ReviewClipStub())
        let draft = "Marly checks 10Gbps."
        let model = TranscriptReviewModel(service: service, session: fixture.session, draft: draft)
        await model.prepare(); await model.analyze()
        let id = try XCTUnwrap(model.decisions.first?.id)
        model.updateDecision(id) { $0.replacement = ""; $0.accepted = true }
        try model.saveProgress()
        let resumed = TranscriptReviewModel(service: service, session: fixture.session, draft: draft)
        await resumed.prepare()
        XCTAssertTrue(resumed.isReady, "Intermediate invalid patches must remain editable after reopen")
        XCTAssertEqual(resumed.decisions.first?.replacement, "")
        XCTAssertThrowsError(try resumed.revised(current: draft))
    }

    func testReanalysisRetainsAdvisoryCorrectionsAndCandidates() async throws {
        let fixture = try ReviewFixture()
        defer { fixture.remove() }
        let service = TranscriptReviewService(repository: ReviewRepository(), privacy: fixture.privacy, analyzer: ReviewAnalyzer(), clips: ReviewClipStub())
        let model = TranscriptReviewModel(service: service, session: fixture.session, draft: "Marly checks 10Gbps.")
        await model.prepare(); await model.analyze()
        let id = try XCTUnwrap(model.decisions.first(where: { $0.origin == "重要內容覆核" })?.id)
        model.updateDecision(id) { $0.confirmedTerm = "10Gbps"; $0.start = 0; $0.end = 5 }
        await model.retranscribe(id)
        await model.analyze()
        XCTAssertEqual(model.decisions.first(where: { $0.id == id })?.confirmedTerm, "10Gbps")
        XCTAssertEqual(model.candidates.first?.issueID, id)
    }

    func testResumedASRDoesNotChangeOriginalAnalysisModelAttribution() async throws {
        let fixture = try ReviewFixture()
        defer { fixture.remove() }
        let service = TranscriptReviewService(repository: ReviewRepository(), privacy: fixture.privacy, analyzer: ReviewAnalyzer(), clips: ReviewClipStub())
        let model = TranscriptReviewModel(service: service, session: fixture.session, draft: "Marly checks DIA.")
        await model.prepare(); await model.analyze(); try model.saveProgress()
        let changed = ReviewRepository(); changed.llmName = "new-llm"
        let resumed = TranscriptReviewModel(service: .init(repository: changed, privacy: fixture.privacy, analyzer: ReviewAnalyzer(), clips: ReviewClipStub()), session: fixture.session, draft: "Marly checks DIA.")
        await resumed.prepare()
        let id = try XCTUnwrap(resumed.decisions.first?.id)
        resumed.updateDecision(id) { $0.start = 0; $0.end = 5 }
        await resumed.retranscribe(id)
        XCTAssertEqual(resumed.llmModel, "llm")
    }
}

extension TranscriptReviewWorkflowTests {
    func testReviewSheetRendersLightAndDarkPreviews() async throws {
        let fixture = try ReviewFixture()
        defer { fixture.remove() }
        let service = TranscriptReviewService(repository: ReviewRepository(), privacy: fixture.privacy, analyzer: ReviewAnalyzer(), clips: ReviewClipStub())
        let model = TranscriptReviewModel(service: service, session: fixture.session, draft: "Marly checks DIA.")
        await model.prepare()
        model.context = "ExampleCo 與 ExampleISP 討論 Campus Wi-Fi 的 10G DIA；請確認技術詞及人名。"
        model.referenceTerms = "Marny\nMarlo\nManny\nExampleISP DNS"
        await model.analyze()
        let id = try XCTUnwrap(model.decisions.first?.id)
        model.updateDecision(id) { $0.confirmedTerm = "Marny"; $0.start = 0; $0.end = 5; $0.replacement = "Marny"; $0.accepted = true }
        await model.retranscribe(id)
        try model.saveProgress()
        let actions = TranscriptReviewActions(service: service, canProcess: { true }, save: { session, _ in .saved(sessionID: session.id, .transcript) })
        for scheme in [ColorScheme.light, .dark] {
            let view = TranscriptReviewSheet(model: model, editorText: .constant("Marly checks DIA."), actions: actions)
                .environment(\.colorScheme, scheme)
            let host = NSHostingView(rootView: view)
            let frame = NSRect(x: 0, y: 0, width: 960, height: 1_220)
            host.frame = frame
            let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: scheme == .light ? .aqua : .darkAqua)
            host.appearance = window.appearance
            window.contentView = host; window.orderFront(nil)
            try await Task.sleep(for: .milliseconds(120))
            window.layoutIfNeeded(); host.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            let name = scheme == .light ? "light" : "dark"
            try data.write(to: URL(fileURLWithPath: "/private/tmp/recorder-review-phase1-\(name).png"))
            XCTAssertGreaterThan(bitmap.pixelsWide, 900)
            XCTAssertGreaterThan(bitmap.pixelsHigh, 1_100)
            window.orderOut(nil); window.close()
        }
    }
}

extension TranscriptReviewWorkflowTests {
    func testResumingWithDifferentProviderDoesNotReuseSameNamedModelCandidate() async throws {
        let fixture = try ReviewFixture()
        defer { fixture.remove() }
        let clips = ReviewClipStub()
        let service = TranscriptReviewService(repository: ReviewRepository(), privacy: fixture.privacy, analyzer: ReviewAnalyzer(), clips: clips)
        let model = TranscriptReviewModel(service: service, session: fixture.session, draft: "Marly checks DIA.")
        await model.prepare(); await model.analyze()
        let id = try XCTUnwrap(model.decisions.first?.id)
        model.updateDecision(id) { $0.start = 0; $0.end = 5 }
        await model.retranscribe(id)
        let other = ReviewRepository(); other.baseURLText = "http://127.0.0.1:9998"
        let resumed = TranscriptReviewModel(service: .init(repository: other, privacy: fixture.privacy, analyzer: ReviewAnalyzer(), clips: clips), session: fixture.session, draft: "Marly checks DIA.")
        await resumed.prepare(); await resumed.retranscribe(id)
        XCTAssertEqual(clips.prompts.count, 2, "Provider identity belongs in the candidate cache key")
    }
}


extension TranscriptReviewWorkflowTests {
    func testAdoptionConfirmsAndStagesTextWithoutTriggeringASR() async throws {
        let fixture = try ReviewFixture(); defer { fixture.remove() }
        let clips = ReviewClipStub()
        let model = TranscriptReviewModel(service: .init(repository: ReviewRepository(), privacy: fixture.privacy, analyzer: ReviewAnalyzer(), clips: clips), session: fixture.session, draft: "Marly checks DIA.")
        await model.prepare(); await model.analyze()
        let id = try XCTUnwrap(model.decisions.first?.id)
        model.adoptCandidate(id, candidate: "Marny")
        XCTAssertEqual(model.decisions.first?.confirmedTerm, "Marny")
        XCTAssertEqual(model.acceptedCount, 1)
        XCTAssertEqual(try model.makeCommit(current: model.baseline).revised, "Marny checks DIA.")
        XCTAssertTrue(clips.prompts.isEmpty, "Adoption and saving text never imply an ASR call")
    }
    func testAlignmentReplacesCoarseRangeCachesAndFeedsOnlyConfirmedTermsToSecondASR() async throws {
        let fixture = try ReviewFixture(); defer { fixture.remove() }
        let report = TranscriptQualityReport(chunks: [.init(chunkIndex: 1, start: 0, duration: 20, text: "Marly checks DIA.", segments: [], segmentsWithConfidence: 0, warnings: [])], finalText: "Marly checks DIA.")
        let manifest = TranscriptionPublicationManifest(model: "asr", language: "yue", chunkCount: 1, responseFormats: ["json"], quality: report)
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(manifest).write(to: fixture.session.folderURL.appendingPathComponent("transcription.json"))
        let aligner = ReviewAlignerStub(); let clips = ReviewClipStub()
        let model = TranscriptReviewModel(service: .init(repository: ReviewRepository(), privacy: fixture.privacy, analyzer: ReviewAnalyzer(), clips: clips, aligner: aligner), session: fixture.session, draft: "Marly checks DIA.")
        await model.prepare(); await model.analyze()
        let id = try XCTUnwrap(model.decisions.first?.id)
        XCTAssertEqual(model.decisions.first?.start, 2)
        XCTAssertEqual(model.decisions.first?.end, 4)
        XCTAssertEqual(model.decisions.first?.rangeSource, .forcedAlignment)
        await model.alignTimes()
        XCTAssertEqual(aligner.calls, 1, "Unchanged aligned ranges are cached")
        model.adoptCandidate(id, candidate: "Marny")
        await model.retranscribe(id)
        XCTAssertEqual(clips.ranges, [.init(start: 2, end: 4)])
        XCTAssertTrue(clips.prompts[0].contains("Marny"))
        model.setAudioTime(id, seconds: 3, start: true)
        XCTAssertEqual(model.decisions.first?.rangeSource, .manual)
        await model.alignTimes()
        XCTAssertEqual(model.decisions.first?.start, 3, "Manual ranges must survive alignment")
    }
    func testLegacyCoarseTimesCannotSilentlyTriggerSecondASR() async throws {
        let fixture = try ReviewFixture(); defer { fixture.remove() }
        let clips = ReviewClipStub()
        let service = TranscriptReviewService(repository: ReviewRepository(), privacy: fixture.privacy, analyzer: ReviewAnalyzer(), clips: clips)
        let model = TranscriptReviewModel(service: service, session: fixture.session, draft: "Marly checks DIA.")
        await model.prepare(); await model.analyze()
        var doc = try XCTUnwrap(model.currentDocument)
        doc.decisions[0].start = 0; doc.decisions[0].end = 20; doc.decisions[0].rangeSource = nil
        try TranscriptReviewStore.save(doc, in: fixture.session.folderURL)
        let resumed = TranscriptReviewModel(service: service, session: fixture.session, draft: model.baseline)
        await resumed.prepare(); await resumed.retranscribe(doc.decisions[0].id)
        XCTAssertTrue(clips.prompts.isEmpty)
        XCTAssertEqual(resumed.decisions.first?.start, 0, "Preserve legacy user data while marking it unverified")
        XCTAssertFalse(resumed.decisions[0].hasUsableAudioRange)
    }
}
private final class ReviewAlignerStub: TranscriptReviewAligning, @unchecked Sendable {
    var calls = 0
    func align(audio: URL, sources: [TranscriptReviewSource], issues: [TranscriptReviewIssue]) async throws -> [TranscriptReviewAlignedIssue] {
        calls += 1
        return issues.map { .init(sourceID: $0.sourceID, quote: $0.quote, start: 2, end: 4) }
    }
}


extension TranscriptReviewWorkflowTests {
    func testManualStartAndEndCanBeEnteredSeparatelyAndAcceptedRebaseKeepsChunkContext() async throws {
        let fixture = try ReviewFixture(); defer { fixture.remove() }
        let model = TranscriptReviewModel(service: .init(repository: ReviewRepository(), privacy: fixture.privacy, analyzer: ReviewAnalyzer(), clips: ReviewClipStub()), session: fixture.session, draft: "Marly checks DIA.")
        await model.prepare(); await model.analyze()
        let id = try XCTUnwrap(model.decisions.first?.id)
        model.setAudioTime(id, seconds: 2, start: true); model.setAudioTime(id, seconds: 4, start: false)
        XCTAssertEqual(model.decisions[0].start, 2); XCTAssertEqual(model.decisions[0].end, 4)
        model.adoptCandidate(id, candidate: "Marny")
        let doc = try XCTUnwrap(model.currentDocument)
        XCTAssertEqual(TranscriptReviewService.rebasedSources(saved: doc, draft: model.baseline), doc.sources,
                       "Staged, uncommitted edits must not invalidate the original chunk context on reopen")
        let sources = try XCTUnwrap(TranscriptReviewService.rebasedSources(saved: doc, draft: "Marny checks DIA."))
        XCTAssertEqual(sources.map(\.text).joined(), "Marny checks DIA.")
        XCTAssertNil(TranscriptReviewService.rebasedSources(saved: doc, draft: "unrelated user edit"))
    }
}


extension TranscriptReviewWorkflowTests {
    func testPrivacyChangeRejectsLateAlignmentResult() async throws {
        let fixture = try ReviewFixture(); defer { fixture.remove() }
        let report = TranscriptQualityReport(chunks: [.init(chunkIndex: 1, start: 0, duration: 20, text: "Marly checks DIA.", segments: [], segmentsWithConfidence: 0, warnings: [])], finalText: "Marly checks DIA.")
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(TranscriptionPublicationManifest(model: "asr", language: "yue", chunkCount: 1, responseFormats: ["json"], quality: report)).write(to: fixture.session.folderURL.appendingPathComponent("transcription.json"))
        let started = expectation(description: "alignment started"), finished = expectation(description: "alignment finished")
        let aligner = DelayedReviewAligner(started: started, finished: finished)
        let model = TranscriptReviewModel(service: .init(repository: ReviewRepository(), privacy: fixture.privacy, analyzer: ReviewAnalyzer(), clips: ReviewClipStub(), aligner: aligner), session: fixture.session, draft: "Marly checks DIA.")
        await model.prepare(); model.startAnalysis()
        await fulfillment(of: [started], timeout: 2)
        fixture.privacy.setEnabled(true)
        await aligner.release()
        await fulfillment(of: [finished], timeout: 2)
        for _ in 0..<10 { await Task.yield() }
        XCTAssertFalse(model.isWorking)
        XCTAssertTrue(model.decisions.allSatisfy { !$0.hasUsableAudioRange })
    }
}
private actor DelayedReviewAligner: TranscriptReviewAligning {
    let started: XCTestExpectation; let finished: XCTestExpectation
    var continuation: CheckedContinuation<Void, Never>?
    init(started: XCTestExpectation, finished: XCTestExpectation) { self.started = started; self.finished = finished }
    func align(audio: URL, sources: [TranscriptReviewSource], issues: [TranscriptReviewIssue]) async throws -> [TranscriptReviewAlignedIssue] {
        await withCheckedContinuation { continuation in self.continuation = continuation; started.fulfill() }
        finished.fulfill()
        return issues.map { .init(sourceID: $0.sourceID, quote: $0.quote, start: 2, end: 4) }
    }
    func release() { continuation?.resume(); continuation = nil }
}

extension TranscriptReviewWorkflowTests {
    func testDefaultLocalAlignerReadsCurrentSavedSpokenLanguage() throws {
        let repository = ReviewRepository()
        let privacy = PrivacyModePolicy(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let service = TranscriptReviewService(repository: repository, privacy: privacy)
        let aligner = try XCTUnwrap(service.aligner as? QwenTranscriptReviewAligner)
        for language in MeetingLanguage.allCases {
            repository.language = language.rawValue
            XCTAssertEqual(try aligner.language(), language)
        }
    }
}
