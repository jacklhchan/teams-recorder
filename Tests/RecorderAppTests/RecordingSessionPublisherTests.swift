import AVFoundation
import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import RecorderApp

final class RecordingSessionPublisherTests: XCTestCase {
    func testOnlyFinalizedArtifactsArePublishedAndPrivatePartialRemainsInPending() async throws {
        let fixture = try PublisherFixture()
        let partial = fixture.sourceFolder.appendingPathComponent("recording.partial.mp4")
        try Data("unpublished frames".utf8).write(to: partial)
        let result = try await fixture.publisher.publish(item: fixture.item, destination: fixture.destination)
        XCTAssertTrue(FileManager.default.fileExists(atPath: partial.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: result.folderURL.appendingPathComponent(partial.lastPathComponent).path))
        let retried = try await fixture.publisher.publish(item: fixture.item, destination: fixture.destination)
        XCTAssertEqual(retried.folderURL, result.folderURL)
    }

    func testRetryRecognizesOlderMarkerWhoseSourceInventoryIncludesPrivatePartial() async throws {
        let fixture = try PublisherFixture()
        let result = try await fixture.publisher.publish(item: fixture.item, destination: fixture.destination)
        let partial = "recording.partial.mp4"
        try Data("private".utf8).write(to: fixture.sourceFolder.appendingPathComponent(partial))
        try Data("private".utf8).write(to: result.folderURL.appendingPathComponent(partial))
        try Data("later notes".utf8).write(to: result.folderURL.appendingPathComponent("notes.txt"))
        let markerURL = result.folderURL.appendingPathComponent(".lmr-publication-v1.json")
        var marker = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: markerURL)) as? [String: Any])
        func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
        let entries: [[String: Any]] = [fixture.recording.lastPathComponent, partial].sorted().map { name in
            let bytes = Data((name == partial ? "private" : "media").utf8)
            return ["path": name, "bytes": bytes.count, "sha256": digest(bytes)]
        }
        marker["inventoryDigest"] = digest(try JSONSerialization.data(withJSONObject: entries, options: [.sortedKeys]))
        try JSONSerialization.data(withJSONObject: marker).write(to: markerURL)
        let retried = try await fixture.publisher.publish(item: fixture.item, destination: fixture.destination)
        XCTAssertEqual(retried.folderURL, result.folderURL)
        XCTAssertEqual(fixture.publishedFolders.count, 1)
    }

    func testUnsupportedDirectorySyncReturnsActionableErrorAndRetainsPending() async throws {
        let fixture = try PublisherFixture()
        for failure in Set([EINVAL, ENOTSUP, EOPNOTSUPP, ENOTTY, ENOSYS]) {
            let publisher = RecordingSessionPublisher(pendingStore: fixture.store, mediaValidator: { _, _ in true }, synchronize: { fd in
                var info = stat()
                if fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFDIR { errno = failure; return -1 }
                return fsync(fd)
            })
            await XCTAssertThrowsErrorAsync(try await publisher.publish(item: fixture.item, destination: fixture.destination)) {
                XCTAssertEqual($0 as? RecordingPublicationError, .directorySyncUnsupported, "errno \(failure)")
            }
            XCTAssertTrue(fixture.sourceExists)
        }
    }

    func testDescriptorMediaProbeChecksActualPlayableUnlinkedFile() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("recording.wav")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000))
            buffer.frameLength = 16_000
            try file.write(from: buffer)
        }
        let fd = open(url.path, O_RDONLY)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { Darwin.close(fd) }
        try FileManager.default.removeItem(at: url)
        try Data([1, 2, 3]).write(to: url)
        XCTAssertTrue(DescriptorMediaProbe.isPlayable(fd, name: url.lastPathComponent))
        let invalid = open(url.path, O_RDONLY)
        defer { Darwin.close(invalid) }
        XCTAssertFalse(DescriptorMediaProbe.isPlayable(invalid, name: url.lastPathComponent))
    }

    func testLegacyMarkerWithEditedSidecarsCompletesValidationUsingAdmittedSource() async throws {
        let fixture = try PublisherFixture()
        let result = try await fixture.publisher.publish(item: fixture.item, destination: fixture.destination)
        let markerURL = result.folderURL.appendingPathComponent(".lmr-publication-v1.json")
        var marker = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: markerURL)) as? [String: Any])
        marker["version"] = 1
        marker.removeValue(forKey: "media")
        marker.removeValue(forKey: "copiedFilesSynced")
        try JSONSerialization.data(withJSONObject: marker).write(to: markerURL)
        try Data("edited".utf8).write(to: result.folderURL.appendingPathComponent("recording-info.json"))
        let retried = try await fixture.publisher.publish(item: fixture.item, destination: fixture.destination)
        XCTAssertEqual(result.folderURL, retried.folderURL)
        var item = fixture.item
        item.publishedFolderName = result.folderURL.lastPathComponent
        item.publishedRecordingName = result.recordingURL.lastPathComponent
        _ = try await fixture.publisher.validatePublished(item: item, destination: fixture.destination)
    }

    func testImmutableValidationRejectsInPlaceWriteDuringMediaValidation() async throws {
        let fixture = try PublisherFixture()
        let result = try await fixture.publisher.publish(item: fixture.item, destination: fixture.destination)
        var item = fixture.item
        item.publishedFolderName = result.folderURL.lastPathComponent
        item.publishedRecordingName = result.recordingURL.lastPathComponent
        let validator = RecordingSessionPublisher(pendingStore: fixture.store, mediaValidator: { _, _ in
            let fd = open(result.recordingURL.path, O_WRONLY)
            guard fd >= 0 else { return false }
            defer { Darwin.close(fd) }
            _ = Data("other".utf8).withUnsafeBytes { Darwin.write(fd, $0.baseAddress!, $0.count) }
            return true
        })
        await XCTAssertThrowsErrorAsync(try await validator.validatePublished(item: item, destination: fixture.destination)) { _ in }
        XCTAssertTrue(fixture.sourceExists)
    }

    func testPublishedMediaSurvivesSidecarEditsAndRejectsSameSizeTampering() async throws {
        let fixture = try PublisherFixture()
        let published = try await fixture.publisher.publish(item: fixture.item, destination: fixture.destination)
        var item = fixture.item
        item.publishedFolderName = published.folderURL.lastPathComponent
        item.publishedRecordingName = published.recordingURL.lastPathComponent
        try Data("edited metadata".utf8).write(to: published.folderURL.appendingPathComponent("recording-info.json"))
        try Data("new transcript".utf8).write(to: published.folderURL.appendingPathComponent("transcript.txt"))
        let verified = try await fixture.publisher.validatePublished(item: item, destination: fixture.destination)
        XCTAssertEqual(verified.verifiedMediaSHA, DotShareRequest.digest(try Data(contentsOf: published.recordingURL)))
        let repeated = try await fixture.publisher.publish(item: fixture.item, destination: fixture.destination)
        XCTAssertEqual(repeated.folderURL, published.folderURL)
        let original = try Data(contentsOf: published.recordingURL)
        try Data(repeating: 0x7f, count: original.count).write(to: published.recordingURL)
        await XCTAssertThrowsErrorAsync(try await fixture.publisher.validatePublished(item: item, destination: fixture.destination)) { _ in }
    }

    func testZeroByteMediaNeedsAttentionWithoutDestinationCopy() async throws {
        let fixture = try PublisherFixture(media: Data())

        await XCTAssertThrowsErrorAsync(try await fixture.publisher.publish(item: fixture.item, destination: fixture.destination)) {
            XCTAssertEqual($0 as? RecordingPublicationError, .invalidMedia)
        }
        XCTAssertTrue(fixture.sourceExists)
        XCTAssertTrue(fixture.destinationIsEmpty)
    }

    func testPublisherRejectsMissingAdmissionIdentityBeforeWritingDestination() async throws {
        let fixture = try PublisherFixture(admit: false)

        await XCTAssertThrowsErrorAsync(try await fixture.publisher.publish(item: fixture.item, destination: fixture.destination)) {
            XCTAssertEqual($0 as? RecordingPublicationError, .invalidSource)
        }
        XCTAssertTrue(fixture.sourceExists)
        XCTAssertTrue(fixture.destinationIsEmpty)
    }

    func testPublisherRejectsMismatchedAdmissionIdentityBeforeWritingDestination() async throws {
        let fixture = try PublisherFixture()
        let wrongIdentity = RecordingPendingSessionIdentity(
            device: fixture.item.sourceIdentity!.device,
            inode: fixture.item.sourceIdentity!.inode + 1
        )
        let mismatched = RecordingPublicationItem(
            id: fixture.item.id,
            sessionDirectoryName: fixture.item.sessionDirectoryName,
            destinationIdentity: fixture.item.destinationIdentity,
            workspaceFenceRevision: fixture.item.workspaceFenceRevision,
            recordingSource: fixture.item.recordingSource,
            health: fixture.item.health,
            metadataWarning: fixture.item.metadataWarning,
            sourceIdentity: wrongIdentity,
            sourceRootIdentity: fixture.item.sourceRootIdentity,
            createdAt: fixture.item.createdAt,
            lastAttemptAt: fixture.item.lastAttemptAt,
            attemptCount: fixture.item.attemptCount,
            state: fixture.item.state,
            failureCategory: fixture.item.failureCategory
        )

        await XCTAssertThrowsErrorAsync(try await fixture.publisher.publish(item: mismatched, destination: fixture.destination)) {
            XCTAssertEqual($0 as? RecordingPublicationError, .invalidSource)
        }
        XCTAssertTrue(fixture.destinationIsEmpty)
    }

    func testNonemptyInvalidMediaIsRejected() async throws {
        let fixture = try PublisherFixture(media: Data("not-media".utf8), mediaValidator: { _, _ in false })

        await XCTAssertThrowsErrorAsync(try await fixture.publisher.publish(item: fixture.item, destination: fixture.destination)) {
            XCTAssertEqual($0 as? RecordingPublicationError, .invalidMedia)
        }
        XCTAssertTrue(fixture.sourceExists)
        XCTAssertTrue(fixture.destinationIsEmpty)
    }

    func testIntermediateDestinationSymlinkIsRejectedWithoutWritingOutside() async throws {
        let fixture = try PublisherFixture()
        let outsideParent = fixture.temporaryRoot.appendingPathComponent("outside-parent", isDirectory: true)
        let outsideDestination = outsideParent.appendingPathComponent("destination", isDirectory: true)
        let linkedParent = fixture.temporaryRoot.appendingPathComponent("linked-parent", isDirectory: true)
        try FileManager.default.createDirectory(at: outsideDestination, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: linkedParent, withDestinationURL: outsideParent)
        let unsafeAccess = RecordingDestinationAccess(
            url: linkedParent.appendingPathComponent("destination", isDirectory: true),
            close: {}
        )

        await XCTAssertThrowsErrorAsync(try await fixture.publisher.publish(item: fixture.item, destination: unsafeAccess)) {
            XCTAssertEqual($0 as? RecordingPublicationError, .destinationUnavailable)
        }

        XCTAssertTrue(fixture.sourceExists)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: outsideDestination.path), [])
    }

    func testMediaValidatorReadsExactOpenedFileAfterPathReplacement() async throws {
        let original = Data("original-media".utf8)
        var fixture: PublisherFixture!
        var observed = Data()
        var didReplace = false
        fixture = try PublisherFixture(media: original, mediaValidator: { descriptor, _ in
            if !didReplace {
                didReplace = true
                let moved = fixture.sourceFolder.appendingPathComponent("moved.m4a")
                try? FileManager.default.moveItem(at: fixture.recording, to: moved)
                try? Data("replacement!!".utf8).write(to: fixture.recording)
                observed = readDescriptor(descriptor)
            }
            return true
        })

        await XCTAssertThrowsErrorAsync(try await fixture.publisher.publish(item: fixture.item, destination: fixture.destination)) { _ in }

        XCTAssertEqual(observed, original)
    }

    func testSymlinkInSessionTreeIsRejectedWithoutFollowingIt() async throws {
        let fixture = try PublisherFixture()
        try FileManager.default.createSymbolicLink(
            at: fixture.sourceFolder.appendingPathComponent("transcript.txt"),
            withDestinationURL: fixture.outsideFile
        )

        await XCTAssertThrowsErrorAsync(try await fixture.publisher.publish(item: fixture.item, destination: fixture.destination)) {
            XCTAssertEqual($0 as? RecordingPublicationError, .unsafeEntry)
        }
        XCTAssertTrue(fixture.sourceExists)
        XCTAssertTrue(fixture.destinationIsEmpty)
    }

    func testSourceEntryIdentityChangeAfterObservationIsRejected() async throws {
        var didReplace = false
        var fixture: PublisherFixture!
        fixture = try PublisherFixture(hooks: .init(afterEntryObservation: { context, directory, name in
            guard context == .source, name == "recording.m4a", !didReplace else { return }
            didReplace = true
            XCTAssertEqual(renameat(directory, name, directory, "old-recording.m4a"), 0)
            let replacement = openat(directory, name, O_WRONLY | O_CREAT | O_EXCL, 0o600)
            XCTAssertGreaterThanOrEqual(replacement, 0)
            if replacement >= 0 {
                _ = Darwin.write(replacement, [UInt8]("media".utf8), 5)
                Darwin.close(replacement)
            }
        }))

        await XCTAssertThrowsErrorAsync(try await fixture.publisher.publish(item: fixture.item, destination: fixture.destination)) {
            XCTAssertEqual($0 as? RecordingPublicationError, .unsafeEntry)
        }
        XCTAssertTrue(fixture.destinationIsEmpty)
    }

    func testRecordingReplacedAfterInventoryBeforeMediaOpenIsRejected() async throws {
        var recordingObservations = 0
        let fixture = try PublisherFixture(hooks: .init(afterEntryObservation: { context, directory, name in
            guard context == .source, name == "recording.m4a" else { return }
            recordingObservations += 1
            guard recordingObservations == 2 else { return }
            XCTAssertEqual(renameat(directory, name, directory, "inventoried-recording.m4a"), 0)
            let replacement = openat(directory, name, O_WRONLY | O_CREAT | O_EXCL, 0o600)
            XCTAssertGreaterThanOrEqual(replacement, 0)
            if replacement >= 0 {
                _ = Darwin.write(replacement, [UInt8]("media".utf8), 5)
                Darwin.close(replacement)
            }
        }))

        await XCTAssertThrowsErrorAsync(try await fixture.publisher.publish(item: fixture.item, destination: fixture.destination)) {
            XCTAssertEqual($0 as? RecordingPublicationError, .invalidMedia)
        }

        XCTAssertEqual(recordingObservations, 2)
        XCTAssertTrue(fixture.sourceExists)
        XCTAssertTrue(fixture.destinationIsEmpty)
    }

    func testTraversalDeeperThanLimitIsRejected() async throws {
        let fixture = try PublisherFixture()
        var folder = fixture.sourceFolder
        for index in 0...32 {
            folder.appendPathComponent("d\(index)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        }

        await XCTAssertThrowsErrorAsync(try await fixture.publisher.publish(item: fixture.item, destination: fixture.destination)) {
            XCTAssertEqual($0 as? RecordingPublicationError, .unsafeEntry)
        }
        XCTAssertTrue(fixture.destinationIsEmpty)
    }

    func testDigestMismatchKeepsSourceAndRemovesExactOwnedStaging() async throws {
        let fixture = try PublisherFixture(hooks: .init(beforeStagingVerification: { staging in
            let descriptor = openat(staging, "recording.m4a", O_WRONLY | O_TRUNC | O_NOFOLLOW)
            XCTAssertGreaterThanOrEqual(descriptor, 0)
            if descriptor >= 0 {
                _ = Darwin.write(descriptor, [UInt8]("other".utf8), 5)
                Darwin.close(descriptor)
            }
        }))

        await XCTAssertThrowsErrorAsync(try await fixture.publisher.publish(item: fixture.item, destination: fixture.destination)) {
            XCTAssertEqual($0 as? RecordingPublicationError, .verificationMismatch)
        }
        XCTAssertTrue(fixture.sourceExists)
        XCTAssertFalse(fixture.stagingExists)
    }

    func testCleanupDoesNotDeleteLateReplacementOfStagingName() async throws {
        let fixture = try PublisherFixture(hooks: .init(
            beforeStagingVerification: { staging in
                let descriptor = openat(staging, "recording.m4a", O_WRONLY | O_TRUNC | O_NOFOLLOW)
                if descriptor >= 0 { Darwin.close(descriptor) }
            },
            beforeStagingCleanup: { parent, name in
                XCTAssertEqual(renameat(parent, name, parent, ".moved-owned-staging"), 0)
                XCTAssertEqual(mkdirat(parent, name, 0o700), 0)
                let replacement = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
                XCTAssertGreaterThanOrEqual(replacement, 0)
                if replacement >= 0 {
                    let sentinel = openat(replacement, "sentinel", O_WRONLY | O_CREAT | O_EXCL, 0o600)
                    if sentinel >= 0 { Darwin.close(sentinel) }
                    Darwin.close(replacement)
                }
            }
        ))

        await XCTAssertThrowsErrorAsync(try await fixture.publisher.publish(item: fixture.item, destination: fixture.destination)) { _ in }

        XCTAssertTrue(fixture.stagingExists)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.stagingURL.appendingPathComponent("sentinel").path))
    }

    func testExistingOriginalDestinationUsesItemIDSuffixAndPreservesExistingBytes() async throws {
        let fixture = try PublisherFixture()
        let originalFolder = fixture.destinationURL.appendingPathComponent("meeting", isDirectory: true)
        let existing = originalFolder.appendingPathComponent("existing")
        try FileManager.default.createDirectory(at: originalFolder, withIntermediateDirectories: false)
        try Data("keep".utf8).write(to: existing)

        let success = try await fixture.publisher.publish(item: fixture.item, destination: fixture.destination)

        XCTAssertEqual(success.folderURL.lastPathComponent, "meeting-\(fixture.item.id.uuidString)")
        XCTAssertEqual(try Data(contentsOf: existing), Data("keep".utf8))
        XCTAssertEqual(fixture.publishedFolders.count, 2)
    }

    func testLateFallbackCollisionIsRejectedWithoutOverwritingEitherDestination() async throws {
        var fixture: PublisherFixture!
        fixture = try PublisherFixture(hooks: .init(beforeFinalRename: { parent, finalName in
            XCTAssertEqual(mkdirat(parent, finalName, 0o700), 0)
            let collision = openat(parent, finalName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            if collision >= 0 {
                let sentinel = openat(collision, "late", O_WRONLY | O_CREAT | O_EXCL, 0o600)
                if sentinel >= 0 { Darwin.close(sentinel) }
                Darwin.close(collision)
            }
        }))
        let originalFolder = fixture.destinationURL.appendingPathComponent("meeting", isDirectory: true)
        try FileManager.default.createDirectory(at: originalFolder, withIntermediateDirectories: false)
        try Data("keep".utf8).write(to: originalFolder.appendingPathComponent("existing"))

        await XCTAssertThrowsErrorAsync(try await fixture.publisher.publish(item: fixture.item, destination: fixture.destination)) {
            XCTAssertEqual($0 as? RecordingPublicationError, .destinationCollision)
        }

        XCTAssertEqual(try Data(contentsOf: originalFolder.appendingPathComponent("existing")), Data("keep".utf8))
        let late = fixture.destinationURL.appendingPathComponent("meeting-\(fixture.item.id.uuidString)/late")
        XCTAssertTrue(FileManager.default.fileExists(atPath: late.path))
        XCTAssertFalse(fixture.stagingExists)
    }

    func testReplacementAtFinalRenameIsPreserved() async throws {
        let fixture = try PublisherFixture(hooks: .init(beforeFinalRename: { parent, name in
            XCTAssertEqual(mkdirat(parent, name, 0o700), 0)
            let replacement = openat(parent, name, O_WRONLY | O_CREAT | O_EXCL, 0o600)
            if replacement >= 0 { Darwin.close(replacement) }
        }))

        await XCTAssertThrowsErrorAsync(try await fixture.publisher.publish(item: fixture.item, destination: fixture.destination)) {
            XCTAssertEqual($0 as? RecordingPublicationError, .destinationCollision)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.destinationURL.appendingPathComponent("meeting").path))
        XCTAssertTrue(fixture.sourceExists)
    }

    func testMarkerWriterCompletesDeterministicShortWrites() async throws {
        let fixture = try PublisherFixture(markerWriter: { descriptor, bytes, count in
            Darwin.write(descriptor, bytes, min(2, count))
        })

        let first = try await fixture.publisher.publish(item: fixture.item, destination: fixture.destination)
        let second = try await fixture.publisher.publish(item: fixture.item, destination: fixture.destination)

        XCTAssertEqual(second, first, "A complete marker must remain decodable and idempotent")
        XCTAssertEqual(fixture.publishedFolders.count, 1)
    }

    func testPostRenameValidationRejectsRecordingSymlinkWithoutReopeningURL() async throws {
        var validations = 0
        let fixture = try PublisherFixture(
            mediaValidator: { descriptor, _ in
                validations += 1
                return !readDescriptor(descriptor).isEmpty
            },
            hooks: .init(beforePublishedValidation: { folder, recordingName in
                XCTAssertEqual(renameat(folder, recordingName, folder, "original.m4a"), 0)
                XCTAssertEqual(symlinkat("original.m4a", folder, recordingName), 0)
            })
        )

        await XCTAssertThrowsErrorAsync(try await fixture.publisher.publish(item: fixture.item, destination: fixture.destination)) {
            XCTAssertEqual($0 as? RecordingPublicationError, .invalidMedia)
        }
        XCTAssertEqual(validations, 1, "The URL/symlink destination must never reach the validator")
    }

    func testCompletedLiveDraftHasIndependentFinalFileAndNeverSeedsPostCallTranscript() throws {
        let fixture = try PublisherFixture()
        let session = try fixture.store.openSession(for: "meeting")
        let editable = TranscriptDocumentStore.editableURL(in: fixture.sourceFolder)
        try fixture.store.saveLiveCaptionDraft("舊草稿", in: session)
        XCTAssertFalse(FileManager.default.fileExists(atPath: editable.path))
        let final = fixture.sourceFolder.appendingPathComponent("Live Transcript - Final.txt")
        XCTAssertFalse(FileManager.default.fileExists(atPath: final.path))
        try fixture.store.saveLiveCaptionDraft("會議重點", in: session, finalizeLiveTranscript: true,
                                               editableText: "即時校訂稿")
        XCTAssertFalse(FileManager.default.fileExists(atPath: editable.path))
        XCTAssertNil(TranscriptDocumentStore.resolvedURL(in: fixture.sourceFolder))
        XCTAssertEqual(try String(contentsOf: final, encoding: .utf8), "即時校訂稿")
        try TranscriptDocumentStore.save("會後轉錄", in: fixture.sourceFolder)
        XCTAssertEqual(try String(contentsOf: final, encoding: .utf8), "即時校訂稿")
        XCTAssertEqual(try TranscriptDocumentStore.read(in: fixture.sourceFolder), "會後轉錄")
    }

    func testLiveCaptionDraftPublishesLatestTextAlongsideAudioWithoutReplacingFinalTranscript() async throws {
        let fixture = try PublisherFixture()
        let session = try fixture.store.openSession(for: "meeting")
        let edited = fixture.sourceFolder.appendingPathComponent("transcript.txt")
        try Data("reviewed minutes".utf8).write(to: edited)
        try fixture.store.saveReviewedCaptionDraft("我：早晨。", in: session)
        try fixture.store.saveLiveCaptionDraft("草稿", in: session)
        try fixture.store.saveLiveCaptionDraft("大家早晨，開始開會。", in: session, finalizeLiveTranscript: true)
        let published = try await fixture.publisher.publish(item: fixture.item, destination: fixture.destination)
        XCTAssertEqual(try String(contentsOf: XCTUnwrap(TranscriptDocumentStore.reviewedDraftURL(in: published.folderURL)), encoding: .utf8), "我：早晨。")
        XCTAssertEqual(try String(contentsOf: published.folderURL.appendingPathComponent("Live Transcript.txt"), encoding: .utf8), "大家早晨，開始開會。")
        XCTAssertEqual(try String(contentsOf: published.folderURL.appendingPathComponent("Live Transcript - Final.txt"), encoding: .utf8), "大家早晨，開始開會。")
        XCTAssertEqual(try String(contentsOf: published.folderURL.appendingPathComponent("transcript.txt"), encoding: .utf8), "reviewed minutes")
    }

    func testVerifiedPublicationReturnsCanonicalDestinationAndKeepsSource() async throws {
        let fixture = try PublisherFixture()

        let success = try await fixture.publisher.publish(item: fixture.item, destination: fixture.destination)

        XCTAssertEqual(success.itemID, fixture.item.id)
        XCTAssertEqual(success.recordingURL.deletingLastPathComponent(), success.folderURL)
        XCTAssertEqual(try Data(contentsOf: success.recordingURL), try Data(contentsOf: fixture.recording))
        XCTAssertTrue(fixture.sourceExists)
    }

    func testMediaSyncFailureRetainsPendingAndRemovesStaging() async throws {
        let fixture = try PublisherFixture()
        let publisher = RecordingSessionPublisher(pendingStore: fixture.store, mediaValidator: { _, _ in true }, synchronize: { fd in
            var attributes = stat()
            if fstat(fd, &attributes) == 0, (attributes.st_mode & S_IFMT) == S_IFREG { errno = EIO; return -1 }
            return fsync(fd)
        })
        await XCTAssertThrowsErrorAsync(try await publisher.publish(item: fixture.item, destination: fixture.destination)) {
            XCTAssertEqual($0 as? RecordingPublicationError, .ioFailure("sync"))
        }
        XCTAssertTrue(fixture.sourceExists)
        XCTAssertTrue(fixture.destinationIsEmpty)
    }

    func testPreviouslyPublishedMarkerRequiresSyncOfExistingMediaBeforeCleanup() async throws {
        let fixture = try PublisherFixture()
        let published = try await fixture.publisher.publish(item: fixture.item, destination: fixture.destination)
        let markerURL = published.folderURL.appendingPathComponent(".lmr-publication-v1.json")
        var marker = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: markerURL)) as? [String: Any])
        marker.removeValue(forKey: "copiedFilesSynced")
        try JSONSerialization.data(withJSONObject: marker).write(to: markerURL)
        var media = stat()
        XCTAssertEqual(stat(published.recordingURL.path, &media), 0)
        let publisher = RecordingSessionPublisher(pendingStore: fixture.store, mediaValidator: { _, _ in true }, synchronize: { fd in
            var attributes = stat()
            if fstat(fd, &attributes) == 0, attributes.st_dev == media.st_dev, attributes.st_ino == media.st_ino {
                errno = EIO
                return -1
            }
            return fsync(fd)
        })
        var item = fixture.item
        item.publishedFolderName = published.folderURL.lastPathComponent
        item.publishedRecordingName = published.recordingURL.lastPathComponent
        await XCTAssertThrowsErrorAsync(try await publisher.validatePublished(item: item, destination: fixture.destination)) {
            XCTAssertEqual($0 as? RecordingPublicationError, .ioFailure("sync"))
        }
        XCTAssertTrue(fixture.sourceExists)
    }

    func testDestinationDirectorySyncFailureRetainsSourceAndRetryUsesSameFolder() async throws {
        let fixture = try PublisherFixture()
        var root = stat()
        XCTAssertEqual(stat(fixture.destinationURL.path, &root), 0)
        let publisher = RecordingSessionPublisher(pendingStore: fixture.store, mediaValidator: { _, _ in true }, synchronize: { fd in
            var attributes = stat()
            if fstat(fd, &attributes) == 0, attributes.st_dev == root.st_dev, attributes.st_ino == root.st_ino { errno = EIO; return -1 }
            return fsync(fd)
        })
        for _ in 0..<2 {
            await XCTAssertThrowsErrorAsync(try await publisher.publish(item: fixture.item, destination: fixture.destination)) {
                XCTAssertEqual($0 as? RecordingPublicationError, .ioFailure("sync"))
            }
            XCTAssertTrue(fixture.sourceExists)
            XCTAssertEqual(fixture.publishedFolders.count, 1)
        }
        let success = try await fixture.publisher.publish(item: fixture.item, destination: fixture.destination)
        XCTAssertEqual(fixture.publishedFolders.first?.lastPathComponent, success.folderURL.lastPathComponent)
        var item = fixture.item
        item.publishedFolderName = success.folderURL.lastPathComponent
        item.publishedRecordingName = success.recordingURL.lastPathComponent
        await XCTAssertThrowsErrorAsync(try await publisher.validatePublished(item: item, destination: fixture.destination)) {
            XCTAssertEqual($0 as? RecordingPublicationError, .ioFailure("sync"))
        }
    }

    func testRetryAfterPublishedRenameRecomputesInventoryBeforeTrustingMarker() async throws {
        let fixture = try PublisherFixture()
        let first = try await fixture.publisher.publish(item: fixture.item, destination: fixture.destination)
        try Data("tampered".utf8).write(to: first.recordingURL)

        let second = try await fixture.publisher.publish(item: fixture.item, destination: fixture.destination)

        XCTAssertNotEqual(second.folderURL, first.folderURL)
        XCTAssertEqual(fixture.publishedFolders.count, 2)
        XCTAssertEqual(try Data(contentsOf: second.recordingURL), Data("media".utf8))
    }

    func testRetryAfterPublishedRenameUsesVerifiedMarkerAndDoesNotDuplicateDestination() async throws {
        let fixture = try PublisherFixture()
        let first = try await fixture.publisher.publish(item: fixture.item, destination: fixture.destination)
        let second = try await fixture.publisher.publish(item: fixture.item, destination: fixture.destination)

        XCTAssertEqual(second, first)
        XCTAssertEqual(fixture.publishedFolders.count, 1)
    }

    func testOversizedMarkerIsNotReadAsIdempotentAuthority() async throws {
        let fixture = try PublisherFixture()
        let first = try await fixture.publisher.publish(item: fixture.item, destination: fixture.destination)
        try Data(repeating: 0x20, count: 65_537).write(to: first.folderURL.appendingPathComponent(".lmr-publication-v1.json"))

        let second = try await fixture.publisher.publish(item: fixture.item, destination: fixture.destination)

        XCTAssertNotEqual(second.folderURL, first.folderURL)
        XCTAssertEqual(fixture.publishedFolders.count, 2)
    }

    func testAllBlockedDestinationOpenWorkersRejectQueuedRetryWithoutAnotherSyscall() async throws {
        let opener = BlockingDestinationOpener()
        let fixture = try PublisherFixture(
            destinationOpenDeadline: .milliseconds(50),
            destinationOpener: opener.open
        )

        let first = Task { () -> Error? in
            do {
                _ = try await fixture.publisher.publish(item: fixture.item, destination: fixture.destination)
                return nil
            } catch {
                return error
            }
        }
        await fulfillment(of: [opener.firstStarted], timeout: 1)

        let second = Task { () -> Error? in
            do {
                _ = try await fixture.publisher.publish(item: fixture.item, destination: fixture.destination)
                return nil
            } catch {
                return error
            }
        }
        await fulfillment(of: [opener.secondStarted], timeout: 1)

        let third = Task { () -> Error? in
            do {
                _ = try await fixture.publisher.publish(item: fixture.item, destination: fixture.destination)
                return nil
            } catch {
                return error
            }
        }

        let firstError = await first.value
        let secondError = await second.value
        let thirdError = await third.value
        XCTAssertEqual(firstError as? RecordingPublicationError, .destinationUnavailable)
        XCTAssertEqual(secondError as? RecordingPublicationError, .destinationUnavailable)
        XCTAssertEqual(thirdError as? RecordingPublicationError, .destinationUnavailable)
        XCTAssertEqual(opener.callCount, 2)
        XCTAssertTrue(fixture.sourceExists)
        XCTAssertTrue(fixture.destinationIsEmpty)

        // An unrelated destination must remain available while both workers
        // for this path are still stuck inside the filesystem.
        let independent = try PublisherFixture(destinationOpenDeadline: .milliseconds(250))
        do {
            let success = try await independent.publisher.publish(item: independent.item, destination: independent.destination)
            XCTAssertEqual(success.itemID, independent.item.id)
        } catch {
            XCTFail("An unrelated destination was blocked: \(error)")
        }

        opener.release()
        opener.release()
        await fulfillment(of: [opener.returned], timeout: 1)
        XCTAssertEqual(opener.callCount, 2)
        XCTAssertTrue(fixture.destinationIsEmpty)
    }

    func testSecondPublishedValidationSucceedsWhileFirstWorkerRemainsBlocked() async throws {
        let opener = FirstOpenBlocksThenSucceedsOpener()
        let fixture = try PublisherFixture()
        let published = try await fixture.publisher.publish(item: fixture.item, destination: fixture.destination)
        let validator = RecordingSessionPublisher(
            pendingStore: fixture.store,
            mediaValidator: { descriptor, _ in !readDescriptor(descriptor).isEmpty },
            destinationOpenDeadline: .milliseconds(50),
            destinationOpener: opener.open
        )
        var publishedItem = fixture.item
        publishedItem.state = .published
        publishedItem.publishedFolderName = published.folderURL.lastPathComponent
        publishedItem.publishedRecordingName = published.recordingURL.lastPathComponent
        publishedItem.publishedSourceDevice = published.sourceDevice
        publishedItem.publishedSourceInode = published.sourceInode
        publishedItem.publishedSourceRootDevice = published.sourceRootDevice
        publishedItem.publishedSourceRootInode = published.sourceRootInode

        let first = Task { () -> Error? in
            do {
                _ = try await validator.validatePublished(item: publishedItem, destination: fixture.destination)
                return nil
            } catch {
                return error
            }
        }
        await fulfillment(of: [opener.firstStarted], timeout: 1)

        let second = try await validator.validatePublished(item: publishedItem, destination: fixture.destination)
        let firstError = await first.value

        XCTAssertEqual(second.itemID, fixture.item.id)
        XCTAssertEqual(firstError as? RecordingPublicationError, .destinationUnavailable)
        XCTAssertGreaterThan(opener.callCount, 1)
        opener.release()
        await fulfillment(of: [opener.returned], timeout: 1)
    }

    func testTimedOutDestinationOpenClosesItsRetainedParentDescriptorExactlyOnce() async throws {
        let opener = BlockingDestinationOpener(expectedReturns: 1)
        let closer = DestinationCloseObserver()
        let fixture = try PublisherFixture(
            destinationOpenDeadline: .milliseconds(50),
            destinationOpener: opener.open,
            destinationCloser: closer.close
        )

        let task = Task { () -> Error? in
            do {
                _ = try await fixture.publisher.publish(item: fixture.item, destination: fixture.destination)
                return nil
            } catch {
                return error
            }
        }
        await fulfillment(of: [opener.firstStarted], timeout: 1)
        let error = await task.value

        XCTAssertEqual(error as? RecordingPublicationError, .destinationUnavailable)
        XCTAssertEqual(closer.closeCount, 1)
        opener.release()
        await fulfillment(of: [opener.returned], timeout: 1)
    }

    func testTimedOutDestinationOpenClosesLateReturnedDescriptorWithoutWriting() async throws {
        let opener = LateDescriptorOpener()
        let closer = DestinationCloseObserver()
        let fixture = try PublisherFixture(
            destinationOpenDeadline: .milliseconds(50),
            destinationOpener: opener.open,
            destinationCloser: closer.close
        )

        let task = Task { () -> Error? in
            do {
                _ = try await fixture.publisher.publish(item: fixture.item, destination: fixture.destination)
                return nil
            } catch {
                return error
            }
        }
        await fulfillment(of: [opener.started], timeout: 1)
        let error = await task.value

        XCTAssertEqual(error as? RecordingPublicationError, .destinationUnavailable)
        XCTAssertEqual(closer.closeCount, 1, "The retained parent closes independently")
        XCTAssertTrue(fixture.destinationIsEmpty)

        opener.release()
        await fulfillment(of: [opener.returned], timeout: 1)
        let descriptor = try XCTUnwrap(opener.returnedDescriptor)
        XCTAssertGreaterThanOrEqual(descriptor, 0, "The late opener must return a real descriptor")
        for _ in 0..<100 where fcntl(descriptor, F_GETFD) >= 0 {
            try await Task.sleep(for: .milliseconds(2))
        }
        XCTAssertEqual(fcntl(descriptor, F_GETFD), -1)
        XCTAssertEqual(errno, EBADF, "The late positive descriptor must be closed by the timed-out request")
        XCTAssertTrue(fixture.destinationIsEmpty)
    }
}

private final class PublisherFixture {
    let temporaryRoot: URL
    let pendingRoot: URL
    let sourceFolder: URL
    let destinationURL: URL
    let outsideFile: URL
    let store: RecordingPendingStore
    let item: RecordingPublicationItem
    let destination: RecordingDestinationAccess
    let publisher: RecordingSessionPublisher

    init(
        media: Data = Data("media".utf8),
        admit: Bool = true,
        mediaValidator: @escaping RecordingSessionPublisher.MediaValidator = { descriptor, _ in
            !readDescriptor(descriptor).isEmpty
        },
        hooks: RecordingSessionPublisher.Hooks = .init(),
        markerWriter: @escaping RecordingSessionPublisher.WriteOperation = { descriptor, bytes, count in
            Darwin.write(descriptor, bytes, count)
        },
        destinationOpenDeadline: Duration = .seconds(2),
        destinationOpener: @escaping RecordingSessionPublisher.DestinationOpener = { parent, name, flags in
            openat(parent, name, flags)
        },
        destinationCloser: @escaping RecordingSessionPublisher.DestinationCloser = { Darwin.close($0) }
    ) throws {
        temporaryRoot = try realDirectoryURL(FileManager.default.temporaryDirectory)
            .appendingPathComponent("publisher-\(UUID().uuidString)", isDirectory: true)
        pendingRoot = temporaryRoot.appendingPathComponent("pending", isDirectory: true)
        destinationURL = temporaryRoot.appendingPathComponent("destination", isDirectory: true)
        outsideFile = temporaryRoot.appendingPathComponent("outside.txt")
        try FileManager.default.createDirectory(at: destinationURL, withIntermediateDirectories: true)
        try Data("outside".utf8).write(to: outsideFile)
        store = RecordingPendingStore(root: pendingRoot)
        try store.prepareRoot()
        sourceFolder = pendingRoot.appendingPathComponent("meeting", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceFolder, withIntermediateDirectories: false)
        try media.write(to: sourceFolder.appendingPathComponent("recording.m4a"))
        let retained = admit ? try store.openSession(for: "meeting") : nil
        item = RecordingPublicationItem(id: UUID(), sessionDirectoryName: "meeting", destinationIdentity: .init(id: UUID()), workspaceFenceRevision: 1, recordingSource: .manual, health: .init(), metadataWarning: nil, sourceIdentity: retained?.identity, sourceRootIdentity: retained?.rootIdentity, createdAt: Date(), lastAttemptAt: nil, attemptCount: 0, state: .pending, failureCategory: nil)
        destination = RecordingDestinationAccess(url: destinationURL, close: {})
        publisher = RecordingSessionPublisher(
            pendingStore: store,
            mediaValidator: mediaValidator,
            hooks: hooks,
            writeOperation: markerWriter,
            destinationOpenDeadline: destinationOpenDeadline,
            destinationOpener: destinationOpener,
            destinationCloser: destinationCloser
        )
    }

    deinit { try? FileManager.default.removeItem(at: temporaryRoot) }

    var recording: URL { sourceFolder.appendingPathComponent("recording.m4a") }
    var sourceExists: Bool { FileManager.default.fileExists(atPath: sourceFolder.path) }
    var stagingURL: URL { destinationURL.appendingPathComponent(".\(item.id.uuidString).lmr-publishing", isDirectory: true) }
    var stagingExists: Bool { FileManager.default.fileExists(atPath: stagingURL.path) }
    var destinationIsEmpty: Bool { (try? FileManager.default.contentsOfDirectory(atPath: destinationURL.path).isEmpty) == true }
    var publishedFolders: [URL] {
        (try? FileManager.default.contentsOfDirectory(at: destinationURL, includingPropertiesForKeys: nil).filter { !$0.lastPathComponent.hasPrefix(".") }) ?? []
    }
}

private final class BlockingDestinationOpener: @unchecked Sendable {
    let firstStarted = XCTestExpectation(description: "first destination open started")
    let secondStarted = XCTestExpectation(description: "second destination open started")
    let returned: XCTestExpectation
    private let lock = NSLock()
    private let releaseSignal = DispatchSemaphore(value: 0)
    private var calls = 0

    init(expectedReturns: Int = 2) {
        returned = XCTestExpectation(description: "blocked destination opens returned")
        returned.expectedFulfillmentCount = expectedReturns
    }

    var callCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }

    func open(parent: Int32, name: String, flags: Int32) -> Int32 {
        defer { returned.fulfill() }
        lock.lock()
        calls += 1
        let call = calls
        lock.unlock()
        if call == 1 { firstStarted.fulfill() }
        if call == 2 { secondStarted.fulfill() }
        releaseSignal.wait()
        return openat(parent, name, flags)
    }

    func release() { releaseSignal.signal() }
}

private final class FirstOpenBlocksThenSucceedsOpener: @unchecked Sendable {
    let firstStarted = XCTestExpectation(description: "first destination open started")
    let returned = XCTestExpectation(description: "first blocked destination open returned")
    private let lock = NSLock()
    private let releaseSignal = DispatchSemaphore(value: 0)
    private var calls = 0

    var callCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }

    func open(parent: Int32, name: String, flags: Int32) -> Int32 {
        lock.lock()
        calls += 1
        let isFirst = calls == 1
        lock.unlock()
        if isFirst {
            defer { returned.fulfill() }
            firstStarted.fulfill()
            releaseSignal.wait()
        }
        return openat(parent, name, flags)
    }

    func release() { releaseSignal.signal() }
}

private final class LateDescriptorOpener: @unchecked Sendable {
    let started = XCTestExpectation(description: "late descriptor opener started")
    let returned = XCTestExpectation(description: "late descriptor opener returned")
    private let lock = NSLock()
    private let releaseSignal = DispatchSemaphore(value: 0)
    private var descriptor: Int32?

    var returnedDescriptor: Int32? {
        lock.lock()
        defer { lock.unlock() }
        return descriptor
    }

    func open(parent: Int32, name: String, flags: Int32) -> Int32 {
        defer { returned.fulfill() }
        started.fulfill()
        releaseSignal.wait()
        let opened = openat(parent, name, flags)
        lock.lock()
        descriptor = opened
        lock.unlock()
        return opened
    }

    func release() { releaseSignal.signal() }
}

private final class DestinationCloseObserver: @unchecked Sendable {
    private let lock = NSLock()
    private var closes = 0

    var closeCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return closes
    }

    func close(_ descriptor: Int32) -> Int32 {
        lock.lock()
        closes += 1
        lock.unlock()
        return Darwin.close(descriptor)
    }
}

private func realDirectoryURL(_ url: URL) throws -> URL {
    var resolved = [CChar](repeating: 0, count: Int(PATH_MAX))
    let succeeded = url.path.withCString { realpath($0, &resolved) != nil }
    guard succeeded else { throw CocoaError(.fileReadNoSuchFile) }
    return URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
}

private func readDescriptor(_ descriptor: Int32) -> Data {
    let copy = dup(descriptor)
    guard copy >= 0 else { return Data() }
    defer { Darwin.close(copy) }
    guard lseek(copy, 0, SEEK_SET) >= 0 else { return Data() }
    var result = Data()
    var buffer = [UInt8](repeating: 0, count: 1024)
    while true {
        let count = Darwin.read(copy, &buffer, buffer.count)
        guard count > 0 else { return result }
        result.append(buffer, count: count)
    }
}

private func XCTAssertThrowsErrorAsync<T>(
    _ expression: @autoclosure () async throws -> T,
    file: StaticString = #filePath,
    line: UInt = #line,
    _ handler: (Error) -> Void
) async {
    do {
        _ = try await expression()
        XCTFail("Expected an error", file: file, line: line)
    } catch {
        handler(error)
    }
}
