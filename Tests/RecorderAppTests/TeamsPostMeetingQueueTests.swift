import Darwin
import Foundation
import XCTest
@testable import RecorderApp

@MainActor
final class TeamsPostMeetingQueueTests: XCTestCase {
    func testWebinarRequiresCodexOptInAndRecoversMandarinAstraJob() throws {
        let f = try PostMeetingFixture()
        let source = try XCTUnwrap(RecordingSource(rawValue: "webinar"))
        let started = Date(timeIntervalSince1970: 100)
        let completion = f.completion(source: source, start: started)
        func admit(enabled: Bool = true, codex: Double?) throws -> Bool {
            try f.queue.enqueue(completion: completion, workspace: f.workspace, enabled: enabled,
                                language: .english, enabledSince: started, codexSince: codex)
        }
        XCTAssertFalse(try admit(enabled: false, codex: 99))
        XCTAssertFalse(try admit(codex: nil))
        XCTAssertFalse(try admit(codex: 101))
        XCTAssertTrue(try admit(codex: 99))
        try f.queue.setStage(.transcribing, for: completion.itemID, in: f.workspace)
        let reopened = TeamsPostMeetingQueue(storeURL: f.store)
        let job = try XCTUnwrap(reopened.next(in: f.workspace))
        XCTAssertEqual(job.id, completion.itemID)
        XCTAssertTrue(job.isWebinar)
        XCTAssertEqual(job.language, .mandarin)
        XCTAssertEqual(job.codexAuthorization, 99)
    }

    func testWebinarOnlySendsOriginalAstraEvenWithManualSharingEnabled() async throws {
        let f = try PostMeetingFixture()
        let live = "Live captions"
        let store = RecordingPendingStore(root: f.workspace)
        let session = try store.openSession(for: f.folder.lastPathComponent)
        try store.saveLiveCaptionDraft(live, in: session, finalizeLiveTranscript: true)
        try TeamsPostMeetingTranscriptSource.markCompletedLive(editableText: live, in: session)
        try Data(#"{"source":"webinar"}"#.utf8).write(
            to: f.folder.appendingPathComponent(RecordingSessionMetadataStore.fileName))
        let since = Date().timeIntervalSince1970 - 5
        try f.queue.enqueue(completion: f.completion(source: .webinar), workspace: f.workspace,
                            enabled: true, language: .cantonese, codexSince: since)
        let job = try XCTUnwrap(f.queue.next(in: f.workspace))
        XCTAssertEqual(TeamsPostMeetingTranscriptSource.resolve(in: f.folder), .completedLive)
        XCTAssertThrowsError(try job.reviewTranscript())
        let outbox = DotShareOutbox(root: f.root.appendingPathComponent("dot"))
        let sharing = DotSharingFeatureModel(store: outbox,
            privacyPolicy: PrivacyModePolicy(defaults: UserDefaults(suiteName: UUID().uuidString)!),
            manualSharingClient: .init(copyText: { _ in XCTFail("clipboard"); return false },
                                       openURL: { _ in XCTFail("browser"); return false }),
            pluginHandoffAvailable: true)
        let request = try DotShareRequest.make(title: "Webinar", meetingStart: Date(),
            timeZoneID: "Asia/Hong_Kong", instructions: "Summarise", transcript: live)
        let result = await sharing.handoffConfirmed(request, sourceFolder: f.folder)
        XCTAssertFalse(result.accepted)
        XCTAssertFalse(sharing.prepareManualSend(request, sourceFolder: f.folder).accepted)
        XCTAssertTrue(try outbox.receipts().isEmpty)

        let metadata = f.folder.appendingPathComponent(RecordingSessionMetadataStore.fileName)
        try Data("corrupt".utf8).write(to: metadata)
        let stale = await sharing.handoffConfirmed(request, sourceFolder: f.folder, webinar: true)
        XCTAssertFalse(stale.accepted)
        XCTAssertFalse(sharing.prepareManualSend(request, sourceFolder: f.folder, webinar: true).accepted)
        try Data(#"{"source":"webinar"}"#.utf8).write(to: metadata)
        let text = "會後逐字稿"
        let manifest = TranscriptionPublicationManifest(model: "gpt-6.3-astra", language: "zh", chunkCount: 1,
            responseFormats: ["json"], quality: TranscriptQualityReport(chunks: [], finalText: text),
            reasoningEffort: "high")
        _ = try TranscriptionArtifactPublisher().publish(rawText: "raw", finalText: text,
            manifest: manifest, logEvents: [.started, .completed], sessionFolder: f.folder)
        XCTAssertEqual(try job.reviewTranscript(), text)
        let sha = try TeamsPostMeetingTranscriptSource.reviewDocument(in: f.folder).revision.sha256
        try f.queue.setStage(.ready, for: job.id, in: f.workspace, pendingDotSHA: sha)
        try outbox.setSharingAllowed(true)
        let restarted = TeamsPostMeetingQueue(storeURL: f.store)
        let ready = try XCTUnwrap(restarted.jobs(in: f.workspace).first)
        let id = try XCTUnwrap(restarted.enqueueAstraForDot(ready, workspace: f.workspace, committedSHA: sha,
            dotSince: since, codexSince: since, instructions: "Summarise", store: outbox))
        XCTAssertEqual(try outbox.readRequest(id: id).transcript, text)
        try Data(live.utf8).write(to: TranscriptDocumentStore.editableURL(in: f.folder))
        XCTAssertThrowsError(try ready.reviewTranscript())
    }

    func testAutoDotRequiresAstraCommitAndCurrentConsent() throws {
        let f = try PostMeetingFixture()
        let since = Date().timeIntervalSince1970 - 1
        try f.queue.enqueue(completion: f.completion(), workspace: f.workspace, enabled: true,
                            language: .english, codexSince: since)
        var job = try XCTUnwrap(f.queue.next(in: f.workspace))
        let store = DotShareOutbox(root: f.root.appendingPathComponent("dot"))
        try store.setSharingAllowed(true)
        let transcript = "[00:00:02] Speaker A：Synthetic Astra meeting.\n[00:00:08] Speaker B：收到。"
        let quality = TranscriptQualityReport(chunks: [], finalText: transcript)
        func publish(_ model: String) throws -> String {
            let manifest = TranscriptionPublicationManifest(model: model, language: "en", chunkCount: 1,
                responseFormats: ["json"], quality: quality, reasoningEffort: "high")
            _ = try TranscriptionArtifactPublisher().publish(rawText: "raw", finalText: transcript, manifest: manifest,
                logEvents: [.started, .completed], sessionFolder: f.folder)
            return try TeamsPostMeetingTranscriptSource.reviewDocument(in: f.folder).revision.sha256
        }
        func send(_ digest: String, dot: Double? = nil, codex: Double? = nil) throws -> String? {
            try f.queue.enqueueAstraForDot(job, workspace: f.workspace, committedSHA: digest,
                dotSince: dot ?? since, codexSince: codex ?? since, instructions: "Summarise", store: store)
        }
        let initialDigest = try publish("gpt-6.3-astra")
        XCTAssertNil(try send(initialDigest))
        try f.queue.setStage(.ready, for: job.id, in: f.workspace, pendingDotSHA: initialDigest)
        job = try XCTUnwrap(f.queue.jobs(in: f.workspace).first)
        XCTAssertNil(try send(publish("other")))
        let digest = try publish("gpt-6.3-astra")
        XCTAssertNil(try send(digest, dot: since + 5))
        XCTAssertNil(try send(digest, codex: since - 5))
        XCTAssertNil(try send("different"))
        try store.setSharingAllowed(false)
        XCTAssertNil(try send(digest))
        try store.setSharingAllowed(true)
        XCTAssertTrue(try store.receipts().isEmpty)
        try Data("edited".utf8).write(to: f.folder.appendingPathComponent("transcript.txt"))
        XCTAssertNil(try send(digest))
        _ = try publish("gpt-6.3-astra")
        let id = try XCTUnwrap(send(digest))
        let reopened = TeamsPostMeetingQueue(storeURL: f.store)
        let recovered = try XCTUnwrap(reopened.jobs(in: f.workspace).first)
        XCTAssertEqual(try reopened.enqueueAstraForDot(recovered, workspace: f.workspace, committedSHA: digest,
            dotSince: since, codexSince: since, instructions: "Edited after restart", store: store), id)
        try reopened.recordDotRequest(id, for: recovered, in: f.workspace)
        XCTAssertNil(try send(digest))
        XCTAssertEqual(try store.receipts().count, 1)
        XCTAssertEqual(try store.readRequest(id: id).transcript, transcript)
        try Data("edited".utf8).write(to: f.folder.appendingPathComponent("transcript.txt"))
        XCTAssertNil(try send(digest))
    }

    func testInterruptedCodexWorkRequiresManualRetryAndKeepsOriginalReady() throws {
        let f = try PostMeetingFixture()
        let completion = f.completion()
        try f.queue.enqueue(completion: completion, workspace: f.workspace, enabled: true, language: .english)
        let job = try XCTUnwrap(f.queue.next(in: f.workspace))
        var notes = TeamsNotesState(phase: .queued, template: .customer, sourceDigest: "fixture")
        try f.queue.setStage(.ready, for: job.id, in: f.workspace, queuedNotes: notes)
        let reopened = TeamsPostMeetingQueue(storeURL: f.store)
        XCTAssertEqual(reopened.jobs(in: f.workspace).first?.notes, notes)
        notes.phase = .generating
        try reopened.setNotes(notes, for: job, in: f.workspace)
        let relaunched = TeamsPostMeetingQueue(storeURL: f.store)
        XCTAssertEqual(relaunched.jobs(in: f.workspace).first?.notes?.phase, .failed)
        XCTAssertEqual(relaunched.jobs(in: f.workspace).first?.stage, .ready)
        try relaunched.setStage(.skipped, for: job.id, in: f.workspace)
        XCTAssertThrowsError(try relaunched.setNotes(notes, for: job, in: f.workspace))
    }

    func testAdmissionUsesTeamsOptInStartTimeAndStablePublicationID() throws {
        let f = try PostMeetingFixture()
        let start = Date(timeIntervalSince1970: 100)
        for (source, enabled, since, started) in [
            (RecordingSource.manual, true, start, start),
            (.imported, true, start, start),
            (.teamsAutomatic, false, start, start),
            (.teamsAutomatic, true, start.addingTimeInterval(1), start),
            (.teamsAutomatic, true, start, nil as Date?)
        ] {
            XCTAssertFalse(try f.queue.enqueue(completion: f.completion(source: source, start: started),
                                               workspace: f.workspace, enabled: enabled, language: .english,
                                               enabledSince: since))
        }
        let completed = f.completion(start: start)
        XCTAssertTrue(try f.queue.enqueue(completion: completed, workspace: f.workspace, enabled: true,
                                          language: .mandarin, enabledSince: start))
        XCTAssertFalse(try f.queue.enqueue(completion: completed, workspace: f.workspace, enabled: true, language: .english))
        let reopened = TeamsPostMeetingQueue(storeURL: f.store)
        let job = try XCTUnwrap(reopened.next(in: f.workspace))
        XCTAssertEqual(job.id, completed.itemID)
        XCTAssertEqual(job.language, .mandarin)
        XCTAssertEqual(job.meetingStart, start)
        XCTAssertEqual(job.timezoneID, TimeZone.current.identifier)
        XCTAssertEqual(job.recordingURL.path, f.recording.path)
        XCTAssertTrue(reopened.jobs(in: f.root).isEmpty)
    }

    func testRestartRequeuesInterruptedWorkAndRetainsExplicitDecisions() throws {
        let f = try PostMeetingFixture()
        let completion = f.completion()
        try f.queue.enqueue(completion: completion, workspace: f.workspace, enabled: true, language: .english)
        try f.queue.setStage(.transcribing, for: completion.itemID, in: f.workspace)
        XCTAssertEqual(f.queue.jobs(in: f.workspace).first?.stage, .transcribing)
        XCTAssertNil(f.queue.next(in: f.workspace))
        let reopened = TeamsPostMeetingQueue(storeURL: f.store)
        XCTAssertEqual(reopened.next(in: f.workspace)?.stage, .pending)
        try reopened.setStage(.needsAttention, for: completion.itemID, in: f.workspace, errorMessage: "Provider unavailable")
        XCTAssertNil(reopened.next(in: f.workspace))
        XCTAssertEqual(reopened.jobs(in: f.workspace).first?.errorMessage, "Provider unavailable")
        try reopened.setStage(.pending, for: completion.itemID, in: f.workspace)
        try reopened.setStage(.ready, for: completion.itemID, in: f.workspace)
        try reopened.setStage(.completed, for: completion.itemID, in: f.workspace)
        let final = TeamsPostMeetingQueue(storeURL: f.store)
        XCTAssertNil(final.next(in: f.workspace))
        XCTAssertFalse(try final.enqueue(completion: completion, workspace: f.workspace, enabled: true, language: .english))
        XCTAssertThrowsError(try final.setStage(.pending, for: completion.itemID, in: f.workspace))
    }

    func testSkippedMeetingIsNotReofferedWhenPublishedAgain() throws {
        let f = try PostMeetingFixture()
        let completion = f.completion()
        try f.queue.enqueue(completion: completion, workspace: f.workspace, enabled: true, language: .english)
        try f.queue.setStage(.skipped, for: completion.itemID, in: f.workspace)
        let reopened = TeamsPostMeetingQueue(storeURL: f.store)
        XCTAssertNil(reopened.next(in: f.workspace))
        XCTAssertFalse(try reopened.enqueue(completion: completion, workspace: f.workspace, enabled: true, language: .cantonese))
        XCTAssertThrowsError(try reopened.setStage(.ready, for: completion.itemID, in: f.workspace))
        XCTAssertEqual(reopened.jobs(in: f.workspace).first?.stage, .skipped)
    }

    func testStoreReadFailureRetainsExistingBytesAndBlocksAdmission() throws {
        let f = try PostMeetingFixture()
        try FileManager.default.createDirectory(at: f.store.deletingLastPathComponent(), withIntermediateDirectories: true)
        let malformed = Data("incomplete queue".utf8)
        try malformed.write(to: f.store)
        XCTAssertTrue(f.queue.jobs(in: f.workspace).isEmpty)
        XCTAssertThrowsError(try f.queue.enqueue(completion: f.completion(), workspace: f.workspace,
                                                enabled: true, language: .english))
        XCTAssertEqual(try Data(contentsOf: f.store), malformed)
    }

    func testReplacedMediaAndForeignWorkspacesAreRejected() throws {
        let f = try PostMeetingFixture()
        let completion = f.completion()
        XCTAssertFalse(try f.queue.enqueue(completion: completion, workspace: f.root, enabled: true, language: .english))
        try f.queue.enqueue(completion: completion, workspace: f.workspace, enabled: true, language: .english)
        let job = try XCTUnwrap(f.queue.next(in: f.workspace))
        XCTAssertTrue(f.queue.jobIsCurrent(job, in: f.workspace))
        XCTAssertFalse(f.queue.jobIsCurrent(job, in: f.root))
        try FileManager.default.moveItem(at: f.recording, to: f.root.appendingPathComponent("retained-media"))
        try Data([2]).write(to: f.recording)
        XCTAssertFalse(f.queue.jobIsCurrent(job, in: f.workspace))
    }

    func testMetadataDriftRequiresPublisherDigestForStagingAndManualHandoff() async throws {
        let f = try PostMeetingFixture()
        let since = Date().timeIntervalSince1970 - 1
        var completion = f.completion()
        completion.verifiedMediaSHA = DotShareRequest.digest(try Data(contentsOf: f.recording))
        try f.queue.enqueue(completion: completion, workspace: f.workspace, enabled: true,
                            language: .english, codexSince: since)
        let job = try XCTUnwrap(f.queue.next(in: f.workspace))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: f.recording.path)
        let staged = try TeamsPostMeetingQueue.stageAudio(for: job, in: f.workspace)
        defer { staged.cleanup() }
        XCTAssertEqual(try Data(contentsOf: staged.url), Data([1]))
        let accepted = job.manualAstraDigest(folder: f.folder, recording: f.recording, since: since, codex: since)
        XCTAssertEqual(accepted, completion.verifiedMediaSHA)
        XCTAssertNil(job.manualAstraDigest(folder: f.folder, recording: f.recording, since: since + 30, codex: since))
        XCTAssertNil(job.manualAstraDigest(folder: f.folder, recording: staged.url, since: since, codex: since))
        // The ASR worker now has a private immutable copy. Metadata changes in
        // the cloud folder must not invalidate the already-verified input.
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: f.recording.path)
        try RecordingSessionMetadataStore.save(.init(source: .teamsAutomatic), in: f.folder)
        let session = RecordingSessionStore.session(for: f.folder, recordingURL: f.recording)
        let text = "Synthetic Astra after cloud sync"
        let manifest = TranscriptionPublicationManifest(model: "gpt-6.3-astra", language: "en", chunkCount: 1,
            responseFormats: ["json"], quality: TranscriptQualityReport(chunks: [], finalText: text), reasoningEffort: "high")
        _ = try TranscriptionArtifactPublisher().publish(rawText: "raw", finalText: text, manifest: manifest,
            logEvents: [.started, .completed], sessionFolder: f.folder)
        let revision = try TeamsPostMeetingTranscriptSource.reviewDocument(in: f.folder).revision
        let input = try XCTUnwrap(ManualAstraInput(session: session))
        XCTAssertNotEqual(input.revision, job.recordingRevision)
        let hash = try input.digest(at: f.recording)
        try f.queue.rememberManualAstra(session: session, revision: revision, dotSince: since, codexSince: since,
                                        mediaSHA: hash)
        let outbox = DotShareOutbox(root: f.root.appendingPathComponent("outbox"))
        try outbox.setSharingAllowed(true)
        XCTAssertTrue(try f.queue.reconcileAstra(in: f.workspace, dotSince: since, codexSince: since, store: outbox))
        let ready = try XCTUnwrap(f.queue.jobs(in: f.workspace).first)
        XCTAssertEqual(ready.pendingDotSHA, revision.sha256)
        XCTAssertNotNil(try f.queue.enqueueAstraForDot(ready, workspace: f.workspace, committedSHA: revision.sha256,
            dotSince: since, codexSince: since, instructions: "Summarise", store: outbox))
        try Data([2]).write(to: f.recording)
        XCTAssertThrowsError(try TeamsPostMeetingQueue.stageAudio(for: job, in: f.workspace))
        XCTAssertThrowsError(try input.digest(at: f.recording))
    }

    func testStagedAudioOwnsPrivateSnapshotAndCleansUp() throws {
        let f = try PostMeetingFixture()
        let payload = Data((0..<(300 * 1024)).map { UInt8(truncatingIfNeeded: $0) })
        try payload.write(to: f.recording)
        try f.queue.enqueue(completion: f.completion(), workspace: f.workspace, enabled: true, language: .english)
        let job = try XCTUnwrap(f.queue.next(in: f.workspace))
        let staged = try TeamsPostMeetingQueue.stageAudio(for: job, in: f.workspace)
        defer { staged.cleanup() }
        XCTAssertNotEqual(staged.url.path, f.recording.path)
        XCTAssertEqual(staged.url.pathExtension, f.recording.pathExtension)
        let directory = staged.url.deletingLastPathComponent()
        let mode = try FileManager.default.attributesOfItem(atPath: staged.url.path)[.posixPermissions] as? NSNumber
        let dirMode = try FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(mode?.intValue, 0o600)
        XCTAssertEqual(dirMode?.intValue, 0o700)
        try FileManager.default.moveItem(at: f.recording, to: f.root.appendingPathComponent("old"))
        try Data([3]).write(to: f.recording)
        XCTAssertEqual(try Data(contentsOf: staged.url), payload)
        XCTAssertThrowsError(try TeamsPostMeetingQueue.stageAudio(for: job, in: f.workspace))
        staged.cleanup()
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }

    func testInPlaceSourceEditAndCancellationDoNotYieldAnUpload() throws {
        let f = try PostMeetingFixture()
        try Data(repeating: 2, count: 300 * 1024).write(to: f.recording)
        try f.queue.enqueue(completion: f.completion(), workspace: f.workspace, enabled: true, language: .english)
        let job = try XCTUnwrap(f.queue.next(in: f.workspace))
        let scratch = f.root.appendingPathComponent("scratch", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
        var checks = 0
        XCTAssertThrowsError(try TeamsPostMeetingQueue.stageAudio(for: job, in: f.workspace, temporaryRoot: scratch) {
            checks += 1
            if checks > 1 { throw CancellationError() }
        }) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: scratch.path).isEmpty)
        try Data([1, 2, 3]).write(to: f.recording)
        XCTAssertThrowsError(try TeamsPostMeetingQueue.stageAudio(for: job, in: f.workspace))
    }

    func testEditDuringStreamingCopyDiscardsPartialStaging() throws {
        let f = try PostMeetingFixture()
        try Data(repeating: 0, count: 300 * 1024).write(to: f.recording)
        try f.queue.enqueue(completion: f.completion(), workspace: f.workspace, enabled: true, language: .english)
        let job = try XCTUnwrap(f.queue.next(in: f.workspace))
        let scratch = f.root.appendingPathComponent("scratch", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
        var checks = 0
        XCTAssertThrowsError(try TeamsPostMeetingQueue.stageAudio(for: job, in: f.workspace, temporaryRoot: scratch) {
            checks += 1
            if checks == 3 {
                let editor = try FileHandle(forWritingTo: f.recording)
                defer { try? editor.close() }
                try editor.write(contentsOf: Data([10]))
            }
        })
        XCTAssertGreaterThanOrEqual(checks, 3)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: scratch.path).isEmpty)
    }

    func testOnlyFinalLiveMarkerMatchingCanonicalTextCountsAsComplete() throws {
        let f = try PostMeetingFixture()
        let store = RecordingPendingStore(root: f.workspace)
        let session = try store.openSession(for: f.folder.lastPathComponent)
        let body = "Speaker one: Good morning.\n"
        try store.saveLiveCaptionDraft(body, in: session, finalizeLiveTranscript: true)
        XCTAssertEqual(TeamsPostMeetingTranscriptSource.resolve(in: f.folder), .missing)
        try TeamsPostMeetingTranscriptSource.markCompletedLive(editableText: body, in: session)
        XCTAssertEqual(TeamsPostMeetingTranscriptSource.resolve(in: f.folder), .completedLive)
        try Data("other text".utf8).write(to: f.folder.appendingPathComponent("transcript.txt"))
        XCTAssertEqual(TeamsPostMeetingTranscriptSource.resolve(in: f.folder), .missing)
    }

    func testPublishedRecordingRetainsCompletedLiveEvidence() async throws {
        let f = try PostMeetingFixture()
        let output = f.root.appendingPathComponent("output", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
        let store = RecordingPendingStore(root: f.workspace)
        let session = try store.openSession(for: f.folder.lastPathComponent)
        let text = "A synthetic meeting transcript.\n"
        try store.saveLiveCaptionDraft(text, in: session, finalizeLiveTranscript: true)
        try TeamsPostMeetingTranscriptSource.markCompletedLive(editableText: text, in: session)
        let item = RecordingPublicationItem(id: UUID(), sessionDirectoryName: session.directoryName,
                                            destinationIdentity: .init(id: UUID()), workspaceFenceRevision: 1,
                                            recordingSource: .teamsAutomatic, health: .init(), metadataWarning: nil,
                                            sourceIdentity: session.identity, sourceRootIdentity: session.rootIdentity,
                                            createdAt: Date(), lastAttemptAt: nil, attemptCount: 0,
                                            state: .pending, failureCategory: nil)
        let publisher = RecordingSessionPublisher(pendingStore: store, mediaValidator: { _, _ in true })
        // Publication opens each destination path component without following symlinks.
        let realPath = try XCTUnwrap(realpath(output.path, nil))
        defer { free(realPath) }
        let destination = URL(fileURLWithPath: String(cString: realPath), isDirectory: true)
        let published = try await publisher.publish(item: item, destination: .init(url: destination, close: {}))
        XCTAssertEqual(TeamsPostMeetingTranscriptSource.resolve(in: published.folderURL), .completedLive)
    }

    func testCanonicalTranscriptionRequiresCompletionEvidenceAndNonemptyText() throws {
        let f = try PostMeetingFixture()
        let manifest = TranscriptionPublicationManifest(model: "test", language: "en", chunkCount: 1, responseFormats: ["json"])
        _ = try TranscriptionArtifactPublisher().publish(rawText: "raw", finalText: "final", manifest: manifest,
                                                        logEvents: [.started, .completed], sessionFolder: f.folder)
        XCTAssertEqual(TeamsPostMeetingTranscriptSource.resolve(in: f.folder), .canonical)
        try Data("  \n".utf8).write(to: f.folder.appendingPathComponent("transcript.txt"))
        XCTAssertEqual(TeamsPostMeetingTranscriptSource.resolve(in: f.folder), .missing)
    }
}

@MainActor
private final class PostMeetingFixture {
    let root: URL
    let workspace: URL
    let folder: URL
    let recording: URL
    let store: URL
    let queue: TeamsPostMeetingQueue

    init() throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString, isDirectory: true)
        workspace = root.appendingPathComponent("recordings", isDirectory: true)
        folder = workspace.appendingPathComponent("meeting-test", isDirectory: true)
        recording = folder.appendingPathComponent("recording.m4a")
        store = root.appendingPathComponent("settings/jobs.json")
        queue = TeamsPostMeetingQueue(storeURL: store)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data([1]).write(to: recording)
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func completion(source: RecordingSource = .teamsAutomatic, start: Date? = Date()) -> RecordingPublicationCompleted {
        var health = RecordingHealthReport()
        health.startedAt = start
        return .init(itemID: UUID(), destinationIdentity: .init(id: UUID()), folderURL: folder, recordingURL: recording,
                     workspaceFence: .initial, source: source, health: health, metadataWarning: nil)
    }
}
