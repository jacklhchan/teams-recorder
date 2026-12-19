import CryptoKit
import Darwin
import Foundation

struct DSHWorkspace: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let customer: String
    let project: String
    var label: String { "\(customer) · \(project)  [\(id)]" }
}

struct DSHRequest: Encodable, Sendable {
    let v = 1
    let op: String
    var meetingID: String?
    var workspaceID: String?
    var revision: Int?
    var sha256: String?
    var startedAt: Double?
    var text: String?

    static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

struct DSHResponse: Decodable, Sendable {
    let v: Int
    let ok: Bool
    var error: String?
    var workspaces: [DSHWorkspace]?
    var meetingID: String?
    var workspaceID: String?
    var revision: Int?
    var sha256: String?

    func validate(_ request: DSHRequest) throws {
        guard v == 1 else { throw DSHFailure.invalid }
        guard ok else {
            switch error {
            case "denied", "conflict": throw DSHFailure.authorization
            case "stale": throw DSHFailure.stale
            case "unavailable": throw DSHFailure.offline
            default: throw DSHFailure.invalid
            }
        }
        if request.op == "workspaces" {
            guard let workspaces, Set(workspaces.map(\.id)).count == workspaces.count,
                  workspaces.allSatisfy({ ws in
                      [ws.id, ws.customer, ws.project].allSatisfy {
                          !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                          $0.rangeOfCharacter(from: .controlCharacters) == nil
                      }
                  }) else { throw DSHFailure.authorization }
        } else {
            guard meetingID == request.meetingID, workspaceID == request.workspaceID,
                  revision == request.revision, sha256 == request.sha256 else { throw DSHFailure.invalid }
        }
    }
}

enum DSHFailure: String, Error {
    case offline = "未收到回條，請檢查 Mac mini 同私人 SSH 連線"
    case invalid = "版本、內容或回條驗證失敗"
    case stale = "已有更新版本，已停止傳送"
    case authorization = "項目權限或資料有變，請重新核對"
    case source = "搵唔到已核實嘅 Astra 定稿，請檢查錄音資料夾同版本"
}

enum DSHTransport {
    static let command = #"/usr/local/bin/python3 -I -B "$HOME/Library/Application Support/DeepSeek-Harness/RecorderBridge/receiver.py""#
    static func send(_ request: DSHRequest) async throws -> DSHResponse {
        try await exchange(request, command: command)
    }

    // No shell interpolation of meeting, workspace, path or transcript fields.
    private static func exchange(_ request: DSHRequest, command: String) async throws -> DSHResponse {
        try Task.checkCancellation()
        let input = Pipe(), output = Pipe()
        let writer = input.fileHandleForWriting, reader = output.fileHandleForReading
        let fd = writer.fileDescriptor
        guard fcntl(fd, F_SETNOSIGPIPE, 1) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
              fcntl(reader.fileDescriptor, F_SETFL, O_NONBLOCK) == 0 else { throw DSHFailure.offline }
        let child = try OwnedCaptionWorker(executable: URL(fileURLWithPath: "/usr/bin/ssh"),
            arguments: ["-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=8", "-o", "StrictHostKeyChecking=yes",
                        "-o", "ClearAllForwardings=yes", "-o", "ForwardAgent=no", "hermes-mini", command],
            input: input, output: output)
        defer { child.stop(immediately: true); try? writer.close(); try? reader.close() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(45))
        var data = try JSONEncoder().encode(request)
        while !data.isEmpty {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw DSHFailure.offline }
            let n = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, min(65536, $0.count)) }
            if n > 0 { data.removeFirst(n) }
            else if errno == EAGAIN || errno == EINTR { try await Task.sleep(for: .milliseconds(5)) }
            else { throw DSHFailure.offline }
        }
        try writer.close()
        var stream = CodexAudioSession.Transport(readFD: reader.fileDescriptor, writeFD: -1, deadline: deadline)
        let response = try await stream.next()
        return try JSONDecoder().decode(DSHResponse.self, from: JSONSerialization.data(withJSONObject: response))
    }

    #if DEBUG
    static func syntheticQA(_ request: DSHRequest) async throws -> DSHResponse {
        try await exchange(request, command: command.replacingOccurrences(of: "RecorderBridge/", with: "RecorderBridgeQA/"))
    }
    #endif
}
