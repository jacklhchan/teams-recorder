import Foundation

struct RecordingPublicationRequest: Equatable, Sendable {
    let id: UUID
    let sessionDirectoryName: String
    let destinationIdentity: RecordingDestinationIdentity
    let workspaceFence: WorkspacePublicationFence
    let source: RecordingSource
    let health: RecordingHealthReport
    let metadataWarning: String?
    let sourceIdentity: RecordingPendingSessionIdentity?
    let sourceRootIdentity: RecordingPendingSessionIdentity?

    init(id: UUID, sessionDirectoryName: String, destinationIdentity: RecordingDestinationIdentity, workspaceFence: WorkspacePublicationFence, source: RecordingSource, health: RecordingHealthReport, metadataWarning: String?, sourceIdentity: RecordingPendingSessionIdentity? = nil, sourceRootIdentity: RecordingPendingSessionIdentity? = nil) {
        self.id = id; self.sessionDirectoryName = sessionDirectoryName; self.destinationIdentity = destinationIdentity; self.workspaceFence = workspaceFence; self.source = source; self.health = health; self.metadataWarning = metadataWarning; self.sourceIdentity = sourceIdentity; self.sourceRootIdentity = sourceRootIdentity
    }
}

struct RecordingPublicationCompleted: Equatable, Sendable {
    let itemID: UUID
    let destinationIdentity: RecordingDestinationIdentity
    let folderURL: URL
    let recordingURL: URL
    let workspaceFence: WorkspacePublicationFence
    let source: RecordingSource
    let health: RecordingHealthReport
    let metadataWarning: String?
    var verifiedMediaSHA: String? = nil
}

struct RecordingPublicationPresentation: Equatable, Sendable {
    let stateText: String
    let pendingCount: Int
    let waitingCount: Int
    let needsAttentionCount: Int
    var retainedLocalCount: Int { pendingCount + waitingCount + needsAttentionCount }
}

enum RecoveryCenterItemState: Equatable, Sendable {
    case publishingOrPending
    case waitingForDestination
    case needsAttention
}

struct RecoveryCenterItem: Identifiable, Equatable, Sendable {
    let id: UUID
    let source: RecordingSource
    let createdAt: Date
    let state: RecoveryCenterItemState
    let safeStatusText: String
    let canRetry: Bool
}

struct RecoveryCenterSnapshot: Equatable, Sendable {
    let presentation: RecordingPublicationPresentation
    let items: [RecoveryCenterItem]
}

@MainActor
protocol RecordingPublicationCoordinating: AnyObject {
    var presentation: RecordingPublicationPresentation { get }
    var onPresentationChange: ((RecordingPublicationPresentation) -> Void)? { get set }
    var recoveryCenterSnapshot: RecoveryCenterSnapshot { get }
    var onRecoveryCenterSnapshotChange: ((RecoveryCenterSnapshot) -> Void)? { get set }
    var onCompleted: ((RecordingPublicationCompleted) throws -> Void)? { get set }
    func recordCaptureStart(_ request: RecordingPublicationRequest) throws
    func recoverStoppedCapture(_ id: UUID)
    func enqueue(_ request: RecordingPublicationRequest)
    func resume()
    func retryNow()
    func shutdown()
}

@MainActor
final class RecordingPublicationCoordinator: RecordingPublicationCoordinating {
    private let manifestStore: any RecordingPublicationManifestStoring
    private let destinationStore: RecordingDestinationStoring
    private let publisher: RecordingSessionPublishing
    private let pendingStore: RecordingPendingStore
    private let retryDelays: [TimeInterval]
    private let sleeper: @Sendable (TimeInterval) async throws -> Void
    private var items: [RecordingPublicationItem] = []
    private var generation: UInt64 = 0
    private var worker: Task<Void, Never>?
    private var sleepingGeneration: UInt64?
    private var loaded = false
    private var persistenceFailed = false
    private var deliveredIDs = Set<UUID>()

    var onPresentationChange: ((RecordingPublicationPresentation) -> Void)?
    var onRecoveryCenterSnapshotChange: ((RecoveryCenterSnapshot) -> Void)?
    var onCompleted: ((RecordingPublicationCompleted) throws -> Void)?

    init(manifestStore: any RecordingPublicationManifestStoring, destinationStore: RecordingDestinationStoring, publisher: RecordingSessionPublishing, pendingStore: RecordingPendingStore, retryDelays: [TimeInterval] = [2, 10, 30, 60, 300], sleeper: @escaping @Sendable (TimeInterval) async throws -> Void = { delay in try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }) {
        self.manifestStore = manifestStore
        self.destinationStore = destinationStore
        self.publisher = publisher
        self.pendingStore = pendingStore
        self.retryDelays = retryDelays.filter { $0 > 0 }.isEmpty ? [1] : retryDelays.filter { $0 > 0 }
        self.sleeper = sleeper
    }

    private var visibleItems: [RecordingPublicationItem] { items.filter { !$0.isActiveCapture } }
    var presentation: RecordingPublicationPresentation { presentation(for: visibleItems) }
    var recoveryCenterSnapshot: RecoveryCenterSnapshot {
        .init(presentation: presentation, items: loaded ? visibleItems.map(recoveryCenterItem(for:)) : [])
    }

    func recordCaptureStart(_ request: RecordingPublicationRequest) throws {
        guard loadIfNeeded(), request.sourceIdentity != nil, request.sourceRootIdentity != nil,
              !items.contains(where: { $0.id == request.id }) else {
            throw RecordingPendingStoreError.unsafeSession
        }
        let previous = items
        // loadOrRebuild may already have listed this newly created, empty
        // folder if this is the first admission on a new installation.
        items.removeAll { $0.sessionDirectoryName == request.sessionDirectoryName && $0.failureCategory == "manifestRecovery" }
        var item = publicationItem(for: request)
        item.state = .needsAttention
        item.failureCategory = RecordingPublicationItem.activeCaptureCategory
        items.append(item)
        guard persist() else {
            items = previous
            throw RecordingPublicationManifestStoreError.writeFailed(EIO)
        }
    }

    func recoverStoppedCapture(_ id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id && $0.isActiveCapture }),
              RecordingPublicationManifestStore.resumeInterruptedCapture(&items[index], in: pendingStore) else { return }
        if persist() { wakeWorker() }
        publishPresentation()
    }

    private func publicationItem(for request: RecordingPublicationRequest) -> RecordingPublicationItem {
        .init(id: request.id, sessionDirectoryName: request.sessionDirectoryName, destinationIdentity: request.destinationIdentity,
              workspaceFenceRevision: request.workspaceFence.revision, recordingSource: request.source, health: request.health,
              metadataWarning: request.metadataWarning, sourceIdentity: request.sourceIdentity, sourceRootIdentity: request.sourceRootIdentity,
              createdAt: Date(), lastAttemptAt: nil, attemptCount: 0, state: .pending, failureCategory: nil)
    }

    func enqueue(_ request: RecordingPublicationRequest) {
        guard loadIfNeeded() else { publishPresentation(); return }
        let item = publicationItem(for: request)
        if let index = items.firstIndex(where: { $0.id == request.id }) {
            let active = items[index]
            guard active.isActiveCapture, active.sessionDirectoryName == item.sessionDirectoryName,
                  active.destinationIdentity == item.destinationIdentity, active.sourceIdentity == item.sourceIdentity,
                  active.sourceRootIdentity == item.sourceRootIdentity else { return }
            items[index] = item
        } else {
            // enqueue supersedes discovery for this folder. Missing identities still
            // take the explicit needs-attention path in drain, before any publication.
            items.removeAll { $0.sessionDirectoryName == item.sessionDirectoryName && $0.failureCategory == "manifestRecovery" }
            items.append(item)
        }
        // Keep the admitted request visible and retryable even when disk persistence
        // fails. Do not start publication until a later save succeeds.
        guard persist() else { publishPresentation(); return }
        publishPresentation(); wakeWorker()
    }

    private func canRevalidate(_ item: RecordingPublicationItem) -> Bool {
        item.state == .needsAttention && item.failureCategory == "invalidSource"
            && (item.recordingSource.isPostMeetingSource || item.verificationRetries != nil)
            && completePublication(item)
    }

    private func completePublication(_ item: RecordingPublicationItem) -> Bool {
        item.publishedFolderName != nil && item.publishedRecordingName != nil
            && item.sourceIdentity != nil && item.sourceRootIdentity != nil
            && item.publishedSourceDevice != nil && item.publishedSourceInode != nil
            && item.publishedSourceRootDevice != nil && item.publishedSourceRootInode != nil
            && !items.contains { $0.id != item.id && $0.sessionDirectoryName == item.sessionDirectoryName }
    }

    // Revalidate the same publication. Never copy over a destination or skip the
    // publisher's checks when reviving an older, already-renamed recording.
    private func rearmVerification(legacyOnly: Bool) -> Bool {
        var changed = false
        for i in items.indices where canRevalidate(items[i]) && (!legacyOnly || items[i].verificationRetries == nil) {
            items[i].state = .published
            items[i].failureCategory = nil
            items[i].verificationRetries = 0
            items[i].lastAttemptAt = nil
            changed = true
        }
        return changed
    }

    func resume() {
        defer { publishPresentation() }
        guard loadIfNeeded() else { return }
        let old = items
        if rearmVerification(legacyOnly: true), !persist() { items = old; return }
        startWorker()
    }

    func retryNow() {
        guard loadIfNeeded() else { publishPresentation(); return }
        let old = items
        _ = rearmVerification(legacyOnly: false)
        for index in items.indices where canRetryRecoveryMetadata(items[index]) {
            _ = RecordingPublicationManifestStore.resumeInterruptedCapture(&items[index], in: pendingStore)
        }
        for index in items.indices where items[index].failureCategory == "directorySyncUnsupported" {
            items[index].state = hasPublishedEvidence(items[index]) ? .published : .pending
            items[index].failureCategory = nil
            items[index].lastAttemptAt = nil
        }
        let retryable = items.filter { $0.state == .waitingForDestination || ($0.state == .pending && $0.failureCategory == "transient") || ($0.state == .published && ($0.failureCategory == "destinationUnavailable" || $0.failureCategory == "transient")) }
        let retained = items.filter { item in !retryable.contains(where: { $0.id == item.id }) }
        items = retryable + retained
        for index in items.indices where items[index].state == .waitingForDestination || (items[index].state == .pending && items[index].failureCategory == "transient") {
            items[index].state = .pending
            items[index].failureCategory = nil
            items[index].lastAttemptAt = nil
        }
        for index in items.indices where items[index].state == .published && (items[index].failureCategory == "destinationUnavailable" || items[index].failureCategory == "transient") {
            items[index].lastAttemptAt = nil
        }
        guard persist() else { items = old; publishPresentation(); return }
        publishPresentation(); wakeWorker()
    }

    func shutdown() { generation &+= 1; worker?.cancel(); worker = nil }

    private func wakeWorker() {
        // A sleeping retry can be interrupted. A publish or validation already in flight owns its item.
        if sleepingGeneration == generation {
            generation &+= 1
            worker?.cancel()
            worker = nil
            sleepingGeneration = nil
        }
        startWorker()
    }

    private func startWorker() {
        guard worker == nil else { return }
        generation &+= 1
        let workerGeneration = generation
        worker = Task { [weak self] in await self?.drain(generation: workerGeneration) }
    }

    private func drain(generation workerGeneration: UInt64) async {
        defer { if generation == workerGeneration { worker = nil; sleepingGeneration = nil; publishPresentation() } }
        while current(workerGeneration) && !persistenceFailed {
            guard let item = nextEligibleItem() else {
                guard let delay = nextRetryDelay() else { return }
                sleepingGeneration = workerGeneration
                do { try await sleeper(delay) } catch { return }
                if sleepingGeneration == workerGeneration { sleepingGeneration = nil }
                continue
            }
            guard item.sourceIdentity != nil, item.sourceRootIdentity != nil else {
                _ = transition(item.id, to: .needsAttention, category: "missingSourceIdentity")
                continue
            }
            if item.state == .published || hasPublishedEvidence(item) { await finishPublished(item, generation: workerGeneration); continue }
            guard transitionToPublishing(item.id, generation: workerGeneration) else { return }
            do {
                let access: RecordingDestinationAccess
                do { access = try destinationStore.access(identity: item.destinationIdentity) }
                catch { guard transition(item.id, to: .waitingForDestination, category: "destinationUnavailable") else { return }; continue }
                defer { access.close() }
                let success = try await publisher.publish(item: item, destination: access)
                guard current(workerGeneration), simpleName(success.folderURL.lastPathComponent), simpleName(success.recordingURL.lastPathComponent) else { return }
                guard markPublished(item.id, success: success, generation: workerGeneration) else { return }
            } catch {
                guard current(workerGeneration), recordFailure(item.id, error: error) else { return }
            }
        }
    }

    private func finishPublished(_ item: RecordingPublicationItem, generation workerGeneration: UInt64) async {
        guard let folder = item.publishedFolderName, let recording = item.publishedRecordingName, simpleName(folder), simpleName(recording) else { _ = transition(item.id, to: .needsAttention, category: "unsafePublishedName"); return }
        do {
            let access: RecordingDestinationAccess
            do { access = try destinationStore.access(identity: item.destinationIdentity) }
            catch { guard current(workerGeneration) else { return }; _ = recordPublishedDestinationUnavailable(item.id); return }
            defer { access.close() }
            let validated = try await publisher.validatePublished(item: item, destination: access)
            guard current(workerGeneration), validated.itemID == item.id, validated.folderURL.lastPathComponent == folder, validated.recordingURL.lastPathComponent == recording else { return }
            guard let sourceDevice = item.publishedSourceDevice, let sourceInode = item.publishedSourceInode,
                  let rootDevice = item.publishedSourceRootDevice, let rootInode = item.publishedSourceRootInode else {
                _ = transition(item.id, to: .needsAttention, category: "missingSourceIdentity")
                return
            }
            if try !pendingStore.isSessionAbsent(named: item.sessionDirectoryName) {
                let session = try pendingStore.openSession(for: item.sessionDirectoryName)
                let expectedRoot = item.sourceRootIdentity.flatMap {
                    $0.inode == rootInode ? $0 : nil
                } ?? .init(device: rootDevice, inode: rootInode)
                let expectedSource = item.sourceIdentity.flatMap {
                    $0.inode == sourceInode ? $0 : nil
                } ?? .init(device: sourceDevice, inode: sourceInode)
                guard session.rootIdentity.matchesPersisted(expectedRoot),
                      session.identity.matchesPersisted(expectedSource) else {
                    _ = transition(item.id, to: .needsAttention, category: "sourceReplacement")
                    return
                }
                try pendingStore.removeRetainedSession(session)
            }
            guard current(workerGeneration) else { return }
            let completed = RecordingPublicationCompleted(itemID: item.id, destinationIdentity: item.destinationIdentity, folderURL: validated.folderURL, recordingURL: validated.folderURL.appendingPathComponent(recording).standardizedFileURL, workspaceFence: .init(revision: item.workspaceFenceRevision), source: item.recordingSource, health: item.health, metadataWarning: item.metadataWarning, verifiedMediaSHA: validated.verifiedMediaSHA)
            if !deliveredIDs.contains(item.id), let onCompleted {
                do {
                    try onCompleted(completed)
                } catch {
                    // Publication already succeeded. Keep its manifest entry so the
                    // consumer can retry this same completion after a write failure.
                    _ = recordPublishedTransient(item.id)
                    return
                }
                deliveredIDs.insert(item.id)
            }
            guard current(workerGeneration) else { return }
            let old = items; items.removeAll { $0.id == item.id }
            guard persist() else { items = old; return }
            destinationStore.prune(keeping: Set(items.map(\.destinationIdentity))); publishPresentation()
        } catch {
            guard current(workerGeneration) else { return }
            if case RecordingPublicationError.destinationUnavailable = error {
                _ = recordPublishedDestinationUnavailable(item.id)
            } else if completePublication(item), let failure = error as? RecordingPublicationError,
                      [.verificationMismatch, .unsafeEntry, .invalidMedia, .invalidSource].contains(failure) {
                recordVerificationFailure(item.id)
            } else if isTerminalPublicationError(error) {
                _ = recordFailure(item.id, error: error)
            } else {
                _ = recordPublishedTransient(item.id)
            }
        }
    }

    private func transitionToPublishing(_ id: UUID, generation: UInt64) -> Bool {
        guard current(generation), let index = items.firstIndex(where: { $0.id == id }) else { return false }
        let old = items[index]; items[index].state = .publishing; items[index].lastAttemptAt = Date(); items[index].attemptCount += 1
        guard persist() else { items[index] = old; return false }; publishPresentation(); return true
    }
    private func markPublished(_ id: UUID, success: RecordingPublicationSuccess, generation: UInt64) -> Bool {
        guard current(generation), let index = items.firstIndex(where: { $0.id == id }) else { return false }
        let old = items[index]; items[index].state = .published; items[index].failureCategory = nil; items[index].publishedFolderName = success.folderURL.lastPathComponent; items[index].publishedRecordingName = success.recordingURL.lastPathComponent; items[index].publishedSourceDevice = success.sourceDevice; items[index].publishedSourceInode = success.sourceInode; items[index].publishedSourceRootDevice = success.sourceRootDevice; items[index].publishedSourceRootInode = success.sourceRootInode
        guard persist() else { items[index] = old; return false }; return true
    }
    private func transition(_ id: UUID, to state: RecordingPublicationState, category: String) -> Bool {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return false }; let old = items[index]; items[index].state = state; items[index].failureCategory = category
        guard persist() else { items[index] = old; return false }; publishPresentation(); return true
    }
    private func recordFailure(_ id: UUID, error: Error) -> Bool {
        let publicationError = error as? RecordingPublicationError
        switch publicationError {
        case .some(.destinationUnavailable): return transition(id, to: .waitingForDestination, category: "destinationUnavailable")
        case .some(.invalidSource), .some(.unsafeEntry), .some(.invalidMedia), .some(.verificationMismatch): return transition(id, to: .needsAttention, category: "invalidSource")
        case .some(.directorySyncUnsupported): return transition(id, to: .needsAttention, category: "directorySyncUnsupported")
        case .some(.destinationCollision): return transition(id, to: .needsAttention, category: "destinationCollision")
        default: return transition(id, to: .pending, category: "transient")
        }
    }
    private func recordPublishedDestinationUnavailable(_ id: UUID) -> Bool {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return false }
        let old = items[index]
        items[index].state = .published
        items[index].failureCategory = "destinationUnavailable"
        items[index].lastAttemptAt = Date()
        items[index].attemptCount += 1
        guard persist() else { items[index] = old; return false }
        publishPresentation()
        return true
    }
    private func recordVerificationFailure(_ id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        let old = items[index]
        let count = old.verificationRetries ?? 0
        let retry = count < 3
        items[index].verificationRetries = retry ? count + 1 : count
        items[index].state = retry ? .published : .needsAttention
        items[index].failureCategory = retry ? "transient" : "invalidSource"
        items[index].lastAttemptAt = Date()
        if !persist() { items[index] = old }
        publishPresentation()
    }

    private func recordPublishedTransient(_ id: UUID) -> Bool {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return false }
        let old = items[index]
        items[index].state = .published
        items[index].failureCategory = "transient"
        items[index].lastAttemptAt = Date()
        items[index].attemptCount += 1
        guard persist() else { items[index] = old; return false }
        publishPresentation()
        return true
    }
    private func nextEligibleItem() -> RecordingPublicationItem? {
        let now = Date()
        return items.first { item in
            guard item.state == .pending || item.state == .published else { return false }
            let delayedRetry = (item.state == .pending && item.failureCategory == "transient")
                || (item.state == .published && (item.failureCategory == "destinationUnavailable" || item.failureCategory == "transient"))
            return !delayedRetry || isEligible(item, now: now)
        }
    }
    private func nextRetryDelay() -> TimeInterval? {
        let now = Date()
        let deadlines = items.compactMap { item -> TimeInterval? in
            guard (item.state == .pending && item.failureCategory == "transient") || (item.state == .published && (item.failureCategory == "destinationUnavailable" || item.failureCategory == "transient")), let last = item.lastAttemptAt else { return nil }
            return max(0, retryDelay(for: item) - now.timeIntervalSince(last))
        }
        return deadlines.min()
    }
    private func isEligible(_ item: RecordingPublicationItem, now: Date) -> Bool { guard let last = item.lastAttemptAt else { return true }; return now.timeIntervalSince(last) >= retryDelay(for: item) }
    private func retryDelay(for item: RecordingPublicationItem) -> TimeInterval {
        let attempt = max(item.attemptCount, item.verificationRetries ?? 0)
        return retryDelays[min(max(attempt - 1, 0), retryDelays.count - 1)]
    }
    private func isTerminalPublicationError(_ error: Error) -> Bool {
        switch error as? RecordingPublicationError {
        case .some(.invalidSource), .some(.unsafeEntry), .some(.invalidMedia), .some(.verificationMismatch), .some(.destinationCollision), .some(.directorySyncUnsupported): return true
        default: return false
        }
    }
    private func hasPublishedEvidence(_ item: RecordingPublicationItem) -> Bool {
        item.publishedFolderName != nil
            || item.publishedRecordingName != nil
            || item.publishedSourceDevice != nil
            || item.publishedSourceInode != nil
            || item.publishedSourceRootDevice != nil
            || item.publishedSourceRootInode != nil
    }
    private func loadIfNeeded() -> Bool { guard !loaded else { return true }; do { items = try manifestStore.loadOrRebuild(from: pendingStore); loaded = true; persistenceFailed = false; return true } catch { persistenceFailed = true; return false } }
    private func persist() -> Bool { do { try manifestStore.save(items); persistenceFailed = false; return true } catch { persistenceFailed = true; return false } }
    private func current(_ candidate: UInt64) -> Bool { generation == candidate && !Task.isCancelled }
    private func presentation(for items: [RecordingPublicationItem]) -> RecordingPublicationPresentation {
        let states = items.map { recoveryCenterItem(for: $0).state }
        let pending = states.filter { $0 == .publishingOrPending }.count
        let waiting = states.filter { $0 == .waitingForDestination }.count
        let attention = states.filter { $0 == .needsAttention }.count
        let text = persistenceFailed ? "Publish failed" : attention > 0 ? "Needs attention" : waiting > 0 ? "Waiting for destination" : pending > 0 ? "Publishing" : "Up to date"
        return .init(stateText: text, pendingCount: pending, waitingCount: waiting, needsAttentionCount: attention)
    }
    private func canRetryRecoveryMetadata(_ item: RecordingPublicationItem) -> Bool {
        item.state == .needsAttention && item.failureCategory == "recoveryMetadata"
            && item.sourceIdentity != nil && item.sourceRootIdentity != nil
    }

    private func recoveryCenterItem(for item: RecordingPublicationItem) -> RecoveryCenterItem {
        if persistenceFailed {
            return .init(id: item.id, source: item.recordingSource, createdAt: item.createdAt,
                         state: .needsAttention,
                         safeStatusText: "The publication queue could not be saved. Local recording retained.",
                         canRetry: true)
        }
        if canRetryRecoveryMetadata(item) {
            return .init(id: item.id, source: item.recordingSource, createdAt: item.createdAt,
                         state: .needsAttention, safeStatusText: "Could not save recovery details. Local recording retained.",
                         canRetry: true)
        }
        if item.failureCategory == "directorySyncUnsupported" {
            return .init(id: item.id, source: item.recordingSource, createdAt: item.createdAt, state: .needsAttention,
                         safeStatusText: "The destination cannot confirm durable storage. Local recording retained. Retry when the destination supports directory sync.",
                         canRetry: true)
        }
        if canRevalidate(item) {
            return .init(id: item.id, source: item.recordingSource, createdAt: item.createdAt, state: .needsAttention,
                         safeStatusText: "Could not verify the saved copy. Original retained. Retry verification.", canRetry: true)
        }
        let needsAttention = item.sourceIdentity == nil || item.sourceRootIdentity == nil || item.state == .needsAttention
        if needsAttention {
            return .init(id: item.id, source: item.recordingSource, createdAt: item.createdAt,
                         state: .needsAttention,
                         safeStatusText: "This local recording needs attention before it can be published.",
                         canRetry: false)
        }
        if item.state == .waitingForDestination || (item.state == .published && item.failureCategory == "destinationUnavailable") {
            return .init(id: item.id, source: item.recordingSource, createdAt: item.createdAt,
                         state: .waitingForDestination, safeStatusText: "Destination access is needed", canRetry: true)
        }
        return .init(id: item.id, source: item.recordingSource, createdAt: item.createdAt,
                     state: .publishingOrPending,
                     safeStatusText: item.failureCategory == "transient" ? "Waiting to retry" : "Publishing local copy",
                     canRetry: false)
    }
    private func publishPresentation() {
        let snapshot = recoveryCenterSnapshot
        onPresentationChange?(snapshot.presentation)
        onRecoveryCenterSnapshotChange?(snapshot)
    }
    private func simpleName(_ name: String) -> Bool { !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\\") && !name.hasPrefix(".") }
}
