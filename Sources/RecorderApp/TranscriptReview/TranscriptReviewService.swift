@preconcurrency import AVFoundation
import Combine
import Foundation

protocol TranscriptReviewClipTranscribing: Sendable {
    func transcribe(source: URL, range: TranscriptReviewAudioRange, prompt: String,
                    snapshot: OpenAICompatibleProviderSnapshot) async throws -> String
}

private struct ReviewTimeoutTransport: ProviderHTTPTransport {
    func response(for request: URLRequest, maximumBodyBytes: Int) async throws -> (Data, HTTPURLResponse) {
        var bounded = request; bounded.timeoutInterval = 120
        return try await URLSessionProviderHTTPTransport().response(for: bounded, maximumBodyBytes: maximumBodyBytes)
    }
}

struct TranscriptReviewClipTranscriber: TranscriptReviewClipTranscribing {
    let client: any ProviderTranscriptionRequesting
    init(client: any ProviderTranscriptionRequesting = OpenAICompatibleTranscriptionClient(
        transport: ReviewTimeoutTransport(), retryPolicy: .init(maximumAttempts: 1))) { self.client = client }

    func transcribe(source: URL, range: TranscriptReviewAudioRange, prompt: String,
                    snapshot: OpenAICompatibleProviderSnapshot) async throws -> String {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("recorder-review-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let clip = folder.appendingPathComponent("clip.m4a")
        try await Self.export(source: source, output: clip, range: range)
        try Task.checkCancellation()
        let size = try clip.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? .max
        guard size > 0, size <= OpenAICompatibleTranscriptionClient.maximumAudioBytes else { throw TranscriptReviewError.tooLarge }
        let data = try Data(contentsOf: clip)
        let result = try await client.transcribe(audioData: data, fileName: "clip.m4a", snapshot: snapshot, prompt: prompt)
        try Task.checkCancellation()
        guard !result.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw TranscriptReviewError.invalidOutput }
        return FoundationTraditionalChineseConverter().convert(result.text)
    }

    static func export(source: URL, output: URL, range: TranscriptReviewAudioRange) async throws {
        try Task.checkCancellation()
        let asset = AVURLAsset(url: source)
        guard !(try await asset.loadTracks(withMediaType: .audio)).isEmpty else { throw TranscriptReviewError.invalidRange }
        let duration = CMTimeGetSeconds(try await asset.load(.duration))
        _ = try TranscriptReviewAudioRange.validated(start: range.start, end: range.end, duration: duration)
        guard let exporter = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
            throw TranscriptionChunkingError.cannotCreateExporter
        }
        exporter.timeRange = CMTimeRange(start: CMTime(seconds: range.start, preferredTimescale: 48_000),
                                         duration: CMTime(seconds: range.end - range.start, preferredTimescale: 48_000))
        try await exporter.export(to: output, as: .m4a)
        try Task.checkCancellation()
    }
}

@MainActor
final class TranscriptReviewService {
    let privacy: PrivacyModePolicy
    let analyzer: any TranscriptReviewAnalyzing
    let clips: any TranscriptReviewClipTranscribing
    let aligner: any TranscriptReviewAligning
    private let repository: any OpenAICompatibleProviderManaging
    init(repository: any OpenAICompatibleProviderManaging, privacy: PrivacyModePolicy,
         analyzer: any TranscriptReviewAnalyzing = TranscriptReviewPipeline(),
         clips: any TranscriptReviewClipTranscribing = TranscriptReviewClipTranscriber(),
         aligner: (any TranscriptReviewAligning)? = nil) {
        self.repository = repository; self.privacy = privacy; self.analyzer = analyzer; self.clips = clips
        self.aligner = aligner ?? QwenTranscriptReviewAligner(language: {
            let profile = try repository.loadProfile(for: repository.activeProviderKind())
            return profile.flatMap { MeetingLanguage(rawValue: $0.language) } ?? .cantonese
        })
    }
    func snapshot() throws -> OpenAICompatibleProviderSnapshot {
        guard privacy.admitThirdPartyProcessing() == .allowed else { throw TranscriptReviewError.unavailable }
        return try repository.snapshot()
    }
    func admit() throws {
        try Task.checkCancellation()
        guard privacy.admitThirdPartyProcessing() == .allowed else { throw TranscriptReviewError.unavailable }
    }

    nonisolated static func prepare(session: RecordingSession, draft: String) throws -> TranscriptReviewDocument {
        guard !draft.isEmpty, draft.utf8.count <= 256_000 else { throw TranscriptReviewError.tooLarge }
        let canonical = try SecureTranscriptDocumentReader().readCanonical(in: session.folderURL, allowLegacy: true)
        let audio = try session.recordingURL.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey])
        guard audio.isRegularFile == true, audio.isSymbolicLink != true,
              let bytes = audio.fileSize, let modified = audio.contentModificationDate else { throw TranscriptReviewError.unsafeArtifact }
        let savedProgress = try TranscriptReviewStore.load(in: session.folderURL)
        var sources = TranscriptReviewSource.make(text: draft, quality: TranscriptQualityReport.load(from: session.folderURL))
        if let saved = savedProgress, saved.recordingPath == session.recordingURL.path,
           saved.recordingBytes == bytes, saved.recordingModifiedAt == modified,
           let rebased = rebasedSources(saved: saved, draft: draft) {
            sources = rebased
        }
        if let saved = savedProgress, saved.version == 1,
           saved.baseRevision == canonical.revision, saved.baseline == draft,
           saved.recordingPath == session.recordingURL.path, saved.recordingBytes == bytes,
           saved.recordingModifiedAt == modified, saved.sources == sources {
            if let analysis = saved.analysis { _ = try analysis.validated(sources: sources) }
            for decision in saved.decisions {
                _ = try TranscriptReviewAnalysis(topic: "review", keywords: [], questions: [], issues: [decision.issue]).validated(sources: sources)
            }
            // Unfinished edits may conflict or be temporarily blank. Keep them
            // editable on restore; validate the selected patch set at commit.
            return saved
        }
        return .init(version: 1, recordingPath: session.recordingURL.path, recordingBytes: bytes,
                     recordingModifiedAt: modified, baseSHA256: canonical.revision.sha256,
                     baseByteCount: canonical.revision.byteCount, baseline: draft,
                     originalCanonical: String(decoding: canonical.data, as: UTF8.self), sources: sources)
    }

    /// A committed review may change text while the original ASR chunk bounds
    /// remain useful context for forced alignment. Rebase ONLY by the exact
    /// accepted patches and exact final string, never by text-length ratios.
    nonisolated static func rebasedSources(saved: TranscriptReviewDocument, draft: String) -> [TranscriptReviewSource]? {
        guard saved.sources.map(\.text).joined() == saved.baseline else { return nil }
        // Restoring uncommitted review progress uses its unchanged baseline.
        if draft == saved.baseline { return saved.sources }
        guard (try? saved.revised(current: saved.baseline)) == draft else { return nil }
        var result: [TranscriptReviewSource] = []; var offset = 0
        for source in saved.sources {
            let patches = saved.decisions.filter { $0.accepted && $0.issue.sourceID == source.id && $0.replacement != $0.issue.quote }.compactMap { decision -> TranscriptReviewPatch? in
                guard let range = TranscriptReviewSource.uniqueRange(of: decision.issue.quote, in: source.text) else { return nil }
                return .init(location: range.location, length: range.length, original: decision.issue.quote, replacement: decision.replacement)
            }
            guard let text = try? TranscriptReviewPatch.applying(patches, to: source.text, baseline: source.text) else { return nil }
            result.append(.init(id: source.id, text: text, location: offset, start: source.start, end: source.end))
            offset += text.utf16.count
        }
        return result.map(\.text).joined() == draft ? result : nil
    }

    nonisolated static func validateAudio(_ document: TranscriptReviewDocument) throws {
        let attributes = try URL(fileURLWithPath: document.recordingPath).resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        guard attributes.fileSize == document.recordingBytes,
              attributes.contentModificationDate == document.recordingModifiedAt else { throw TranscriptReviewError.stale }
    }
}
