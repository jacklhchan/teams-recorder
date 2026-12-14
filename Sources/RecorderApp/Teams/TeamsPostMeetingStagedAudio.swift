import CryptoKit
import Darwin
import Foundation

struct PostMeetingAudioRevision: Codable, Equatable, Sendable {
    let size: Int64
    let modifiedSeconds: Int
    let modifiedNanoseconds: Int
    let changedSeconds: Int
    let changedNanoseconds: Int

    func sameSizeAndModification(as other: Self) -> Bool {
        size == other.size && modifiedSeconds == other.modifiedSeconds && modifiedNanoseconds == other.modifiedNanoseconds
    }

    init(_ info: stat) {
        size = info.st_size
        modifiedSeconds = info.st_mtimespec.tv_sec
        modifiedNanoseconds = info.st_mtimespec.tv_nsec
        changedSeconds = info.st_ctimespec.tv_sec
        changedNanoseconds = info.st_ctimespec.tv_nsec
    }
}

private enum StagingError: LocalizedError {
    case sourceChanged, copyFailed

    var errorDescription: String? {
        switch self {
        case .sourceChanged: "The original Teams recording changed or is unavailable."
        case .copyFailed: "The recording could not be prepared for transcription."
        }
    }
}

/// Retain this object until the transcription preparer has finished reading its URL.
final class TeamsPostMeetingStagedAudio: @unchecked Sendable {
    let url: URL
    private let parent: Int32
    fileprivate let directory: Int32
    private let directoryName: String
    private let lock = NSLock()
    private var cleaned = false

    fileprivate init(under root: URL, fileExtension: String) throws {
        let parent = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parent >= 0 else { throw StagingError.copyFailed }
        let directoryName = "lmr-teams-audio-" + UUID().uuidString
        guard mkdirat(parent, directoryName, 0o700) == 0 else {
            close(parent)
            throw StagingError.copyFailed
        }
        let directory = openat(parent, directoryName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else {
            _ = unlinkat(parent, directoryName, AT_REMOVEDIR)
            close(parent)
            throw StagingError.copyFailed
        }
        self.parent = parent
        self.directory = directory
        self.directoryName = directoryName
        let name = fileExtension.isEmpty ? "recording" : "recording." + fileExtension
        url = root.appendingPathComponent(directoryName, isDirectory: true).appendingPathComponent(name)
    }

    func cleanup() {
        lock.withLock {
            guard !cleaned else { return }
            cleaned = true
            _ = unlinkat(directory, url.lastPathComponent, 0)
            var opened = stat(), linked = stat()
            if fstat(directory, &opened) == 0,
               fstatat(parent, directoryName, &linked, AT_SYMLINK_NOFOLLOW) == 0,
               opened.st_dev == linked.st_dev, opened.st_ino == linked.st_ino {
                _ = unlinkat(parent, directoryName, AT_REMOVEDIR)
            }
            close(directory)
            close(parent)
        }
    }

    deinit { cleanup() }
}

extension TeamsPostMeetingQueue {
    nonisolated static func stageAudio(for job: TeamsPostMeetingJob, in workspace: URL) throws -> TeamsPostMeetingStagedAudio {
        try stageAudio(for: job, in: workspace, temporaryRoot: FileManager.default.temporaryDirectory) {
            try Task.checkCancellation()
        }
    }

    nonisolated static func stageAudio(
        for job: TeamsPostMeetingJob, in workspace: URL, temporaryRoot: URL, checkCancellation: () throws -> Void
    ) throws -> TeamsPostMeetingStagedAudio {
        try checkCancellation()
        let root = workspace.resolvingSymlinksInPath().standardizedFileURL
        guard root.path == job.workspaceURL.path,
              job.folderURL.deletingLastPathComponent().path == root.path,
              job.recordingURL.deletingLastPathComponent().path == job.folderURL.path,
              let revision = job.recordingRevision, revision.size > 0 else { throw StagingError.sourceChanged }
        let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        let workspaceFD = open(root.path, directoryFlags)
        guard workspaceFD >= 0 else { throw StagingError.sourceChanged }
        defer { close(workspaceFD) }
        let folderName = job.folderURL.lastPathComponent, mediaName = job.recordingURL.lastPathComponent
        let folderFD = openat(workspaceFD, folderName, directoryFlags)
        guard folderFD >= 0 else { throw StagingError.sourceChanged }
        defer { close(folderFD) }
        let audio = openat(folderFD, mediaName, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard audio >= 0 else { throw StagingError.sourceChanged }
        defer { close(audio) }

        var rootInfo = stat(), folderInfo = stat(), audioInfo = stat()
        guard fstat(workspaceFD, &rootInfo) == 0, PostMeetingFileIdentity(rootInfo, kind: S_IFDIR) == job.workspaceIdentity,
              fstat(folderFD, &folderInfo) == 0, PostMeetingFileIdentity(folderInfo, kind: S_IFDIR) == job.folderIdentity,
              fstat(audio, &audioInfo) == 0, PostMeetingFileIdentity(audioInfo, kind: S_IFREG) == job.recordingIdentity,
              PostMeetingAudioRevision(audioInfo).sameSizeAndModification(as: revision) else { throw StagingError.sourceChanged }
        let current = PostMeetingAudioRevision(audioInfo)
        guard current == revision || job.verifiedMediaSHA != nil else { throw StagingError.sourceChanged }

        let staged = try TeamsPostMeetingStagedAudio(under: temporaryRoot, fileExtension: job.recordingURL.pathExtension)
        do {
            let output = openat(staged.directory, staged.url.lastPathComponent,
                                O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard output >= 0 else { throw StagingError.copyFailed }
            let count: Int64
            do {
                count = try copyAudio(from: audio, to: output, size: revision.size, expectedSHA: job.verifiedMediaSHA, checkCancellation: checkCancellation)
            } catch {
                close(output)
                throw error
            }
            guard close(output) == 0 else { throw StagingError.copyFailed }
            try checkCancellation()
            guard count == revision.size,
                  fstat(audio, &audioInfo) == 0, PostMeetingAudioRevision(audioInfo) == current,
                  lstat(root.path, &rootInfo) == 0, PostMeetingFileIdentity(rootInfo, kind: S_IFDIR) == job.workspaceIdentity,
                  fstatat(workspaceFD, folderName, &folderInfo, AT_SYMLINK_NOFOLLOW) == 0,
                  PostMeetingFileIdentity(folderInfo, kind: S_IFDIR) == job.folderIdentity,
                  fstatat(folderFD, mediaName, &audioInfo, AT_SYMLINK_NOFOLLOW) == 0,
                  PostMeetingFileIdentity(audioInfo, kind: S_IFREG) == job.recordingIdentity,
                  PostMeetingAudioRevision(audioInfo) == current else { throw StagingError.sourceChanged }
            return staged
        } catch {
            staged.cleanup()
            throw error
        }
    }

    private nonisolated static func copyAudio(
        from input: Int32, to output: Int32, size: Int64, expectedSHA: String?, checkCancellation: () throws -> Void
    ) throws -> Int64 {
        var buffer = [UInt8](repeating: 0, count: 128 * 1024)
        var digest = SHA256()
        var total: Int64 = 0
        while total < size {
            try checkCancellation()
            let capacity = Int(min(Int64(buffer.count), size - total))
            let count = Darwin.read(input, &buffer, capacity)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { throw StagingError.sourceChanged }
            if expectedSHA != nil { digest.update(data: buffer.prefix(count)) }
            try buffer.withUnsafeBytes { bytes in
                var offset = 0
                while offset < count {
                    let written = Darwin.write(output, bytes.baseAddress!.advanced(by: offset), count - offset)
                    if written < 0 && errno == EINTR { continue }
                    guard written > 0 else { throw StagingError.copyFailed }
                    offset += written
                }
            }
            total += Int64(count)
        }
        if let expectedSHA, digest.finalize().map({ String(format: "%02x", $0) }).joined() != expectedSHA {
            throw StagingError.sourceChanged
        }
        return total
    }
}
