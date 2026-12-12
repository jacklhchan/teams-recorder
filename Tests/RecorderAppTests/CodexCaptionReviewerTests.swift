import Darwin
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

    func testCodexNotesProofreadThenStructureActionsWithoutChangingAttribution() async throws {
        let (runner, root) = try fixture(respond + "\n" + #"""
        if /usr/bin/grep -q '"targets"' schema.json; then exit 2; fi
        if /usr/bin/grep -q '"edits"' schema.json; then
            /usr/bin/grep -q 'Swich' || exit 3
            echo '{"edits":[{"id":0,"text":"Switch."},{"id":1,"text":"Review uplink."}]}' > "$out"
        else
            /usr/bin/grep -q 'Switch.' || exit 4
            /usr/bin/grep -q 'Technical' instructions.txt || exit 5
            echo '{"highlights":["Uplink"],"decisions":[],"actions":[{"task":"Review uplink","owner":"Test A","deadline":""}],"questions":[]}' > "$out"
        fi
        """#)
        let draft = try await runner.meetingNotes(
            "00:05 我：Swich.\n00:08 對方 2：Review uplink.\n", language: .english,
            template: .technical, privacy: policy())
        XCTAssertTrue(draft.contains("00:05 我：Switch.\n00:08 對方 2：Review uplink."))
        XCTAssertTrue(draft.contains("Review uplink | Test A | —"))
        XCTAssertTrue(draft.contains("Technical"))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["codex"])
    }

    func testNotesRejectsProofreaderInventingSpeakerOrNewRow() async throws {
        let (runner, _) = try fixture(respond + "\n" + #"""
        echo '{"edits":[{"id":0,"text":"Speaker 4: New person"}]}' > "$out"
        """#)
        do {
            _ = try await runner.meetingNotes("00:05 我：Swich.", language: .english,
                                              template: .internalMeeting, privacy: policy())
            XCTFail()
        } catch { XCTAssertEqual(error as? CodexCaptionReviewError, .invalidResponse) }
    }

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

    func testCancelledReviewStopsCLIAndHelperAndCanReviewAgain() async throws {
        try await checkInterruptedReview(cancel: true)
    }

    func testTimedOutReviewStopsCLIAndHelperAndCanReviewAgain() async throws {
        try await checkInterruptedReview(cancel: false)
    }

    private func checkInterruptedReview(cancel: Bool) async throws {
        // Keep the real subprocesses identifiable even if the CLI gets killed before wait returns.
        let script = #"""
        if [ ! -f ../pids ]; then
            trap '' TERM
            /bin/sleep 12 &
            helper=$!
            echo "$$ $helper" > ../starting
            mv ../starting ../pids
            wait "$helper"
            exit 1
        fi
        """# + "\n" + respond + "\n" + #"echo '{"edits":[{"id":7,"text":"Recovered."}]}' > "$out""#
        let (runner, root) = try fixture(script, timeout: cancel ? .seconds(10) : .seconds(1))
        let privacy = policy()
        let started = root.appendingPathComponent("pids")
        let finished = expectation(description: "Interrupted review returned within its cleanup budget")
        let task = Task {
            defer { finished.fulfill() }
            do {
                _ = try await runner.review(batch, privacy: privacy, language: .english)
                XCTFail("The interrupted review returned edits")
            } catch {
                if cancel { XCTAssertTrue(error is CancellationError) }
                else { XCTAssertEqual(error as? CodexCaptionReviewError, .timedOut) }
            }
        }
        defer { task.cancel() }
        let startupDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !FileManager.default.fileExists(atPath: started.path), ContinuousClock.now < startupDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let pids = try String(contentsOf: started, encoding: .utf8).split(whereSeparator: \.isWhitespace)
            .compactMap { pid_t($0) }
        XCTAssertEqual(pids.count, 2)
        if cancel { task.cancel() }
        await fulfillment(of: [finished], timeout: 3)

        func hasExited(_ pid: pid_t) -> Bool {
            Darwin.kill(pid, 0) == -1 && errno == ESRCH
        }
        let exitDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !pids.allSatisfy(hasExited), ContinuousClock.now < exitDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(pids.allSatisfy(hasExited), "CLI or helper still exists")
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: root.path)), ["codex", "pids"])
        let edits = try await runner.review(batch, privacy: privacy, language: .english)
        XCTAssertEqual(edits.map(\.text), ["Recovered."])
    }
}
