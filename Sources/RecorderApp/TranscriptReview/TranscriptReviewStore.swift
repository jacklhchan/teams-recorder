import Darwin
import Foundation

/// Sidecars contain meeting content, never provider credentials. Each file is
/// owner-only, bounded, and atomically replaced relative to a non-symlink folder.
enum TranscriptReviewStore {
    static let draftName = "transcript-review-draft.json"
    static let maximumBytes = 16 * 1_024 * 1_024

    static func load(in folder: URL) throws -> TranscriptReviewDocument? {
        let descriptor = try openFolder(folder)
        defer { close(descriptor) }
        let file = openat(descriptor, draftName, O_RDONLY | O_NOFOLLOW)
        if file < 0, errno == ENOENT { return nil }
        guard file >= 0 else { throw TranscriptReviewError.unsafeArtifact }
        defer { close(file) }
        var status = stat()
        guard fstat(file, &status) == 0, status.st_mode & S_IFMT == S_IFREG,
              status.st_nlink == 1, status.st_size >= 0, status.st_size <= maximumBytes else {
            throw TranscriptReviewError.unsafeArtifact
        }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: false)
        let data = try handle.read(upToCount: maximumBytes + 1) ?? Data()
        guard data.count <= maximumBytes else { throw TranscriptReviewError.tooLarge }
        return try JSONDecoder().decode(TranscriptReviewDocument.self, from: data)
    }

    static func save(_ document: TranscriptReviewDocument, in folder: URL) throws {
        try write(JSONEncoder().encode(document), name: draftName, in: folder)
    }

    /// The Library calls this while holding its shared RecordingSessionMutationGate.
    /// History is durable before canonical replacement; a failed save leaves a
    /// clearly marked prepared record, not a falsely published revision.
    static func commit(_ commit: TranscriptReviewCommit, in folder: URL) throws {
        let current = try SecureTranscriptDocumentReader().readCanonical(in: folder, allowLegacy: true)
        guard current.revision == commit.baseRevision else { throw TranscriptReviewError.stale }
        guard commit.original.utf8.count <= SecureTranscriptDocumentReader.maximumBytes,
              commit.revised.utf8.count <= SecureTranscriptDocumentReader.maximumBytes,
              !commit.revised.isEmpty else { throw TranscriptReviewError.tooLarge }
        let name = "transcript-review-revision-\(commit.id.uuidString).json"
        try write(JSONEncoder().encode(History(state: "prepared", revision: commit)), name: name, in: folder)
        try TranscriptDocumentStore.save(commit.revised, in: folder)
        // A prepared history record remains sufficient for recovery if finalizing
        // this auxiliary status fails after the canonical file was committed.
        try? write(JSONEncoder().encode(History(state: "published", revision: commit)), name: name, in: folder)
    }

    private struct History: Codable { let state: String; let revision: TranscriptReviewCommit }

    private static func openFolder(_ folder: URL) throws -> Int32 {
        guard folder.standardizedFileURL == folder.resolvingSymlinksInPath().standardizedFileURL else {
            throw TranscriptReviewError.unsafeArtifact
        }
        let value = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard value >= 0 else { throw TranscriptReviewError.unsafeArtifact }
        return value
    }

    private static func write(_ data: Data, name: String, in folder: URL) throws {
        guard data.count <= maximumBytes, !name.contains("/") else { throw TranscriptReviewError.tooLarge }
        let directory = try openFolder(folder)
        defer { close(directory) }
        var existing = stat()
        if fstatat(directory, name, &existing, AT_SYMLINK_NOFOLLOW) == 0 {
            guard existing.st_mode & S_IFMT == S_IFREG, existing.st_nlink == 1 else {
                throw TranscriptReviewError.unsafeArtifact
            }
        } else if errno != ENOENT { throw TranscriptReviewError.unsafeArtifact }
        let temporary = ".review-\(UUID().uuidString).tmp"
        let file = openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(0o600))
        guard file >= 0 else { throw TranscriptReviewError.unsafeArtifact }
        defer { close(file); unlinkat(directory, temporary, 0) }
        try data.withUnsafeBytes { buffer in
            var written = 0
            while written < buffer.count {
                let count = Darwin.write(file, buffer.baseAddress!.advanced(by: written), buffer.count - written)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw TranscriptReviewError.unsafeArtifact }
                written += count
            }
        }
        guard fsync(file) == 0, renameat(directory, temporary, directory, name) == 0 else {
            throw TranscriptReviewError.unsafeArtifact
        }
    }
}
