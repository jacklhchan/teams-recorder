import AVFoundation
import XCTest
@testable import RecorderApp

@MainActor
final class CodexPostCallTests: XCTestCase {
    private func makeFolder() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func audio(in dir: URL) throws -> URL {
        let url = dir.appendingPathComponent("synthetic.wav")
        let fmt = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let file = try AVAudioFile(forWriting: url, settings: fmt.settings)
        let b = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 120_000))
        b.frameLength = b.frameCapacity
        for c in 0..<2 {
            for i in 0..<Int(b.frameLength) { b.floatChannelData![c][i] = 0.1 * sin(Float(i) / 11) }
        }
        try file.write(from: b)
        return url
    }

    func testAstraPublishesOnlyPostCallAndPreservesBothLiveFiles() async throws {
        let dir = try makeFolder()
        let url = try audio(in: dir)
        let live = dir.appendingPathComponent("Live Transcript - Final.txt")
        let original = dir.appendingPathComponent("Live Transcript.txt")
        try Data("corrected".utf8).write(to: live)
        try Data("original".utf8).write(to: original)
        let capture = AudioChunks411()
        let service = CodexPostCallTranscriber(publisher: .init(), admission: AlwaysAllowThirdPartyProcessing.shared,
                                               seconds: 1) { data, hint in
            XCTAssertTrue(hint.contains("FortiGate"))
            XCTAssertTrue(hint.contains("Cantonese"))
            return await capture.append(data)
        }
        let result = try await service.run(audio: url, folder: dir, options: .init(prompt: "FortiGate", engine: .codex)) { _ in }
        let chunks = await capture.data
        XCTAssertEqual(chunks.count, 3)
        XCTAssertTrue(chunks.allSatisfy { $0.prefix(4) == Data("RIFF".utf8) && $0.count <= 32044 })
        XCTAssertEqual(Double(chunks.reduce(0) { $0 + $1.count - 44 }) / 32000, 2.5, accuracy: 0.01)
        XCTAssertEqual(try String(contentsOf: live, encoding: .utf8), "corrected")
        XCTAssertEqual(try String(contentsOf: original, encoding: .utf8), "original")
        XCTAssertEqual(try String(contentsOf: result.transcriptURL, encoding: .utf8), "[00:00:00] Speaker ?：part 1\n[00:00:01] Speaker ?：part 2\n[00:00:02] Speaker ?：part 3")
        XCTAssertEqual(TeamsPostMeetingTranscriptSource.resolve(in: dir), .canonical)
        let manifest = try String(contentsOf: XCTUnwrap(result.manifestURL), encoding: .utf8)
        XCTAssertTrue(manifest.contains("gpt-6.3-astra"))
        XCTAssertTrue(manifest.contains("high"))
    }

    func testNoPublicationOnMidwayPrivacyBlockOrFailure() async throws {
        let dir = try makeFolder()
        let audio = try audio(in: dir)
        let old = dir.appendingPathComponent("transcript.txt")
        try Data("prior".utf8).write(to: old)
        let policy = PrivacyModePolicy(defaults: try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)))
        let capture = AudioChunks411()
        let service = CodexPostCallTranscriber(publisher: .init(), admission: policy, seconds: 1) { data, _ in
            await policy.setEnabled(true)
            return await capture.append(data)
        }
        for _ in 0..<2 {
            do {
                _ = try await service.run(audio: audio, folder: dir, options: .init(engine: .codex)) { _ in }
                XCTFail("Blocked transcription published")
            } catch {}
        }
        let sent = await capture.data
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(try String(contentsOf: old, encoding: .utf8), "prior")
    }

    func testTimeoutRetriesOnlyFailedChunkAndPublishesInOrder() async throws {
        let dir = try makeFolder()
        let url = try audio(in: dir)
        let capture = AudioChunks411()
        let service = CodexPostCallTranscriber(publisher: .init(), admission: AlwaysAllowThirdPartyProcessing.shared,
                                               seconds: 1) { data, _ in
            let reply = await capture.append(data)
            if reply.first?.text == "part 2" { throw CodexAudioSession.Failure.timedOut }
            return reply
        }
        let result = try await service.run(audio: url, folder: dir, options: .init(engine: .codex)) { _ in }
        let sent = await capture.data
        XCTAssertEqual(sent.count, 4)
        XCTAssertEqual(sent[1], sent[2])
        XCTAssertNotEqual(sent[0], sent[2])
        let text = try String(contentsOf: result.transcriptURL, encoding: .utf8)
        XCTAssertEqual(text, "[00:00:00] Speaker ?：part 1\n[00:00:01] Speaker ?：part 3\n[00:00:02] Speaker ?：part 4")
    }

    func testTimeoutCannotRetryAfterPrivacyBlock() async throws {
        let dir = try makeFolder()
        let url = try audio(in: dir)
        let policy = PrivacyModePolicy(defaults: try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)))
        let capture = AudioChunks411()
        let service = CodexPostCallTranscriber(publisher: .init(), admission: policy, seconds: 1) { data, _ in
            _ = await capture.append(data)
            await policy.setEnabled(true)
            throw CodexAudioSession.Failure.timedOut
        }
        do {
            _ = try await service.run(audio: url, folder: dir, options: .init(engine: .codex)) { _ in }
            XCTFail("Privacy block was ignored")
        } catch { XCTAssertEqual(error as? CodexCaptionReviewError, .privacyBlocked) }
        let sent = await capture.data
        XCTAssertEqual(sent.count, 1)
    }

    func testOutOfOrderBatchPublishesInAudioOrder() async throws {
        let dir = try makeFolder()
        let url = try audio(in: dir)
        let service = CodexPostCallTranscriber(publisher: .init(), admission: AlwaysAllowThirdPartyProcessing.shared,
                                               seconds: 1, batchSize: 3) { data, _ in
            let ms = (data.count - 44) / 32
            if ms == 1000 { try await Task.sleep(for: .milliseconds(150)) }
            if ms != 1000 { XCTAssertEqual(Double(ms), 500, accuracy: 1) }
            return [.init(startMs: 0, endMs: ms, text: ms == 1000 ? "full" : "tail")]
        }
        let result = try await service.run(audio: url, folder: dir, options: .init(engine: .codex)) { _ in }
        let text = try String(contentsOf: result.transcriptURL, encoding: .utf8)
        XCTAssertEqual(text, "[00:00:00] Speaker ?：full\n[00:00:01] Speaker ?：full\n[00:00:02] Speaker ?：tail")
    }

    func testBoundedTimeoutAndPermanentFailuresPreservePriorText() async throws {
        let dir = try makeFolder()
        let url = try audio(in: dir)
        let old = dir.appendingPathComponent("transcript.txt")
        try Data("prior".utf8).write(to: old)
        for (failure, count) in [(CodexAudioSession.Failure.timedOut, 3), (.wrongModel, 1), (.loginRequired, 1)] {
            let capture = AudioChunks411()
            let service = CodexPostCallTranscriber(publisher: .init(), admission: AlwaysAllowThirdPartyProcessing.shared,
                                                   seconds: 1) { data, _ in
                _ = await capture.append(data)
                throw failure
            }
            do {
                _ = try await service.run(audio: url, folder: dir, options: .init(engine: .codex)) { _ in }
                XCTFail("Unexpected publication")
            } catch { XCTAssertEqual(error as? CodexAudioSession.Failure, failure) }
            let sent = await capture.data
            XCTAssertEqual(sent.count, count)
            XCTAssertEqual(try String(contentsOf: old, encoding: .utf8), "prior")
        }
    }

    func testLegacyCombinedTranscriptIsPreservedOnce() throws {
        let dir = try makeFolder()
        let final = dir.appendingPathComponent("Live Transcript - Final.txt")
        try Data("old live".utf8).write(to: dir.appendingPathComponent("Live Transcript.txt"))
        try TranscriptDocumentStore.save("edited live", in: dir)
        try TeamsPostMeetingTranscriptSource.preserveLegacyLive(in: dir)
        try TranscriptDocumentStore.save("new post call", in: dir)
        try TeamsPostMeetingTranscriptSource.preserveLegacyLive(in: dir)
        XCTAssertEqual(try String(contentsOf: final, encoding: .utf8), "edited live")
    }
}

private actor AudioChunks411 {
    var data = [Data]()
    func append(_ chunk: Data) -> [AstraTurn] {
        data.append(chunk)
        return [.init(startMs: 0, endMs: (chunk.count - 44) / 32, text: "part \(data.count)")]
    }
}
