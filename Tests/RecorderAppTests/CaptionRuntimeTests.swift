import Darwin
import XCTest
@testable import RecorderApp

final class CaptionRuntimeTests: XCTestCase {
    @MainActor
    func testLiveLanguageDefaultsToCantoneseAndPersistsIndependentlyOfEngine() throws {
        let suite = "caption-language-" + UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let initial = MeetingCaptions(preferences: prefs)
        XCTAssertEqual(initial.selectedLanguage, .cantonese)
        initial.selectedLanguage = .english
        initial.selectedEngine = .qwenHK
        XCTAssertEqual(initial.activeLanguage, .cantonese)
        let restored = MeetingCaptions(preferences: prefs)
        XCTAssertEqual(restored.selectedLanguage, .english)
        XCTAssertEqual(restored.selectedEngine, .qwenHK)
        restored.selectedLanguage = .mandarin
        XCTAssertEqual(MeetingCaptions(preferences: prefs).selectedLanguage, .mandarin)
        let script = URL(fileURLWithPath: "/fixture/dialogue_captions.py")
        let model = URL(fileURLWithPath: "/fixture/model")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        for language in MeetingLanguage.allCases {
            prefs.set(language.rawValue, forKey: "liveTranscriptLanguage")
            let captions = MeetingCaptions(runtimeRoot: root, preferences: prefs)
            captions.selectedLanguage = .english
            XCTAssertEqual(captions.workerArguments(script: script, model: model),
                           ["-I", "-B", script.path, LiveTranscriptEngine.qwenHK.rawValue, model.path, "--language", language.rawValue])
        }
        let speaker = root.appendingPathComponent("model/remote-speaker-campplus.onnx")
        try FileManager.default.createDirectory(at: speaker.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1]).write(to: speaker)
        let installed = MeetingCaptions(runtimeRoot: root, preferences: prefs)
        XCTAssertEqual(Array(installed.workerArguments(script: script, model: model).suffix(2)), ["--speaker-model", speaker.path])
        prefs.set("unknown", forKey: "liveTranscriptLanguage")
        XCTAssertEqual(MeetingCaptions(preferences: prefs).selectedLanguage, .cantonese)
    }

    func testConfiguredRuntimeTakesPriorityAndMissingOverrideFailsClosed() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let bin = root.appendingPathComponent("python/bin")
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        let installed = bin.appendingPathComponent("python3.13")
        try fm.createSymbolicLink(at: installed, withDestinationURL: URL(fileURLWithPath: "/bin/sh"))
        let runtime = RecorderSpeechRuntime(environment: [:])
        XCTAssertEqual(runtime.captionPython(root: root), installed)
        let missing = root.appendingPathComponent("missing")
        let custom = RecorderSpeechRuntime(environment: ["RECORDER_CAPTION_PYTHON": missing.path,
                                                        "RECORDER_CAPTION_MODEL_17": root.path])
        XCTAssertNil(custom.captionPython(root: root))
        XCTAssertEqual(custom.captionModel(root: root, engine: .qwenHK17).path, root.path)
    }

    func testVersionMatchedAlignmentDiscoveryAndExplicitMissingRuntime() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let model = root.appendingPathComponent("Alignment Models/" + QwenTranscriptReviewAligner.modelName)
        let runtimes = root.appendingPathComponent("oMLX.app/Contents/Resources/Python")
        let bin = runtimes.appendingPathComponent("cpython-3.12/bin")
        let modules = runtimes.appendingPathComponent("framework-mlx-base/lib/python3.12/site-packages")
        for directory in [model, bin, modules] { try fm.createDirectory(at: directory, withIntermediateDirectories: true) }
        try Data().write(to: model.appendingPathComponent("config.json"))
        let python = bin.appendingPathComponent("python3.12")
        try fm.createSymbolicLink(at: python, withDestinationURL: URL(fileURLWithPath: "/bin/sh"))
        let runtime = RecorderSpeechRuntime(environment: [:], applicationRoots: [root])
        let actual = try XCTUnwrap(runtime.alignment(support: root))
        XCTAssertEqual(actual.python, python)
        XCTAssertEqual(actual.packages?.path, modules.path)
        let missing = RecorderSpeechRuntime(environment: ["RECORDER_ALIGNMENT_PYTHON": "/missing/python"], applicationRoots: [root])
        XCTAssertNil(missing.alignment(support: root))
    }

    @MainActor
    func testCaptionWindowDoesNotRetainItsModel() {
        weak var observed: MeetingCaptions?
        autoreleasepool {
            let captions = MeetingCaptions(preferences: UserDefaults(suiteName: UUID().uuidString)!)
            observed = captions
            captions.showWindow()
        }
        XCTAssertNil(observed)
    }

    func testReviewedFilePrefersNewNameAndCanOpenLegacyDraft() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let old = root.appendingPathComponent("Live Transcript - Codex.txt")
        try Data("first".utf8).write(to: old)
        XCTAssertEqual(TranscriptDocumentStore.reviewedDraftURL(in: root), old)
        let reviewed = root.appendingPathComponent("Live Transcript - Reviewed.txt")
        try Data("second".utf8).write(to: reviewed)
        XCTAssertEqual(TranscriptDocumentStore.reviewedDraftURL(in: root), reviewed)
    }

    func testOwnedGroupCleanupReachesDescendantWhileOtherWorkerSurvives() throws {
        let unrelated = Process()
        unrelated.executableURL = URL(fileURLWithPath: "/bin/sleep")
        unrelated.arguments = ["20"]
        try unrelated.run()
        defer { unrelated.terminate(); unrelated.waitUntilExit() }
        let input = Pipe(), output = Pipe()
        let worker = try OwnedCaptionWorker(executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "trap '' TERM; sleep 20 & echo $!; wait"], input: input, output: output)
        defer { worker.stop() }
        let child = try XCTUnwrap(Int32(String(decoding: output.fileHandleForReading.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)))
        XCTAssertEqual(getpgid(child), worker.pid)
        worker.stop()
        worker.stop()
        let deadline = Date().addingTimeInterval(3)
        while kill(child, 0) == 0 && Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        XCTAssertEqual(kill(child, 0), -1)
        XCTAssertTrue(unrelated.isRunning)
    }

    @MainActor
    func testIncrementalDeltaEventsConvertAndRollbackWithoutRebuildingPriorLines() throws {
        let suite = "caption-delta-" + UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let captions = MeetingCaptions(preferences: prefs)
        let gen = UUID()

        try captions.applyEventJSONForTesting(Data(#"""
            {"delta":true,"keepCommitted":0,"appendedCommitted":[{"id":"10:0","speaker":"我","text":"开会"}],"pendingRows":[{"id":"20:1","speaker":"對方","text":"收到"}]}
            """#.utf8), id: gen)
        XCTAssertEqual(captions.turns.confirmedText, "我：開會")
        XCTAssertEqual(captions.displayedConfirmed, "我：開會")
        XCTAssertEqual(captions.displayedPartial, "對方：收到")

        // Partial-only update keeps confirmed text unchanged and updates partial.
        try captions.applyEventJSONForTesting(Data(#"""
            {"delta":true,"keepCommitted":1,"appendedCommitted":[],"pendingRows":[{"id":"20:1","speaker":"對方","text":"收到了"}]}
            """#.utf8), id: gen)
        XCTAssertEqual(captions.turns.confirmedText, "我：開會")
        XCTAssertEqual(captions.displayedPartial, "對方：收到了")

        // Rollback + re-commit with an inserted earlier turn.
        try captions.applyEventJSONForTesting(Data(#"""
            {"delta":true,"keepCommitted":0,"appendedCommitted":[{"id":"5:1","speaker":"對方","text":"你好"},{"id":"10:0","speaker":"我","text":"开会"}],"pendingRows":[]}
            """#.utf8), id: gen)
        XCTAssertEqual(captions.turns.confirmedText, "對方：你好\n我：開會")
        XCTAssertEqual(captions.displayedConfirmed, "對方：你好\n我：開會")
        XCTAssertEqual(captions.displayedPartial, "")
    }

    @MainActor
    func testChangeLanguagePersistsSelectionWhenIdle() throws {
        let suite = "caption-change-lang-" + UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let captions = MeetingCaptions(preferences: prefs)
        XCTAssertEqual(captions.selectedLanguage, .cantonese)
        captions.changeLanguage(.english)
        XCTAssertEqual(captions.selectedLanguage, .english)
        XCTAssertEqual(prefs.string(forKey: "liveTranscriptLanguage"), "en")
        captions.changeLanguage(.cantonese)
        XCTAssertEqual(captions.selectedLanguage, .cantonese)
        XCTAssertEqual(prefs.string(forKey: "liveTranscriptLanguage"), "yue")
    }
}

extension TranscriptReviewClientTests {
    @MainActor
    func testLiveRevisionUsesSelectedLLMAndBlocksAfterPrivacyEnabled() async throws {
        let settings = UserDefaults(suiteName: UUID().uuidString)!
        let privacy = PrivacyModePolicy(defaults: settings)
        let transport = CaptionFixtureTransport()
        let snapshot = try OpenAICompatibleProviderSnapshot.validated(profile: .hktValidated(groupID: "77", asrModel: "speech", llmModel: "fixture-llm", language: "yue", prompt: ""), apiKey: "fixture-key")
        let provider = CaptionRevisionProvider(transport: transport)
        let batch = CaptionRevisionBatch(preceding: [], targets: [.init(id: 0, prefix: "我：", text: "example")], following: [])
        let review = provider.reviewer(snapshot: snapshot, privacy: privacy, language: .english)
        let response = try await review(batch)
        XCTAssertEqual(response.first?.text, "Example")
        let requests = await transport.requests
        let request = try XCTUnwrap(requests.first)
        XCTAssertEqual(request.url, snapshot.profile.baseURL.appendingPathComponent("chat/completions"))
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-API-KEY"), "fixture-key")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(request.httpBody)) as? [String: Any])
        XCTAssertEqual(body["model"] as? String, "fixture-llm")
        XCTAssertEqual((body["response_format"] as? [String: String])?["type"], "json_object")
        let messages = try XCTUnwrap(body["messages"] as? [[String: String]])
        let instructions = try XCTUnwrap(messages.first?["content"])
        XCTAssertTrue(instructions.contains("English"))
        XCTAssertFalse(instructions.contains("香港粵語 ASR 校對員"))
        privacy.setEnabled(true)
        do { _ = try await review(batch); XCTFail("Local Only must block transport") } catch {}
        let after = await transport.requests
        XCTAssertEqual(after.count, 1)
    }
    @MainActor
    func testLiveReviewRetriesUnsupportedJSONFormatOnceAndRejectsUnrelatedFailures() async throws {
        let privacy = PrivacyModePolicy(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let profile = try OpenAICompatibleProviderProfile.hktValidated(groupID: "77", asrModel: "s", llmModel: "l", language: "yue", prompt: "")
        let snapshot = try OpenAICompatibleProviderSnapshot.validated(profile: profile, apiKey: "fixture")
        let batch = CaptionRevisionBatch(preceding: [], targets: [.init(id: 0, prefix: "", text: "example")], following: [])
        for message in ["Unsupported parameter: response_format", "invalid model"] {
            let transport = CaptionFixtureTransport(firstError: message)
            let review = CaptionRevisionProvider(transport: transport).reviewer(snapshot: snapshot, privacy: privacy, language: .english)
            if message.contains("response_format") {
                let edits = try await review(batch)
                XCTAssertEqual(edits.first?.text, "Example")
                let requests = await transport.requests
                XCTAssertEqual(requests.count, 2)
                let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(requests.last?.httpBody)) as? [String: Any])
                XCTAssertNil(body["response_format"])
            } else {
                do { _ = try await review(batch); XCTFail("Unexpected retry") } catch {}
                let calls = await transport.requests.count
                XCTAssertEqual(calls, 1)
            }
        }
    }

}

private actor CaptionFixtureTransport: ProviderHTTPTransport {
    var requests: [URLRequest] = []
    let firstError: String?
    init(firstError: String? = nil) { self.firstError = firstError }
    func response(for request: URLRequest, maximumBodyBytes: Int) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        if let firstError, requests.count == 1 {
            return (try JSONSerialization.data(withJSONObject: ["error": ["message": firstError]]),
                    HTTPURLResponse(url: request.url!, statusCode: 400, httpVersion: nil, headerFields: nil)!)
        }
        let reply = #"{"edits":[{"id":0,"text":"Example"}]}"#
        let envelope = ["choices": [["finish_reason": "stop", "message": ["content": "```json\n" + reply + "\n```"]]]]
        return (try JSONSerialization.data(withJSONObject: envelope), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
}
