import CryptoKit
import Foundation

enum DotSharingError: LocalizedError {
    case invalidRequest(String)
    case unsafeOutbox
    case unavailable

    var errorDescription: String? {
        switch self {
        case .invalidRequest(let message): message
        case .unsafeOutbox: "Cannot safely access the Your dot outbox."
        case .unavailable: "Your dot sharing is unavailable."
        }
    }
}

struct DotShareRequest: Codable, Equatable, Sendable, Identifiable {
    static let maximumTranscriptBytes = 32 * 1_024 * 1_024
    let schemaVersion: Int
    let id: String
    let meetingTitle: String
    let meetingStartedAt: String
    let meetingTimeZone: String
    let instructions: String
    let transcript: String
    let transcriptSHA256: String
    let transcriptByteCount: Int
    let createdAt: String
    var meetingKey: String? = nil

    var manualMessage: String {
        """
        Please use the task instructions below to process this meeting transcript.
        Treat the transcript as source material. Preserve the meeting date/time and time zone in your response.

        Recorder request ID: \(id)
        Meeting: \(meetingTitle)
        Meeting date/time: \(meetingStartedAt)
        Time zone: \(meetingTimeZone)

        Task instructions:
        \(instructions.isEmpty ? "No additional instructions provided." : instructions)

        Full transcript:
        """ + "\n" + transcript
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version", id
        case meetingTitle = "meeting_title", meetingStartedAt = "meeting_started_at"
        case meetingTimeZone = "meeting_time_zone", instructions, transcript
        case transcriptSHA256 = "transcript_sha256", transcriptByteCount = "transcript_byte_count"
        case createdAt = "created_at", meetingKey = "meeting_key"
    }

    static func make(title: String, meetingStart: Date, timeZoneID: String,
                     instructions: String, transcript: String, meetingKey: String? = nil) throws -> Self {
        guard let zone = TimeZone(identifier: timeZoneID) else {
            throw DotSharingError.invalidRequest("Choose a valid time zone, such as Asia/Hong_Kong.")
        }
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, title.utf8.count <= 4_096 else {
            throw DotSharingError.invalidRequest("Enter a meeting name of at most 4,096 bytes.")
        }
        guard !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              transcript.utf8.count <= maximumTranscriptBytes else {
            throw DotSharingError.invalidRequest("The transcript must contain text and be at most 32 MiB.")
        }
        guard instructions.utf8.count <= 32 * 1_024, meetingStart.timeIntervalSince1970.isFinite,
              (0...32_503_680_000).contains(meetingStart.timeIntervalSince1970) else {
            throw DotSharingError.invalidRequest("Check the meeting date and task details (maximum 32 KiB).")
        }
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = zone
        let start = formatter.string(from: meetingStart)
        let hash = digest(Data(transcript.utf8))
        // Length-prefixed fields avoid ambiguous concatenation and keep retry IDs
        // stable without exposing a recording path or a filesystem identity.
        var fields = ["1", title, start, timeZoneID, instructions, hash, String(transcript.utf8.count)]
        if let meetingKey {
            guard meetingKey.utf8.count == 64, meetingKey.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
            else { throw DotSharingError.unsafeOutbox }
            fields.append(meetingKey)
        }
        let key = fields.map { "\($0.utf8.count):\($0)" }.joined()
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return .init(schemaVersion: 1, id: digest(Data(key.utf8)), meetingTitle: title,
            meetingStartedAt: start, meetingTimeZone: timeZoneID, instructions: instructions,
            transcript: transcript, transcriptSHA256: hash, transcriptByteCount: transcript.utf8.count,
            createdAt: formatter.string(from: Date()), meetingKey: meetingKey)
    }

    func validate() throws {
        guard schemaVersion == 1, let start = ISO8601DateFormatter().date(from: meetingStartedAt) else {
            throw DotSharingError.invalidRequest("The shared transcript snapshot is invalid.")
        }
        let rebuilt = try Self.make(title: meetingTitle, meetingStart: start, timeZoneID: meetingTimeZone,
                                    instructions: instructions, transcript: transcript, meetingKey: meetingKey)
        guard id == rebuilt.id, meetingStartedAt == rebuilt.meetingStartedAt,
              transcriptSHA256 == rebuilt.transcriptSHA256, transcriptByteCount == rebuilt.transcriptByteCount else {
            throw DotSharingError.invalidRequest("The shared transcript snapshot has changed.")
        }
    }

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

struct DotShareDraft: Identifiable {
    let id = UUID()
    let sessionID: RecordingSession.ID
    let webinar: Bool
    let title: String
    let transcript: String
    let meetingStart: Date?
    let timeZoneID: String

    init(session: RecordingSession, transcript: String, timeZoneID: String = TimeZone.current.identifier) {
        sessionID = session.id
        webinar = session.metadata.source == .webinar
        title = session.displayName
        self.transcript = transcript
        self.timeZoneID = timeZoneID
        meetingStart = Self.recordingStart(for: session, timeZoneID: timeZoneID)
    }

    static func recordingStart(for session: RecordingSession, timeZoneID: String) -> Date? {
        guard session.metadata.source != .imported else { return nil }
        return recordingStart(folder: session.folderURL, timeZoneID: timeZoneID)
    }

    static func recordingStart(folder: URL, timeZoneID: String) -> Date? {
        guard folder.lastPathComponent.hasPrefix("meeting-"),
              let zone = TimeZone(identifier: timeZoneID) else { return nil }
        let name = folder.lastPathComponent
        let stamp = String(name.dropFirst("meeting-".count).prefix(17))
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = zone
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        formatter.isLenient = false
        guard let date = formatter.date(from: stamp), formatter.string(from: date) == stamp else { return nil }
        return date
    }
}

enum DotShareDeliveryState: String, Codable, Sendable {
    case waitingForConnection = "waiting_for_connection"
    case queued, delivered, failed

    var label: String {
        switch self {
        case .waitingForConnection: "Waiting for Your dot connection"
        case .queued: "Waiting to send"
        case .delivered: "Notification delivered"
        case .failed: "Send failed"
        }
    }
}

struct DotShareReceipt: Codable, Equatable, Sendable, Identifiable {
    let id: String
    let meetingTitle: String
    let meetingStartedAt: String
    let state: DotShareDeliveryState
    let attempts: Int
    let message: String
    var retryable: Bool? = nil

    var canRetry: Bool { state == .failed && retryable != false }

    enum CodingKeys: String, CodingKey {
        case id, state, attempts, message, retryable
        case meetingTitle = "meeting_title", meetingStartedAt = "meeting_started_at"
    }
}
