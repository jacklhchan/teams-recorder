import Darwin
import Foundation

struct DotShareOutbox: Sendable {
    let root: URL

    // Persist only request IDs and authorization metadata. A pre-existing
    // unmarked snapshot is never silently reclassified as an automatic share.
    private struct AutomaticPolicy: Codable {
        struct Entry: Codable {
            let meeting: String
            let since: Double
            var superseded = false
            var manual = false
        }

        var revokedThrough: Double = 0
        var entries = [String: Entry]()

        func withdrawn(_ id: String) -> Bool {
            guard let entry = entries[id], !entry.manual else { return false }
            return entry.superseded || entry.since <= revokedThrough
        }
    }

    private var automaticURL: URL { root.appendingPathComponent("automatic.json") }

    private func automaticPolicy() throws -> AutomaticPolicy {
        var info = stat()
        if lstat(automaticURL.path, &info) != 0, errno == ENOENT { return .init() }
        return try JSONDecoder().decode(AutomaticPolicy.self, from: read(automaticURL, maximumBytes: 4_194_304))
    }

    private func updateAutomatic(_ change: (inout AutomaticPolicy) throws -> Void) throws {
        try prepare()
        let descriptor = open(root.appendingPathComponent("automatic.lock").path,
                              O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw DotSharingError.unsafeOutbox }
        defer { Darwin.close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_nlink == 1, info.st_uid == getuid(), info.st_mode & 0o077 == 0,
              flock(descriptor, LOCK_EX) == 0 else { throw DotSharingError.unsafeOutbox }
        var policy = try automaticPolicy()
        try change(&policy)
        let data = try JSONEncoder().encode(policy)
        guard data.count <= 4_194_304 else { throw DotSharingError.unsafeOutbox }
        try write(data, to: automaticURL)
    }

    func revokeAutomatic(through since: Double) throws {
        guard since.isFinite, since > 0 else { throw DotSharingError.unavailable }
        try updateAutomatic { $0.revokedThrough = max($0.revokedThrough, since) }
    }

    func supersede(id: String) throws {
        try validateID(id)
        try updateAutomatic { $0.entries[id]?.superseded = true }
    }

    func enqueueAutomatic(_ request: DotShareRequest, meetingID: String, authorizedSince: Double) throws -> DotShareReceipt {
        try request.validate()
        guard !meetingID.isEmpty, authorizedSince.isFinite, authorizedSince > 0,
              try sharingAllowed() else { throw DotSharingError.unavailable }
        let meeting = DotShareRequest.digest(Data(meetingID.utf8))
        guard request.meetingKey == nil || request.meetingKey == meeting else { throw DotSharingError.unsafeOutbox }
        try updateAutomatic { policy in
            guard authorizedSince > policy.revokedThrough, !policy.withdrawn(request.id) else {
                throw DotSharingError.unavailable
            }
            if let previous = policy.entries[request.id] {
                guard previous.meeting == meeting, previous.since == authorizedSince, !previous.superseded else {
                    throw DotSharingError.unavailable
                }
            } else {
                let manual = FileManager.default.fileExists(atPath: url("requests", request.id).path)
                policy.entries[request.id] = .init(meeting: meeting, since: authorizedSince, manual: manual)
            }
            for (id, other) in policy.entries where other.meeting == meeting && id != request.id {
                guard other.since <= authorizedSince else { throw DotSharingError.unavailable }
                policy.entries[id]?.superseded = true
            }
        }
        guard try sharingAllowed() else { throw DotSharingError.unavailable }
        return try publish(request, automatic: true)
    }

    func enqueue(_ request: DotShareRequest) throws -> DotShareReceipt {
        try request.validate()
        try prepare()
        if try automaticPolicy().entries[request.id] != nil {
            try updateAutomatic { $0.entries[request.id]?.manual = true }
        }
        return try publish(request)
    }

    private func publish(_ request: DotShareRequest, automatic: Bool = false) throws -> DotShareReceipt {
        // Pre-upgrade bridges enumerate only requests/. They must not be able
        // to bypass revocations while their stdio process is still resident.
        let destination = url(automatic ? "automatic-requests" : "requests", request.id)
        if FileManager.default.fileExists(atPath: url("requests", request.id).path)
            || FileManager.default.fileExists(atPath: url("automatic-requests", request.id).path) {
            _ = try readRequest(id: request.id)
            return try readReceipt(id: request.id)
        }
        let receipt = DotShareReceipt(id: request.id, meetingTitle: request.meetingTitle,
            meetingStartedAt: request.meetingStartedAt, state: .waitingForConnection,
            attempts: 0, message: "Queued on this Mac. Connect the Recorder plugin and subscribe in Your dot.")
        // Publish the snapshot last, so the bridge cannot observe a request
        // until its initial receipt is durable.
        try write(JSONEncoder().encode(receipt), to: url("receipts", request.id))
        try write(JSONEncoder().encode(request), to: destination)
        return receipt
    }

    func readRequest(id: String) throws -> DotShareRequest {
        try validateID(id)
        var path = url("requests", id)
        if !FileManager.default.fileExists(atPath: path.path) {
            let policy = try automaticPolicy()
            guard policy.entries[id] != nil, !policy.withdrawn(id), try sharingAllowed() else {
                throw DotSharingError.unavailable
            }
            path = url("automatic-requests", id)
        }
        let request = try JSONDecoder().decode(DotShareRequest.self,
            from: read(path, maximumBytes: 256 * 1_024 * 1_024))
        try request.validate()
        guard request.id == id else { throw DotSharingError.unsafeOutbox }
        return request
    }

    func receipts() throws -> [DotShareReceipt] {
        guard FileManager.default.fileExists(atPath: root.path) else { return [] }
        try validateDirectory(root)
        let directory = root.appendingPathComponent("receipts", isDirectory: true)
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        try validateDirectory(directory)
        return try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") }
            .map { try readReceipt(id: String($0.dropLast(5))) }
            .sorted { $0.meetingStartedAt > $1.meetingStartedAt }
    }

    // Task instructions and the display title can change between a manual
    // handoff and recovery. Compare both the actual start and the exact bytes.
    func existingAstraRequest(start: Date, folderStart: Date?, text: String) throws -> String? {
        let formatter = ISO8601DateFormatter()
        let starts = [start, folderStart].compactMap { $0 }.map { floor($0.timeIntervalSince1970) }
        let policy = try automaticPolicy()
        for receipt in try receipts() where !policy.withdrawn(receipt.id) {
            guard let date = formatter.date(from: receipt.meetingStartedAt),
                  starts.contains(floor(date.timeIntervalSince1970)) else { continue }
            let request = try readRequest(id: receipt.id)
            if request.meetingStartedAt == receipt.meetingStartedAt,
               request.transcript.utf8.elementsEqual(text.utf8) { return request.id }
        }
        return nil
    }

    // Poll receipt metadata only. A pull-based Dot can read a request while
    // the optional webhook still says waitingForConnection.
    func failedRequests(ids: [String]) throws -> [String] {
        try ids.filter { id in
            try validateID(id)
            guard try readReceipt(id: id).state == .failed else { return false }
            let status = try deliveryStatus(id: id)
            return status.lastSuccess == nil && !status.withdrawn
        }
    }

    // Read only the bounded sidecars, never the transcript, when polling.
    func deliveryStatus(id: String) throws -> DotDeliveryStatus {
        let receipt = try readReceipt(id: id)
        let path = url("readback", id)
        var readback: DotDeliveryStatus.Readback?
        if FileManager.default.fileExists(atPath: path.path) {
            readback = try JSONDecoder().decode(DotDeliveryStatus.Readback.self,
                                                from: read(path, maximumBytes: 4_096))
        }
        return try DotDeliveryStatus(receipt: receipt, readback: readback, withdrawn: automaticPolicy().withdrawn(id))
    }

    func retryDelivery(id: String) throws {
        try requestRetry(id: id)
    }

    func requestRetry(id: String) throws {
        guard try sharingAllowed(), try deliveryStatus(id: id).canRetry else {
            throw DotSharingError.unavailable
        }
        _ = try readRequest(id: id)
        guard try sharingAllowed(), try !automaticPolicy().withdrawn(id) else { throw DotSharingError.unavailable }
        try write(Data("{}".utf8), to: url("retry", id))
    }

    func setSharingAllowed(_ allowed: Bool) throws {
        try prepare()
        try write(JSONSerialization.data(withJSONObject: ["schema_version": 1, "enabled": allowed]),
                  to: root.appendingPathComponent("policy.json"))
    }

    func sharingAllowed() throws -> Bool {
        let data = try read(root.appendingPathComponent("policy.json"), maximumBytes: 1_024)
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any])?["enabled"] as? Bool == true
    }

    private func readReceipt(id: String) throws -> DotShareReceipt {
        try validateID(id)
        let receipt = try JSONDecoder().decode(DotShareReceipt.self, from: read(url("receipts", id), maximumBytes: 32 * 1_024))
        guard receipt.id == id else { throw DotSharingError.unsafeOutbox }
        return receipt
    }

    private func url(_ directory: String, _ id: String) -> URL {
        root.appendingPathComponent(directory, isDirectory: true).appendingPathComponent("\(id).json")
    }

    private func validateID(_ id: String) throws {
        guard id.count == 64, id.allSatisfy({ "0123456789abcdef".contains($0) }) else {
            throw DotSharingError.unsafeOutbox
        }
    }

    private func prepare() throws {
        for directory in [root] + ["requests", "automatic-requests", "receipts", "retry"].map({ root.appendingPathComponent($0, isDirectory: true) }) {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                   attributes: [.posixPermissions: 0o700])
            try validateDirectory(directory)
        }
    }

    private func validateDirectory(_ url: URL) throws {
        let descriptor = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw DotSharingError.unsafeOutbox }
        defer { Darwin.close(descriptor) }
        var attributes = stat()
        guard fstat(descriptor, &attributes) == 0, attributes.st_uid == getuid(), attributes.st_mode & 0o077 == 0 else {
            throw DotSharingError.unsafeOutbox
        }
    }

    private func read(_ url: URL, maximumBytes: Int) throws -> Data {
        try validateDirectory(root)
        try validateDirectory(url.deletingLastPathComponent())
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw DotSharingError.unsafeOutbox }
        defer { Darwin.close(descriptor) }
        var before = stat()
        guard fstat(descriptor, &before) == 0, before.st_mode & S_IFMT == S_IFREG,
              before.st_uid == getuid(), before.st_nlink == 1, before.st_mode & 0o077 == 0,
              before.st_size >= 0, before.st_size <= maximumBytes else { throw DotSharingError.unsafeOutbox }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
        while true {
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            guard count >= 0, data.count + count <= maximumBytes else { throw DotSharingError.unsafeOutbox }
            if count == 0 { break }
            data.append(buffer, count: count)
        }
        var after = stat()
        guard fstat(descriptor, &after) == 0, before.st_size == after.st_size,
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
              before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
              before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec else {
            throw DotSharingError.unsafeOutbox
        }
        return data
    }

    private func write(_ data: Data, to url: URL) throws {
        try validateDirectory(root)
        let parent = url.deletingLastPathComponent()
        try validateDirectory(parent)
        let directory = open(parent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw DotSharingError.unsafeOutbox }
        defer { Darwin.close(directory) }
        let name = ".\(UUID().uuidString).tmp"
        let descriptor = openat(directory, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw DotSharingError.unsafeOutbox }
        defer { Darwin.close(descriptor); _ = unlinkat(directory, name, 0) }
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(descriptor, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw DotSharingError.unsafeOutbox }
                offset += count
            }
        }
        guard fsync(descriptor) == 0, renameat(directory, name, directory, url.lastPathComponent) == 0,
              fsync(directory) == 0 else { throw DotSharingError.unsafeOutbox }
    }
}
