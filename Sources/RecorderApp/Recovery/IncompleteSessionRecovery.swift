import AudioToolbox
import AVFoundation
import Darwin
import Foundation

struct IncompleteSessionRecovery {
    typealias MetadataSaver = (RecordingSessionMetadata, URL) throws -> Void
    typealias BeforeNoReplaceRename = (URL, URL) throws -> Void
    typealias DescriptorBackupValidator = (Int32) -> Bool

    private let fileManager: FileManager
    private let metadataSaver: MetadataSaver
    private let beforeNoReplaceRename: BeforeNoReplaceRename?
    private let descriptorBackupValidator: DescriptorBackupValidator

    init(
        fileManager: FileManager = .default,
        metadataSaver: @escaping MetadataSaver = RecordingSessionMetadataStore.save,
        beforeNoReplaceRename: BeforeNoReplaceRename? = nil,
        descriptorBackupValidator: @escaping DescriptorBackupValidator = Self.liveDescriptorBackupValidator
    ) {
        self.fileManager = fileManager
        self.metadataSaver = metadataSaver
        self.beforeNoReplaceRename = beforeNoReplaceRename
        self.descriptorBackupValidator = descriptorBackupValidator
    }

    func recover(in baseFolder: URL) {
        guard let folders = try? fileManager.contentsOfDirectory(
            at: baseFolder,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        for folder in folders where RecordingSessionStore.isSupportedSessionFolder(folder) {
            recoverSession(in: folder)
        }
    }

    /// Pending-session recovery deliberately operates on the retained descriptor.
    /// It does not use `displayURL`, which may have been replaced after admission.
    private static let safetyFormats = ["caf", "m4a"]

    @discardableResult
    func recover(in session: RecordingPendingSession) -> Bool {
        guard promoteSafetyAudio(in: session) else { return false }
        let store = RecordingPendingStore(root: session.displayURL.deletingLastPathComponent())
        try? store.markAudioRecovered(in: session)
        return true
    }

    // A durable capture journal also covers termination between the exclusive rename
    // and the metadata commit, or just after successful MP4 finalization.
    func recoverJournaledCapture(in session: RecordingPendingSession, store: RecordingPendingStore,
                                 source: RecordingSource) throws {
        _ = promoteSafetyAudio(in: session)
        let directory = session.fileDescriptor
        if !regularFile(named: "recording.mp4", in: directory),
           Self.safetyFormats.contains(where: { regularFile(named: "recording.\($0)", in: directory) }) {
            try store.markAudioRecovered(in: session, source: source)
        } else if regularFile(named: "recording.mp4", in: directory) {
            try store.updateRecordingSourceMetadata(source, in: session)
        }
    }

    private func promoteSafetyAudio(in session: RecordingPendingSession) -> Bool {
        guard !hasAnyFinal(in: session.fileDescriptor) else { return false }
        return Self.safetyFormats.contains { promoteBackup(in: session, extension: $0) }
    }

    private func promoteBackup(in session: RecordingPendingSession, extension ext: String) -> Bool {
        let directory = session.fileDescriptor
        let backupName = "recording.audio-backup.\(ext)"
        let finalName = "recording.\(ext)"
        let descriptor = openat(directory, backupName, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { return false }
        defer { Darwin.close(descriptor) }
        var opened = stat()
        guard fstat(descriptor, &opened) == 0, (opened.st_mode & S_IFMT) == S_IFREG,
              descriptorBackupValidator(descriptor) else { return false }
        var current = stat()
        guard fstatat(directory, backupName, &current, AT_SYMLINK_NOFOLLOW) == 0,
              sameIdentity(opened, current), !hasAnyFinal(in: directory) else { return false }
        return renameatx_np(directory, backupName, directory, finalName, UInt32(RENAME_EXCL)) == 0
    }

    private func recoverSession(in folder: URL) {
        guard RecordingSessionStore.recordingURL(in: folder) == nil else { return }
        for ext in Self.safetyFormats {
            let backup = folder.appendingPathComponent("recording.audio-backup.\(ext)")
            let final = folder.appendingPathComponent("recording.\(ext)")
            guard isValidBackup(backup), promoteNoReplace(backup, to: final) else { continue }
            var metadata = RecordingSessionMetadataStore.load(in: folder)
            metadata.recoveryState = .recoveredAfterInterruption
            try? metadataSaver(metadata, folder)
            return
        }
    }

    private func isValidBackup(_ url: URL) -> Bool {
        guard RecordingSessionStore.isRegularFile(url),
              let file = try? AVAudioFile(forReading: url),
              file.length > 0,
              file.processingFormat.sampleRate.isFinite,
              file.processingFormat.sampleRate > 0,
              file.processingFormat.channelCount >= 1 else {
            return false
        }
        return true
    }

    private func promoteNoReplace(_ source: URL, to destination: URL) -> Bool {
        guard RecordingSessionStore.isRegularFile(source),
              source.deletingLastPathComponent().standardizedFileURL == destination.deletingLastPathComponent().standardizedFileURL else {
            return false
        }
        var destinationAttributes = stat()
        if destination.path.withCString({ lstat($0, &destinationAttributes) }) == 0 {
            return false
        }
        guard errno == ENOENT else { return false }

        do {
            try beforeNoReplaceRename?(source, destination)
        } catch {
            return false
        }

        let result = source.path.withCString { sourcePath in
            destination.path.withCString { destinationPath in
                renameatx_np(AT_FDCWD, sourcePath, AT_FDCWD, destinationPath, UInt32(RENAME_EXCL))
            }
        }
        return result == 0
    }

    private func regularFile(named name: String, in directory: Int32) -> Bool {
        var attributes = stat()
        return fstatat(directory, name, &attributes, AT_SYMLINK_NOFOLLOW) == 0 && (attributes.st_mode & S_IFMT) == S_IFREG
    }

    private func hasAnyFinal(in directory: Int32) -> Bool {
        (["recording.mp4", "recording.m4a"] + ManualTranscriptionImporter.supportedExtensions.sorted().filter { $0 != "m4a" }.map { "recording.\($0)" })
            .contains { regularFile(named: $0, in: directory) }
    }

    private static func liveDescriptorBackupValidator(_ descriptor: Int32) -> Bool {
        // AudioFile probes bytes from the already admitted inode, including
        // legacy M4A and unfinalized, packet-aligned CAF. No path is reopened.
        var fd = descriptor
        return withUnsafeMutablePointer(to: &fd) { context in
            var file: AudioFileID?
            let status = AudioFileOpenWithCallbacks(context, { context, offset, count, buffer, actual in
                let descriptor = context.assumingMemoryBound(to: Int32.self).pointee
                var n: Int
                repeat { n = pread(descriptor, buffer, Int(count), offset) } while n < 0 && errno == EINTR
                guard n >= 0 else { return kAudioFileUnspecifiedError }
                actual.pointee = UInt32(n)
                return noErr
            }, nil, { context in
                var st = stat()
                return fstat(context.assumingMemoryBound(to: Int32.self).pointee, &st) == 0 ? st.st_size : 0
            }, nil, 0, &file)
            guard status == noErr, let file else { return false }
            defer { AudioFileClose(file) }
            var packets: UInt64 = 0
            var size = UInt32(MemoryLayout.size(ofValue: packets))
            guard AudioFileGetProperty(file, kAudioFilePropertyAudioDataPacketCount, &size, &packets) == noErr,
                  packets > 0 else { return false }
            var format = AudioStreamBasicDescription()
            size = UInt32(MemoryLayout.size(ofValue: format))
            return AudioFileGetProperty(file, kAudioFilePropertyDataFormat, &size, &format) == noErr
                && format.mSampleRate.isFinite && format.mSampleRate > 0 && format.mChannelsPerFrame > 0
        }
    }

    private func sameIdentity(_ lhs: stat, _ rhs: stat) -> Bool {
        (lhs.st_mode & S_IFMT) == (rhs.st_mode & S_IFMT)
            && lhs.st_dev == rhs.st_dev
            && lhs.st_ino == rhs.st_ino
            && lhs.st_size == rhs.st_size
    }
}
