import CryptoKit
import Darwin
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

    // 410 seeded transcript.txt from live captions. Keep that version, including manual
    // changes, before its first replacement by a post-call transcription.
    static func preserveLegacyLive(in folder: URL) throws {
        guard TranscriptDocumentStore.liveDraftURL(in: folder) != nil,
              TranscriptDocumentStore.liveFinalURL(in: folder) == nil,
              !FileManager.default.fileExists(atPath: folder.appendingPathComponent(TranscriptDocumentStore.manifestFileName).path),
              FileManager.default.fileExists(atPath: TranscriptDocumentStore.editableURL(in: folder).path) else { return }
        let document = try SecureTranscriptDocumentReader().readCanonical(in: folder, allowLegacy: false)
        let fd = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw SecureTranscriptReadError.unsafeFile }
        defer { close(fd) }
        try OwnerOnlyArtifactWriter.writeAtomically(document.data, named: TranscriptDocumentStore.liveFinalName,
                                                   in: fd, onlyIfMissing: true)
    }

    static func reviewDocument(in folder: URL) throws -> TranscriptDocumentSnapshot {
        do { return try SecureTranscriptDocumentReader().readCanonical(in: folder, allowLegacy: false) }
        catch SecureTranscriptReadError.missing {
            guard folder.standardizedFileURL == folder.resolvingSymlinksInPath().standardizedFileURL,
                  let url = TranscriptDocumentStore.liveFinalURL(in: folder) else { throw SecureTranscriptReadError.missing }
            let data = try OwnerOnlyArtifactWriter.readRegularFile(at: url, maximumBytes: SecureTranscriptDocumentReader.maximumBytes)
            let revision = TranscriptDocumentRevision(sha256: "sha256:" + TeamsNotesState.digest(data), byteCount: data.count)
            // Manual review may open a changed final copy. Automatic reuse still requires
            // the original digest in resolve() and queuedNotes(for:committed:).
            guard !data.isEmpty, String(data: data, encoding: .utf8) != nil,
                  !FileManager.default.fileExists(atPath: folder.appendingPathComponent(TranscriptDocumentStore.manifestFileName).path)
            else { throw SecureTranscriptReadError.unsafeFile }
            return .init(url: url, data: data, revision: revision)
        }
    }

    static func resolve(in folder: URL) -> Self {
        guard let document = try? reviewDocument(in: folder),
              let text = String(data: document.data, encoding: .utf8),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .missing }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if document.url.lastPathComponent == TranscriptDocumentStore.editableFileName,
           let data = try? TranscriptionArtifactPublisher.readQualityManifest(in: folder),
           let manifest = try? decoder.decode(TranscriptionPublicationManifest.self, from: data),
           manifest.schemaVersion == 1, manifest.chunkCount > 0,
           let raw = try? OwnerOnlyArtifactWriter.readRegularFile(at: folder.appendingPathComponent("transcript.raw.txt"),
                                                                  maximumBytes: SecureTranscriptDocumentReader.maximumBytes),
           let rawText = String(data: raw, encoding: .utf8),
           !rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return .canonical }

        return matchesCompletedLive(document.revision, in: folder) ? .completedLive : .missing
    }

    static func originalAstra(in folder: URL) throws -> (text: String, sha256: String)? {
        guard resolve(in: folder) == .canonical else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let manifest = try decoder.decode(TranscriptionPublicationManifest.self,
            from: TranscriptionArtifactPublisher.readQualityManifest(in: folder))
        let snapshot = try SecureTranscriptDocumentReader().readCanonical(in: folder, allowLegacy: false)
        guard manifest.model == "gpt-6.3-astra", manifest.reasoningEffort == "high",
              let text = String(data: snapshot.data, encoding: .utf8), manifest.quality?.matches(text) == true
        else { return nil }
        return (text, snapshot.revision.sha256)
    }

    static func matchesCompletedLive(_ revision: TranscriptDocumentRevision, in folder: URL) -> Bool {
        guard let data = try? OwnerOnlyArtifactWriter.readRegularFile(at: folder.appendingPathComponent(markerName),
                                                                      maximumBytes: 2048),
              let marker = try? JSONDecoder().decode(LiveCompletion.self, from: data) else { return false }
        return marker.version == 1 && marker.sha256 == revision.sha256
    }
}
