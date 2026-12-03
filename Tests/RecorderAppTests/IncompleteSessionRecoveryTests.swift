@preconcurrency import AVFoundation
import Foundation
import XCTest
@testable import RecorderApp

final class IncompleteSessionRecoveryTests: XCTestCase {
    func testDescriptorRecoveryRejectsBackupReplacedAfterValidation() throws {
        let root = try makeRoot()
        let folder = try makeFolder(in: root, name: "meeting-replaced-backup")
        let backupName = "recording.audio-backup.m4a"
        try Data("original backup".utf8).write(to: folder.appendingPathComponent(backupName))
        let handle = try RecordingPendingStore(root: root).openSession(for: "meeting-replaced-backup")

        IncompleteSessionRecovery(descriptorBackupValidator: { _ in
            XCTAssertEqual(renameat(handle.fileDescriptor, backupName, handle.fileDescriptor, "old-backup.m4a"), 0)
            let replacement = openat(handle.fileDescriptor, backupName, O_WRONLY | O_CREAT | O_EXCL, 0o600)
            XCTAssertGreaterThanOrEqual(replacement, 0)
            if replacement >= 0 { Darwin.close(replacement) }
            return true
        }).recover(in: handle)

        var value = stat()
        XCTAssertNotEqual(fstatat(handle.fileDescriptor, "recording.m4a", &value, AT_SYMLINK_NOFOLLOW), 0)
        XCTAssertEqual(fstatat(handle.fileDescriptor, backupName, &value, AT_SYMLINK_NOFOLLOW), 0)
    }

    func testDescriptorRecoveryPromotesBackupWithoutReopeningDisplayURL() throws {
        let root = try makeRoot()
        let folder = try makeFolder(in: root, name: "meeting-descriptor")
        try Data("descriptor backup".utf8).write(to: folder.appendingPathComponent("recording.audio-backup.m4a"))
        let handle = try RecordingPendingStore(root: root).openSession(for: "meeting-descriptor")
        try FileManager.default.moveItem(at: folder, to: root.appendingPathComponent("retained-session", isDirectory: true))
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: root)

        IncompleteSessionRecovery(descriptorBackupValidator: { _ in true }).recover(in: handle)

        var value = stat()
        XCTAssertEqual(fstatat(handle.fileDescriptor, "recording.m4a", &value, AT_SYMLINK_NOFOLLOW), 0)
        XCTAssertEqual(value.st_mode & S_IFMT, S_IFREG)
    }
    func testPromotesValidBackupAndWritesRecoveryMetadata() throws {
        let root = try makeRoot()
        let folder = try makeFolder(in: root, name: "meeting-interrupted")
        let backup = folder.appendingPathComponent("recording.audio-backup.m4a")
        try writeValidM4A(to: backup)

        IncompleteSessionRecovery().recover(in: root)

        let final = folder.appendingPathComponent("recording.m4a")
        XCTAssertTrue(RecordingSessionStore.isRegularFile(final))
        XCTAssertFalse(FileManager.default.fileExists(atPath: backup.path))
        XCTAssertEqual(RecordingSessionMetadataStore.load(in: folder).recoveryState, .recoveredAfterInterruption)
    }

    func testInvalidBackupAndPartialAreRetained() throws {
        let root = try makeRoot()
        let folder = try makeFolder(in: root, name: "meeting-interrupted")
        let backup = folder.appendingPathComponent("recording.audio-backup.m4a")
        let partial = folder.appendingPathComponent("recording.partial.mp4")
        try Data([1, 2, 3]).write(to: backup)
        try Data([4, 5, 6]).write(to: partial)

        IncompleteSessionRecovery().recover(in: root)

        XCTAssertTrue(FileManager.default.fileExists(atPath: backup.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: partial.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("recording.m4a").path))
    }

    func testExistingFinalWinsWithoutChangingBackupOrMetadata() throws {
        let root = try makeRoot()
        let folder = try makeFolder(in: root, name: "meeting-interrupted")
        let final = folder.appendingPathComponent("recording.m4a")
        let backup = folder.appendingPathComponent("recording.audio-backup.m4a")
        let original = Data([9, 8, 7])
        try original.write(to: final)
        try writeValidM4A(to: backup)
        try RecordingSessionMetadataStore.save(.init(recoveryState: .none), in: folder)

        IncompleteSessionRecovery().recover(in: root)

        XCTAssertEqual(try Data(contentsOf: final), original)
        XCTAssertTrue(FileManager.default.fileExists(atPath: backup.path))
        XCTAssertEqual(RecordingSessionMetadataStore.load(in: folder).recoveryState, .none)
    }

    func testEveryExistingManualFinalWinsWithoutChangingBackupOrMetadata() throws {
        let root = try makeRoot()
        let extensions = ManualTranscriptionImporter.supportedExtensions.sorted()
        for (index, fileExtension) in extensions.enumerated() {
            let folder = try makeFolder(in: root, name: "manual-final-\(fileExtension)")
            let final = folder.appendingPathComponent("recording.\(fileExtension)")
            let backup = folder.appendingPathComponent("recording.audio-backup.m4a")
            let original = Data([7, 8, UInt8(index)])
            try original.write(to: final)
            try writeValidM4A(to: backup)

            IncompleteSessionRecovery().recover(in: root)

            XCTAssertEqual(try Data(contentsOf: final), original, fileExtension)
            XCTAssertTrue(FileManager.default.fileExists(atPath: backup.path), fileExtension)
            XCTAssertEqual(RecordingSessionMetadataStore.load(in: folder).recoveryState, .none, fileExtension)
        }
    }

    func testNoReplacePromotionPreservesFinalCreatedAfterValidation() throws {
        let root = try makeRoot()
        let folder = try makeFolder(in: root, name: "meeting-race")
        let backup = folder.appendingPathComponent("recording.audio-backup.m4a")
        let final = folder.appendingPathComponent("recording.m4a")
        let racedFinal = Data([6, 5, 4])
        try writeValidM4A(to: backup)

        let recovery = IncompleteSessionRecovery(beforeNoReplaceRename: { _, destination in
            try racedFinal.write(to: destination)
        })
        recovery.recover(in: root)

        XCTAssertEqual(try Data(contentsOf: final), racedFinal)
        XCTAssertTrue(FileManager.default.fileExists(atPath: backup.path))
        XCTAssertEqual(RecordingSessionMetadataStore.load(in: folder).recoveryState, .none)
    }

    func testNoReplacePromotionRejectsSymlinkDestinationWithoutFollowingIt() throws {
        let root = try makeRoot()
        let folder = try makeFolder(in: root, name: "meeting-symlink")
        let backup = folder.appendingPathComponent("recording.audio-backup.m4a")
        let target = folder.appendingPathComponent("target.m4a")
        let final = folder.appendingPathComponent("recording.m4a")
        let targetContents = Data([1, 3, 5])
        try writeValidM4A(to: backup)
        try targetContents.write(to: target)
        try FileManager.default.createSymbolicLink(at: final, withDestinationURL: target)

        IncompleteSessionRecovery().recover(in: root)

        XCTAssertTrue(try FileManager.default.destinationOfSymbolicLink(atPath: final.path).hasSuffix("target.m4a"))
        XCTAssertEqual(try Data(contentsOf: target), targetContents)
        XCTAssertTrue(FileManager.default.fileExists(atPath: backup.path))
        XCTAssertEqual(RecordingSessionMetadataStore.load(in: folder).recoveryState, .none)
    }

    func testNoReplacePromotionRejectsDirectoryDestination() throws {
        let root = try makeRoot()
        let folder = try makeFolder(in: root, name: "meeting-directory")
        let backup = folder.appendingPathComponent("recording.audio-backup.m4a")
        let final = folder.appendingPathComponent("recording.m4a")
        try writeValidM4A(to: backup)
        try FileManager.default.createDirectory(at: final, withIntermediateDirectories: true)

        IncompleteSessionRecovery().recover(in: root)

        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: final.path, isDirectory: &isDirectory))
        XCTAssertTrue(isDirectory.boolValue)
        XCTAssertTrue(FileManager.default.fileExists(atPath: backup.path))
        XCTAssertEqual(RecordingSessionMetadataStore.load(in: folder).recoveryState, .none)
    }

    func testMetadataFailureKeepsPromotedFinalAndSecondLaunchIsIdempotent() throws {
        let root = try makeRoot()
        let folder = try makeFolder(in: root, name: "meeting-interrupted")
        let backup = folder.appendingPathComponent("recording.audio-backup.m4a")
        try writeValidM4A(to: backup)
        let recovery = IncompleteSessionRecovery(metadataSaver: { _, _ in throw TestError.metadata })

        recovery.recover(in: root)
        let final = folder.appendingPathComponent("recording.m4a")
        let firstContents = try Data(contentsOf: final)
        recovery.recover(in: root)

        XCTAssertEqual(try Data(contentsOf: final), firstContents)
        XCTAssertFalse(FileManager.default.fileExists(atPath: backup.path))
    }

    func testOnlySupportedSessionFoldersAreScanned() throws {
        let root = try makeRoot()
        let folder = try makeFolder(in: root, name: "other-interrupted")
        try writeValidM4A(to: folder.appendingPathComponent("recording.audio-backup.m4a"))

        IncompleteSessionRecovery().recover(in: root)

        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("recording.audio-backup.m4a").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("recording.m4a").path))
    }

    // Child XCTest writes synthetic stereo samples and exits by signal. This exercises
    // a real encoder teardown boundary without touching the running Recorder.
    func testInterruptedSafetyRecordingRecoversPlayableSamplesExactlyOnce() async throws {
        let env = ProcessInfo.processInfo.environment
        if let path = env["RECORDER_CRASH_FIXTURE_FOLDER"], let count = Int(env["RECORDER_CRASH_BLOCKS"] ?? "") {
            let output = RecordingOutputURLs(folder: URL(fileURLWithPath: path))
            let store = RecordingPendingStore(root: URL(fileURLWithPath: path).deletingLastPathComponent())
            let handle = try store.openSession(for: URL(fileURLWithPath: path).lastPathComponent)
            guard flock(handle.fileDescriptor, LOCK_EX | LOCK_NB) == 0 else { throw TestError.metadata }
            let writer = try AACMixedAudioWriter.safetyWriter(url: output.audioBackup)
            let block = MixedAudioBlock(startFrame: 0, left: Array(repeating: 0.35, count: 960),
                                        right: Array(repeating: -0.35, count: 960))
            for _ in 0..<count { try writer.write(block) }
            if env["RECORDER_CRASH_AFTER_CLOSE"] == "1" { try writer.close() }
            Darwin.kill(getpid(), SIGKILL)
            return
        }
        let root = try makeRoot()
        for (count, closing) in [(10, false), (100, false), (500, true)] {
            let folder = try makeFolder(in: root, name: "meeting-crash-\(count)")
            let store = RecordingPendingStore(root: root)
            let handle = try store.openSession(for: folder.lastPathComponent)
            let manifest = RecordingPublicationManifestStore(manifestURL: store.manifestURL)
            let destination = try makeRoot()
            let identity = RecordingDestinationIdentity(id: UUID())
            let journal = RecordingPublicationItem(id: UUID(), sessionDirectoryName: folder.lastPathComponent,
                destinationIdentity: identity, workspaceFenceRevision: 0, recordingSource: .teamsAutomatic,
                health: RecordingHealthReport(), metadataWarning: nil, sourceIdentity: handle.identity, sourceRootIdentity: handle.rootIdentity,
                createdAt: Date(), attemptCount: 0, state: .needsAttention, failureCategory: RecordingPublicationItem.activeCaptureCategory)
            try manifest.save([journal])
            let child = Process()
            child.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            child.arguments = ["xctest", "-XCTest", "RecorderAppTests.IncompleteSessionRecoveryTests/testInterruptedSafetyRecordingRecoversPlayableSamplesExactlyOnce", Bundle(for: Self.self).bundlePath]
            child.environment = env.merging(["RECORDER_CRASH_FIXTURE_FOLDER":folder.path,
                                              "RECORDER_CRASH_BLOCKS":String(count),
                                              "RECORDER_CRASH_AFTER_CLOSE":closing ? "1":"0"]) { _, new in new }
            try child.run()
            child.waitUntilExit()
            XCTAssertEqual(child.terminationReason, .uncaughtSignal)
            XCTAssertEqual(child.terminationStatus, SIGKILL)
            let recovered = try XCTUnwrap(manifest.loadOrRebuild(from: store).first(where: { $0.id == journal.id }))
            XCTAssertEqual(recovered.state, .pending)
            XCTAssertEqual(recovered.destinationIdentity, identity)
            let publisher = RecordingSessionPublisher(pendingStore: store)
            let access = RecordingDestinationAccess(url: destination, close: {})
            let published = try await publisher.publish(item: recovered, destination: access)
            let final = published.recordingURL
            XCTAssertEqual(final.lastPathComponent, "recording.caf")
            XCTAssertEqual(published.folderURL.deletingLastPathComponent().standardizedFileURL, destination.standardizedFileURL)
            let file = try AVAudioFile(forReading: final)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 960))
            let expected = count * 960
            var decoded = 0
            var matchingStereoFrames = 0
            while decoded < Int(file.length) {
                try file.read(into: buffer, frameCount: AVAudioFrameCount(min(960, Int(file.length) - decoded)))
                guard buffer.frameLength > 0 else { break }
                let channels = try XCTUnwrap(buffer.floatChannelData)
                // An unclosed IMA4 stream may decode a final 64-frame padding packet.
                let sourceFrames = min(Int(buffer.frameLength), max(0, expected - decoded))
                for i in 0..<sourceFrames where channels[0][i] > 0.15 && channels[1][i] < -0.15 {
                    matchingStereoFrames += 1
                }
                decoded += Int(buffer.frameLength)
            }
            XCTAssertGreaterThanOrEqual(decoded, expected)
            XCTAssertLessThanOrEqual(decoded, expected + 64)
            XCTAssertGreaterThanOrEqual(matchingStereoFrames, expected - 64)
            print("Recovery frames written \(expected), decoded \(decoded), stereo verified \(matchingStereoFrames), closing \(closing)")
            let metadata = RecordingSessionMetadataStore.load(in: published.folderURL)
            XCTAssertEqual(metadata.recoveryState, .recoveredAfterInterruption)
            XCTAssertEqual(metadata.source, .teamsAutomatic)
            let first = try Data(contentsOf: final)
            let replay = try await publisher.publish(item: recovered, destination: access)
            XCTAssertEqual(replay.recordingURL, final)
            XCTAssertEqual(try Data(contentsOf: replay.recordingURL), first)
        }
    }

    private func makeRoot() throws -> URL {
        // The publisher rejects symlink ancestors, including macOS's /var alias.
        var resolved = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard realpath(NSTemporaryDirectory(), &resolved) != nil else { throw CocoaError(.fileReadNoSuchFile) }
        let root = URL(fileURLWithPath: String(cString: resolved), isDirectory: true).appendingPathComponent("recovery-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func makeFolder(in root: URL, name: String) throws -> URL {
        let folder = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func writeValidM4A(to url: URL) throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2
        ])
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480))
        buffer.frameLength = 480
        try file.write(from: buffer)
    }

    private enum TestError: Error { case metadata }
}
