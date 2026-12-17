import Darwin
import Foundation

struct TranscriptionPublicationManifest: Codable, Equatable, Sendable {
    let schemaVersion: Int
    let createdAt: Date
    let model: String
    let language: String
    let chunkCount: Int
    let responseFormats: [String]
    let quality: TranscriptQualityReport?
    let reasoningEffort: String?

    init(
        schemaVersion: Int = 1,
        createdAt: Date = Date(),
        model: String,
        language: String,
        chunkCount: Int,
        responseFormats: [String],
        quality: TranscriptQualityReport? = nil,
        reasoningEffort: String? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.createdAt = createdAt
        self.model = model
        self.language = language
        self.chunkCount = chunkCount
        self.responseFormats = responseFormats
        self.quality = quality
        self.reasoningEffort = reasoningEffort
    }
}

enum TranscriptionFailureDiagnosticStage: String, Codable, Equatable, Sendable {
    case preparation
    case upload
    case publication
}

enum TranscriptionFailureDiagnosticCode: String, Codable, Equatable, Sendable {
    case preparationFailure = "preparation_failure"
    case providerHTTPFailure = "provider_http_failure"
    case providerTransportFailure = "provider_transport_failure"
    case providerResponseTooLarge = "provider_response_too_large"
    case audioChunkTooLarge = "audio_chunk_too_large"
    case invalidArtifact = "invalid_artifact"
    case committedRevisionMismatch = "committed_revision_mismatch"
    case publicationFailure = "publication_failure"
}

struct TranscriptionFailureDiagnostic: Encodable, Equatable, Sendable {
    static let maximumBytes = 64 * 1_024
    static let event = "transcription_failure"

    var event: String { Self.event }
    let stage: TranscriptionFailureDiagnosticStage
    let errorCode: TranscriptionFailureDiagnosticCode
    let httpStatus: Int?

    init(
        stage: TranscriptionFailureDiagnosticStage,
        errorCode: TranscriptionFailureDiagnosticCode,
        httpStatus: Int? = nil
    ) {
        self.stage = stage
        self.errorCode = errorCode
        self.httpStatus = httpStatus.flatMap { (100...599).contains($0) ? $0 : nil }
    }

    private enum CodingKeys: String, CodingKey {
        case event, stage, errorCode, httpStatus
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Self.event, forKey: .event)
        try container.encode(stage, forKey: .stage)
        try container.encode(errorCode, forKey: .errorCode)
        try container.encodeIfPresent(httpStatus, forKey: .httpStatus)
    }
}

struct PublishedTranscriptionArtifacts: Equatable, Sendable {
    let transcriptURL: URL
    let rawTranscriptURL: URL
    let manifestURL: URL
    let logURL: URL
    let committedTranscriptRevision: TranscriptDocumentRevision
}

enum TranscriptionLogEvent: Equatable, Sendable {
    static let maximumChunkCount = 10_000

    case started
    case preparedChunks(Int)
    case completedChunk(current: Int, total: Int)
    case completed

    fileprivate var line: String {
        switch self {
        case .started:
            "Native transcription started"
        case .preparedChunks(let count):
            "Prepared \(Self.bounded(count)) audio chunks"
        case .completedChunk(let current, let total):
            "Completed chunk \(Self.bounded(current)) of \(Self.bounded(total))"
        case .completed:
            "Native transcription completed"
        }
    }

    private static func bounded(_ value: Int) -> Int {
        min(max(0, value), maximumChunkCount)
    }
}

enum TranscriptionArtifactPublicationError:
    LocalizedError,
    Equatable
{
    case unsafeExistingArtifact(String)
    case unsafeSessionFolder
    case diagnosticTooLarge
    case artifactWriteFailed

    var errorDescription: String? {
        switch self {
        case .unsafeExistingArtifact(let name):
            "Refusing to replace unsafe transcription artifact \(name)."
        case .unsafeSessionFolder:
            "Refusing to write a transcription diagnostic outside a regular session folder."
        case .diagnosticTooLarge:
            "Transcription diagnostic exceeds the maximum size."
        case .artifactWriteFailed:
            "Unable to write the transcription artifact safely."
        }
    }
}

enum OwnerOnlyArtifactCapability: Equatable, Sendable {
    case ownerOnlyApplied
    case ownerOnlyUnavailable
}

struct TranscriptionArtifactPublisher: @unchecked Sendable {
    static let failureDiagnosticFileName = "transcription.failure.json"
    static let canonicalNames = [
        "transcript.raw.txt",
        "transcript.txt",
        "transcription.json",
        "transcription.log"
    ]

    let maximumBackupsPerArtifact: Int
    private let lifecyclePolicyProvider: () -> RecordingDataLifecyclePolicy
    private let fileManager: FileManager
    private let mutationGate: RecordingSessionMutationGate
    private let modeMutation: (Int32, mode_t) -> Int32
    private let onOwnerOnlyCapability: (OwnerOnlyArtifactCapability) -> Void

    var activeLifecyclePolicy: RecordingDataLifecyclePolicy {
        lifecyclePolicyProvider()
    }

    init(
        maximumBackupsPerArtifact: Int = 3,
        fileManager: FileManager = .default,
        mutationGate: RecordingSessionMutationGate = .init(),
        lifecyclePolicy: RecordingDataLifecyclePolicy = .safeDefault,
        lifecyclePolicyProvider: (() -> RecordingDataLifecyclePolicy)? = nil,
        modeMutation: @escaping (Int32, mode_t) -> Int32 = fchmod,
        onOwnerOnlyCapability: @escaping (OwnerOnlyArtifactCapability) -> Void = { _ in }
    ) {
        self.maximumBackupsPerArtifact = max(
            0,
            maximumBackupsPerArtifact
        )
        self.fileManager = fileManager
        self.mutationGate = mutationGate
        self.lifecyclePolicyProvider = lifecyclePolicyProvider ?? { lifecyclePolicy }
        self.modeMutation = modeMutation
        self.onOwnerOnlyCapability = onOwnerOnlyCapability
    }

    static func readQualityManifest(in folder: URL) throws -> Data {
        try OwnerOnlyArtifactWriter.readRegularFile(
            at: folder.appendingPathComponent("transcription.json"),
            maximumBytes: 32 * 1_024 * 1_024
        )
    }

    func publish(
        rawText: String,
        finalText: String,
        manifest: TranscriptionPublicationManifest,
        logEvents: [TranscriptionLogEvent],
        sessionFolder: URL,
        now: Date = Date(),
        beforeCommit: () throws -> Void = {}
    ) throws -> PublishedTranscriptionArtifacts {
        try mutationGate.withMutation(for: sessionFolder) {
        let lifecyclePolicy = lifecyclePolicyProvider()
        let staging = sessionFolder.appendingPathComponent(
            ".transcription-publish-\(UUID().uuidString)",
            isDirectory: true
        )
        try OwnerOnlyArtifactWriter.createDirectory(
            at: staging,
            enforceOwnerOnly: lifecyclePolicy.ownerOnlyForNewLocalArtifacts,
            modeMutation: modeMutation,
            onOwnerOnlyCapability: onOwnerOnlyCapability
        )
        defer { try? fileManager.removeItem(at: staging) }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let contents: [(String, Data)] = [
            ("transcript.raw.txt", Data(rawText.utf8)),
            ("transcript.txt", Data(finalText.utf8)),
            ("transcription.json", try encoder.encode(manifest)),
            (
                "transcription.log",
                safeSuccessLog(now: now, policy: lifecyclePolicy)
            )
        ]
        for (name, data) in contents {
            try OwnerOnlyArtifactWriter.writeAtomically(
                data,
                to: staging.appendingPathComponent(name),
                enforceOwnerOnly: lifecyclePolicy.ownerOnlyForNewLocalArtifacts,
                modeMutation: modeMutation,
                onOwnerOnlyCapability: onOwnerOnlyCapability
            )
        }

        for (name, _) in contents {
            let destination = sessionFolder.appendingPathComponent(name)
            try validateExistingArtifact(destination)
            if fileManager.fileExists(atPath: destination.path) {
                let backup = sessionFolder.appendingPathComponent(
                    "\(name).previous-\(backupStamp(now))-\(UUID().uuidString)"
                )
                try OwnerOnlyArtifactWriter.writeAtomically(
                    OwnerOnlyArtifactWriter.readRegularFile(at: destination),
                    to: backup,
                    enforceOwnerOnly: lifecyclePolicy.ownerOnlyForNewLocalArtifacts,
                    modeMutation: modeMutation,
                    onOwnerOnlyCapability: onOwnerOnlyCapability
                )
            }
        }
        try beforeCommit()
        try TeamsPostMeetingTranscriptSource.preserveLegacyLive(in: sessionFolder)
        for (name, _) in contents {
            let staged = staging.appendingPathComponent(name)
            let destination = sessionFolder.appendingPathComponent(name)
            let data = try OwnerOnlyArtifactWriter.readRegularFile(at: staged)
            try OwnerOnlyArtifactWriter.writeAtomically(
                data,
                to: destination,
                enforceOwnerOnly: lifecyclePolicy.ownerOnlyForNewLocalArtifacts,
                modeMutation: modeMutation,
                onOwnerOnlyCapability: onOwnerOnlyCapability
            )
            try pruneBackups(for: name, in: sessionFolder)
        }
        try expireLegacyRuns(
            in: sessionFolder,
            olderThan: 7 * 86_400,
            now: now
        )

        let revision = try SecureTranscriptDocumentReader().readCanonical(
            in: sessionFolder,
            allowLegacy: false
        ).revision
        return .init(
            transcriptURL: sessionFolder.appendingPathComponent(
                "transcript.txt"
            ),
            rawTranscriptURL: sessionFolder.appendingPathComponent(
                "transcript.raw.txt"
            ),
            manifestURL: sessionFolder.appendingPathComponent(
                "transcription.json"
            ),
            logURL: sessionFolder.appendingPathComponent(
                "transcription.log"
            ),
            committedTranscriptRevision: revision
        )
        }
    }

    func publishFailureDiagnostic(
        _ diagnostic: TranscriptionFailureDiagnostic,
        sessionFolder: URL
    ) throws -> URL {
        let safeSessionFolder = sessionFolder.standardizedFileURL
        try validateSessionFolder(safeSessionFolder)
        return try mutationGate.withMutation(for: safeSessionFolder) {
            let lifecyclePolicy = lifecyclePolicyProvider()
            let data = lifecyclePolicy.redactGeneratedDiagnostics
                ? try JSONEncoder().encode(safeFailureDiagnostic(diagnostic))
                : Data()
            guard data.count <= TranscriptionFailureDiagnostic.maximumBytes else {
                throw TranscriptionArtifactPublicationError.diagnosticTooLarge
            }
            let destination = safeSessionFolder.appendingPathComponent(
                Self.failureDiagnosticFileName
            )
            try validateExistingArtifact(destination)
            try OwnerOnlyArtifactWriter.writeAtomically(
                data,
                to: destination,
                enforceOwnerOnly: lifecyclePolicy.ownerOnlyForNewLocalArtifacts,
                modeMutation: modeMutation,
                onOwnerOnlyCapability: onOwnerOnlyCapability
            )
            return destination
        }
    }

    func expireLegacyRuns(
        in sessionFolder: URL,
        olderThan age: TimeInterval,
        now: Date = Date()
    ) throws {
        let runs = sessionFolder.appendingPathComponent(
            ".transcription-runs",
            isDirectory: true
        )
        var attributes = stat()
        guard runs.path.withCString({
            lstat($0, &attributes)
        }) == 0, (attributes.st_mode & S_IFMT) == S_IFDIR else {
            return
        }
        let children = try fileManager.contentsOfDirectory(
            at: runs,
            includingPropertiesForKeys: [
                .isDirectoryKey,
                .isSymbolicLinkKey,
                .contentModificationDateKey
            ],
            options: [.skipsHiddenFiles]
        )
        for child in children {
            let values = try child.resourceValues(
                forKeys: [
                    .isDirectoryKey,
                    .isSymbolicLinkKey,
                    .contentModificationDateKey
                ]
            )
            guard values.isDirectory == true,
                  values.isSymbolicLink != true,
                  let modified = values.contentModificationDate,
                  now.timeIntervalSince(modified) > age else {
                continue
            }
            try fileManager.removeItem(at: child)
        }
    }

    private func validateExistingArtifact(_ url: URL) throws {
        var attributes = stat()
        guard url.path.withCString({ lstat($0, &attributes) }) == 0 else {
            return
        }
        guard (attributes.st_mode & S_IFMT) == S_IFREG else {
            throw TranscriptionArtifactPublicationError
                .unsafeExistingArtifact(url.lastPathComponent)
        }
    }

    private func validateSessionFolder(_ url: URL) throws {
        var attributes = stat()
        guard url.path.withCString({ lstat($0, &attributes) }) == 0,
              (attributes.st_mode & S_IFMT) == S_IFDIR else {
            throw TranscriptionArtifactPublicationError.unsafeSessionFolder
        }
    }

    private func pruneBackups(
        for canonicalName: String,
        in sessionFolder: URL
    ) throws {
        let prefix = "\(canonicalName).previous-"
        let backups = try fileManager.contentsOfDirectory(
            at: sessionFolder,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )
        .filter {
            $0.lastPathComponent.hasPrefix(prefix)
                && RecordingSessionStore.isRegularFile($0)
        }
        .sorted {
            $0.lastPathComponent > $1.lastPathComponent
        }
        for backup in backups.dropFirst(maximumBackupsPerArtifact) {
            try fileManager.removeItem(at: backup)
        }
    }

    private func safeSuccessLog(
        now: Date,
        policy: RecordingDataLifecyclePolicy
    ) -> Data {
        guard policy.redactGeneratedDiagnostics else { return Data() }
        let diagnostic = RecordingDiagnosticRedactor.redact(.init(
            event: .transcriptionSucceeded,
            component: .transcription,
            stage: .publication,
            outcome: .succeeded,
            errorCode: .unknown,
            httpStatus: nil,
            attemptCount: 0,
            timestamp: now,
            artifactClass: .transcriptionLog,
            byteCount: 0
        ))
        return (try? JSONEncoder().encode(diagnostic)) ?? Data()
    }

    private func safeFailureDiagnostic(
        _ diagnostic: TranscriptionFailureDiagnostic
    ) -> SafeRecordingDiagnostic {
        RecordingDiagnosticRedactor.redact(.init(
            event: .transcriptionFailure,
            component: .transcription,
            stage: diagnostic.stage.recordingDiagnosticStage,
            outcome: .failed,
            errorCode: diagnostic.errorCode.recordingDiagnosticCode,
            httpStatus: diagnostic.httpStatus,
            attemptCount: 0,
            timestamp: Date(),
            artifactClass: .transcriptionFailureDiagnostic,
            byteCount: 0
        ))
    }

    private func backupStamp(_ date: Date) -> String {
        Self.backupFormatter.string(from: date)
    }

    private static let backupFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMddHHmmssSSS"
        return formatter
    }()
}

private extension TranscriptionFailureDiagnosticStage {
    var recordingDiagnosticStage: RecordingDiagnosticStage {
        switch self {
        case .preparation: .preparation
        case .upload: .upload
        case .publication: .publication
        }
    }
}

private extension TranscriptionFailureDiagnosticCode {
    var recordingDiagnosticCode: RecordingDiagnosticErrorCode {
        switch self {
        case .providerHTTPFailure: .providerHTTPFailure
        case .providerTransportFailure: .providerTransportFailure
        case .invalidArtifact: .invalidArtifact
        case .publicationFailure: .publicationFailure
        default: .unknown
        }
    }
}

enum OwnerOnlyArtifactWriter {
    static func createDirectory(
        at url: URL,
        enforceOwnerOnly: Bool = true,
        modeMutation: (Int32, mode_t) -> Int32 = fchmod,
        onOwnerOnlyCapability: (OwnerOnlyArtifactCapability) -> Void = { _ in }
    ) throws {
        guard mkdir(url.path, 0o700) == 0 else {
            throw TranscriptionArtifactPublicationError.artifactWriteFailed
        }
        let descriptor = open(
            url.path,
            O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        )
        guard descriptor >= 0 else {
            throw TranscriptionArtifactPublicationError.artifactWriteFailed
        }
        defer { Darwin.close(descriptor) }

        // Some filesystems do not support POSIX modes. The directory remains
        // usable and the publication continues with the mode requested at
        // creation instead of deleting an otherwise valid result.
        if enforceOwnerOnly {
            onOwnerOnlyCapability(modeMutation(descriptor, 0o700) == 0 ? .ownerOnlyApplied : .ownerOnlyUnavailable)
        }
    }

    static func writeAtomically(
        _ data: Data,
        to destination: URL,
        enforceOwnerOnly: Bool = true,
        modeMutation: (Int32, mode_t) -> Int32 = fchmod,
        onOwnerOnlyCapability: (OwnerOnlyArtifactCapability) -> Void = { _ in }
    ) throws {
        let directoryURL = destination.deletingLastPathComponent()
        let directory = open(
            directoryURL.path,
            O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        )
        guard directory >= 0 else {
            throw TranscriptionArtifactPublicationError.artifactWriteFailed
        }
        defer { Darwin.close(directory) }

        try writeAtomically(data, named: destination.lastPathComponent, in: directory,
                            enforceOwnerOnly: enforceOwnerOnly, modeMutation: modeMutation,
                            onOwnerOnlyCapability: onOwnerOnlyCapability)
    }

    static func writeAtomically(
        _ data: Data, named name: String, in directory: Int32,
        onlyIfMissing: Bool = false,
        enforceOwnerOnly: Bool = true,
        modeMutation: (Int32, mode_t) -> Int32 = fchmod,
        onOwnerOnlyCapability: (OwnerOnlyArtifactCapability) -> Void = { _ in }
    ) throws {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\0") else {
            throw TranscriptionArtifactPublicationError.artifactWriteFailed
        }
        let temporaryName = ".owner-only-artifact-\(UUID().uuidString).tmp"
        let descriptor = openat(
            directory,
            temporaryName,
            O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
            0o600
        )
        guard descriptor >= 0 else {
            throw TranscriptionArtifactPublicationError.artifactWriteFailed
        }
        defer {
            Darwin.close(descriptor)
            _ = unlinkat(directory, temporaryName, 0)
        }

        // Keep the successful write when mode mutation is unsupported. The
        // open mode is already owner-only on POSIX-capable filesystems.
        if enforceOwnerOnly {
            onOwnerOnlyCapability(modeMutation(descriptor, 0o600) == 0 ? .ownerOnlyApplied : .ownerOnlyUnavailable)
        }
        try writeAll(data, to: descriptor)
        guard fsync(descriptor) == 0 else {
            throw TranscriptionArtifactPublicationError.artifactWriteFailed
        }
        let result = onlyIfMissing
            ? renameatx_np(directory, temporaryName, directory, name, UInt32(RENAME_EXCL))
            : renameat(directory, temporaryName, directory, name)
        if result != 0 {
            if onlyIfMissing && errno == EEXIST { return }
            throw TranscriptionArtifactPublicationError.artifactWriteFailed
        }
        _ = fsync(directory)
    }

    static func readRegularFile(at url: URL, maximumBytes: Int? = nil) throws -> Data {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else {
            throw TranscriptionArtifactPublicationError.artifactWriteFailed
        }
        defer { Darwin.close(descriptor) }

        var attributes = stat()
        guard fstat(descriptor, &attributes) == 0,
              (attributes.st_mode & S_IFMT) == S_IFREG,
              attributes.st_nlink == 1 else {
            throw TranscriptionArtifactPublicationError.artifactWriteFailed
        }
        if let maximumBytes, attributes.st_size > maximumBytes {
            throw TranscriptionArtifactPublicationError.artifactWriteFailed
        }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
        while true {
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            guard count >= 0 else {
                throw TranscriptionArtifactPublicationError.artifactWriteFailed
            }
            guard count > 0 else { return data }
            if let maximumBytes, count > maximumBytes - data.count {
                throw TranscriptionArtifactPublicationError.artifactWriteFailed
            }
            data.append(buffer, count: Int(count))
        }
    }

    private static func writeAll(_ data: Data, to descriptor: Int32) throws {
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                guard let baseAddress = bytes.baseAddress else { return }
                let count = Darwin.write(
                    descriptor,
                    baseAddress.advanced(by: offset),
                    bytes.count - offset
                )
                guard count > 0 else {
                    throw TranscriptionArtifactPublicationError.artifactWriteFailed
                }
                offset += Int(count)
            }
        }
    }
}
