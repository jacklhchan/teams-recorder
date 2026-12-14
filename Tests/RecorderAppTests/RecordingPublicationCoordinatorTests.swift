import Darwin
import Foundation
import XCTest
@testable import RecorderApp

@MainActor
final class RecordingPublicationCoordinatorTests: XCTestCase {
    func testLiveCaptureWaitsForWriterAndRelaunchPublishesOnceToOriginalDestination() async throws {
        let f = try CoordinatorFixture()
        let session = try f.pending.openSession(for: f.request.sessionDirectoryName)
        XCTAssertEqual(flock(session.fileDescriptor, LOCK_EX | LOCK_NB), 0)
        try f.coordinator.recordCaptureStart(f.request)
        XCTAssertEqual(f.coordinator.recoveryCenterSnapshot.items.count, 0)
        let held = try XCTUnwrap(f.manifest.loadOrRebuild(from: f.pending).first)
        XCTAssertTrue(held.isActiveCapture)
        XCTAssertEqual(held.destinationIdentity, f.request.destinationIdentity)
        XCTAssertEqual(f.publisher.attemptCount, 0)
        XCTAssertEqual(flock(session.fileDescriptor, LOCK_UN), 0)
        let relaunched = RecordingPublicationCoordinator(manifestStore: f.manifest, destinationStore: f.destination,
                                                        publisher: f.publisher, pendingStore: f.pending)
        relaunched.resume()
        await f.waitForIdle()
        relaunched.resume()
        await f.waitForIdle()
        XCTAssertEqual(f.publisher.publishedIDs, [f.request.id])
        XCTAssertFalse(f.sourceExists)
    }

    func testRetryNowRewritesRecoveryMetadataAndPublishesWithoutRelaunch() async throws {
        let f = try CoordinatorFixture(destinationAvailable: false)
        let folder = f.pending.root.appendingPathComponent(f.request.sessionDirectoryName)
        let metadata = folder.appendingPathComponent(RecordingSessionMetadataStore.fileName)
        try Data([1]).write(to: folder.appendingPathComponent("recording.caf"))
        try FileManager.default.createDirectory(at: metadata, withIntermediateDirectories: false)
        try f.coordinator.recordCaptureStart(f.request)
        f.coordinator.recoverStoppedCapture(f.request.id)

        XCTAssertEqual(f.coordinator.recoveryCenterSnapshot.items.first?.canRetry, true)
        f.coordinator.retryNow()
        await f.waitForIdle()
        XCTAssertEqual(f.coordinator.presentation.needsAttentionCount, 1)
        XCTAssertEqual(f.publisher.attemptCount, 0)

        try FileManager.default.removeItem(at: metadata)
        f.coordinator.retryNow()
        await f.waitForIdle()
        XCTAssertEqual(RecordingSessionMetadataStore.load(in: folder).recoveryState, .recoveredAfterInterruption)
        XCTAssertEqual(f.coordinator.presentation.waitingCount, 1)
        f.destinationAvailable = true
        f.coordinator.retryNow()
        await f.waitForIdle()
        XCTAssertEqual(f.publisher.publishedIDs, [f.request.id])
    }

    func testFailedStopReleasesJournalToWorkerWithoutRestart() async throws {
        let f = try CoordinatorFixture(destinationAvailable: false)
        try f.coordinator.recordCaptureStart(f.request)
        f.coordinator.recoverStoppedCapture(f.request.id)
        await f.waitForIdle()
        XCTAssertEqual(f.coordinator.recoveryCenterSnapshot.items.map(\.id), [f.request.id])
        XCTAssertEqual(f.coordinator.presentation.waitingCount, 1)
        f.destinationAvailable = true
        f.coordinator.retryNow()
        await f.waitForIdle()
        XCTAssertEqual(f.publisher.publishedIDs, [f.request.id])
    }

    func testNormalStopReplacesCaptureJournalWithFinalHealthAndPublishesOnlyOnce() async throws {
        let f = try CoordinatorFixture()
        try f.coordinator.recordCaptureStart(f.request)
        f.coordinator.enqueue(f.request)
        f.coordinator.enqueue(f.request)
        await f.waitForIdle()
        XCTAssertEqual(f.publisher.publishedIDs, [f.request.id])
        XCTAssertTrue(f.persistedItems.isEmpty)
    }

    func testRecoverySnapshotGroupsMixedDurableStatesAndRetainedCount() throws {
        let fixture = try CoordinatorFixture()
        let pending = recoveryItem(from: fixture.request, name: "private-pending", state: .pending)
        let waiting = recoveryItem(from: fixture.request, name: "private-waiting", state: .waitingForDestination, category: "destinationUnavailable")
        let attention = recoveryItem(from: fixture.request, name: "private-attention", state: .needsAttention, category: "invalidSource")
        let coordinator = RecordingPublicationCoordinator(
            manifestStore: ScriptedCoordinatorManifestStore(items: [pending, waiting, attention]),
            destinationStore: fixture.destination,
            publisher: fixture.publisher,
            pendingStore: fixture.pending,
            retryDelays: [300]
        )
        var publishedSnapshots: [RecoveryCenterSnapshot] = []
        coordinator.onRecoveryCenterSnapshotChange = { publishedSnapshots.append($0) }

        coordinator.resume()

        let snapshot = coordinator.recoveryCenterSnapshot
        XCTAssertEqual(snapshot.presentation.retainedLocalCount, 3)
        XCTAssertEqual(snapshot.items.map(\.state), [.publishingOrPending, .waitingForDestination, .needsAttention])
        XCTAssertEqual(snapshot.items.map(\.safeStatusText), ["Publishing local copy", "Destination access is needed", "This local recording needs attention before it can be published."])
        XCTAssertEqual(publishedSnapshots.last, snapshot)
        XCTAssertFalse(String(describing: snapshot).contains("private-pending"))
        XCTAssertFalse(String(describing: snapshot).contains("private-waiting"))
        XCTAssertFalse(String(describing: snapshot).contains("private-attention"))
    }

    func testRecoverySnapshotMapsLegacyMissingIdentityToNeedsAttention() throws {
        let fixture = try CoordinatorFixture()
        let legacy = RecordingPublicationItem(
            id: UUID(), sessionDirectoryName: fixture.request.sessionDirectoryName,
            destinationIdentity: fixture.request.destinationIdentity,
            workspaceFenceRevision: fixture.request.workspaceFence.revision,
            recordingSource: fixture.request.source, health: fixture.request.health,
            metadataWarning: "private metadata", createdAt: Date(), lastAttemptAt: nil,
            attemptCount: 0, state: .pending, failureCategory: nil
        )
        let coordinator = RecordingPublicationCoordinator(
            manifestStore: ScriptedCoordinatorManifestStore(items: [legacy]),
            destinationStore: fixture.destination, publisher: fixture.publisher,
            pendingStore: fixture.pending, retryDelays: [300]
        )

        coordinator.resume()

        let snapshot = coordinator.recoveryCenterSnapshot
        let item = try XCTUnwrap(snapshot.items.first)
        XCTAssertEqual(item.state, .needsAttention)
        XCTAssertEqual(item.safeStatusText, "This local recording needs attention before it can be published.")
        XCTAssertFalse(item.canRetry)
        XCTAssertEqual(snapshot.presentation.pendingCount, 0)
        XCTAssertEqual(snapshot.presentation.waitingCount, 0)
        XCTAssertEqual(snapshot.presentation.needsAttentionCount, 1)
        XCTAssertEqual(snapshot.presentation.stateText, "Needs attention")
        XCTAssertEqual(coordinator.presentation, snapshot.presentation)
        XCTAssertTrue(fixture.sourceExists)
    }

    func testRecoverySnapshotMarksOnlyWaitingDestinationItemRetryable() throws {
        let fixture = try CoordinatorFixture()
        let waiting = recoveryItem(from: fixture.request, name: "private-waiting", state: .waitingForDestination, category: "destinationUnavailable")
        let pending = recoveryItem(from: fixture.request, name: "private-pending", state: .pending)
        let coordinator = RecordingPublicationCoordinator(
            manifestStore: ScriptedCoordinatorManifestStore(items: [waiting, pending]),
            destinationStore: fixture.destination, publisher: fixture.publisher,
            pendingStore: fixture.pending, retryDelays: [300]
        )

        coordinator.resume()

        XCTAssertEqual(coordinator.recoveryCenterSnapshot.items.map(\.canRetry), [true, false])
    }

    @MainActor
    func testManifestSaveFailureBeforePublishingRetainsSourceAndDoesNotInvokePublisherOrCompletion() async throws {
        let fixture = try CoordinatorFixture()
        let failingManifest = FailingCoordinatorManifestStore()
        let coordinator = RecordingPublicationCoordinator(
            manifestStore: failingManifest,
            destinationStore: fixture.destination,
            publisher: fixture.publisher,
            pendingStore: fixture.pending,
            retryDelays: [1]
        )
        var presentations: [RecordingPublicationPresentation] = []
        var completions: [RecordingPublicationCompleted] = []
        coordinator.onPresentationChange = { presentations.append($0) }
        coordinator.onCompleted = { completions.append($0) }

        coordinator.enqueue(fixture.request)
        await fixture.waitForIdle()

        XCTAssertEqual(fixture.publisher.attemptCount, 0)
        XCTAssertTrue(completions.isEmpty)
        XCTAssertTrue(fixture.sourceExists)
        XCTAssertEqual(presentations.last?.stateText, "Publish failed")
    }
    func testRetryNowDuringPublishLetsOriginalAttemptFinishExactlyOnce() async throws {
        let fixture = try CoordinatorFixture()
        fixture.publisher.suspendNextPublish = true
        fixture.coordinator.enqueue(fixture.request)
        await fixture.publisher.waitUntilSuspended()
        fixture.coordinator.retryNow()
        fixture.publisher.completeSuspendedPublish()
        await fixture.waitForIdle()

        XCTAssertEqual(fixture.publisher.attemptCount, 1)
        XCTAssertEqual(fixture.completions.values.map(\.itemID), [fixture.request.id])
        XCTAssertFalse(fixture.sourceExists)
    }

    func testOfflineAttemptRetainsSourceAndManualRetryPublishesThenCleansUp() async throws {
        let fixture = try CoordinatorFixture(destinationAvailable: false)
        fixture.coordinator.enqueue(fixture.request)
        await fixture.waitForIdle()

        XCTAssertEqual(fixture.coordinator.presentation.waitingCount, 1)
        XCTAssertTrue(fixture.sourceExists)

        fixture.destinationAvailable = true
        fixture.coordinator.retryNow()
        await fixture.waitForIdle()

        XCTAssertEqual(fixture.publisher.publishedIDs, [fixture.request.id])
        XCTAssertEqual(fixture.completions.values.map(\.itemID), [fixture.request.id])
        XCTAssertFalse(fixture.sourceExists)
    }

    func testRelaunchPublishedItemDeliversCompletionAndCleansUp() async throws {
        let fixture = try CoordinatorFixture(manifestState: .published)
        fixture.coordinator.resume()
        await fixture.waitForIdle()

        XCTAssertEqual(fixture.completions.values.map(\.itemID), [fixture.request.id])
        XCTAssertFalse(fixture.sourceExists)
        XCTAssertTrue(try fixture.manifest.loadOrRebuild(from: fixture.pending).isEmpty)
    }

    func testUnsupportedDirectorySyncRetainsSourceUntilManualRetry() async throws {
        let fixture = try CoordinatorFixture(publisherErrors: [.directorySyncUnsupported])
        fixture.coordinator.enqueue(fixture.request)
        await fixture.waitForIdle()
        fixture.coordinator.resume()
        await fixture.waitForIdle()
        XCTAssertEqual(fixture.publisher.attemptCount, 1)
        XCTAssertEqual(fixture.persistedItems.first?.failureCategory, "directorySyncUnsupported")
        XCTAssertTrue(fixture.sourceExists)
        fixture.coordinator.retryNow()
        await fixture.waitForIdle()
        XCTAssertEqual(fixture.completions.values.count, 1)
        XCTAssertFalse(fixture.sourceExists)
    }

    func testInvalidMediaNeedsAttentionAndDoesNotAutoRetry() async throws {
        let fixture = try CoordinatorFixture(publisherError: .invalidMedia)
        fixture.coordinator.enqueue(fixture.request)
        await fixture.waitForIdle()
        fixture.coordinator.resume()
        await fixture.waitForIdle()

        XCTAssertEqual(fixture.publisher.attemptCount, 1)
        XCTAssertEqual(fixture.coordinator.presentation.needsAttentionCount, 1)
        XCTAssertTrue(fixture.sourceExists)
    }

    func testShutdownRejectsLatePublisherSuccessWithoutCallbackOrCleanup() async throws {
        let fixture = try CoordinatorFixture()
        fixture.publisher.suspendNextPublish = true
        fixture.coordinator.enqueue(fixture.request)
        await fixture.publisher.waitUntilSuspended()

        fixture.coordinator.shutdown()
        fixture.publisher.completeSuspendedPublish()
        await fixture.waitForIdle()

        XCTAssertTrue(fixture.sourceExists)
        XCTAssertTrue(fixture.completions.values.isEmpty)
        XCTAssertEqual(fixture.coordinator.presentation.pendingCount, 1)
    }

    func testSourceReplacementBeforeCleanupIsNeverDeleted() async throws {
        let fixture = try CoordinatorFixture()
        fixture.publisher.beforeSuccess = {
            let source = fixture.pending.root.appendingPathComponent(fixture.request.sessionDirectoryName)
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
            try? Data("replacement".utf8).write(to: source.appendingPathComponent("keep"))
        }

        fixture.coordinator.enqueue(fixture.request)
        await fixture.waitForIdle()

        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.pending.root.appendingPathComponent("meeting/keep").path))
        XCTAssertEqual(fixture.coordinator.presentation.needsAttentionCount, 1)
    }
    func testPublishedStateRetainsDirectChildNamesForRelaunchCompletion() throws {
        let item = RecordingPublicationItem(
            id: UUID(), sessionDirectoryName: "meeting", destinationIdentity: .init(id: UUID()),
            workspaceFenceRevision: 7, recordingSource: .manual, health: .init(), metadataWarning: nil,
            createdAt: Date(), lastAttemptAt: nil, attemptCount: 1, state: .published,
            failureCategory: nil, publishedFolderName: "meeting", publishedRecordingName: "recording.m4a"
        )

        XCTAssertEqual(item.publishedFolderName, "meeting")
        XCTAssertEqual(item.publishedRecordingName, "recording.m4a")
    }

    func testPresentationIncludesRetainedLocalItems() {
        let presentation = RecordingPublicationPresentation(
            stateText: "Waiting", pendingCount: 1, waitingCount: 2, needsAttentionCount: 3
        )

        XCTAssertEqual(presentation.retainedLocalCount, 6)
    }

    func testPublishedDestinationUnavailableRemainsTerminalWaitingAndManualRetryValidatesBeforeCompleting() async throws {
        let fixture = try CoordinatorFixture(destinationAvailable: false, manifestState: .published)
        fixture.coordinator.resume()
        await fixture.waitForIdle()

        let waiting = try XCTUnwrap(fixture.persistedItems.first)
        XCTAssertEqual(waiting.state, .published)
        XCTAssertEqual(waiting.failureCategory, "destinationUnavailable")
        XCTAssertEqual(fixture.coordinator.presentation.pendingCount, 0)
        XCTAssertEqual(fixture.coordinator.presentation.waitingCount, 1)
        XCTAssertEqual(fixture.publisher.attemptCount, 0)

        fixture.destinationAvailable = true
        fixture.coordinator.retryNow()
        await fixture.waitForIdle()

        XCTAssertEqual(fixture.publisher.validationIDs, [fixture.request.id])
        XCTAssertEqual(fixture.completions.values.map(\.itemID), [fixture.request.id])
    }

    func testTransientFailureWakesForBoundedBackoffWithoutBusyLoop() async throws {
        let fixture = try CoordinatorFixture(publisherErrors: [.ioFailure("once")], retryDelays: [0.02])
        fixture.coordinator.enqueue(fixture.request)
        await fixture.wait(seconds: 0.12)

        XCTAssertEqual(fixture.publisher.attemptCount, 2)
        XCTAssertEqual(fixture.publisher.publishedIDs, [fixture.request.id])
        XCTAssertLessThan(fixture.publisher.attemptCount, 4)
    }

    func testRecheckOfPublishedCopyResumesOnceWithoutRepublishing() async throws {
        let f = try CoordinatorFixture(manifestState: .published, retryDelays: [0.01])
        f.publisher.validationErrors = [.verificationMismatch, .verificationMismatch]
        f.coordinator.resume()
        await f.waitForIdle()
        XCTAssertEqual(f.publisher.validationIDs.count, 3)
        XCTAssertTrue(f.publisher.publishedIDs.isEmpty)
        XCTAssertEqual(f.completions.values.count, 1)
        XCTAssertFalse(f.sourceExists)
    }

    func testRecoveryOfPreviouslyPublishedInvalidSourceRequiresRevalidation() async throws {
        let f = try CoordinatorFixture(manifestState: .needsAttention, publishedEvidence: true, source: .teamsAutomatic)
        var item = try XCTUnwrap(f.persistedItems.first)
        item.failureCategory = "invalidSource"
        try f.manifest.save([item])
        f.coordinator.resume()
        await f.waitForIdle()
        XCTAssertEqual(f.publisher.validationIDs, [item.id])
        XCTAssertTrue(f.publisher.publishedIDs.isEmpty)
        XCTAssertEqual(f.completions.values.count, 1)
        XCTAssertTrue(f.persistedItems.isEmpty)
    }

    func testPersistentVerificationMismatchStopsRetryingAndRetainsOriginal() async throws {
        let f = try CoordinatorFixture(manifestState: .published, retryDelays: [0.01])
        f.publisher.validationError = .verificationMismatch
        f.coordinator.resume()
        await f.waitForIdle()
        XCTAssertEqual(f.publisher.validationIDs.count, 4)
        XCTAssertTrue(f.sourceExists)
        XCTAssertTrue(f.completions.values.isEmpty)
        XCTAssertEqual(f.coordinator.presentation.needsAttentionCount, 1)
        XCTAssertEqual(f.coordinator.recoveryCenterSnapshot.items.first?.canRetry, true)
        f.publisher.validationError = nil
        f.coordinator.retryNow()
        await f.waitForIdle()
        XCTAssertEqual(f.completions.values.count, 1)
    }

    func testPublishedValidationFailureNeedsAttentionBeforeCallbackOrDelete() async throws {
        let fixture = try CoordinatorFixture(manifestState: .published, retryDelays: [0.01])
        fixture.publisher.validationError = .verificationMismatch
        fixture.coordinator.resume()
        await fixture.waitForIdle()

        XCTAssertTrue(fixture.completions.values.isEmpty)
        XCTAssertTrue(fixture.sourceExists)
        XCTAssertEqual(fixture.coordinator.presentation.needsAttentionCount, 1)
    }

    func testLegacyPublishedItemMissingRootIdentityFailsClosedBeforeCallbackOrDelete() async throws {
        let fixture = try CoordinatorFixture(manifestState: .published)
        var item = try XCTUnwrap(fixture.persistedItems.first)
        item.publishedSourceRootDevice = nil
        try fixture.manifest.save([item])
        fixture.coordinator.resume()
        await fixture.waitForIdle()

        XCTAssertTrue(fixture.completions.values.isEmpty)
        XCTAssertTrue(fixture.sourceExists)
        XCTAssertEqual(fixture.coordinator.presentation.needsAttentionCount, 1)
    }

    func testShutdownRejectsLatePublisherFailureWithoutTransition() async throws {
        let fixture = try CoordinatorFixture()
        fixture.publisher.suspendNextPublish = true
        fixture.coordinator.enqueue(fixture.request)
        await fixture.publisher.waitUntilSuspended()
        fixture.coordinator.shutdown()
        fixture.publisher.completeSuspendedPublish(throwing: .ioFailure("late"))
        await fixture.waitForIdle()

        XCTAssertTrue(fixture.completions.values.isEmpty)
        XCTAssertTrue(fixture.sourceExists)
        XCTAssertEqual(fixture.coordinator.presentation.pendingCount, 1)
    }

    func testFailedEnqueueRemainsVisibleAndCanRetryAfterManifestRepair() async throws {
        let fixture = try CoordinatorFixture()
        let store = ScriptedCoordinatorManifestStore(items: [], failingSaveCalls: [1])
        let coordinator = RecordingPublicationCoordinator(manifestStore: store, destinationStore: fixture.destination, publisher: fixture.publisher, pendingStore: fixture.pending)
        coordinator.enqueue(fixture.request)
        await fixture.waitForIdle()
        XCTAssertEqual(coordinator.recoveryCenterSnapshot.items.map(\.id), [fixture.request.id])
        XCTAssertEqual(coordinator.presentation.needsAttentionCount, 1)
        XCTAssertEqual(coordinator.recoveryCenterSnapshot.items.first?.canRetry, true)
        XCTAssertEqual(fixture.publisher.attemptCount, 0)
        store.failingSaveCalls = []
        coordinator.retryNow()
        await fixture.waitForIdle()
        XCTAssertEqual(fixture.publisher.attemptCount, 1)
        XCTAssertTrue(coordinator.recoveryCenterSnapshot.items.isEmpty)
        XCTAssertFalse(fixture.sourceExists)
    }

    func testScriptedManifestPublishingTransitionSaveFailureStopsBeforePublisher() async throws {
        let fixture = try CoordinatorFixture()
        let store = ScriptedCoordinatorManifestStore(items: [], failingSaveCalls: [2])
        let coordinator = RecordingPublicationCoordinator(manifestStore: store, destinationStore: fixture.destination, publisher: fixture.publisher, pendingStore: fixture.pending, retryDelays: [1])

        coordinator.enqueue(fixture.request)
        await fixture.waitForIdle()

        XCTAssertEqual(store.saveCalls, 2)
        XCTAssertEqual(fixture.publisher.attemptCount, 0)
        XCTAssertTrue(fixture.sourceExists)
        XCTAssertEqual(coordinator.presentation.stateText, "Publish failed")
    }

    func testPublishedRemovalPersistenceFailureStopsWithoutDuplicateCallbackAndRetryFinishes() async throws {
        let fixture = try CoordinatorFixture(manifestState: .published)
        let store = ScriptedCoordinatorManifestStore(items: fixture.persistedItems, failingSaveCalls: [1])
        let coordinator = RecordingPublicationCoordinator(manifestStore: store, destinationStore: fixture.destination, publisher: fixture.publisher, pendingStore: fixture.pending, retryDelays: [1])
        let completions = CompletionBox()
        coordinator.onCompleted = { completions.append($0) }

        coordinator.resume()
        await fixture.waitForIdle()

        XCTAssertEqual(completions.values.count, 1)
        XCTAssertEqual(fixture.destination.pruneCalls, 0)
        XCTAssertLessThanOrEqual(store.saveCalls, 1)
        XCTAssertEqual(coordinator.presentation.stateText, "Publish failed")

        store.failingSaveCalls = []
        coordinator.retryNow()
        await fixture.waitForIdle()

        XCTAssertTrue(store.items.isEmpty)
        XCTAssertEqual(completions.values.count, 1)
        XCTAssertEqual(fixture.destination.pruneCalls, 1)
    }

    func testFailedInitialLoadRemainsReloadableOnSecondResume() async throws {
        let fixture = try CoordinatorFixture(manifestState: .published)
        var item = try XCTUnwrap(fixture.persistedItems.first)
        item.state = .pending
        let store = ScriptedCoordinatorManifestStore(items: [item], failingLoads: 1)
        let coordinator = RecordingPublicationCoordinator(manifestStore: store, destinationStore: fixture.destination, publisher: fixture.publisher, pendingStore: fixture.pending, retryDelays: [1])

        coordinator.resume()
        XCTAssertEqual(coordinator.presentation.stateText, "Publish failed")
        coordinator.resume()
        await fixture.waitForIdle()

        XCTAssertEqual(store.loadCalls, 2)
        XCTAssertEqual(fixture.publisher.publishedIDs, [])
        XCTAssertEqual(fixture.publisher.validationIDs, [fixture.request.id])
    }

    func testRootReplacementMovingSameSessionInodeFailsClosedBeforeCallback() async throws {
        let fixture = try CoordinatorFixture()
        fixture.publisher.afterSourceOpened = {
            let originalRoot = fixture.pending.root
            let oldRoot = fixture.temporaryRoot.appendingPathComponent("old-pending", isDirectory: true)
            let originalSession = originalRoot.appendingPathComponent("meeting", isDirectory: true)
            var original = stat()
            XCTAssertEqual(lstat(originalSession.path, &original), 0)
            try FileManager.default.moveItem(at: originalRoot, to: oldRoot)
            try FileManager.default.createDirectory(at: originalRoot, withIntermediateDirectories: false)
            let movedSession = oldRoot.appendingPathComponent("meeting", isDirectory: true)
            let replacement = originalRoot.appendingPathComponent("meeting", isDirectory: true)
            try FileManager.default.moveItem(at: movedSession, to: replacement)
            var moved = stat(); var replacementRoot = stat()
            XCTAssertEqual(lstat(replacement.path, &moved), 0)
            XCTAssertEqual(lstat(originalRoot.path, &replacementRoot), 0)
            XCTAssertEqual(moved.st_ino, original.st_ino)
            XCTAssertNotEqual(replacementRoot.st_ino, fixture.publisher.admittedRootInode)
        }

        fixture.coordinator.enqueue(fixture.request)
        await fixture.waitForIdle()

        XCTAssertTrue(fixture.completions.values.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.pending.root.appendingPathComponent("meeting").path))
        XCTAssertEqual(fixture.coordinator.presentation.needsAttentionCount, 1)
    }

    func testRetryNowMovesRetryableItemAheadOfNeedsAttentionAndWakesSuspendedWorker() async throws {
        let fixture = try CoordinatorFixture(manifestState: .published)
        var retry = try XCTUnwrap(fixture.persistedItems.first)
        retry.state = .pending; retry.failureCategory = "transient"; retry.lastAttemptAt = Date(); retry.attemptCount = 1
        let blocked = RecordingPublicationItem(id: UUID(), sessionDirectoryName: retry.sessionDirectoryName, destinationIdentity: retry.destinationIdentity, workspaceFenceRevision: retry.workspaceFenceRevision, recordingSource: retry.recordingSource, health: retry.health, metadataWarning: retry.metadataWarning, sourceIdentity: retry.sourceIdentity, sourceRootIdentity: retry.sourceRootIdentity, createdAt: retry.createdAt, lastAttemptAt: retry.lastAttemptAt, attemptCount: retry.attemptCount, state: .needsAttention, failureCategory: "invalidSource", publishedFolderName: retry.publishedFolderName, publishedRecordingName: retry.publishedRecordingName, publishedSourceDevice: retry.publishedSourceDevice, publishedSourceInode: retry.publishedSourceInode, publishedSourceRootDevice: retry.publishedSourceRootDevice, publishedSourceRootInode: retry.publishedSourceRootInode)
        let store = ScriptedCoordinatorManifestStore(items: [blocked, retry])
        let sleeper = SuspendedSleeper()
        let coordinator = RecordingPublicationCoordinator(manifestStore: store, destinationStore: fixture.destination, publisher: fixture.publisher, pendingStore: fixture.pending, retryDelays: [300], sleeper: { _ in try await sleeper.sleep() })

        coordinator.resume()
        await sleeper.waitUntilSleeping()
        coordinator.retryNow()
        await fixture.waitForIdle()

        XCTAssertEqual(fixture.publisher.publishedIDs, [])
        XCTAssertEqual(fixture.publisher.validationIDs.first, retry.id)
        XCTAssertEqual(fixture.publisher.validationIDs.count, 1)
    }

    func testDestinationCollisionNeedsAttentionAndDoesNotAutoRetry() async throws {
        let fixture = try CoordinatorFixture(publisherError: .destinationCollision)
        fixture.coordinator.enqueue(fixture.request)
        await fixture.waitForIdle()
        fixture.coordinator.resume()
        await fixture.waitForIdle()

        XCTAssertEqual(fixture.publisher.attemptCount, 1)
        XCTAssertEqual(fixture.coordinator.presentation.needsAttentionCount, 1)
        XCTAssertTrue(fixture.sourceExists)
    }

    func testMissingAdmissionIdentityNeedsAttentionWithoutInvokingPublisher() async throws {
        let fixture = try CoordinatorFixture()
        let legacyRequest = RecordingPublicationRequest(
            id: UUID(),
            sessionDirectoryName: fixture.request.sessionDirectoryName,
            destinationIdentity: fixture.request.destinationIdentity,
            workspaceFence: fixture.request.workspaceFence,
            source: fixture.request.source,
            health: fixture.request.health,
            metadataWarning: nil
        )

        fixture.coordinator.enqueue(legacyRequest)
        await fixture.waitForIdle()

        XCTAssertEqual(fixture.publisher.attemptCount, 0)
        XCTAssertEqual(fixture.coordinator.presentation.needsAttentionCount, 1)
    }

    func testPublishedValidationDestinationUnavailableRemainsTerminalUntilManualRetry() async throws {
        let fixture = try CoordinatorFixture(manifestState: .published)
        fixture.publisher.validationErrors = [.destinationUnavailable]
        fixture.coordinator.resume()
        await fixture.waitForIdle()

        let waiting = try XCTUnwrap(fixture.persistedItems.first)
        XCTAssertEqual(waiting.state, .published)
        XCTAssertEqual(waiting.failureCategory, "destinationUnavailable")
        XCTAssertEqual(fixture.publisher.attemptCount, 0)

        fixture.coordinator.retryNow()
        await fixture.waitForIdle()

        XCTAssertEqual(fixture.publisher.validationIDs, [fixture.request.id, fixture.request.id])
        XCTAssertEqual(fixture.publisher.attemptCount, 0)
        XCTAssertEqual(fixture.completions.values.map(\.itemID), [fixture.request.id])
        XCTAssertFalse(fixture.sourceExists)
    }

    func testUnacknowledgedCompletionRetriesAcrossRestartWithoutRepublishingMedia() async throws {
        let fixture = try CoordinatorFixture(retryDelays: [300])
        var offered: [UUID] = []
        fixture.coordinator.onCompleted = { completion in
            offered.append(completion.itemID)
            throw CocoaError(.fileWriteOutOfSpace)
        }
        fixture.coordinator.enqueue(fixture.request)
        await fixture.waitForIdle()
        let retained = try XCTUnwrap(fixture.persistedItems.first)
        XCTAssertEqual(retained.state, .published)
        XCTAssertEqual(retained.failureCategory, "transient")
        XCTAssertFalse(fixture.sourceExists)
        fixture.coordinator.retryNow()
        await fixture.waitForIdle()
        XCTAssertEqual(offered, [fixture.request.id, fixture.request.id])
        fixture.coordinator.shutdown()

        let restarted = RecordingPublicationCoordinator(manifestStore: fixture.manifest,
            destinationStore: fixture.destination, publisher: fixture.publisher, pendingStore: fixture.pending)
        defer { restarted.shutdown() }
        restarted.onCompleted = { fixture.completions.append($0) }
        restarted.retryNow()
        await fixture.waitForIdle()
        XCTAssertEqual(fixture.completions.values.map(\.itemID), [fixture.request.id])
        XCTAssertTrue(fixture.persistedItems.isEmpty)
        XCTAssertEqual(fixture.publisher.publishedIDs, [fixture.request.id])
    }

    func testPublishedValidationTransientFailureRetainsPublishedItemAndRetryValidatesWithoutRepublishing() async throws {
        let fixture = try CoordinatorFixture(manifestState: .published, retryDelays: [300])
        fixture.publisher.validationErrors = [.ioFailure("read")]
        fixture.coordinator.resume()
        await fixture.waitForIdle()

        let retained = try XCTUnwrap(fixture.persistedItems.first)
        XCTAssertEqual(retained.state, .published)
        XCTAssertEqual(retained.failureCategory, "transient")
        XCTAssertTrue(fixture.sourceExists)
        XCTAssertEqual(fixture.publisher.attemptCount, 0)
        XCTAssertEqual(fixture.publisher.validationIDs, [fixture.request.id])

        fixture.coordinator.retryNow()
        await fixture.waitForIdle()

        XCTAssertEqual(fixture.publisher.attemptCount, 0)
        XCTAssertEqual(fixture.publisher.validationIDs, [fixture.request.id, fixture.request.id])
        XCTAssertTrue(fixture.persistedItems.isEmpty)
        XCTAssertEqual(fixture.completions.values.map(\.itemID), [fixture.request.id])
        XCTAssertFalse(fixture.sourceExists)
    }

    func testLegacyPendingTransientWithPublishedEvidenceValidatesWithoutRepublishing() async throws {
        let fixture = try CoordinatorFixture(manifestState: .pending, publishedEvidence: true, retryDelays: [300])
        fixture.publisher.validationErrors = [.ioFailure("read")]
        fixture.coordinator.resume()
        await fixture.waitForIdle()

        let retained = try XCTUnwrap(fixture.persistedItems.first)
        XCTAssertEqual(retained.state, .published)
        XCTAssertEqual(retained.failureCategory, "transient")
        XCTAssertTrue(fixture.sourceExists)
        XCTAssertEqual(fixture.publisher.attemptCount, 0)
        XCTAssertEqual(fixture.publisher.validationIDs, [fixture.request.id])

        fixture.coordinator.retryNow()
        await fixture.waitForIdle()

        XCTAssertEqual(fixture.publisher.attemptCount, 0)
        XCTAssertEqual(fixture.publisher.validationIDs, [fixture.request.id, fixture.request.id])
        XCTAssertTrue(fixture.persistedItems.isEmpty)
        XCTAssertEqual(fixture.completions.values.map(\.itemID), [fixture.request.id])
        XCTAssertFalse(fixture.sourceExists)
    }

    func testLegacyPendingTransientPartialPublishedEvidenceFailsClosedWithoutRepublishing() async throws {
        let cases: [(String, (inout RecordingPublicationItem) -> Void)] = [
            ("folder only", { item in
                item.publishedRecordingName = nil
                item.publishedSourceDevice = nil
                item.publishedSourceInode = nil
                item.publishedSourceRootDevice = nil
                item.publishedSourceRootInode = nil
            }),
            ("unsafe folder", { $0.publishedFolderName = "../unsafe" }),
            ("unsafe recording", { $0.publishedRecordingName = ".hidden.m4a" }),
            ("missing published source", { $0.publishedSourceInode = nil }),
            ("missing published root", { $0.publishedSourceRootInode = nil })
        ]

        for (_, mutate) in cases {
            let fixture = try CoordinatorFixture(manifestState: .pending, publishedEvidence: true)
            var item = try XCTUnwrap(fixture.persistedItems.first)
            mutate(&item)
            let store = ScriptedCoordinatorManifestStore(items: [item])
            let coordinator = RecordingPublicationCoordinator(manifestStore: store, destinationStore: fixture.destination, publisher: fixture.publisher, pendingStore: fixture.pending, retryDelays: [300])
            let completions = CompletionBox()
            coordinator.onCompleted = { completions.append($0) }

            coordinator.resume()
            await fixture.waitForIdle()

            XCTAssertEqual(store.items.first?.state, .needsAttention)
            XCTAssertEqual(fixture.publisher.attemptCount, 0)
            XCTAssertTrue(fixture.sourceExists)
            XCTAssertTrue(completions.values.isEmpty)
        }
    }
}

private func recoveryItem(from request: RecordingPublicationRequest, name: String, state: RecordingPublicationState, category: String? = nil) -> RecordingPublicationItem {
    RecordingPublicationItem(
        id: UUID(), sessionDirectoryName: name,
        destinationIdentity: request.destinationIdentity,
        workspaceFenceRevision: request.workspaceFence.revision,
        recordingSource: request.source, health: request.health,
        metadataWarning: "private metadata", sourceIdentity: request.sourceIdentity,
        sourceRootIdentity: request.sourceRootIdentity, createdAt: Date(),
        lastAttemptAt: state == .pending ? Date() : nil, attemptCount: 1,
        state: state, failureCategory: category
    )
}

private final class FailingCoordinatorManifestStore: RecordingPublicationManifestStoring, @unchecked Sendable {
    func loadOrRebuild(from pendingStore: RecordingPendingStore) throws -> [RecordingPublicationItem] { [] }
    func save(_ items: [RecordingPublicationItem]) throws { throw RecordingPublicationManifestStoreError.writeFailed(EIO) }
}

private final class ScriptedCoordinatorManifestStore: RecordingPublicationManifestStoring, @unchecked Sendable {
    private let lock = NSLock()
    var items: [RecordingPublicationItem]
    var failingSaveCalls: Set<Int>
    private(set) var saveCalls = 0
    private(set) var loadCalls = 0
    private var failingLoads: Int

    init(items: [RecordingPublicationItem], failingSaveCalls: Set<Int> = [], failingLoads: Int = 0) {
        self.items = items; self.failingSaveCalls = failingSaveCalls; self.failingLoads = failingLoads
    }
    func loadOrRebuild(from pendingStore: RecordingPendingStore) throws -> [RecordingPublicationItem] {
        lock.lock(); defer { lock.unlock() }
        loadCalls += 1
        if failingLoads > 0 { failingLoads -= 1; throw RecordingPublicationManifestStoreError.readFailed(EIO) }
        return items
    }
    func save(_ items: [RecordingPublicationItem]) throws {
        lock.lock(); defer { lock.unlock() }
        saveCalls += 1
        if failingSaveCalls.contains(saveCalls) { throw RecordingPublicationManifestStoreError.writeFailed(EIO) }
        self.items = items
    }
}

private final class SuspendedSleeper: @unchecked Sendable {
    private let lock = NSLock(); private var continuation: CheckedContinuation<Void, Error>?
    func sleep() async throws { try await withCheckedThrowingContinuation { continuation in lock.lock(); self.continuation = continuation; lock.unlock() } }
    func waitUntilSleeping() async { for _ in 0..<100 where continuation == nil { await Task.yield() } }
}

@MainActor
private final class CoordinatorFixture {
    let temporaryRoot: URL
    let pending: RecordingPendingStore
    let manifest: RecordingPublicationManifestStore
    let destination = CoordinatorDestinationStore()
    let publisher: CoordinatorPublisher
    let request: RecordingPublicationRequest
    let completions = CompletionBox()
    let coordinator: RecordingPublicationCoordinator

    var destinationAvailable: Bool { get { destination.available } set { destination.available = newValue } }
    var sourceExists: Bool { FileManager.default.fileExists(atPath: pending.root.appendingPathComponent(request.sessionDirectoryName).path) }

    var persistedItems: [RecordingPublicationItem] { (try? manifest.loadOrRebuild(from: pending)) ?? [] }

    init(destinationAvailable: Bool = true, manifestState: RecordingPublicationState? = nil, publishedEvidence: Bool = false, publisherError: RecordingPublicationError? = nil, publisherErrors: [RecordingPublicationError] = [], retryDelays: [TimeInterval] = [0], source: RecordingSource = .manual) throws {
        temporaryRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let root = temporaryRoot.appendingPathComponent("pending", isDirectory: true)
        pending = RecordingPendingStore(root: root)
        try pending.prepareRoot()
        let name = "meeting"
        try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: false)
        let identity = RecordingDestinationIdentity(id: UUID())
        let admitted = try pending.openSession(for: name)
        request = .init(id: UUID(), sessionDirectoryName: name, destinationIdentity: identity, workspaceFence: .init(revision: 3), source: .manual, health: .init(), metadataWarning: nil, sourceIdentity: admitted.identity, sourceRootIdentity: admitted.rootIdentity)
        manifest = RecordingPublicationManifestStore(manifestURL: pending.manifestURL)
        destination.available = destinationAvailable
        destination.identity = identity
        destination.url = temporaryRoot.appendingPathComponent("destination", isDirectory: true)
        try FileManager.default.createDirectory(at: destination.url, withIntermediateDirectories: true)
        publisher = CoordinatorPublisher(error: publisherError, errors: publisherErrors, destination: destination.url, pending: pending)
        if let manifestState {
            let session = try pending.openSession(for: name)
            let hasPublishedEvidence = manifestState == .published || publishedEvidence
            try manifest.save([.init(id: request.id, sessionDirectoryName: name, destinationIdentity: identity, workspaceFenceRevision: 3, recordingSource: source, health: .init(), metadataWarning: nil, sourceIdentity: session.identity, sourceRootIdentity: session.rootIdentity, createdAt: Date(), lastAttemptAt: nil, attemptCount: 0, state: manifestState, failureCategory: publishedEvidence ? "transient" : nil, publishedFolderName: hasPublishedEvidence ? "meeting" : nil, publishedRecordingName: hasPublishedEvidence ? "recording.m4a" : nil, publishedSourceDevice: hasPublishedEvidence ? session.identity.device : nil, publishedSourceInode: hasPublishedEvidence ? session.identity.inode : nil, publishedSourceRootDevice: hasPublishedEvidence ? session.rootIdentity.device : nil, publishedSourceRootInode: hasPublishedEvidence ? session.rootIdentity.inode : nil)])
        } else {
            try manifest.save([])
        }
        coordinator = .init(manifestStore: manifest, destinationStore: destination, publisher: publisher, pendingStore: pending, retryDelays: retryDelays)
        coordinator.onCompleted = { [completions] completion in completions.append(completion) }
    }

    deinit { try? FileManager.default.removeItem(at: temporaryRoot) }

    func waitForIdle() async {
        for _ in 0..<30 { await Task.yield(); try? await Task.sleep(nanoseconds: 5_000_000) }
    }

    func wait(seconds: TimeInterval) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        await waitForIdle()
    }
}

private final class CoordinatorDestinationStore: RecordingDestinationStoring, @unchecked Sendable {
    private let lock = NSLock()
    var identity: RecordingDestinationIdentity!
    var url: URL!
    var available = true
    var currentIdentity: RecordingDestinationIdentity? { identity }
    func restore(defaultURL: URL) -> RecordingDestinationSelection { .init(identity: identity, url: url, state: .ready) }
    func save(_ url: URL) throws { self.url = url }
    func access(identity: RecordingDestinationIdentity) throws -> RecordingDestinationAccess {
        lock.lock(); defer { lock.unlock() }
        guard available, identity == self.identity else { throw RecordingPublicationError.destinationUnavailable }
        return .init(url: url, close: {})
    }
    private(set) var pruneCalls = 0
    func prune(keeping identities: Set<RecordingDestinationIdentity>) { lock.lock(); pruneCalls += 1; lock.unlock() }
}

private final class CoordinatorPublisher: RecordingSessionPublishing, @unchecked Sendable {
    private let lock = NSLock()
    private let error: RecordingPublicationError?
    private var errors: [RecordingPublicationError]
    private let destination: URL
    private let pending: RecordingPendingStore
    private(set) var publishedIDs: [UUID] = []
    private(set) var attemptCount = 0
    private(set) var validationIDs: [UUID] = []
    var beforeSuccess: (() -> Void)?
    var validationError: RecordingPublicationError?
    var validationErrors: [RecordingPublicationError] = []
    var afterSourceOpened: (() throws -> Void)?
    private(set) var admittedRootInode: ino_t = 0
    var suspendNextPublish = false
    private var suspendedContinuation: CheckedContinuation<RecordingPublicationSuccess, Error>?
    init(error: RecordingPublicationError?, errors: [RecordingPublicationError], destination: URL, pending: RecordingPendingStore) { self.error = error; self.errors = errors; self.destination = destination; self.pending = pending }
    func publish(item: RecordingPublicationItem, destination: RecordingDestinationAccess) async throws -> RecordingPublicationSuccess {
        withLock { attemptCount += 1 }
        if let error { throw error }
        if let error = withLockResult({ errors.isEmpty ? nil : errors.removeFirst() }) { throw error }
        let source = try pending.openSession(for: item.sessionDirectoryName)
        admittedRootInode = ino_t(source.rootIdentity.inode)
        try afterSourceOpened?()
        withLock { publishedIDs.append(item.id) }
        if suspendNextPublish {
            return try await withCheckedThrowingContinuation { continuation in
                lock.lock(); suspendedContinuation = continuation; lock.unlock()
            }
        }
        beforeSuccess?()
        let folder = self.destination.appendingPathComponent("meeting", isDirectory: true)
        return .init(itemID: item.id, folderURL: folder, recordingURL: folder.appendingPathComponent("recording.m4a"), sourceDevice: source.identity.device, sourceInode: source.identity.inode, sourceRootDevice: source.rootIdentity.device, sourceRootInode: source.rootIdentity.inode)
    }
    func waitUntilSuspended() async {
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            if withLockResult({ suspendedContinuation != nil }) { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Publisher did not reach its suspended operation")
    }
    func completeSuspendedPublish() {
        completeSuspendedPublish(throwing: nil)
    }
    func completeSuspendedPublish(throwing failure: RecordingPublicationError?) {
        lock.lock()
        let continuation = suspendedContinuation
        suspendedContinuation = nil
        lock.unlock()
        guard let continuation else { return }
        if let failure { continuation.resume(throwing: failure); return }
        let folder = destination.appendingPathComponent("meeting", isDirectory: true)
        do {
            let source = try pending.openSession(for: "meeting")
            continuation.resume(returning: .init(itemID: publishedIDs.last!, folderURL: folder, recordingURL: folder.appendingPathComponent("recording.m4a"), sourceDevice: source.identity.device, sourceInode: source.identity.inode, sourceRootDevice: source.rootIdentity.device, sourceRootInode: source.rootIdentity.inode))
        } catch { continuation.resume(throwing: error) }
    }
    func validatePublished(item: RecordingPublicationItem, destination: RecordingDestinationAccess) async throws -> RecordingPublicationSuccess {
        withLock { validationIDs.append(item.id) }
        if let validationError { throw validationError }
        if let error = withLockResult({ validationErrors.isEmpty ? nil : validationErrors.removeFirst() }) { throw error }
        guard let device = item.publishedSourceDevice, let inode = item.publishedSourceInode,
              let rootDevice = item.publishedSourceRootDevice, let rootInode = item.publishedSourceRootInode,
              let folder = item.publishedFolderName, let recording = item.publishedRecordingName else { throw RecordingPublicationError.verificationMismatch }
        return .init(itemID: item.id, folderURL: destination.url.appendingPathComponent(folder), recordingURL: destination.url.appendingPathComponent(folder).appendingPathComponent(recording), sourceDevice: device, sourceInode: inode, sourceRootDevice: rootDevice, sourceRootInode: rootInode)
    }
    private func withLock(_ operation: () -> Void) { lock.lock(); defer { lock.unlock() }; operation() }
    private func withLockResult<T>(_ operation: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return operation() }
}

private final class CompletionBox: @unchecked Sendable {
    private let lock = NSLock(); private var storage: [RecordingPublicationCompleted] = []
    var values: [RecordingPublicationCompleted] { lock.lock(); defer { lock.unlock() }; return storage }
    func append(_ value: RecordingPublicationCompleted) { lock.lock(); storage.append(value); lock.unlock() }
}
