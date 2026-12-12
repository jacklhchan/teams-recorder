import AVFoundation
import Darwin
import Foundation

struct RecordingSession: Identifiable, Hashable, Sendable {
    let id: URL
    let folderURL: URL
    let recordingURL: URL
    let createdAt: Date
    let duration: TimeInterval
    let fileSize: Int64
    let metadata: RecordingSessionMetadata
    let searchDocument: RecordingLibrarySearchDocument

    init(
        id: URL,
        folderURL: URL,
        recordingURL: URL,
        createdAt: Date,
        duration: TimeInterval,
        fileSize: Int64,
        metadata: RecordingSessionMetadata,
        searchDocument: RecordingLibrarySearchDocument = .empty
    ) {
        self.id = id
        self.folderURL = folderURL
        self.recordingURL = recordingURL
        self.createdAt = createdAt
        self.duration = duration
        self.fileSize = fileSize
        self.metadata = metadata
        self.searchDocument = searchDocument
    }

    var displayName: String {
        Self.resolvedDisplayName(
            metadata: metadata,
            fallbackFolderName: folderURL.lastPathComponent
        )
    }

    /// Imported sessions have UUID-owned physical folders. Those folder names
    /// are not user-facing when legacy metadata has no source-file title.
    static func resolvedDisplayName(
        metadata: RecordingSessionMetadata,
        fallbackFolderName: String
    ) -> String {
        if let title = metadata.title {
            return title
        }
        if metadata.source == .imported {
            return "Imported recording"
        }
        return fallbackFolderName
    }

    var tags: [String] { metadata.tags }
    var isFavorite: Bool { metadata.isFavorite }
    var mediaKind: RecordingMediaKind { metadata.mediaKind }
    var screenIntervals: [RecordedScreenInterval] { metadata.screenIntervals }
    var capturedTeamsWindow: RecordedTeamsWindowIdentity? { metadata.capturedTeamsWindow }
    var recoveryState: RecordingRecoveryState { metadata.recoveryState }

    var durationText: String {
        let seconds = max(0, Int(duration.rounded()))
        return String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }

    var fileSizeText: String {
        ByteCountFormatter.string(fromByteCount: fileSize, countStyle: .file)
    }

    func withRecordingURL(_ url: URL) -> RecordingSession {
        .init(id: id, folderURL: folderURL, recordingURL: url, createdAt: createdAt,
              duration: duration, fileSize: fileSize, metadata: metadata, searchDocument: searchDocument)
    }

    func replacingSearchDocument(
        _ searchDocument: RecordingLibrarySearchDocument
    ) -> RecordingSession {
        RecordingSession(
            id: id,
            folderURL: folderURL,
            recordingURL: recordingURL,
            createdAt: createdAt,
            duration: duration,
            fileSize: fileSize,
            metadata: metadata,
            searchDocument: searchDocument
        )
    }
}

enum ManualTranscriptionImportError: LocalizedError {
    case missingSourceFile
    case unsupportedAudioFile

    var errorDescription: String? {
        switch self {
        case .missingSourceFile:
            return "Selected audio file was not found."
        case .unsupportedAudioFile:
            return "Selected file does not have a supported audio extension."
        }
    }
}

enum ManualTranscriptionImporter {
    static let supportedExtensions: Set<String> = ["m4a", "mp3", "wav", "flac", "aac", "aiff", "aif", "caf"]

    struct ImportOperations {
        let makeFolderName: (Date) -> String
        let copyItem: (URL, URL) throws -> Void
        let saveMetadata: (RecordingSessionMetadata, URL) throws -> Void

        static let live = ImportOperations(
            makeFolderName: { now in
                "manual-\(folderStamp.string(from: now))-\(UUID().uuidString)"
            },
            copyItem: { sourceURL, recordingURL in
                try FileManager.default.copyItem(at: sourceURL, to: recordingURL)
            },
            saveMetadata: { metadata, folder in
                try RecordingSessionMetadataStore.save(metadata, in: folder)
            }
        )
    }

    static func importAudioFile(_ sourceURL: URL, into baseFolder: URL, now: Date = Date()) throws -> RecordingSession {
        try importAudioFile(sourceURL, into: baseFolder, now: now, operations: .live)
    }

    static func importAudioFile(
        _ sourceURL: URL,
        into baseFolder: URL,
        now: Date,
        operations: ImportOperations
    ) throws -> RecordingSession {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: sourceURL.path) else {
            throw ManualTranscriptionImportError.missingSourceFile
        }

        let fileExtension = sourceURL.pathExtension.lowercased()
        guard supportedExtensions.contains(fileExtension) else {
            throw ManualTranscriptionImportError.unsupportedAudioFile
        }

        try fileManager.createDirectory(at: baseFolder, withIntermediateDirectories: true)
        let folder = baseFolder.appendingPathComponent(
            operations.makeFolderName(now),
            isDirectory: true
        )
        try fileManager.createDirectory(at: folder, withIntermediateDirectories: false)

        do {
            let recordingURL = folder.appendingPathComponent("recording.\(fileExtension)")
            try operations.copyItem(sourceURL, recordingURL)
            try operations.saveMetadata(
                .init(
                    title: sourceURL.deletingPathExtension().lastPathComponent,
                    titleOrigin: .unset,
                    source: .imported
                ),
                folder
            )

            return RecordingSessionStore.session(for: folder, recordingURL: recordingURL)
        } catch {
            try? fileManager.removeItem(at: folder)
            throw error
        }
    }

    private static let folderStamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        return formatter
    }()
}

enum RecordingSessionStore {
    private static let supportedFolderPrefixes = ["meeting-", "test-", "manual-"]

    static func load(from baseFolder: URL) -> [RecordingSession] {
        let fileManager = FileManager.default
        guard let folders = try? fileManager.contentsOfDirectory(
            at: baseFolder,
            includingPropertiesForKeys: [.creationDateKey, .isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        return folders.compactMap { folder in
            guard isSupportedSessionFolder(folder) else {
                return nil
            }
            guard let recordingURL = Self.recordingURL(in: folder) else { return nil }
            return Self.session(for: folder, recordingURL: recordingURL)
        }
        .sorted { $0.createdAt > $1.createdAt }
    }

    static func session(for folder: URL, recordingURL: URL) -> RecordingSession {
        let folderValues = try? folder.resourceValues(forKeys: [.creationDateKey])
        let fileValues = try? recordingURL.resourceValues(forKeys: [.fileSizeKey])
        let duration = Self.duration(for: recordingURL)
        var metadata = RecordingSessionMetadataStore.load(in: folder)
        let createdAt = folderValues?.creationDate ?? Date.distantPast
        if recordingURL.lastPathComponent == "recording.mp4", !metadata.screenIntervals.isEmpty {
            metadata.mediaKind = .video
        } else {
            metadata.mediaKind = .audio
            metadata.screenIntervals = []
            metadata.capturedTeamsWindow = nil
        }

        let displayName = RecordingSession.resolvedDisplayName(
            metadata: metadata,
            fallbackFolderName: folder.lastPathComponent
        )

        return RecordingSession(
            id: folder,
            folderURL: folder,
            recordingURL: recordingURL,
            createdAt: createdAt,
            duration: duration,
            fileSize: Int64(fileValues?.fileSize ?? 0),
            metadata: metadata,
            searchDocument: RecordingLibrarySearchDocument.load(
                folderURL: folder,
                displayName: displayName,
                createdAt: createdAt,
                metadata: metadata
            )
        )
    }

    @discardableResult
    static func moveToTrash(folder: URL) throws -> Bool {
        var resultingURL: NSURL?
        try FileManager.default.trashItem(at: folder, resultingItemURL: &resultingURL)
        return resultingURL != nil
    }

    static func isSupportedSessionFolder(_ folder: URL) -> Bool {
        supportedFolderPrefixes.contains { folder.lastPathComponent.hasPrefix($0) }
            && isRegularFile(folder, directory: true)
    }

    static func recordingURL(in folder: URL) -> URL? {
        guard let contents = try? FileManager.default.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return nil }
        for fileName in ["recording.mp4", "recording.m4a"] {
            guard let candidate = contents.first(where: { $0.lastPathComponent == fileName }) else { continue }
            if isRegularFile(candidate) { return candidate }
        }
        for fileExtension in ManualTranscriptionImporter.supportedExtensions.sorted() where fileExtension != "m4a" {
            let fileName = "recording.\(fileExtension)"
            guard let candidate = contents.first(where: { $0.lastPathComponent == fileName }) else { continue }
            if isRegularFile(candidate) {
                return candidate
            }
        }
        return nil
    }

    static func isRegularFile(_ url: URL, directory: Bool = false) -> Bool {
        var attributes = stat()
        guard url.path.withCString({ lstat($0, &attributes) }) == 0 else { return false }
        if directory { return (attributes.st_mode & S_IFMT) == S_IFDIR }
        return (attributes.st_mode & S_IFMT) == S_IFREG
    }

    private static func duration(for url: URL) -> TimeInterval {
        let asset = AVURLAsset(url: url)
        return CMTimeGetSeconds(asset.duration).isFinite ? CMTimeGetSeconds(asset.duration) : 0
    }
}
