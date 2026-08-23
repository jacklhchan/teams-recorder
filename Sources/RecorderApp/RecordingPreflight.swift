import Foundation

enum RecordingPreflightKind: Equatable {
    case manual
    case teamsAutomatic
}

enum RecordingSignalObservation: Equatable {
    case detected
    case silent
    case unavailable
}

enum RecordingCaptureObservation: Equatable {
    case ready
    case selectedApplicationDisconnected
    case unavailable
}

enum RecordingLifecycleObservation: Equatable {
    case idle
    case transitionOwned
}

enum RecordingStorageObservation: Equatable {
    case decision(RecordingStorageDecision)
    case localAdmissionUnavailable
    case capacityUnavailable
}

enum RecordingReadinessSeverity: Equatable {
    case warning
    case blocked
}

enum RecordingReadinessIssueCode: String, Equatable {
    case screenPermission
    case microphonePermission
    case captureUnavailable
    case lifecycleBusy
    case localAdmissionUnavailable
    case localStorageCritical
    case storageWarning
    case storageAudioOnly
    case storageUnavailable
    case microphoneNotSelected
    case microphoneSilent
    case microphoneSignalUnavailable
    case systemAudioSilent
    case systemAudioSignalUnavailable
    case destinationUnavailable
    case readinessTimedOut
}

enum RecordingReadinessRepairAction: Equatable {
    case openCaptureSettings
    case refreshCapture
    case chooseMicrophone
    case chooseOutputFolder
}

struct RecordingReadinessIssue: Equatable {
    let code: RecordingReadinessIssueCode
    let severity: RecordingReadinessSeverity
    let message: String
    let repairAction: RecordingReadinessRepairAction?
}

struct RecordingReadinessSnapshot: Equatable {
    let kind: RecordingPreflightKind
    let screenPermission: CapturePermissionState
    let microphonePermission: CapturePermissionState
    let capture: RecordingCaptureObservation
    let lifecycle: RecordingLifecycleObservation
    let expectsMicrophone: Bool
    let expectsSystemAudio: Bool
    let microphoneSelected: Bool
    let microphoneSignal: RecordingSignalObservation
    let systemSignal: RecordingSignalObservation
    let storage: RecordingStorageObservation
    let destination: RecordingDestinationState
}

enum RecordingReadinessDecision: Equatable {
    case ready
    case warning([RecordingReadinessIssue])
    case blocked([RecordingReadinessIssue])
}

enum RecordingReadinessEvaluator {
    static func evaluate(_ snapshot: RecordingReadinessSnapshot) -> RecordingReadinessDecision {
        var blockers: [RecordingReadinessIssue] = []

        appendPermissionBlockers(snapshot, to: &blockers)

        switch snapshot.capture {
        case .ready:
            break
        case .selectedApplicationDisconnected:
            blockers.append(RecordingReadinessIssue(
                code: .captureUnavailable,
                severity: .blocked,
                message: "The selected application is disconnected.",
                repairAction: .refreshCapture
            ))
        case .unavailable:
            blockers.append(RecordingReadinessIssue(
                code: .captureUnavailable,
                severity: .blocked,
                message: "The capture source is unavailable.",
                repairAction: .refreshCapture
            ))
        }

        if snapshot.lifecycle == .transitionOwned {
            blockers.append(RecordingReadinessIssue(
                code: .lifecycleBusy,
                severity: .blocked,
                message: "Another recording transition is in progress.",
                repairAction: nil
            ))
        }

        switch snapshot.storage {
        case .localAdmissionUnavailable:
            blockers.append(RecordingReadinessIssue(
                code: .localAdmissionUnavailable,
                severity: .blocked,
                message: "The local recording folder is not ready for a safe recording.",
                repairAction: nil
            ))
        case .capacityUnavailable:
            blockers.append(RecordingReadinessIssue(
                code: .storageUnavailable,
                severity: .blocked,
                message: "Available local storage could not be confirmed safely.",
                repairAction: nil
            ))
        case let .decision(decision) where decision == .stop:
            blockers.append(RecordingReadinessIssue(
                code: .localStorageCritical,
                severity: .blocked,
                message: "Recording cannot start safely because local storage is critically low.",
                repairAction: nil
            ))
        case .decision:
            break
        }

        guard blockers.isEmpty else {
            return .blocked(blockers)
        }

        var warnings: [RecordingReadinessIssue] = []

        if snapshot.expectsMicrophone {
            if !snapshot.microphoneSelected {
                warnings.append(RecordingReadinessIssue(
                    code: .microphoneNotSelected,
                    severity: .warning,
                    message: "No microphone is selected; the system default may be used.",
                    repairAction: .chooseMicrophone
                ))
            }

            switch snapshot.microphoneSignal {
            case .detected:
                break
            case .silent:
                warnings.append(RecordingReadinessIssue(
                    code: .microphoneSilent,
                    severity: .warning,
                    message: "No microphone signal is currently detected.",
                    repairAction: .chooseMicrophone
                ))
            case .unavailable:
                warnings.append(RecordingReadinessIssue(
                    code: .microphoneSignalUnavailable,
                    severity: .warning,
                    message: "Microphone signal could not be confirmed.",
                    repairAction: .chooseMicrophone
                ))
            }
        }

        if snapshot.expectsSystemAudio {
            switch snapshot.systemSignal {
            case .detected:
                break
            case .silent:
                warnings.append(RecordingReadinessIssue(
                    code: .systemAudioSilent,
                    severity: .warning,
                    message: "No system-audio signal is currently detected.",
                    repairAction: .openCaptureSettings
                ))
            case .unavailable:
                warnings.append(RecordingReadinessIssue(
                    code: .systemAudioSignalUnavailable,
                    severity: .warning,
                    message: "System-audio signal could not be confirmed.",
                    repairAction: .openCaptureSettings
                ))
            }
        }

        switch snapshot.destination {
        case .ready:
            break
        case .needsFolderAccess, .unavailable:
            warnings.append(RecordingReadinessIssue(
                code: .destinationUnavailable,
                severity: .warning,
                message: "The recording will be kept locally until destination access is restored.",
                repairAction: .chooseOutputFolder
            ))
        }

        switch snapshot.storage {
        case let .decision(decision) where decision == .warn:
            warnings.append(RecordingReadinessIssue(
                code: .storageWarning,
                severity: .warning,
                message: "Storage is low; recording can continue with all selected capture sources.",
                repairAction: nil
            ))
        case let .decision(decision) where decision == .audioOnly:
            warnings.append(RecordingReadinessIssue(
                code: .storageAudioOnly,
                severity: .warning,
                message: "Storage is low; recording can start with screen capture disabled.",
                repairAction: nil
            ))
        case .decision, .localAdmissionUnavailable, .capacityUnavailable:
            break
        }

        return warnings.isEmpty ? .ready : .warning(warnings)
    }

    private static func appendPermissionBlockers(
        _ snapshot: RecordingReadinessSnapshot,
        to blockers: inout [RecordingReadinessIssue]
    ) {
        switch snapshot.screenPermission {
        case .granted:
            break
        case .notDetermined, .denied, .restricted:
            blockers.append(RecordingReadinessIssue(
                code: .screenPermission,
                severity: .blocked,
                message: "Screen & System Audio permission is required.",
                repairAction: .openCaptureSettings
            ))
        }

        guard snapshot.expectsMicrophone else {
            return
        }

        switch snapshot.microphonePermission {
        case .granted:
            break
        case .notDetermined, .denied, .restricted:
            blockers.append(RecordingReadinessIssue(
                code: .microphonePermission,
                severity: .blocked,
                message: "Microphone permission is required.",
                repairAction: .openCaptureSettings
            ))
        }
    }
}

struct RecordingPreflightRequest: Equatable {
    let id: UUID
    let kind: RecordingPreflightKind
}

enum RecordingPreflightState: Equatable {
    case idle
    case checking(RecordingPreflightRequest)
    case ready(RecordingPreflightRequest)
    case warning(RecordingPreflightRequest, [RecordingReadinessIssue])
    case blocked(RecordingPreflightRequest, [RecordingReadinessIssue])

    var requestID: UUID? {
        switch self {
        case .idle:
            return nil
        case let .checking(request), let .ready(request),
             let .warning(request, _), let .blocked(request, _):
            return request.id
        }
    }
}

enum RecordingPreflightResolution: Equatable {
    case ready(RecordingPreflightRequest)
    case warning(RecordingPreflightRequest, [RecordingReadinessIssue])
    case blocked(RecordingPreflightRequest, [RecordingReadinessIssue])
    case stale
}

@MainActor
final class RecordingPreflightCoordinator {
    private enum RaceOutcome {
        case snapshot(RecordingReadinessSnapshot)
        case timedOut
        case stale
    }

    private final class ActiveRequest: @unchecked Sendable {
        let request: RecordingPreflightRequest
        let generation: UInt64
        let gate: RaceGate
        var loaderTask: Task<Void, Never>?
        var deadlineTask: Task<Void, Never>?

        init(
            request: RecordingPreflightRequest,
            generation: UInt64,
            gate: RaceGate
        ) {
            self.request = request
            self.generation = generation
            self.gate = gate
        }
    }

    private final class RaceGate: @unchecked Sendable {
        private let lock = NSLock()
        private var resolved = false
        private var continuation: CheckedContinuation<RaceOutcome, Never>?
        private var pendingOutcome: RaceOutcome?

        func install(_ continuation: CheckedContinuation<RaceOutcome, Never>) {
            let outcome: RaceOutcome? = withLock {
                if let pendingOutcome {
                    self.pendingOutcome = nil
                    return pendingOutcome
                }
                if resolved {
                    return .stale
                }
                self.continuation = continuation
                return nil
            }

            outcome.map { continuation.resume(returning: $0) }
        }

        @discardableResult
        func resolve(_ outcome: RaceOutcome) -> Bool {
            let continuation: CheckedContinuation<RaceOutcome, Never>? = withLock {
                guard !resolved else {
                    return nil
                }
                resolved = true
                guard let continuation = self.continuation else {
                    pendingOutcome = outcome
                    return nil
                }
                self.continuation = nil
                return continuation
            }

            continuation?.resume(returning: outcome)
            return continuation != nil
        }

        private func withLock<T>(_ body: () -> T) -> T {
            lock.lock()
            defer { lock.unlock() }
            return body()
        }
    }

    private let deadline: @Sendable () async -> Void
    private var generation: UInt64 = 0
    private var activeRequest: ActiveRequest?

    private(set) var state: RecordingPreflightState = .idle

    init(
        deadline: @escaping @Sendable () async -> Void = {
            try? await Task.sleep(for: .seconds(2))
        }
    ) {
        self.deadline = deadline
    }

    func evaluate(
        kind: RecordingPreflightKind,
        load: @escaping @MainActor @Sendable (
            RecordingPreflightRequest
        ) async -> RecordingReadinessSnapshot
    ) async -> RecordingPreflightResolution {
        invalidate()

        generation &+= 1
        let request = RecordingPreflightRequest(id: UUID(), kind: kind)
        let gate = RaceGate()
        let activeRequest = ActiveRequest(
            request: request,
            generation: generation,
            gate: gate
        )
        self.activeRequest = activeRequest
        state = .checking(request)

        let deadline = self.deadline
        let outcome = await withTaskCancellationHandler(operation: {
            await withCheckedContinuation { (continuation: CheckedContinuation<RaceOutcome, Never>) in
                gate.install(continuation)
                activeRequest.loaderTask = Task { @MainActor [gate, load, request] in
                    let snapshot = await load(request)
                    gate.resolve(.snapshot(snapshot))
                }
                activeRequest.deadlineTask = Task.detached { [deadline, gate] in
                    await deadline()
                    gate.resolve(.timedOut)
                }
            }
        }, onCancel: {
            gate.resolve(.stale)
        })

        activeRequest.loaderTask?.cancel()
        activeRequest.deadlineTask?.cancel()
        activeRequest.loaderTask = nil
        activeRequest.deadlineTask = nil

        guard isCurrent(activeRequest) else {
            return .stale
        }

        switch outcome {
        case let .snapshot(snapshot):
            switch RecordingReadinessEvaluator.evaluate(snapshot) {
            case .ready:
                state = .ready(request)
                return .ready(request)
            case let .warning(issues):
                state = .warning(request, issues)
                return .warning(request, issues)
            case let .blocked(issues):
                state = .blocked(request, issues)
                return .blocked(request, issues)
            }
        case .timedOut:
            let issue = RecordingReadinessIssue(
                code: .readinessTimedOut,
                severity: .blocked,
                message: "Recording readiness could not be confirmed in time.",
                repairAction: nil
            )
            state = .blocked(request, [issue])
            return .blocked(request, [issue])
        case .stale:
            if isCurrent(activeRequest) {
                self.activeRequest = nil
                state = .idle
            }
            return .stale
        }
    }

    func acceptWarning(requestID: UUID) -> RecordingPreflightRequest? {
        guard case let .warning(request, _) = state, request.id == requestID else {
            return nil
        }
        state = .ready(request)
        return request
    }

    func cancel(requestID: UUID) -> Bool {
        guard let activeRequest, activeRequest.request.id == requestID else {
            return false
        }
        invalidate()
        return true
    }

    func invalidate() {
        generation &+= 1
        guard let activeRequest else {
            state = .idle
            return
        }
        self.activeRequest = nil
        activeRequest.gate.resolve(.stale)
        activeRequest.loaderTask?.cancel()
        activeRequest.deadlineTask?.cancel()
        state = .idle
    }

    private func isCurrent(_ activeRequest: ActiveRequest) -> Bool {
        self.activeRequest === activeRequest
            && generation == activeRequest.generation
            && state.requestID == activeRequest.request.id
    }
}
