import Darwin
import Foundation

enum CodexCaptionReviewError: LocalizedError, Equatable {
    case missingCLI, loginRequired, timedOut, unavailable, invalidResponse, privacyBlocked, tooLarge

    var errorDescription: String? {
        switch self {
        case .missingCLI: return "搵唔到 Codex CLI。請安裝 ChatGPT 或 Codex CLI，再試一次。"
        case .loginRequired: return "請先用 ChatGPT 帳戶登入 Codex，再試一次。"
        case .timedOut: return "Codex 校訂逾時，請再試一次。"
        case .unavailable: return "Codex 未能完成校訂，請檢查網絡及帳戶能否使用 GPT-6.2 Sol，再試一次。"
        case .invalidResponse: return "Codex 回覆格式或字幕編號有誤，已保留原文。"
        case .privacyBlocked: return "已開啟 Privacy Mode，無法將字幕交畀 Codex 校訂。"
        case .tooLarge: return "今批字幕超過 Codex 校訂大小限制。"
        }
    }
}

/// Runs the user's signed-in CLI. Only the structured caption batch goes on stdin.
/// The child never inherits Recorder's provider credentials or working directory.
struct CodexCaptionReviewer: Sendable {
    let executable: URL
    var temporaryRoot = FileManager.default.temporaryDirectory
    var timeout: Duration = .seconds(45)

    static func makeReviewer(privacy: PrivacyModePolicy, language: MeetingLanguage) throws -> LiveTranscriptRevision.Reviewer {
        let runner = try installed()
        return { batch in try await runner.review(batch, privacy: privacy, language: language) }
    }

    static func installed() throws -> Self {
        let chatGPTCLI = "ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex"
        let candidates = ["/Applications/" + chatGPTCLI,
                          FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/" + chatGPTCLI).path,
                          "/Applications/Codex.app/Contents/Resources/codex",
                          "/opt/homebrew/bin/codex", "/usr/local/bin/codex"]
        guard let path = candidates.first(where: FileManager.default.isExecutableFile(atPath:)) else {
            throw CodexCaptionReviewError.missingCLI
        }
        return Self(executable: URL(fileURLWithPath: path))
    }

    func review(_ batch: CaptionRevisionBatch, privacy: PrivacyModePolicy, language: MeetingLanguage) async throws -> [CaptionRevisionBatch.Edit] {
        try await checkAdmission(privacy)
        let payload = try JSONEncoder().encode(batch)
        let data = try await runStructured(payload, schema: Self.schema,
                                           instructions: CaptionRevisionProvider.instructions(for: language),
                                           privacy: privacy)
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data),
              reply.edits.map(\.id) == batch.targets.map(\.id),
              reply.edits.allSatisfy({ !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            throw CodexCaptionReviewError.invalidResponse
        }
        return reply.edits
    }

    func runStructured(_ payload: Data, schema schemaText: String, instructions instructionText: String,
                       privacy: PrivacyModePolicy) async throws -> Data {
        try await checkAdmission(privacy)
        guard payload.count <= 96 * 1024 else { throw CodexCaptionReviewError.tooLarge }
        let directory = temporaryRoot.appendingPathComponent("Recorder-Codex-" + UUID().uuidString, isDirectory: true)
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? fm.removeItem(at: directory) }

            let statusURL = directory.appendingPathComponent("login-status")
            guard fm.createFile(atPath: statusURL.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                throw CodexCaptionReviewError.unavailable
            }
            let statusHandle = try FileHandle(forWritingTo: statusURL)
            defer { try? statusHandle.close() }
            let status = try await run(["login", "status"], in: directory, output: statusHandle, timeout: min(timeout, .seconds(8)))
            let statusText = String(decoding: try Self.read(statusURL, maximum: 8192), as: UTF8.self)
            guard status == 0, statusText.split(whereSeparator: \.isNewline).contains("Logged in using ChatGPT") else {
                throw CodexCaptionReviewError.loginRequired
            }
            try fm.removeItem(at: statusURL)

            let schema = directory.appendingPathComponent("schema.json")
            try schemaText.write(to: schema, atomically: true, encoding: .utf8)
            let instructions = directory.appendingPathComponent("instructions.txt")
            try instructionText.write(to: instructions, atomically: true, encoding: .utf8)
            let result = directory.appendingPathComponent("response.json")
            let input = directory.appendingPathComponent("stdin")
            guard fm.createFile(atPath: input.path, contents: payload, attributes: [.posixPermissions: 0o600]) else {
                throw CodexCaptionReviewError.unavailable
            }
            let inputHandle = try FileHandle(forReadingFrom: input)
            defer { try? inputHandle.close() }
            try fm.removeItem(at: input)
            let args = Self.arguments(instructions: instructions, schema: schema, result: result)
            try await checkAdmission(privacy)
            guard try await run(args, in: directory, input: inputHandle, timeout: timeout) == 0 else {
                throw CodexCaptionReviewError.unavailable
            }
            try await checkAdmission(privacy)
            guard let data = try? Self.read(result, maximum: 128 * 1024) else {
                throw CodexCaptionReviewError.invalidResponse
            }
            return data
        } catch let error as CodexCaptionReviewError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw CodexCaptionReviewError.unavailable
        }
    }

    private struct Reply: Decodable { let edits: [CaptionRevisionBatch.Edit] }
    private static let schema = #"""
    {"type":"object","properties":{"edits":{"type":"array","items":{"type":"object","properties":{"id":{"type":"integer"},"text":{"type":"string"}},"required":["id","text"],"additionalProperties":false}}},"required":["edits"],"additionalProperties":false}
    """#

    private static func arguments(instructions: URL, schema: URL, result: URL) -> [String] {
        // Absolute paths start with '/', so the CLI's key=value parser treats them as raw strings.
        // Keep the account state DB. Pointing sqlite_home at a new directory rebuilds its index every batch.
        let privateDirectory = instructions.deletingLastPathComponent().path
        var args = ["exec", "--ignore-user-config", "--ignore-rules", "--ephemeral", "--skip-git-repo-check",
                    "-m", "gpt-6.2-sol", "-c", #"model_reasoning_effort="low""#,
                    "-c", #"forced_login_method="chatgpt""#, "-c", #"approval_policy="never""#,
                    "-c", #"default_permissions="recorder""#, "-c", #"permissions.recorder.filesystem={":root"="deny"}"#,
                    "-c", "permissions.recorder.network.enabled=false", "-c", #"web_search="disabled""#,
                    "-c", "project_doc_max_bytes=0", "-c", #"history.persistence="none""#,
                    "-c", "log_dir=" + privateDirectory,
                    "-c", "model_instructions_file=" + instructions.path, "--enable", "skip_host_skill_discovery"]
        for feature in ["shell_tool", "unified_exec", "code_mode_host", "apps", "plugins", "hooks",
                        "multi_agent", "multi_agent_v2", "memories", "skill_search", "skill_mcp_dependency_install",
                        "computer_use", "browser_use", "in_app_browser", "view_image", "image_generation"] {
            args += ["--disable", feature]
        }
        return args + ["--output-schema", schema.path, "-o", result.path, "-"]
    }

    private func checkAdmission(_ privacy: PrivacyModePolicy) async throws {
        try Task.checkCancellation()
        guard await privacy.admitThirdPartyProcessing() == .allowed else { throw CodexCaptionReviewError.privacyBlocked }
    }

    private static func read(_ url: URL, maximum: Int) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: maximum + 1) ?? Data()
        guard data.count <= maximum else { throw CodexCaptionReviewError.invalidResponse }
        return data
    }

    private func run(_ arguments: [String], in directory: URL, input: FileHandle = .nullDevice,
                     output: FileHandle = .nullDevice, timeout: Duration) async throws -> Int32 {
        let process = Process()
        process.executableURL = executable
        process.currentDirectoryURL = directory
        process.arguments = arguments
        var environment = ["HOME": FileManager.default.homeDirectoryForCurrentUser.path, "TMPDIR": directory.path,
                           "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8"]
        if let codexHome = ProcessInfo.processInfo.environment["CODEX_HOME"] { environment["CODEX_HOME"] = codexHome }
        process.environment = environment
        process.standardInput = input
        process.standardOutput = output
        process.standardError = output

        try Task.checkCancellation()
        try process.run()
        let deadline = ContinuousClock.now.advanced(by: timeout)
        do {
            while process.isRunning {
                try Task.checkCancellation()
                guard ContinuousClock.now < deadline else { throw CodexCaptionReviewError.timedOut }
                try await Task.sleep(for: .milliseconds(50))
            }
        } catch {
            if process.isRunning {
                // exec may own helper children. Never signal Recorder's own process group.
                let pid = process.processIdentifier
                if getpgid(pid) != pid || Darwin.kill(-pid, SIGKILL) != 0 {
                    _ = Darwin.kill(pid, SIGKILL)
                }
                // Foundation reaps the child asynchronously. Waiting synchronously here
                // can hang after SIGKILL and prevent cancellation or timeout from returning.
            }
            throw error
        }
        try Task.checkCancellation()
        return process.terminationStatus
    }
}
