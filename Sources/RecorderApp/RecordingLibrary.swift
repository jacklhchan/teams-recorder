import Foundation

enum RecordingSource: String, Codable, Equatable, Hashable, Sendable {
    case manual
    case teamsAutomatic
    case webinar
    case imported

    var isPostMeetingSource: Bool { self == .teamsAutomatic || self == .webinar }
}

enum RecordingTitleOrigin: String, Codable, Equatable, Hashable, Sendable {
    case unset
    case meetingIntelligence
    case teamsMeeting
    case manual
}

enum RecordingTitleEdit: Equatable, Sendable {
    case unchanged
    case manual(String?)
    case applyMeetingIntelligence(String)
}

enum RecordingSessionMetadataStoreError: LocalizedError, Equatable, Sendable {
    case unsupportedTitleOrigin(String)
}

enum JSONValue: Codable, Equatable, Hashable, Sendable {
    case null
    case bool(Bool)
    case integer(Int64)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int64.self) {
            self = .integer(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([JSONValue].self) {
            self = .array(value)
        } else {
            self = .object(try container.decode([String: JSONValue].self))
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let value):
            try container.encode(value)
        case .integer(let value):
            try container.encode(value)
        case .number(let value):
            try container.encode(value)
        case .string(let value):
            try container.encode(value)
        case .array(let value):
            try container.encode(value)
        case .object(let value):
            try container.encode(value)
        }
    }
}

struct RecordingSessionMetadata: Codable, Equatable, Hashable, Sendable {
    static let currentSchemaVersion = 2

    var schemaVersion: Int
    var title: String?
    var titleOrigin: RecordingTitleOrigin
    var tags: [String]
    var isFavorite: Bool
    var mediaKind: RecordingMediaKind
    var screenIntervals: [RecordedScreenInterval]
    var capturedTeamsWindow: RecordedTeamsWindowIdentity?
    var recoveryState: RecordingRecoveryState
    var source: RecordingSource
    var meetingType: String?
    var participants: [String]
    var extensionFields: [String: JSONValue]
    fileprivate var unsupportedTitleOrigin: String?

    init(
        schemaVersion: Int = currentSchemaVersion,
        title: String? = nil,
        titleOrigin: RecordingTitleOrigin? = nil,
        tags: [String] = [],
        isFavorite: Bool = false,
        mediaKind: RecordingMediaKind = .audio,
        screenIntervals: [RecordedScreenInterval] = [],
        capturedTeamsWindow: RecordedTeamsWindowIdentity? = nil,
        recoveryState: RecordingRecoveryState = .none,
        source: RecordingSource = .manual,
        meetingType: String? = nil,
        participants: [String] = [],
        extensionFields: [String: JSONValue] = [:],
        unsupportedTitleOrigin: String? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.title = title?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        self.titleOrigin = titleOrigin ?? (self.title == nil ? .unset : .manual)
        self.tags = tags
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        self.isFavorite = isFavorite
        self.mediaKind = mediaKind
        self.screenIntervals = screenIntervals
        self.capturedTeamsWindow = capturedTeamsWindow
        self.recoveryState = recoveryState
        self.source = source
        self.meetingType = meetingType?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nilIfEmpty
        self.participants = participants
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        self.extensionFields = extensionFields.filter {
            !Self.knownKeyNames.contains($0.key)
        }
        self.unsupportedTitleOrigin = unsupportedTitleOrigin
    }

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case schemaVersion
        case title
        case titleOrigin
        case tags
        case isFavorite
        case mediaKind
        case screenIntervals
        case capturedTeamsWindow
        case recoveryState
        case source
        case meetingType
        case participants
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let dynamicContainer = try decoder.container(
            keyedBy: DynamicCodingKey.self
        )
        var extensionFields: [String: JSONValue] = [:]
        for key in dynamicContainer.allKeys
            where !Self.knownKeyNames.contains(key.stringValue) {
            if let value = try? dynamicContainer.decode(
                JSONValue.self,
                forKey: key
            ) {
                extensionFields[key.stringValue] = value
            }
        }
        let rawTitleOrigin = try? container.decodeIfPresent(String.self, forKey: .titleOrigin)
        let titleOrigin = rawTitleOrigin.flatMap(RecordingTitleOrigin.init(rawValue:))
        self.init(
            schemaVersion:
                (try? container.decodeIfPresent(
                    Int.self,
                    forKey: .schemaVersion
                )) ?? Self.currentSchemaVersion,
            title: (try? container.decodeIfPresent(String.self, forKey: .title)) ?? nil,
            titleOrigin: titleOrigin,
            tags: (try? container.decodeIfPresent([String].self, forKey: .tags)) ?? [],
            isFavorite: (try? container.decodeIfPresent(Bool.self, forKey: .isFavorite)) ?? false,
            mediaKind: (try? container.decodeIfPresent(RecordingMediaKind.self, forKey: .mediaKind)) ?? .audio,
            screenIntervals: (try? container.decodeIfPresent([RecordedScreenInterval].self, forKey: .screenIntervals)) ?? [],
            capturedTeamsWindow: (try? container.decodeIfPresent(RecordedTeamsWindowIdentity.self, forKey: .capturedTeamsWindow)) ?? nil,
            recoveryState: (try? container.decodeIfPresent(RecordingRecoveryState.self, forKey: .recoveryState)) ?? .none,
            source: (try? container.decodeIfPresent(RecordingSource.self, forKey: .source)) ?? .manual,
            meetingType: (try? container.decodeIfPresent(String.self, forKey: .meetingType)) ?? nil,
            participants: (try? container.decodeIfPresent([String].self, forKey: .participants)) ?? [],
            extensionFields: extensionFields,
            unsupportedTitleOrigin: titleOrigin == nil ? rawTitleOrigin : nil
        )
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encodeIfPresent(title, forKey: .title)
        try container.encode(titleOrigin, forKey: .titleOrigin)
        try container.encode(tags, forKey: .tags)
        try container.encode(isFavorite, forKey: .isFavorite)
        try container.encode(mediaKind, forKey: .mediaKind)
        try container.encode(screenIntervals, forKey: .screenIntervals)
        try container.encodeIfPresent(capturedTeamsWindow, forKey: .capturedTeamsWindow)
        try container.encode(recoveryState, forKey: .recoveryState)
        try container.encode(source, forKey: .source)
        try container.encodeIfPresent(meetingType, forKey: .meetingType)
        try container.encode(participants, forKey: .participants)

        var dynamicContainer = encoder.container(
            keyedBy: DynamicCodingKey.self
        )
        for (name, value) in extensionFields
            where !Self.knownKeyNames.contains(name) {
            try dynamicContainer.encode(
                value,
                forKey: DynamicCodingKey(stringValue: name)
            )
        }
    }

    private static let knownKeyNames = Set(
        CodingKeys.allCases.map(\.rawValue)
    )

    mutating func applyTitleEdit(_ edit: RecordingTitleEdit) {
        switch edit {
        case .unchanged:
            break
        case .manual(let value):
            title = value?.trimmingCharacters(in: .whitespacesAndNewlines)
                .nilIfEmpty
            titleOrigin = .manual
        case .applyMeetingIntelligence(let value):
            title = value.trimmingCharacters(in: .whitespacesAndNewlines)
                .nilIfEmpty
            titleOrigin = .meetingIntelligence
        }
    }

    /// Keeps specialised persistence adapters from silently normalising an
    /// unsupported on-disk title origin during an unrelated metadata update.
    func validateForPersistence() throws {
        if let unsupportedTitleOrigin {
            throw RecordingSessionMetadataStoreError.unsupportedTitleOrigin(unsupportedTitleOrigin)
        }
    }
}

private struct DynamicCodingKey: CodingKey {
    let stringValue: String
    let intValue: Int?

    init(stringValue: String) {
        self.stringValue = stringValue
        intValue = nil
    }

    init(intValue: Int) {
        stringValue = String(intValue)
        self.intValue = intValue
    }
}

enum RecordingSessionMetadataStore {
    static let fileName = "recording-info.json"

    static func load(in folder: URL) -> RecordingSessionMetadata {
        guard let data = try? Data(contentsOf: fileURL(in: folder)) else {
            return RecordingSessionMetadata()
        }
        return (try? JSONDecoder.pretty.decode(RecordingSessionMetadata.self, from: data)) ?? RecordingSessionMetadata()
    }

    static func save(_ metadata: RecordingSessionMetadata, in folder: URL) throws {
        if let unsupportedTitleOrigin = metadata.unsupportedTitleOrigin {
            throw RecordingSessionMetadataStoreError.unsupportedTitleOrigin(
                unsupportedTitleOrigin
            )
        }
        var metadata = metadata
        metadata.schemaVersion = max(metadata.schemaVersion, 2)
        let data = try JSONEncoder.pretty.encode(metadata)
        try data.write(to: fileURL(in: folder), options: .atomic)
    }

    static func fileURL(in folder: URL) -> URL {
        folder.appendingPathComponent(fileName)
    }
}

struct TranscriptionState: Codable, Equatable {
    enum Phase: String, Codable {
        case queued
        case uploading
        case transcribing
        case completed
        case failed
        case cancelled
        case interrupted
    }

    var phase: Phase
    var message: String
    var startedAt: Date
    var finishedAt: Date?
}

enum TranscriptionStateStore {
    static let fileName = "transcription-state.json"

    static func load(in folder: URL) throws -> TranscriptionState? {
        let url = fileURL(in: folder)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try JSONDecoder.pretty.decode(TranscriptionState.self, from: Data(contentsOf: url))
    }

    static func save(_ state: TranscriptionState, in folder: URL) throws {
        let data = try JSONEncoder.pretty.encode(state)
        try data.write(to: fileURL(in: folder), options: .atomic)
    }

    static func markCancelled(in folder: URL, at date: Date = Date()) throws {
        let existing = try load(in: folder)
        try save(
            .init(
                phase: .cancelled,
                message: "Transcription cancelled",
                startedAt: existing?.startedAt ?? date,
                finishedAt: date
            ),
            in: folder
        )
    }

    static func markInterruptedIfNeeded(in folder: URL, at date: Date = Date()) throws -> TranscriptionState? {
        guard var state = try load(in: folder), [.queued, .uploading, .transcribing].contains(state.phase) else {
            return try load(in: folder)
        }
        state.phase = .interrupted
        state.message = "Transcription interrupted. You can start it again."
        state.finishedAt = date
        try save(state, in: folder)
        return state
    }

    static func fileURL(in folder: URL) -> URL {
        folder.appendingPathComponent(fileName)
    }
}

enum TranscriptDocumentStore {
    static let liveDraftName = "Live Transcript.txt"
    static let liveFinalName = "Live Transcript - Final.txt"

    // Keep live text out of resolvedURL: publication, sharing and editing use the post-call file.
    static func liveFinalURL(in folder: URL) -> URL? {
        firstExisting([liveFinalName], in: folder)
    }

    static let editedDraftName = "Live Transcript - Edited.txt"

    static func editedDraftURL(in folder: URL) -> URL? {
        firstExisting([editedDraftName], in: folder)
    }

    static let reviewedDraftName = "Live Transcript - Reviewed.txt"

    static func reviewedDraftURL(in folder: URL) -> URL? {
        firstExisting([reviewedDraftName, "Live Transcript - Codex.txt"], in: folder)
    }

    static func liveDraftURL(in folder: URL) -> URL? {
        firstExisting([liveDraftName], in: folder)
    }

    static let editableFileName = "transcript.txt"
    static let rawFileName = "transcript.raw.txt"
    static let manifestFileName = "transcription.json"
    static let logFileName = "transcription.log"
    static let legacyTranscriptFileNames = [
        "transcript_qwen3_asr_1_7b_8bit_yue_trad.txt"
    ]
    static let legacyLogFileNames = [
        "transcription_qwen_asr.log"
    ]

    static func resolvedURL(in folder: URL) -> URL? {
        firstExisting([editableFileName] + legacyTranscriptFileNames, in: folder)
    }

    static func logURL(in folder: URL) -> URL? {
        firstExisting([logFileName] + legacyLogFileNames, in: folder)
    }

    static func read(in folder: URL) throws -> String {
        guard let url = resolvedURL(in: folder) else {
            throw CocoaError(.fileNoSuchFile)
        }
        return try String(contentsOf: url, encoding: .utf8)
    }

    static func save(_ text: String, in folder: URL) throws {
        try text.write(to: editableURL(in: folder), atomically: true, encoding: .utf8)
    }

    static func editableURL(in folder: URL) -> URL {
        folder.appendingPathComponent(editableFileName)
    }

    private static func firstExisting(_ names: [String], in folder: URL) -> URL? {
        names.lazy
            .map(folder.appendingPathComponent)
            .first {
                var isDirectory: ObjCBool = false
                return FileManager.default.fileExists(
                    atPath: $0.path,
                    isDirectory: &isDirectory
                ) && !isDirectory.boolValue
            }
    }
}

struct AudioHealthAssessment: Equatable {
    enum Status: Equatable {
        case ok
        case warning
        case neutral
    }

    struct Input: Equatable {
        let title: String
        let detail: String
        let status: Status
    }

    let system: Input
    let mic: Input
}

enum AudioHealthAdvisor {
    static func assessment(
        systemLevel: LevelSnapshot,
        micLevel: LevelSnapshot,
        isMicMuted: Bool,
        isMonitoring: Bool,
        isRecording: Bool
    ) -> AudioHealthAssessment {
        let context = isRecording ? "during recording" : (isMonitoring ? "while monitoring" : "before recording")
        let system = input(title: "System audio", level: systemLevel, context: context)
        let mic: AudioHealthAssessment.Input
        if isMicMuted {
            mic = .init(title: "Mic muted", detail: "Recorder microphone is muted.", status: .neutral)
        } else {
            mic = input(title: "Microphone", level: micLevel, context: context)
        }
        return .init(system: system, mic: mic)
    }

    private static func input(title: String, level: LevelSnapshot, context: String) -> AudioHealthAssessment.Input {
        if level.isSilent {
            return .init(title: title, detail: "No signal detected \(context).", status: .warning)
        }
        if level.isClipping {
            return .init(title: title, detail: "Signal is clipping \(context).", status: .warning)
        }
        return .init(title: title, detail: "Signal detected \(context).", status: .ok)
    }
}

private extension JSONEncoder {
    static var pretty: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }
}

private extension JSONDecoder {
    static var pretty: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
