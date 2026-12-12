import CryptoKit
import Foundation

enum TeamsPostMeetingTranscriptSource: Equatable {
    case canonical, completedLive, missing

    private struct LiveCompletion: Codable {
        let version: Int
        let sha256: String
    }

    private static let markerName = "live-transcript-completion.json"

    static func markCompletedLive(editableText: String, in session: RecordingPendingSession) throws {
        guard !editableText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let digest = SHA256.hash(data: Data(editableText.utf8)).map { String(format: "%02x", $0) }.joined()
        let marker = LiveCompletion(version: 1, sha256: "sha256:" + digest)
        try OwnerOnlyArtifactWriter.writeAtomically(try JSONEncoder().encode(marker), named: markerName,
                                                   in: session.fileDescriptor)
    }

    static func resolve(in folder: URL) -> Self {
        guard let document = try? SecureTranscriptDocumentReader().readCanonical(in: folder, allowLegacy: false),
              let text = String(data: document.data, encoding: .utf8),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .missing }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let data = try? TranscriptionArtifactPublisher.readQualityManifest(in: folder),
           let manifest = try? decoder.decode(TranscriptionPublicationManifest.self, from: data),
           manifest.schemaVersion == 1, manifest.chunkCount > 0,
           let raw = try? OwnerOnlyArtifactWriter.readRegularFile(at: folder.appendingPathComponent("transcript.raw.txt"),
                                                                  maximumBytes: SecureTranscriptDocumentReader.maximumBytes),
           let rawText = String(data: raw, encoding: .utf8),
           !rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return .canonical }

        return matchesCompletedLive(document.revision, in: folder) ? .completedLive : .missing
    }

    static func matchesCompletedLive(_ revision: TranscriptDocumentRevision, in folder: URL) -> Bool {
        guard let data = try? OwnerOnlyArtifactWriter.readRegularFile(at: folder.appendingPathComponent(markerName),
                                                                      maximumBytes: 2048),
              let marker = try? JSONDecoder().decode(LiveCompletion.self, from: data) else { return false }
        return marker.version == 1 && marker.sha256 == revision.sha256
    }
}
