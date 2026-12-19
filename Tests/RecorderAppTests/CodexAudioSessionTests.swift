import Foundation
import XCTest
@testable import RecorderApp

final class CodexAudioSessionTests: XCTestCase {
    // The test double speaks only the four JSON-RPC requests we need. No account or provider is used.
    // CI can take longer to start the subprocess or drain the 20 MB flood fixture.
    // Protocol tests must exercise rejection, not accidentally race a short timeout.
    private func client(_ mode: String = "success", timeout: Duration = .seconds(30)) throws -> CodexAudioSession {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent(mode)
        try #"""
        #!/usr/bin/python3 -I
        import sys, json, os, time, base64
        mode = os.path.basename(sys.argv[0])
        assert sys.argv[1:4] == ["app-server", "--listen", "stdio://"]
        assert "synthetic" not in " ".join(sys.argv)
        assert "OPENAI_API_KEY" not in os.environ
        assert os.stat(".").st_mode & 0o777 == 0o700
        assert "permissions.recorder.network.enabled=false" in sys.argv and "hooks" in sys.argv
        def emit(x):
            print(json.dumps(x),flush=True)
        def accept(method, result):
            req=json.loads(sys.stdin.readline())
            assert req["method"]==method
            if result is not None:
                emit({"id":req["id"], "result":result})
            return req["params"]
        accept("initialize",{})
        accept("initialized",None)
        accept("account/read",{"account":{"type":"apiKey" if mode=="wrongLogin" else "chatgpt"}})
        thread=accept("thread/start",{"model":"wrong" if mode=="wrongModel" else "gpt-6.3-astra","modelProvider":"openai","thread":{"id":"thread","ephemeral":True},"approvalPolicy":"never"})
        assert thread["model"]=="gpt-6.3-astra" and thread["ephemeral"] is True
        assert thread["approvalPolicy"]=="never" and thread["modelProvider"]=="openai"
        if mode=="blocked":
            time.sleep(15)
        if mode=="flood":
            print("A"*20000000,flush=True)
        turn=accept("turn/start",{"turn":{"id":"turn"}})
        assert turn["threadId"]=="thread" and turn["effort"]=="high"
        assert turn["outputSchema"]["required"]==["turns"]
        hint,audio=turn["input"]
        assert hint["type"]=="text" and "synthetic" in hint["text"]
        assert audio["type"]=="audio" and audio["url"].startswith("data:audio/wav;base64,")
        assert base64.b64decode(audio["url"].split(",")[1]) == b"wav"
        text="broken" if mode=="broken" else json.dumps({"turns":[] if mode=="silence" else [{"startMs":100,"endMs":2200,"text":"廣東話 test"}]})
        emit({"method":"item/completed","params":{"threadId":"thread","turnId":"other" if mode=="stale" else "turn","item":{"type":"agentMessage","text":text}}})
        emit({"method":"turn/completed","params":{"threadId":"thread","turn":{"id":"turn","status":"failed" if mode=="failed" else "completed"}}})
        """#.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        return .init(executable: executable, timeout: timeout)
    }

    private let wav = Data("wav".utf8)

    func testStructuredHighEffortAudioAndSilence() async throws {
        let text = try await client().transcribe(wav: wav, guidance: "synthetic")
        XCTAssertEqual(text, [AstraTurn(startMs: 100, endMs: 2200, text: "廣東話 test")])
        let silence = try await client("silence").transcribe(wav: wav, guidance: "synthetic")
        XCTAssertTrue(silence.isEmpty)
    }

    func testRejectsWrongAccountAndModelBeforeSendingAudio() async throws {
        for (mode, expected) in [("wrongLogin", CodexAudioSession.Failure.loginRequired), ("wrongModel", .wrongModel)] {
            let session = try client(mode)
            do { _ = try await session.transcribe(wav: wav, guidance: "synthetic"); XCTFail(mode) }
            catch { XCTAssertEqual(error as? CodexAudioSession.Failure, expected, mode) }
        }
    }

    func testInvalidOrUncommittedRepliesCannotPublish() async throws {
        let cases: [(String, CodexAudioSession.Failure)] = [
            ("broken", .invalidResponse), ("failed", .unavailable),
            ("stale", .invalidResponse), ("flood", .invalidResponse),
        ]
        for (mode, expected) in cases {
            let session = try client(mode)
            do { _ = try await session.transcribe(wav: wav, guidance: "synthetic"); XCTFail(mode) }
            catch { XCTAssertEqual(error as? CodexAudioSession.Failure, expected, mode) }
        }
    }

    func testTimeoutAndCancellationBoundBlockedUpload() async throws {
        let session = try client("blocked", timeout: .seconds(1))
        let data = Data(repeating: 1, count: 1_000_000)
        let start = ContinuousClock.now
        do { _ = try await session.transcribe(wav: data, guidance: "synthetic"); XCTFail() }
        catch { XCTAssertEqual(error as? CodexAudioSession.Failure, .timedOut) }
        let blocked = try client("blocked", timeout: .seconds(5))
        let task = Task { try await blocked.transcribe(wav: data, guidance: "synthetic") }
        try await Task.sleep(for: .milliseconds(400))
        task.cancel()
        do { _ = try await task.value; XCTFail() }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertLessThan(start.duration(to: .now), .seconds(4))
    }
}
