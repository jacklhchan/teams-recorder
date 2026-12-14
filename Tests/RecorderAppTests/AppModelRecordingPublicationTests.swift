import Foundation
import XCTest
@testable import RecorderApp

@MainActor
final class AppModelRecordingPublicationTests: XCTestCase {
    func testVerifiedManualAstraBeforeAndAfterPublicationQueuesOnce() async throws {
        for early in [true, false] {
            let f = try AppModelPublicationFixture()
            defer { f.model.shutdown() }
            let model = f.model
            model.setTeamsPostMeetingEnabled(true)
            model.setCodexPostCallEnabled(true)
            model.setAutoDotEnabled(true)
            model.dotSharingFeature.start()
            var health = RecordingHealthReport()
            health.startedAt = Date()
            let request = RecordingPublicationRequest(id: UUID(), sessionDirectoryName: "meeting-synthetic",
                destinationIdentity: f.destinationStore.identity, workspaceFence: .initial,
                source: .teamsAutomatic, health: health, metadataWarning: nil)
            let completion = try f.makeDestinationCompletion(for: request)
            let session = RecordingSessionStore.session(for: completion.folderURL, recordingURL: completion.recordingURL)
            let text = "Synthetic manual Astra transcript."
            let manifest = TranscriptionPublicationManifest(model: "gpt-6.3-astra", language: "en", chunkCount: 1,
                responseFormats: ["json"], quality: TranscriptQualityReport(chunks: [], finalText: text), reasoningEffort: "high")
            _ = try TranscriptionArtifactPublisher().publish(rawText: "raw", finalText: text, manifest: manifest,
                logEvents: [.started, .completed], sessionFolder: completion.folderURL)
            let revision = try TeamsPostMeetingTranscriptSource.reviewDocument(in: completion.folderURL).revision
            if !early {
                f.publication.complete(with: completion)
                await f.settleInitialLibraryLoad()
                XCTAssertTrue(try model.dotSharingFeature.store.receipts().isEmpty, "a folder alone cannot authorize sharing")
            }
            model.manualAstraCommitted(session: session, revision: revision)
            if early { f.publication.complete(with: completion) }
            await f.settleInitialLibraryLoad()
            let id = try XCTUnwrap(model.postMeetingJobs.first?.dotRequestID)
            XCTAssertEqual(try model.dotSharingFeature.store.readRequest(id: id).transcript, text)
            model.housekeepingInstructions = "Changed instructions"
            model.manualAstraCommitted(session: session, revision: revision)
            await f.settleInitialLibraryLoad()
            XCTAssertEqual(try model.dotSharingFeature.store.receipts().count, 1)
        }
    }

    func testRecoveryLinksExistingAstraRequestWithPreRollWithoutResending() async throws {
        let f = try AppModelPublicationFixture()
        let model = f.model
        defer { model.shutdown() }
        model.setTeamsPostMeetingEnabled(true)
        model.setCodexPostCallEnabled(true)
        model.setAutoDotEnabled(true)
        model.dotSharingFeature.start()
        let start = Date()
        let folderStart = start.addingTimeInterval(7)
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.dateFormat = "yyyy-MM-dd-HHmmss"
        var health = RecordingHealthReport()
        health.startedAt = start
        let request = RecordingPublicationRequest(id: UUID(), sessionDirectoryName: "meeting-" + stamp.string(from: folderStart) + "-test",
            destinationIdentity: f.destinationStore.identity, workspaceFence: .init(revision: 4),
            source: .teamsAutomatic, health: health, metadataWarning: nil)
        let completion = try f.makeDestinationCompletion(for: request)
        let text = "Previously shared, synthetic Astra transcript."
        let manifest = TranscriptionPublicationManifest(model: "gpt-6.3-astra", language: "en", chunkCount: 1,
            responseFormats: ["json"], quality: TranscriptQualityReport(chunks: [], finalText: text), reasoningEffort: "high")
        _ = try TranscriptionArtifactPublisher().publish(rawText: "raw", finalText: text, manifest: manifest,
            logEvents: [.started, .completed], sessionFolder: completion.folderURL)
        let prior = try DotShareRequest.make(title: "Before rename", meetingStart: folderStart,
            timeZoneID: TimeZone.current.identifier, instructions: "Earlier task", transcript: text)
        _ = try model.dotSharingFeature.store.enqueue(prior)
        f.publication.complete(with: completion)
        await f.settleInitialLibraryLoad()
        XCTAssertEqual(model.postMeetingJobs.first?.dotRequestID, prior.id)
        XCTAssertEqual(try model.dotSharingFeature.store.receipts().count, 1)
    }

    func testManualAstraRejectsRewrittenRecordingAndRevokedConsent() async throws {
        for rewrite in [true, false] {
            let f = try AppModelPublicationFixture()
            let model = f.model
            defer { model.shutdown() }
            model.setTeamsPostMeetingEnabled(true)
            model.setCodexPostCallEnabled(true)
            model.setAutoDotEnabled(true)
            model.dotSharingFeature.start()
            var health = RecordingHealthReport()
            health.startedAt = Date()
            let request = RecordingPublicationRequest(id: UUID(), sessionDirectoryName: "meeting-synthetic",
                destinationIdentity: f.destinationStore.identity, workspaceFence: .initial,
                source: .teamsAutomatic, health: health, metadataWarning: nil)
            let completion = try f.makeDestinationCompletion(for: request)
            let text = "Do not share this synthetic transcript"
            let manifest = TranscriptionPublicationManifest(model: "gpt-6.3-astra", language: "en", chunkCount: 1,
                responseFormats: ["json"], quality: TranscriptQualityReport(chunks: [], finalText: text), reasoningEffort: "high")
            _ = try TranscriptionArtifactPublisher().publish(rawText: "raw", finalText: text, manifest: manifest,
                logEvents: [.started, .completed], sessionFolder: completion.folderURL)
            f.publication.complete(with: completion)
            await f.settleInitialLibraryLoad()
            if rewrite {
                let file = try FileHandle(forWritingTo: completion.recordingURL)
                try file.write(contentsOf: Data("replaced!".utf8))
                try file.close()
            } else {
                model.setAutoDotEnabled(false)
                model.setAutoDotEnabled(true)
            }
            let session = RecordingSessionStore.session(for: completion.folderURL, recordingURL: completion.recordingURL)
            let revision = try TeamsPostMeetingTranscriptSource.reviewDocument(in: completion.folderURL).revision
            model.manualAstraCommitted(session: session, revision: revision)
            await f.settleInitialLibraryLoad()
            XCTAssertTrue(try model.dotSharingFeature.store.receipts().isEmpty)
        }
    }

    func testPostMeetingFailureNoticeIsPrivate() {
        let content = RecordingAlerts.postMeetingFailureContent()
        XCTAssertEqual(content.categoryIdentifier, RecordingAlerts.category)
        XCTAssertTrue(content.userInfo.isEmpty)
        XCTAssertEqual(content.body, "Open Recorder to check recording recovery, transcription or Dot delivery.")
    }

    func testEditedFinalLiveCanBeReviewedButDoesNotAuthorizeAutomaticWork() async throws {
        let f = try AppModelPublicationFixture()
        defer { f.model.shutdown() }
        f.model.setTeamsPostMeetingEnabled(true)
        let job = try await f.publishCompletedTranscript()
        let edited = "Manually edited"
        try Data(edited.utf8).write(to: XCTUnwrap(TranscriptDocumentStore.liveFinalURL(in: job.folderURL)))
        XCTAssertEqual(TeamsPostMeetingTranscriptSource.resolve(in: job.folderURL), .missing)
        XCTAssertEqual(try f.model.postMeetingTranscript(job.id), edited)
    }

    func testTurningOffCodexBeforePublicationNeverRedirectsAudio() async throws {
        let f = try AppModelPublicationFixture()
        defer { f.model.shutdown() }
        f.model.setTeamsPostMeetingEnabled(true)
        f.model.setCodexPostCallEnabled(true)
        var health = RecordingHealthReport()
        health.startedAt = Date()
        let request = RecordingPublicationRequest(id: UUID(), sessionDirectoryName: "meeting-20261214-100000-teams",
            destinationIdentity: f.destinationStore.identity, workspaceFence: .initial,
            source: .teamsAutomatic, health: health, metadataWarning: nil)
        let completion = try f.makeDestinationCompletion(for: request)
        f.model.setCodexPostCallEnabled(false)
        f.publication.complete(with: completion)
        await f.settleInitialLibraryLoad()
        XCTAssertTrue(f.model.postMeetingJobs.isEmpty)
    }

    func testAstraIsForNewMeetingsOnlyAndDoesNotReuseCompleteCaptions() async throws {
        let fixture = try AppModelPublicationFixture()
        let model = fixture.model
        defer { model.shutdown() }
        model.setTeamsPostMeetingEnabled(true)
        let old = Date()
        try await Task.sleep(for: .milliseconds(10))
        model.setCodexPostCallEnabled(true)
        model.setPrivacyModeEnabled(true)
        for (name, start) in [("previous", old), ("new", Date())] {
            var health = RecordingHealthReport()
            health.startedAt = start
            let request = RecordingPublicationRequest(id: UUID(), sessionDirectoryName: name,
                destinationIdentity: fixture.destinationStore.identity, workspaceFence: .initial,
                source: .teamsAutomatic, health: health, metadataWarning: nil)
            let completion = try fixture.makeDestinationCompletion(for: request)
            let session = try RecordingPendingStore(root: fixture.destination).openSession(for: name)
            try RecordingPendingStore(root: fixture.destination).saveLiveCaptionDraft("Live", in: session, finalizeLiveTranscript: true)
            try TeamsPostMeetingTranscriptSource.markCompletedLive(editableText: "Live", in: session)
            fixture.publication.complete(with: completion)
            await fixture.settleInitialLibraryLoad()
        }
        XCTAssertEqual(model.postMeetingJobs.count, 2)
        let prior = try XCTUnwrap(model.postMeetingJobs.first { $0.folderURL.lastPathComponent == "previous" })
        let current = try XCTUnwrap(model.postMeetingJobs.first { $0.folderURL.lastPathComponent == "new" })
        XCTAssertNil(prior.codexAuthorization)
        XCTAssertEqual(prior.stage, .ready)
        XCTAssertNotNil(current.codexAuthorization)
        XCTAssertEqual(current.stage, .pending)
        XCTAssertNil(model.transcribingSessionID)
        model.setCodexPostCallEnabled(false)
        model.setCodexPostCallEnabled(true)
        await fixture.settleInitialLibraryLoad()
        XCTAssertEqual(model.postMeetingJobs.first { $0.id == current.id }?.stage, .needsAttention)
    }

    func testAstraBadAudioDoesNotSubstituteLiveOrSavedProvider() async throws {
        let fixture = try AppModelPublicationFixture(service: PostMeetingFixtureASR())
        let model = fixture.model
        defer { model.shutdown() }
        model.setTeamsPostMeetingEnabled(true)
        model.setCodexPostCallEnabled(true)
        var health = RecordingHealthReport()
        health.startedAt = Date()
        let request = RecordingPublicationRequest(id: UUID(), sessionDirectoryName: "test-bad-audio",
            destinationIdentity: fixture.destinationStore.identity, workspaceFence: .initial,
            source: .teamsAutomatic, health: health, metadataWarning: nil)
        let completion = try fixture.makeDestinationCompletion(for: request)
        let store = RecordingPendingStore(root: fixture.destination)
        let session = try store.openSession(for: completion.folderURL.lastPathComponent)
        try store.saveLiveCaptionDraft("Live", in: session, finalizeLiveTranscript: true)
        try TeamsPostMeetingTranscriptSource.markCompletedLive(editableText: "Live", in: session)
        fixture.publication.complete(with: completion)
        for _ in 0..<300 where model.postMeetingJobs.first?.stage != .needsAttention {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(model.postMeetingJobs.first?.stage, .needsAttention, model.statusMessage)
        XCTAssertEqual(TeamsPostMeetingTranscriptSource.resolve(in: completion.folderURL), .completedLive)
        XCTAssertNil(TranscriptDocumentStore.resolvedURL(in: completion.folderURL))
        XCTAssertFalse(model.lastTranscriptionStatus.contains("Configure"))
    }

    func testCodexNotesOffByDefaultForCompletedLocalTranscript() async throws {
        let f = try AppModelPublicationFixture()
        defer { f.model.shutdown() }
        f.model.setPrivacyModeEnabled(false)
        f.model.setTeamsPostMeetingEnabled(true)
        XCTAssertFalse(f.model.autoTeamsNotesEnabled)
        let job = try await f.publishCompletedTranscript()
        XCTAssertEqual(job.stage, .ready)
        XCTAssertNil(job.notes)
    }

    func testNewLocalTranscriptGetsTechnicalNotesWithoutOverwritingOrSharing() async throws {
        var copies: [String] = []
        var calls = 0
        let f = try AppModelPublicationFixture(dot: .init(copyText: { copies.append($0); return true }, openURL: { _ in true }))
        let model = f.model
        defer { model.shutdown() }
        model.setPrivacyModeEnabled(false)
        model.setTeamsPostMeetingEnabled(true)
        model.notesGenerator = { source, language, template, _ in
            XCTAssertEqual(source, "00:05 我：Switch.\n")
            XCTAssertEqual(template, .technical)
            calls += 1
            return "## Decisions\nSynthetic approved decision"
        }
        model.teamsNotesTemplate = .technical
        model.setAutoTeamsNotesEnabled(true)
        let job = try await f.publishCompletedTranscript()
        await f.waitForNotes(.saved)
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(try model.postMeetingTranscript(job.id), "00:05 我：Switch.\n")
        let draft = try model.postMeetingNotes(job.id)
        XCTAssertTrue(draft.contains("Synthetic approved decision"))
        XCTAssertTrue(copies.isEmpty)
        let stale = await model.confirmPostMeeting(job.id, expectedTranscript: "old", usingNotes: true)
        XCTAssertFalse(stale)
        let accepted = await model.confirmPostMeeting(job.id, expectedTranscript: draft, usingNotes: true)
        XCTAssertTrue(accepted)
        XCTAssertTrue(copies.first?.hasSuffix(draft) == true)
        XCTAssertTrue(model.postMeetingJobs.isEmpty)
    }

    func testEditedCanonicalWithOldManifestRequiresManualNotes() async throws {
        let f = try AppModelPublicationFixture()
        let model = f.model
        defer { model.shutdown() }
        model.setPrivacyModeEnabled(false)
        model.setTeamsPostMeetingEnabled(true)
        model.setAutoTeamsNotesEnabled(true)
        var calls = 0
        model.notesGenerator = { _, _, _, _ in calls += 1; return "Synthetic minutes" }
        var health = RecordingHealthReport()
        health.startedAt = Date()
        let request = RecordingPublicationRequest(id: UUID(), sessionDirectoryName: "meeting-20261203-140005-teams",
            destinationIdentity: f.destinationStore.identity, workspaceFence: .initial,
            source: .teamsAutomatic, health: health, metadataWarning: nil)
        let completion = try f.makeDestinationCompletion(for: request)
        let original = try TranscriptionArtifactPublisher().publish(rawText: "original raw", finalText: "original",
            manifest: .init(model: "fixture", language: "en", chunkCount: 1, responseFormats: ["text"]),
            logEvents: [.completed], sessionFolder: completion.folderURL)
        let edit = Data("Edited after publication".utf8)
        try edit.write(to: original.transcriptURL, options: .atomic)
        f.publication.complete(with: completion)
        await f.settleInitialLibraryLoad()
        XCTAssertEqual(model.postMeetingJobs.first?.stage, .ready)
        XCTAssertNil(model.postMeetingJobs.first?.notes)
        XCTAssertEqual(calls, 0)
        model.runTeamsNotes(request.id, template: .technical, expectedDigest: TeamsNotesState.digest(edit))
        await f.waitForNotes(.saved)
        XCTAssertEqual(calls, 1)
    }

    func testAutoNotesDoesNotBackfillOldRecordingsOrSendUnderLocalOnly() async throws {
        let f = try AppModelPublicationFixture()
        let model = f.model
        defer { model.shutdown() }
        model.setTeamsPostMeetingEnabled(true)
        let start = Date()
        var calls = 0
        model.notesGenerator = { _,_,_,_ in calls += 1; return "Synthetic minutes" }
        try await Task.sleep(for: .milliseconds(2))
        model.setAutoTeamsNotesEnabled(true)
        let job = try await f.publishCompletedTranscript(start: start)
        await f.settleInitialLibraryLoad()
        XCTAssertNil(model.postMeetingJobs.first?.notes)
        model.setPrivacyModeEnabled(true)
        model.runTeamsNotes(job.id, template: .internalMeeting)
        await f.settleInitialLibraryLoad()
        XCTAssertEqual(calls, 0)
        model.setPrivacyModeEnabled(false)
        model.runTeamsNotes(job.id, template: .customer)
        await f.waitForNotes(.saved)
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(model.postMeetingJobs.first?.notes?.template, .customer)
        XCTAssertEqual(model.postMeetingJobs.first?.stage, .ready)
    }

    func testNotesTimeoutRequiresRetryAndRejectsModifiedDraftOrChangedSource() async throws {
        let f = try AppModelPublicationFixture()
        let model = f.model
        defer { model.shutdown() }
        model.setPrivacyModeEnabled(false)
        model.setTeamsPostMeetingEnabled(true)
        model.setAutoTeamsNotesEnabled(true)
        var attempts = 0
        model.notesGenerator = { _,_,_,_ in
            attempts += 1
            if attempts == 1 { throw CodexCaptionReviewError.timedOut }
            return "Synthetic minutes"
        }
        let job = try await f.publishCompletedTranscript()
        await f.waitForNotes(.failed)
        XCTAssertEqual(attempts, 1)
        model.runTeamsNotes(job.id, template: .customer)
        await f.waitForNotes(.saved)
        XCTAssertEqual(attempts, 2)
        let file = try XCTUnwrap(model.postMeetingJobs.first?.notes?.url(in: job.folderURL))
        XCTAssertEqual(try model.postMeetingNotes(job.id), "Synthetic minutes")
        try Data("External edits".utf8).write(to: file)
        XCTAssertThrowsError(try model.postMeetingNotes(job.id))
        try Data("Synthetic minutes".utf8).write(to: file)
        try Data("Different source".utf8).write(to: job.folderURL.appendingPathComponent("transcript.txt"))
        XCTAssertThrowsError(try model.postMeetingNotes(job.id))
        XCTAssertEqual(try model.postMeetingTranscript(job.id), "Different source")
    }

    func testDisablingAutomaticNotesClearsWaitingConsentBeforePrivacyIsLifted() async throws {
        let f = try AppModelPublicationFixture()
        let model = f.model
        defer { model.shutdown() }
        model.setPrivacyModeEnabled(false)
        model.setTeamsPostMeetingEnabled(true)
        model.setAutoTeamsNotesEnabled(true)
        model.setPrivacyModeEnabled(true)
        model.notesGenerator = { _,_,_,_ in XCTFail("Unexpected external request"); return "" }
        _ = try await f.publishCompletedTranscript()
        XCTAssertEqual(model.postMeetingJobs.first?.notes?.phase, .queued)
        model.setAutoTeamsNotesEnabled(false)
        model.setPrivacyModeEnabled(false)
        await f.settleInitialLibraryLoad()
        XCTAssertEqual(model.postMeetingJobs.first?.notes?.phase, .failed)
        XCTAssertEqual(model.postMeetingJobs.first?.stage, .ready)
    }

    func testPrivacyToggleCancelsActiveNotesAndIgnoresLateOutput() async throws {
        let f = try AppModelPublicationFixture()
        let model = f.model
        defer { model.shutdown() }
        model.setPrivacyModeEnabled(false)
        model.setTeamsPostMeetingEnabled(true)
        model.setAutoTeamsNotesEnabled(true)
        var resume: CheckedContinuation<String, Never>?
        model.notesGenerator = { _,_,_,_ in await withCheckedContinuation { resume = $0 } }
        let job = try await f.publishCompletedTranscript()
        await f.waitForNotes(.generating)
        await f.settleInitialLibraryLoad()
        XCTAssertNotNil(resume)
        model.setPrivacyModeEnabled(true)
        resume?.resume(returning: "Unexpected late draft")
        await f.waitForNotes(.failed)
        await f.settleInitialLibraryLoad()
        XCTAssertThrowsError(try model.postMeetingNotes(job.id))
        XCTAssertEqual(model.postMeetingJobs.first?.stage, .ready)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: job.folderURL.path).contains { $0.hasSuffix(".md") })
    }

    func testPostMeetingOnlyAdmitsNewTeamsAndHonoursPrivacyAndSkip() async throws {
        let fixture = try AppModelPublicationFixture()
        let model = fixture.model
        defer { model.shutdown() }
        XCTAssertFalse(model.teamsPostMeetingEnabled)
        model.setTeamsPostMeetingEnabled(true)
        model.setPrivacyModeEnabled(true)
        let now = Date()
        var health = RecordingHealthReport()
        health.startedAt = now
        model.captions.selectedLanguage = .english
        let request = RecordingPublicationRequest(id: UUID(), sessionDirectoryName: "meeting-20261203-140000-teams",
            destinationIdentity: fixture.destinationStore.identity, workspaceFence: .initial,
            source: .teamsAutomatic, health: health, metadataWarning: nil)
        let completion = try fixture.makeDestinationCompletion(for: request)
        fixture.publication.complete(with: completion)
        fixture.publication.complete(with: completion)
        await fixture.settleInitialLibraryLoad()
        let job = try XCTUnwrap(model.postMeetingJobs.first)
        XCTAssertEqual(model.postMeetingJobs.count, 1)
        XCTAssertEqual(job.id, request.id)
        XCTAssertEqual(job.language, .english)
        XCTAssertEqual(job.stage, .pending)
        XCTAssertNil(model.transcribingSessionID)
        XCTAssertThrowsError(try model.postMeetingTranscript(job.id))
        model.skipPostMeeting(job.id)
        fixture.publication.complete(with: completion)
        XCTAssertTrue(model.postMeetingJobs.isEmpty)
    }

    func testPublishedTeamsTranscribesThenWaitsForExactPerMeetingConfirmation() async throws {
        var copies: [String] = []
        let service = PostMeetingFixtureASR()
        let profile = try OpenAICompatibleProviderProfile.validated(baseURLText: "https://example.invalid/v1",
            asrModel: "fixture", llmModel: "fixture", language: "en", prompt: "")
        let fixture = try AppModelPublicationFixture(provider: RecordingProviderRepository(profile: profile, hasAPIKey: true),
            service: service, dot: .init(copyText: { copies.append($0); return true }, openURL: { _ in true }))
        let model = fixture.model
        defer { model.shutdown() }
        model.setPrivacyModeEnabled(false)
        model.setTeamsPostMeetingEnabled(true)
        model.captions.selectedLanguage = .mandarin
        model.setAutoTeamsNotesEnabled(true)
        model.notesGenerator = { source, _, _, _ in
            XCTAssertTrue(source.contains("fixture zh"))
            return "Synthetic minutes"
        }
        var health = RecordingHealthReport()
        health.startedAt = Date()
        let request = RecordingPublicationRequest(id: UUID(), sessionDirectoryName: "meeting-20261203-140005-teams",
            destinationIdentity: fixture.destinationStore.identity, workspaceFence: .initial,
            source: .teamsAutomatic, health: health, metadataWarning: nil)
        let completion = try fixture.makeDestinationCompletion(for: request)
        fixture.publication.complete(with: completion)
        for _ in 0..<200 where model.postMeetingJobs.first?.stage != .ready {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(model.postMeetingJobs.first?.stage, .ready, model.statusMessage)
        let transcript = try model.postMeetingTranscript(request.id)
        XCTAssertTrue(transcript.contains("fixture zh"))
        await fixture.waitForNotes(.saved)
        XCTAssertEqual(model.postMeetingJobs.first?.notes?.phase, .saved)
        XCTAssertTrue(copies.isEmpty)
        let stale = await model.confirmPostMeeting(request.id, expectedTranscript: "earlier draft")
        XCTAssertFalse(stale)
        model.setPrivacyModeEnabled(true)
        let blocked = await model.confirmPostMeeting(request.id, expectedTranscript: transcript)
        XCTAssertFalse(blocked)
        XCTAssertTrue(copies.isEmpty)
        model.setPrivacyModeEnabled(false)
        let accepted = await model.confirmPostMeeting(request.id, expectedTranscript: transcript)
        XCTAssertTrue(accepted, model.statusMessage)
        XCTAssertEqual(copies.count, 1)
        XCTAssertTrue(copies.first?.hasSuffix(transcript) == true)
        XCTAssertTrue(copies.first?.contains(model.housekeepingInstructions) == true)
        fixture.publication.complete(with: completion)
        XCTAssertTrue(model.postMeetingJobs.isEmpty)
    }

    func testLostWriterOutputRecoversAdmittedCaptureWithoutRestart() async throws {
        let fixture = try AppModelPublicationFixture()
        XCTAssertEqual(fixture.model.startRecordingFromControl(), .accepted)
        await fixture.waitForRecorderStart()
        let id = try XCTUnwrap(fixture.publication.admissions.single)
        // The fixture writer finalizes to this file. A directory makes its write fail.
        let folder = try XCTUnwrap(fixture.engine.outputFolder)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("recording.m4a"), withIntermediateDirectories: false)
        await fixture.model.finishRecording(playAfterStop: false)
        XCTAssertEqual(fixture.publication.recovered, [id])
        XCTAssertTrue(fixture.publication.requests.isEmpty)
        XCTAssertTrue(fixture.model.statusMessage.contains("Recovery Center"))
    }

    func testFatalCaptureStopPublishesExactlyOnceWithOriginalDestination() async throws {
        let fixture = try AppModelPublicationFixture()
        _ = fixture.model.startRecordingFromControl()
        await fixture.waitForRecorderStart()
        let capturedIdentity = try XCTUnwrap(fixture.model.recordingDestinationIdentity)
        fixture.model.setOutputFolder(fixture.otherDestination)
        fixture.captureSource.onEvent?(.streamFailed)
        await fixture.waitForRecorderStop()
        let request = try XCTUnwrap(fixture.publication.requests.single)
        XCTAssertEqual(request.sessionDirectoryName, fixture.localResultFolderName)
        XCTAssertEqual(request.health.streamFailures, 1)
        XCTAssertEqual(request.destinationIdentity, capturedIdentity)
        XCTAssertEqual(request.workspaceFence, .initial)
        await fixture.model.finishRecording(playAfterStop: false)
        XCTAssertEqual(fixture.publication.requests.count, 1)
    }

    func testQuitProtectionTracksRecordingFinalizationAndRetainedCopies() async throws {
        let fixture = try AppModelPublicationFixture()
        XCTAssertEqual(fixture.model.terminationState, .ready)
        XCTAssertEqual(fixture.model.startRecordingFromControl(), .accepted)
        await fixture.waitForRecorderStart()
        XCTAssertEqual(fixture.model.terminationState, .recording)
        fixture.model.startOrStop()
        XCTAssertTrue(fixture.model.isFinalizingRecording)
        XCTAssertEqual(fixture.model.terminationState, .finalizing)
        await fixture.waitForRecorderStop()
        fixture.publication.emitPresentation(.init(stateText: "Publishing", pendingCount: 1, waitingCount: 0, needsAttentionCount: 0))
        XCTAssertEqual(fixture.model.terminationState, .ready)
        fixture.publication.emitPresentation(.init(stateText: "Needs attention", pendingCount: 0, waitingCount: 0, needsAttentionCount: 1))
        XCTAssertEqual(fixture.model.recordingPublicationPresentation.retainedLocalCount, 1)
        XCTAssertEqual(fixture.model.terminationState, .ready)
    }

    func testPlainLanguageStatusShowsSavedLocallyAfterFinalization() async throws {
        let fixture = try AppModelPublicationFixture()

        XCTAssertEqual(fixture.model.startRecordingFromControl(), .accepted)
        await fixture.waitForRecorderStart()
        fixture.model.startOrStop()
        await fixture.waitForRecorderStop()

        XCTAssertEqual(fixture.model.statusMessage, "Saved locally")
    }

    func testManifestFailureIsShownEvenWhenNoItemsCouldBeLoaded() throws {
        let fixture = try AppModelPublicationFixture()
        fixture.publication.emitPresentation(.init(stateText: "Publish failed", pendingCount: 0, waitingCount: 0, needsAttentionCount: 0))
        XCTAssertEqual(fixture.model.statusMessage, "Saved locally — publication queue could not be saved; needs attention")
    }

    func testPlainLanguageStatusShowsSafeDestinationLabelWhilePublishing() throws {
        let fixture = try AppModelPublicationFixture()

        fixture.publication.emitPresentation(.init(
            stateText: "Publishing raw-path-sentinel raw-error-sentinel",
            pendingCount: 1,
            waitingCount: 0,
            needsAttentionCount: 0
        ))

        XCTAssertEqual(fixture.model.statusMessage, "Publishing to OneDrive")
    }

    func testPlainLanguageStatusShowsPublishedAfterVerifiedCompletion() async throws {
        let fixture = try AppModelPublicationFixture()
        _ = fixture.model.startRecordingFromControl()
        await fixture.waitForRecorderStart()
        fixture.model.startOrStop()
        await fixture.waitForRecorderStop()

        let request = try XCTUnwrap(fixture.publication.requests.single)
        fixture.publication.complete(with: try fixture.makeDestinationCompletion(for: request))

        XCTAssertEqual(fixture.model.statusMessage, "Published")
    }

    func testPlainLanguageStatusDistinguishesWaitingAndNeedsAttention() throws {
        let fixture = try AppModelPublicationFixture()

        fixture.publication.emitPresentation(.init(
            stateText: "Waiting for destination",
            pendingCount: 0,
            waitingCount: 1,
            needsAttentionCount: 0
        ))
        XCTAssertEqual(
            fixture.model.statusMessage,
            "Saved locally — waiting for destination"
        )

        fixture.publication.emitPresentation(.init(
            stateText: "Needs attention",
            pendingCount: 0,
            waitingCount: 0,
            needsAttentionCount: 1
        ))
        XCTAssertEqual(
            fixture.model.statusMessage,
            "Saved locally — needs attention"
        )
    }

    func testPlainLanguageStatusExcludesHealthRawErrorAndPathSentinels() throws {
        let fixture = try AppModelPublicationFixture()

        fixture.publication.emitPresentation(.init(
            stateText: "Publishing raw-health-error-sentinel raw-path-sentinel",
            pendingCount: 1,
            waitingCount: 0,
            needsAttentionCount: 0
        ))

        XCTAssertEqual(fixture.model.statusMessage, "Publishing to OneDrive")
        XCTAssertFalse(fixture.model.statusMessage.contains("raw-health-error-sentinel"))
        XCTAssertFalse(fixture.model.statusMessage.contains("raw-path-sentinel"))
        XCTAssertFalse(fixture.model.statusMessage.contains("raw-device-uid-sentinel"))
    }

    func testCoordinatorRecoverySnapshotIsProjectedWithoutPendingStoreRead() throws {
        let fixture = try AppModelPublicationFixture()
        let snapshot = RecoveryCenterSnapshot(
            presentation: .init(
                stateText: "Needs attention",
                pendingCount: 1,
                waitingCount: 1,
                needsAttentionCount: 1
            ),
            items: [
                .init(
                    id: UUID(), source: .manual,
                    createdAt: Date(timeIntervalSince1970: 1),
                    state: .publishingOrPending,
                    safeStatusText: "Publishing local copy", canRetry: false
                ),
                .init(
                    id: UUID(), source: .teamsAutomatic,
                    createdAt: Date(timeIntervalSince1970: 2),
                    state: .waitingForDestination,
                    safeStatusText: "Destination access is needed", canRetry: true
                ),
                .init(
                    id: UUID(), source: .manual,
                    createdAt: Date(timeIntervalSince1970: 3),
                    state: .needsAttention,
                    safeStatusText: "This local recording needs attention before it can be published.",
                    canRetry: false
                )
            ]
        )

        fixture.publication.emitRecoveryCenterSnapshot(snapshot)

        XCTAssertEqual(fixture.model.recoveryCenterSnapshot, snapshot)
    }

    func testRetryPendingRecordingsDelegatesOnceWithoutSnapshotMutation() throws {
        let fixture = try AppModelPublicationFixture()
        let snapshot = RecoveryCenterSnapshot(
            presentation: .init(
                stateText: "Waiting for destination",
                pendingCount: 0,
                waitingCount: 1,
                needsAttentionCount: 0
            ),
            items: [.init(
                id: UUID(), source: .manual,
                createdAt: Date(timeIntervalSince1970: 4),
                state: .waitingForDestination,
                safeStatusText: "Destination access is needed", canRetry: true
            )]
        )
        fixture.publication.emitRecoveryCenterSnapshot(snapshot)

        fixture.model.retryPendingRecordings()

        XCTAssertEqual(fixture.publication.retryNowCalls, 1)
        XCTAssertEqual(fixture.model.recoveryCenterSnapshot, snapshot)
    }

    func testLegacyNeedsAttentionSnapshotRemainsVisibleAfterProjection() throws {
        let fixture = try AppModelPublicationFixture()
        let legacyItem = RecoveryCenterItem(
            id: UUID(), source: .manual,
            createdAt: Date(timeIntervalSince1970: 5),
            state: .needsAttention,
            safeStatusText: "This local recording needs attention before it can be published.",
            canRetry: false
        )
        let snapshot = RecoveryCenterSnapshot(
            presentation: .init(
                stateText: "Needs attention",
                pendingCount: 0,
                waitingCount: 0,
                needsAttentionCount: 1
            ),
            items: [legacyItem]
        )

        fixture.publication.emitRecoveryCenterSnapshot(snapshot)

        XCTAssertEqual(fixture.model.recoveryCenterSnapshot.items, [legacyItem])
    }

    func testRestoredDestinationIsLibraryWorkspaceButRecordingStartsInPendingRoot() async throws {
        let fixture = try AppModelPublicationFixture()

        XCTAssertEqual(fixture.model.startRecordingFromControl(), .accepted)
        await fixture.waitForRecorderStart()

        XCTAssertEqual(fixture.model.outputFolder, fixture.destination)
        XCTAssertEqual(fixture.engine.outputFolder?.deletingLastPathComponent(), fixture.pendingRoot)
    }

    func testStopEnqueuesPendingSessionWithoutFinalizingLibrary() async throws {
        let fixture = try AppModelPublicationFixture()
        _ = fixture.model.startRecordingFromControl()
        await fixture.waitForRecorderStart()

        fixture.model.startOrStop()
        await fixture.waitForRecorderStop()

        let request = try XCTUnwrap(fixture.publication.requests.single)
        XCTAssertEqual(request.sessionDirectoryName, fixture.localResultFolderName)
        let admitted = try fixture.pendingStore.openSession(for: request.sessionDirectoryName)
        XCTAssertEqual(request.sourceIdentity, admitted.identity)
        XCTAssertEqual(request.sourceRootIdentity, admitted.rootIdentity)
        XCTAssertTrue(fixture.library.sessions.isEmpty)
        XCTAssertEqual(fixture.model.statusMessage, "Saved locally")
    }

    func testCurrentPublishedCompletionFinalizesDestinationWithCapturedFence() async throws {
        let fixture = try AppModelPublicationFixture()
        _ = fixture.model.startRecordingFromControl()
        await fixture.waitForRecorderStart()
        fixture.model.startOrStop()
        await fixture.waitForRecorderStop()
        let request = try XCTUnwrap(fixture.publication.requests.single)
        let completion = try fixture.makeDestinationCompletion(for: request)

        fixture.publication.complete(with: completion)
        await fixture.waitForLibraryFinalization()

        let session = try XCTUnwrap(fixture.library.sessions.single)
        XCTAssertEqual(session.folderURL, completion.folderURL.standardizedFileURL)
        XCTAssertEqual(session.recordingURL, completion.recordingURL.standardizedFileURL)
    }

    func testDestinationChangeRejectsStalePublishedCompletion() async throws {
        let fixture = try AppModelPublicationFixture()
        _ = fixture.model.startRecordingFromControl()
        await fixture.waitForRecorderStart()
        fixture.model.startOrStop()
        await fixture.waitForRecorderStop()
        let completion = try fixture.makeDestinationCompletion(for: XCTUnwrap(fixture.publication.requests.single))

        fixture.model.setOutputFolder(fixture.otherDestination)
        fixture.publication.complete(with: completion)
        for _ in 0 ..< 20 { await Task.yield() }

        XCTAssertTrue(fixture.library.sessions.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: completion.folderURL.path))
    }

    func testNeedsFolderAccessStillRecordsLocallyAndQueuesCapturedIdentity() async throws {
        let fixture = try AppModelPublicationFixture(destinationState: .needsFolderAccess)

        XCTAssertEqual(fixture.model.startRecordingFromControl(), .accepted)
        await fixture.waitForRecorderStart()
        fixture.model.startOrStop()
        await fixture.waitForRecorderStop()

        XCTAssertEqual(fixture.model.recordingDestinationState, .needsFolderAccess)
        XCTAssertEqual(fixture.publication.requests.single?.destinationIdentity, fixture.destinationStore.identity)
    }

    func testDestinationChangeDuringRecordingQueuesOldIdentityAndFence() async throws {
        let fixture = try AppModelPublicationFixture()
        XCTAssertEqual(fixture.model.startRecordingFromControl(), .accepted)
        await fixture.waitForRecorderStart()
        let capturedIdentity = try XCTUnwrap(fixture.model.recordingDestinationIdentity)
        fixture.model.setOutputFolder(fixture.otherDestination)
        fixture.model.startOrStop()
        await fixture.waitForRecorderStop()

        let request = try XCTUnwrap(fixture.publication.requests.single)
        XCTAssertEqual(request.destinationIdentity, capturedIdentity)
        XCTAssertEqual(request.workspaceFence, .initial)
    }

    func testReplacingPendingSessionAfterStartPreventsMetadataAndPublication() async throws {
        let fixture = try AppModelPublicationFixture()
        XCTAssertEqual(fixture.model.startRecordingFromControl(), .accepted)
        await fixture.waitForRecorderStart()
        let admitted = try XCTUnwrap(fixture.engine.outputFolder)
        let moved = admitted.deletingLastPathComponent()
            .appendingPathComponent("original-session", isDirectory: true)
        try FileManager.default.moveItem(at: admitted, to: moved)
        try FileManager.default.createDirectory(at: admitted, withIntermediateDirectories: false)
        let replacement = admitted.appendingPathComponent("replacement.txt")
        try Data("replacement".utf8).write(to: replacement)

        fixture.model.startOrStop()
        await fixture.waitForStoppedWithoutPublication()

        XCTAssertEqual(fixture.metadataCounter.value, 0)
        XCTAssertTrue(fixture.publication.requests.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: replacement.path))
        XCTAssertEqual(fixture.model.statusMessage, "Recording saved locally, but publication needs attention")
    }

    func testSaveFailureLeavesCurrentDestinationAndFenceUnchanged() throws {
        let fixture = try AppModelPublicationFixture()
        let originalFolder = fixture.model.outputFolder
        let originalIdentity = fixture.model.recordingDestinationIdentity
        fixture.destinationStore.saveError = PublicationDestinationStoreError.saveFailed

        fixture.model.setOutputFolder(fixture.otherDestination)

        XCTAssertEqual(fixture.model.outputFolder, originalFolder)
        XCTAssertEqual(fixture.model.recordingDestinationIdentity, originalIdentity)
    }

    func testInitialOutputFolderIsSavedAsTheAuthoritativeDestination() throws {
        let fixture = try AppModelPublicationFixture(initialOutputFolder: true)

        XCTAssertEqual(fixture.model.outputFolder, fixture.otherDestination)
        XCTAssertEqual(fixture.destinationStore.url, fixture.otherDestination)
        XCTAssertEqual(fixture.model.recordingDestinationState, .ready)
    }

    func testStartupCompletionFinalizesWithoutAnInMemoryEnqueueContext() async throws {
        let fixture = try AppModelPublicationFixture()
        await fixture.settleInitialLibraryLoad()
        let request = fixture.makeRequest()
        let completion = try fixture.makeDestinationCompletion(for: request)

        fixture.publication.complete(with: completion)
        await fixture.waitForLibraryFinalization()

        XCTAssertEqual(fixture.library.sessions.single?.folderURL, completion.folderURL.standardizedFileURL)
    }

    func testStartupCompletionRejectsMismatchedIdentityOrFence() async throws {
        let fixture = try AppModelPublicationFixture()
        await fixture.settleInitialLibraryLoad()
        let request = fixture.makeRequest()
        let completion = try fixture.makeDestinationCompletion(for: request)
        let wrongIdentity = RecordingDestinationIdentity(id: UUID())

        fixture.publication.complete(with: .init(
            itemID: completion.itemID,
            destinationIdentity: wrongIdentity,
            folderURL: completion.folderURL,
            recordingURL: completion.recordingURL,
            workspaceFence: completion.workspaceFence,
            source: completion.source,
            health: completion.health,
            metadataWarning: completion.metadataWarning
        ))
        fixture.publication.complete(with: .init(
            itemID: completion.itemID,
            destinationIdentity: request.destinationIdentity,
            folderURL: completion.folderURL,
            recordingURL: completion.recordingURL,
            workspaceFence: .init(revision: completion.workspaceFence.revision + 1),
            source: completion.source,
            health: completion.health,
            metadataWarning: completion.metadataWarning
        ))
        for _ in 0 ..< 20 { await Task.yield() }

        XCTAssertTrue(fixture.library.sessions.isEmpty)
    }
}

@MainActor
private final class AppModelPublicationFixture {
    let root: URL
    let destination: URL
    let otherDestination: URL
    let pendingRoot: URL
    let pendingStore: RecordingPendingStore
    let engine: RecordingEngine
    let captureSource = PublicationCaptureSource()
    let publication = PublicationCoordinatorSpy()
    let destinationStore: PublicationDestinationStore
    let library: LibraryFeatureModel
    let model: AppModel
    let metadataCounter: PublicationMetadataCounter

    init(
        destinationState: RecordingDestinationState = .ready,
        initialOutputFolder: Bool = false,
        provider: (any OpenAICompatibleProviderManaging)? = nil,
        service: (any TranscriptionServicing)? = nil,
        dot: DotManualSharingClient? = nil
    ) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        destination = root.appendingPathComponent("OneDrive", isDirectory: true)
        otherDestination = root.appendingPathComponent("Other", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: otherDestination, withIntermediateDirectories: true)
        let paths = AppPaths(homeDirectory: root, applicationSupportRoot: root)
        pendingRoot = paths.pendingRecordingsDirectory
        pendingStore = RecordingPendingStore(root: pendingRoot)
        metadataCounter = PublicationMetadataCounter()
        destinationStore = PublicationDestinationStore(url: destination, state: destinationState)
        engine = RecordingEngine(captureSource: captureSource, writerFactory: { PublicationWriter(outputURL: $0) }, mixerBlockFrames: 4)
        library = LibraryFeatureModel(
            sessionLoader: { RecordingSessionStore.load(from: $0) },
            sessionReloader: { RecordingSessionStore.session(for: $0.folderURL, recordingURL: $0.recordingURL) },
            searchDocumentLoader: { session in
                RecordingLibrarySearchDocument.load(
                    folderURL: session.folderURL,
                    displayName: session.displayName,
                    createdAt: session.createdAt,
                    metadata: session.metadata
                )
            },
            recovery: { _ in },
            trashHandler: { _ in true }
        )
        model = AppModel(
            defaults: UserDefaults(suiteName: UUID().uuidString)!,
            providerRepository: provider,
            appPaths: paths,
            recorder: engine,
            recordingDestinationStore: destinationStore,
            recordingPublicationCoordinator: publication,
            inputDevices: {
                [.init(id: 1, uid: "publication-mic", name: "Publication Mic", manufacturer: "Tests", channelCount: 1)]
            },
            defaultInputDeviceID: { 1 },
            performStartupWork: false,
            initialOutputFolder: initialOutputFolder ? otherDestination : nil,
            transcriptionService: service,
            libraryFeature: library,
            recordingSourceMetadataUpdater: { [metadataCounter] _, _, _ in
                metadataCounter.value += 1
            },
            dotManualSharingClient: dot
        )
        model.systemAudioPermission = .granted
        model.microphonePermission = .granted
        let application = CaptureApplication(
            processID: 1,
            bundleIdentifier: "com.example.publication",
            name: "Publication Tests"
        )
        model.captureSelection = .init(
            mode: .selectedApplication,
            selectedBundleIdentifier: application.bundleIdentifier
        )
        model.resolvedCaptureSelection = .application(application)
        model.refreshSessions()
    }

    deinit { try? FileManager.default.removeItem(at: root) }
    var localResultFolderName: String { engine.outputFolder!.lastPathComponent }

    func waitForRecorderStart() async {
        // Publication tests exercise an admitted recording, not cancellation
        // during the gap between the engine's start and AppModel registration.
        await waitUntil { self.engine.isRecording && !self.model.isCaptureLifecycleWorking }
    }
    func waitForRecorderStop() async { await waitUntil { !self.engine.isRecording && !self.publication.requests.isEmpty } }
    func waitForStoppedWithoutPublication() async { await waitUntil { !self.engine.isRecording } }
    func waitForLibraryFinalization() async { await waitUntil { !self.library.sessions.isEmpty } }

    func settleInitialLibraryLoad() async {
        for _ in 0 ..< 20 { await Task.yield() }
    }

    func publishCompletedTranscript(start: Date = Date()) async throws -> TeamsPostMeetingJob {
        var health = RecordingHealthReport()
        health.startedAt = start
        let request = RecordingPublicationRequest(id: UUID(), sessionDirectoryName: "meeting-20261203-140005-teams",
            destinationIdentity: destinationStore.identity, workspaceFence: .initial,
            source: .teamsAutomatic, health: health, metadataWarning: nil)
        let completion = try makeDestinationCompletion(for: request)
        let store = RecordingPendingStore(root: destination)
        let session = try store.openSession(for: completion.folderURL.lastPathComponent)
        let text = "00:05 我：Switch.\n"
        try store.saveLiveCaptionDraft(text, in: session, finalizeLiveTranscript: true)
        try TeamsPostMeetingTranscriptSource.markCompletedLive(editableText: text, in: session)
        publication.complete(with: completion)
        await waitUntil { self.model.postMeetingJobs.first?.stage == .ready }
        return try XCTUnwrap(model.postMeetingJobs.first)
    }

    func waitForNotes(_ phase: TeamsNotesPhase) async {
        await waitUntil { self.model.postMeetingJobs.first?.notes?.phase == phase }
    }

    func makeDestinationCompletion(for request: RecordingPublicationRequest) throws -> RecordingPublicationCompleted {
        let folder = destination.appendingPathComponent(request.sessionDirectoryName, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let recording = folder.appendingPathComponent("recording.m4a")
        try Data("published".utf8).write(to: recording)
        try RecordingSessionMetadataStore.save(.init(source: request.source), in: folder)
        return .init(itemID: request.id, destinationIdentity: request.destinationIdentity, folderURL: folder.standardizedFileURL, recordingURL: recording.standardizedFileURL, workspaceFence: request.workspaceFence, source: request.source, health: request.health, metadataWarning: request.metadataWarning)
    }

    func makeRequest() -> RecordingPublicationRequest {
        .init(
            id: UUID(),
            sessionDirectoryName: "meeting-startup-completion",
            destinationIdentity: destinationStore.identity,
            workspaceFence: .initial,
            source: .manual,
            health: .init(),
            metadataWarning: nil
        )
    }

    private func waitUntil(_ condition: @escaping @MainActor () -> Bool) async {
        for _ in 0 ..< 400 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition(), "status: \(model.statusMessage)")
    }
}

@MainActor
private final class PublicationCoordinatorSpy: RecordingPublicationCoordinating {
    private(set) var admissions: [UUID] = []
    private(set) var recovered: [UUID] = []
    func recordCaptureStart(_ request: RecordingPublicationRequest) throws { admissions.append(request.id) }
    func recoverStoppedCapture(_ id: UUID) { recovered.append(id) }

    var presentation = RecordingPublicationPresentation(stateText: "Up to date", pendingCount: 0, waitingCount: 0, needsAttentionCount: 0)
    var onPresentationChange: ((RecordingPublicationPresentation) -> Void)?
    var recoveryCenterSnapshot = RecoveryCenterSnapshot(
        presentation: .init(stateText: "Up to date", pendingCount: 0, waitingCount: 0, needsAttentionCount: 0),
        items: []
    )
    var onRecoveryCenterSnapshotChange: ((RecoveryCenterSnapshot) -> Void)?
    var onCompleted: ((RecordingPublicationCompleted) throws -> Void)?
    private(set) var requests: [RecordingPublicationRequest] = []
    private(set) var retryNowCalls = 0
    func enqueue(_ request: RecordingPublicationRequest) { requests.append(request) }
    func resume() {}
    func retryNow() { retryNowCalls += 1 }
    func shutdown() {}
    func complete(with completion: RecordingPublicationCompleted, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertNoThrow(try onCompleted?(completion), file: file, line: line)
    }
    func emitPresentation(_ presentation: RecordingPublicationPresentation) {
        self.presentation = presentation
        onPresentationChange?(presentation)
    }
    func emitRecoveryCenterSnapshot(_ snapshot: RecoveryCenterSnapshot) {
        recoveryCenterSnapshot = snapshot
        onRecoveryCenterSnapshotChange?(snapshot)
    }
}

private final class PublicationDestinationStore: RecordingDestinationStoring {
    let identity = RecordingDestinationIdentity(id: UUID())
    var url: URL
    var state: RecordingDestinationState
    var saveError: Error?
    init(url: URL, state: RecordingDestinationState = .ready) { self.url = url; self.state = state }
    var currentIdentity: RecordingDestinationIdentity? { identity }
    func restore(defaultURL _: URL) -> RecordingDestinationSelection { .init(identity: identity, url: url, state: state) }
    func save(_ url: URL) throws {
        if let saveError { throw saveError }
        self.url = url
        state = .ready
    }
    func access(identity _: RecordingDestinationIdentity) throws -> RecordingDestinationAccess { .init(url: url, close: {}) }
    func prune(keeping _: Set<RecordingDestinationIdentity>) {}
}

private enum PublicationDestinationStoreError: Error { case saveFailed }

@MainActor
private final class PublicationMetadataCounter {
    var value = 0
}

private final class PublicationCaptureSource: CaptureSourceProtocol {
    var onEvent: ((CaptureEvent) -> Void)?
    let screenVideoFormat = ScreenVideoFormat(width: 1, height: 1, pixelFormat: 0)
    func refreshContent() async throws -> [CaptureApplication] { [] }
    func refreshTeamsWindows() async throws -> [TeamsWindowSnapshot] { [] }
    func reconnect(selection _: ResolvedCaptureSelection) async throws {}
    func updateVideoTarget(_: TeamsWindowIdentity?) async throws -> CaptureFilterRevision { .init(sessionGeneration: 0, revision: 0) }
    func start(selection _: ResolvedCaptureSelection, microphoneUID _: String?, onAudio _: @escaping (AudioFrameBlock) -> Void, onVideo _: @escaping (ScreenVideoFrame) -> Void, onEvent: @escaping (CaptureEvent) -> Void) async throws { self.onEvent = onEvent }
    func stop() async {}
}

private final class PublicationWriter: MixedAudioWriting {
    let outputURL: URL
    init(outputURL: URL) { self.outputURL = outputURL }
    func write(_: MixedAudioBlock) throws {}
    func close() throws { try Data("local".utf8).write(to: outputURL) }
}

private extension Array {
    var single: Element? { count == 1 ? first : nil }
}


private struct PostMeetingFixtureASR: TranscriptionServicing {
    func transcribe(_ request: TranscriptionServiceRequest,
                    onProgress: @escaping @Sendable (TranscriptionServiceProgress) -> Void) async throws -> TranscriptionServiceResult {
        let language = request.snapshot.profile.language
        let text = "fixture " + language
        let artifacts = try TranscriptionArtifactPublisher().publish(rawText: text, finalText: text,
            manifest: .init(model: "fixture", language: language, chunkCount: 1, responseFormats: ["text"]),
            logEvents: [.completed], sessionFolder: request.sessionFolder)
        return .init(transcriptURL: artifacts.transcriptURL, rawTranscriptURL: artifacts.rawTranscriptURL,
                     manifestURL: artifacts.manifestURL, logURL: artifacts.logURL,
                     committedTranscriptRevision: artifacts.committedTranscriptRevision)
    }
}
