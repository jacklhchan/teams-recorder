import Foundation
import XCTest
@testable import RecorderApp

@MainActor
final class CodexCaptionReviewerTests: XCTestCase {
    private let batch = CaptionRevisionBatch(preceding: [], targets: [.init(id: 7, prefix: "", text: "synthetic sample")], following: [])

    private func fixture(_ body: String, login: String = "Logged in using ChatGPT", timeout: Duration = .seconds(3)) throws -> (CodexCaptionReviewer, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let cli = root.appendingPathComponent("codex")
        try """
        #!/bin/sh
        if [ "$1" = "login" ]; then echo '\(login)' >&2; exit 0; fi
        \(body)
        """.write(to: cli, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        return (CodexCaptionReviewer(executable: cli, temporaryRoot: root, timeout: timeout), root)
    }

    private func policy(_ blocked: Bool = false) -> PrivacyModePolicy {
        let policy = PrivacyModePolicy(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        policy.setEnabled(blocked)
        return policy
    }

    private let respond = #"""
    out=''
    while [ "$#" -gt 0 ]; do
      if [ "$1" = "-o" ]; then shift; out="$1"; fi
      shift
    done
    """#

    func testReviewSendsBatchOnStdinInPrivateDirectoryAndReturnsEdits() async throws {
        let (runner, root) = try fixture(#"""
        [ "$(/usr/bin/stat -f %Lp .)" = 700 ] || exit 1
        case "$*" in *"synthetic sample"*|*"sqlite_home="*) exit 1;; esac
        for flag in --ephemeral --ignore-user-config --ignore-rules gpt-6.2-sol 'model_reasoning_effort="low"' 'log_dir=' 'default_permissions="recorder"' 'permissions.recorder.filesystem={":root"="deny"}' shell_tool unified_exec plugins apps hooks; do
          case "$*" in *"$flag"*) ;; *) exit 1;; esac
        done
        /usr/bin/grep -q 'synthetic sample' || exit 1
        """# + "\n" + respond + "\n" + #"echo '{"edits":[{"id":7,"text":"Synthetic sample."}]}' > "$out""#)
        let edits = try await runner.review(batch, privacy: policy(), language: .english)
        XCTAssertEqual(edits.map(\.text), ["Synthetic sample."])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["codex"])
    }

    func testRejectsWrongTargetAndCleansUp() async throws {
        let (runner, root) = try fixture(respond + "\n" + #"echo '{"edits":[{"id":8,"text":"Wrong row"}]}' > "$out""#)
        do { _ = try await runner.review(batch, privacy: policy(), language: .english); XCTFail() }
        catch { XCTAssertEqual(error as? CodexCaptionReviewError, .invalidResponse) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["codex"])
    }

    func testOversizeInputAndResponsesAreRejected() async throws {
        let tooLarge = CaptionRevisionBatch(preceding: [], targets: [.init(id: 1, prefix: "", text: String(repeating: "a", count: 96 * 1024))], following: [])
        let (runner, root) = try fixture(respond + "\n" + #"/usr/bin/head -c 131073 /dev/zero > "$out""#)
        do { _ = try await runner.review(tooLarge, privacy: policy(), language: .english); XCTFail() }
        catch { XCTAssertEqual(error as? CodexCaptionReviewError, .tooLarge) }
        do { _ = try await runner.review(batch, privacy: policy(), language: .english); XCTFail() }
        catch { XCTAssertEqual(error as? CodexCaptionReviewError, .invalidResponse) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["codex"])
    }

    func testNonzeroExitDiscardsPartialResultAndPrivateDiagnostics() async throws {
        let (runner, _) = try fixture(respond + "\n" + #"""
        echo '{"edits":[{"id":7,"text":"Partial reply"}]}' > "$out"
        echo 'PRIVATE_DIAGNOSTIC' >&2
        exit 1
        """#)
        do { _ = try await runner.review(batch, privacy: policy(), language: .english); XCTFail() }
        catch {
            XCTAssertEqual(error as? CodexCaptionReviewError, .unavailable)
            XCTAssertFalse(error.localizedDescription.contains("PRIVATE_DIAGNOSTIC"))
        }
    }

    func testRequiresChatGPTLoginBeforeSending() async throws {
        let (runner, root) = try fixture("touch ../did-send", login: "Logged in using an API key")
        do { _ = try await runner.review(batch, privacy: policy(), language: .english); XCTFail() }
        catch { XCTAssertEqual(error as? CodexCaptionReviewError, .loginRequired) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["codex"])
    }

    func testPrivacyBlocksBeforeLaunch() async throws {
        let (runner, _) = try fixture("exit 0")
        do { _ = try await runner.review(batch, privacy: policy(true), language: .english); XCTFail() }
        catch { XCTAssertEqual(error as? CodexCaptionReviewError, .privacyBlocked) }
    }

    func testTimeoutAndCancellationTerminateUncooperativeProcessAndCleanUp() async throws {
        for cancel in [false, true] {
            let (runner, root) = try fixture("trap '' TERM; touch ../started; while :; do :; done", timeout: cancel ? .seconds(30) : .milliseconds(400))
            let privacy = policy()
            let task = Task { try await runner.review(batch, privacy: privacy, language: .english) }
            if cancel {
                for _ in 0..<100 {
                    if FileManager.default.fileExists(atPath: root.appendingPathComponent("started").path) { break }
                    try await Task.sleep(for: .milliseconds(20))
                }
                XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("started").path))
                task.cancel()
            }
            do { _ = try await task.value; XCTFail() }
            catch {
                if cancel { XCTAssertTrue(error is CancellationError) }
                else { XCTAssertEqual(error as? CodexCaptionReviewError, .timedOut) }
            }
            XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: root.path)), ["codex", "started"])
        }
    }
}
