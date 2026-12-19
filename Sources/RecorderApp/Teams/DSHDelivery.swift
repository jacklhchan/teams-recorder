import Combine
import Foundation

/// The local outbox stores references only. Every attempt rechecks the current,
/// committed Astra file after validating the exact project on the receiver.
struct DSHItem: Identifiable, Codable, Equatable {
    enum Phase: String, Codable {
        case waiting = "等候揀選項目"
        case queued = "待送"
        case confirmed = "已收妥全文"
        case blocked = "已暫停，請核對"
        case withdrawing = "等候撤權確認"
        case revoked = "已撤權"
    }
    let id: UUID
    let started: Date
    var digest: String
    var revision = 1
    var target: DSHWorkspace?
    var phase: Phase = .waiting
    var attempts = 0
    var next: Date?
    var failure: String?
    var success: Date?

    var remoteID: String { DSHRequest.hash(Data(id.uuidString.utf8)) }
    mutating func queue(_ action: Phase) {
        phase = action
        attempts = 0
        failure = nil
        next = Date()
    }
}

@MainActor
final class DSHDelivery: ObservableObject {
    typealias Send = (DSHRequest) async throws -> DSHResponse
    struct State: Codable {
        var since: Double?
        var items: [DSHItem] = []
    }
    @Published private(set) var state = State()
    @Published private(set) var projects: [DSHWorkspace] = []
    @Published private(set) var message: String?
    @Published private(set) var paused = false
    private let file: URL
    private let send: Send
    private var worker: Task<Void, Never>?
    private var catalog: Task<Void, Never>?
    private var active: UUID?
    private var broken = false
    var resolve: ((DSHItem) throws -> String)?
    var enabled: Bool { state.since != nil }
    var items: [DSHItem] { state.items }
    init(file: URL, send: @escaping Send = DSHTransport.send) {
        self.file = file
        self.send = send
        if FileManager.default.fileExists(atPath: file.path) {
            do {
                state = try JSONDecoder().decode(State.self, from: OwnerOnlyArtifactWriter.readRegularFile(at: file))
                guard Set(items.map(\.id)).count == items.count else { throw DSHFailure.invalid }
            } catch { halt() }
        }
    }

    private func halt() {
        broken = true
        stop()
        message = "無法核實或儲存 DSH 佇列，已停止。請檢查本機權限同空間。"
    }

    private func save(_ updated: State) {
        guard !broken else { return }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try OwnerOnlyArtifactWriter.writeAtomically(try JSONEncoder().encode(updated), to: file)
            state = updated
            schedule()
        } catch { halt() }
    }

    func stop() {
        worker?.cancel()
        worker = nil
        active = nil
        catalog?.cancel()
        catalog = nil
        projects = []
    }

    func privacy(_ value: Bool) {
        paused = value
        if value { stop() } else { schedule() }
    }

    func enable(_ value: Bool, now: Date = Date()) {
        guard enabled != value, !broken, !value || !paused else { return }
        stop()
        var copy = state
        copy.since = value ? now.timeIntervalSince1970 : nil
        if !value {
            // Cancelling a pending transmission must also cover a lost receipt.
            // Only explicit withdrawal removes previously confirmed deliveries.
            for i in copy.items.indices where [.queued, .blocked, .waiting].contains(copy.items[i].phase) {
                Self.withdraw(&copy.items[i])
            }
        }
        save(copy)
    }

    func register(_ jobs: [TeamsPostMeetingJob], codex: Double?) {
        guard let since = state.since, let codex, codex > 0, since >= codex, !paused, !broken else { return }
        var copy = state
        for job in jobs where job.codexAuthorization == codex && job.meetingStart.timeIntervalSince1970 >= since
            && job.createdAt.timeIntervalSince1970 >= since && [.ready, .completed, .skipped].contains(job.stage) {
            guard let digest = job.astraCommitSHA else { continue }
            if let i = copy.items.firstIndex(where: { $0.id == job.id }) {
                guard copy.items[i].digest != digest else { continue }
                if active == job.id { stop() }
                copy.items[i].digest = digest
                if [.withdrawing, .revoked].contains(copy.items[i].phase) { continue }
                copy.items[i].revision += 1
                if copy.items[i].target != nil && copy.items[i].phase != .blocked { copy.items[i].queue(.queued) }
            } else if job.stage != .skipped {
                copy.items.append(.init(id: job.id, started: job.meetingStart, digest: digest))
            }
        }
        if copy.items != items { save(copy) }
    }

    func refresh() {
        guard enabled, !paused, !broken else { return }
        catalog?.cancel()
        projects = []
        message = "正在核對 Mac mini 項目…"
        catalog = Task { [weak self, send] in
            let request = DSHRequest(op: "workspaces")
            do {
                let reply = try await send(request)
                try reply.validate(request)
                guard let self, !Task.isCancelled, !self.paused, self.enabled else { return }
                self.projects = reply.workspaces ?? []
                self.message = self.projects.isEmpty ? "未有已登記項目" : nil
            } catch {
                if !Task.isCancelled { self?.message = ((error as? DSHFailure) ?? .offline).rawValue }
            }
        }
    }

    // A series is a user-selected set of meeting IDs, never a title match.
    func confirm(_ ids: Set<UUID>, project: DSHWorkspace) {
        guard let since = state.since, !paused, !ids.isEmpty, projects.contains(project) else { return }
        var copy = state
        let chosen = copy.items.indices.filter { ids.contains(copy.items[$0].id) }
        guard chosen.count == ids.count, chosen.allSatisfy({ i in
            let item = copy.items[i]
            return item.started.timeIntervalSince1970 >= since && [.waiting, .revoked].contains(item.phase)
        }) else { return }
        for i in chosen {
            if copy.items[i].phase == .revoked { copy.items[i].revision += 1 }
            copy.items[i].target = project
            copy.items[i].queue(.queued)
        }
        save(copy)
    }

    private static func withdraw(_ item: inout DSHItem) {
        item.revision += 1
        item.queue(.withdrawing)
        if item.target == nil { item.phase = .revoked; item.next = nil }
    }

    func revoke(_ id: UUID) {
        guard let i = items.firstIndex(where: { $0.id == id }),
              ![.withdrawing, .revoked].contains(items[i].phase) else { return }
        if active == id { stop() }
        var copy = state
        Self.withdraw(&copy.items[i])
        save(copy)
    }

    func retry(_ id: UUID) {
        guard !paused, active != id, let i = items.firstIndex(where: { $0.id == id }),
              items[i].phase == .withdrawing || (enabled && [.queued, .blocked].contains(items[i].phase)) else { return }
        var copy = state
        copy.items[i].queue(items[i].phase == .withdrawing ? .withdrawing : .queued)
        save(copy)
    }

    private func schedule() {
        guard !paused, !broken, active == nil else { return }
        worker?.cancel()
        guard let item = items.filter({ $0.next != nil && ($0.phase == .withdrawing || (enabled && $0.phase == .queued)) })
            .min(by: { ($0.next ?? .distantFuture) < ($1.next ?? .distantFuture) }), let due = item.next else { return }
        worker = Task { [weak self] in
            if due > Date() { try? await Task.sleep(for: .seconds(min(600, max(0, due.timeIntervalSinceNow)))) }
            guard let self, !Task.isCancelled, !self.paused else { return }
            self.active = item.id
            await self.attempt(item)
        }
    }

    private func attempt(_ item: DSHItem) async {
        let withdrawing = item.phase == .withdrawing
        var failure: DSHFailure?
        do {
            guard let project = item.target else { throw DSHFailure.authorization }
            var request = DSHRequest(op: withdrawing ? "revoke" : "deliver", meetingID: item.remoteID,
                                     workspaceID: project.id, revision: item.revision)
            if !withdrawing {
                let check = DSHRequest(op: "workspaces")
                let catalog = try await send(check)
                try Task.checkCancellation()
                try catalog.validate(check)
                guard catalog.workspaces?.contains(project) == true, enabled, !paused else { throw DSHFailure.authorization }
                guard let text = try? resolve?(item), "sha256:" + DSHRequest.hash(Data(text.utf8)) == item.digest,
                      text.utf8.count <= 4 * 1024 * 1024 else { throw DSHFailure.source }
                request.text = text
                request.startedAt = item.started.timeIntervalSince1970
                request.sha256 = String(item.digest.dropFirst("sha256:".count))
            }
            try Task.checkCancellation()
            let ack = try await send(request)
            try ack.validate(request)
        } catch { failure = (error as? DSHFailure) ?? .offline }
        guard !Task.isCancelled, !paused, active == item.id, let i = items.firstIndex(of: item) else { return }
        active = nil
        var copy = state
        var result = item
        result.next = nil
        result.failure = failure?.rawValue
        if let failure {
            let delays = [5, 30, 120, 300, 600]
            if failure == .offline && item.attempts < delays.count {
                result.next = Date().addingTimeInterval(Double(delays[item.attempts]))
                result.attempts += 1
            } else if !withdrawing { result.phase = .blocked }
        } else if withdrawing {
            result.phase = .revoked
            result.target = nil
        } else {
            result.success = Date()
            result.phase = .confirmed
        }
        copy.items[i] = result
        save(copy)
    }
}
