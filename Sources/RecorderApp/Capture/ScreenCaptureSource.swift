@preconcurrency import AVFoundation
@preconcurrency import ScreenCaptureKit
import AppKit
import OSLog
import CoreGraphics
import Foundation

enum CaptureEvent: Error, Equatable {
    case applicationDisconnected(String)
    case selectedApplicationRequiresReconnect
    case screenRecordingPermissionDenied
    case microphonePermissionDenied
    case microphoneUnavailable
    case microphoneDisconnected
    case microphoneSilence
    case systemAudioCaptureFailed
    case microphoneCaptureFailed
    case invalidSampleBuffer(AudioSourceKind)
    case conversionFailed(AudioSourceKind)
    case missingCaptureEntitlements
    case streamStoppedByUser
    case streamStoppedBySystem
    case streamFailed
    case screenTargetLost(CaptureFilterRevision)
    case screenFrameUnavailable(CaptureFilterRevision)
    case screenCaptureFailed
}

enum CaptureStatus: Equatable {
    case ready(String)
    case warning(String)
    case error(String)
}

enum CaptureStatusMapper {
    static func status(for event: CaptureEvent, isWebinar: Bool = false) -> CaptureStatus {
        switch event {
        case .applicationDisconnected, .selectedApplicationRequiresReconnect:
            return .warning("App audio disconnected")
        case .screenRecordingPermissionDenied:
            return .error("Screen & System Audio Recording permission denied")
        case .microphonePermissionDenied:
            return .error("Microphone permission denied")
        case .microphoneUnavailable:
            return .error("Microphone unavailable")
        case .microphoneDisconnected:
            return .warning("Microphone disconnected")
        case .microphoneSilence:
            return .warning("No microphone signal")
        case .systemAudioCaptureFailed:
            return .error("System audio capture failed")
        case .microphoneCaptureFailed:
            return .error("Microphone capture failed")
        case .invalidSampleBuffer, .conversionFailed:
            return .warning("Audio buffer skipped")
        case .missingCaptureEntitlements:
            return .error("Audio capture is missing required entitlements")
        case .streamStoppedByUser:
            return .warning("Audio capture stopped by user")
        case .streamStoppedBySystem:
            return .error("Audio capture stopped by macOS")
        case .streamFailed:
            return .error("Audio capture failed")
        case .screenTargetLost:
            return .warning(isWebinar ? "Webinar window was closed" : "Teams screen target was closed")
        case .screenFrameUnavailable:
            return .warning(isWebinar ? "Webinar window frame unavailable" : "Teams screen frame unavailable")
        case .screenCaptureFailed:
            return .warning("Screen frame capture unavailable")
        }
    }
}

enum CaptureSourceError: LocalizedError, Equatable {
    case noDisplay
    case selectedApplicationUnavailable
    case microphoneDeviceUnavailable
    case screenRecordingPermissionDenied
    case microphonePermissionDenied
    case systemAudioCaptureFailed
    case microphoneCaptureFailed
    case missingCaptureEntitlements
    case streamAlreadyRunning
    case streamStartCancelled
    case streamStoppedByUser
    case streamStoppedBySystem
    case streamFailure

    var errorDescription: String? {
        switch self {
        case .noDisplay:
            return "No display is available for system audio capture."
        case .selectedApplicationUnavailable:
            return "The selected application is no longer running."
        case .microphoneDeviceUnavailable:
            return "The selected microphone is unavailable."
        case .screenRecordingPermissionDenied:
            return "Screen & System Audio Recording permission is denied."
        case .microphonePermissionDenied:
            return "Microphone permission is denied."
        case .systemAudioCaptureFailed:
            return "System audio capture failed."
        case .microphoneCaptureFailed:
            return "Microphone capture failed."
        case .missingCaptureEntitlements:
            return "Audio capture is missing required entitlements."
        case .streamAlreadyRunning:
            return "Audio capture is already running."
        case .streamStartCancelled:
            return "Audio capture start was cancelled."
        case .streamStoppedByUser:
            return "Audio capture was stopped by the user."
        case .streamStoppedBySystem:
            return "Audio capture was stopped by macOS."
        case .streamFailure:
            return "Audio capture failed."
        }
    }
}

enum CaptureErrorMapper {
    static func event(for error: NSError) -> CaptureEvent {
        guard error.domain == SCStreamErrorDomain,
              let code = SCStreamError.Code(rawValue: error.code) else {
            return .streamFailed
        }
        switch code {
        case .userDeclined:
            return .screenRecordingPermissionDenied
        case .failedNoMatchingApplicationContext:
            return .selectedApplicationRequiresReconnect
        case .missingEntitlements:
            return .missingCaptureEntitlements
        case .userStopped:
            return .streamStoppedByUser
        case .failedToStartAudioCapture, .failedToStopAudioCapture:
            return .systemAudioCaptureFailed
        case .failedToStartMicrophoneCapture:
            return .microphoneCaptureFailed
        case .systemStoppedStream:
            return .streamStoppedBySystem
        default:
            return .streamFailed
        }
    }

    static func sourceError(for event: CaptureEvent) -> CaptureSourceError {
        switch event {
        case .screenRecordingPermissionDenied:
            return .screenRecordingPermissionDenied
        case .microphonePermissionDenied:
            return .microphonePermissionDenied
        case .microphoneUnavailable, .microphoneDisconnected:
            return .microphoneDeviceUnavailable
        case .systemAudioCaptureFailed:
            return .systemAudioCaptureFailed
        case .microphoneCaptureFailed:
            return .microphoneCaptureFailed
        case .selectedApplicationRequiresReconnect, .applicationDisconnected:
            return .selectedApplicationUnavailable
        case .missingCaptureEntitlements:
            return .missingCaptureEntitlements
        case .streamStoppedByUser:
            return .streamStoppedByUser
        case .streamStoppedBySystem:
            return .streamStoppedBySystem
        default:
            return .streamFailure
        }
    }
}

enum CaptureStreamStopClassifier {
    static func event(for error: NSError) -> CaptureEvent {
        let event = CaptureErrorMapper.event(for: error)
        // A delegate stop is terminal: the stream and microphone output are already gone.
        switch event {
        case .streamStoppedByUser, .streamStoppedBySystem, .missingCaptureEntitlements:
            return event
        default:
            return .streamFailed
        }
    }
}

enum CaptureMicrophoneAuthorization {
    case authorized
    case denied
    case restricted
    case notDetermined

    init(_ status: AVAuthorizationStatus) {
        switch status {
        case .authorized:
            self = .authorized
        case .denied:
            self = .denied
        case .restricted:
            self = .restricted
        case .notDetermined:
            self = .notDetermined
        @unknown default:
            self = .denied
        }
    }
}

enum CapturePermissionPreflight {
    static func error(
        screenCaptureAllowed: Bool,
        microphoneAuthorization: CaptureMicrophoneAuthorization,
        requiresMicrophone: Bool = true
    ) -> CaptureEvent? {
        guard screenCaptureAllowed else {
            return .screenRecordingPermissionDenied
        }
        guard requiresMicrophone else { return nil }
        switch microphoneAuthorization {
        case .authorized:
            return nil
        case .denied, .restricted, .notDetermined:
            return .microphonePermissionDenied
        }
    }
}

enum CaptureProcessResolver {
    static func currentApplication(
        for selection: ResolvedCaptureSelection,
        availableApplications: [CaptureApplication]
    ) -> CaptureApplication? {
        guard case let .application(selectedApplication) = selection else {
            return nil
        }
        return availableApplications.first {
            $0.processID == selectedApplication.processID &&
                $0.bundleIdentifier == selectedApplication.bundleIdentifier
        }
    }
}

enum MicrophoneDeviceResolver {
    static func resolve(
        coreAudioUID: String,
        availableCaptureDeviceUIDs: [String]
    ) throws -> String {
        guard availableCaptureDeviceUIDs.contains(coreAudioUID) else {
            throw CaptureSourceError.microphoneDeviceUnavailable
        }
        return coreAudioUID
    }

    static func resolveCurrentCaptureDeviceUID(coreAudioUID: String?) throws -> String? {
        guard let coreAudioUID else {
            return nil
        }
        guard !coreAudioUID.isEmpty else {
            throw CaptureSourceError.microphoneDeviceUnavailable
        }
        let session = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone],
            mediaType: .audio,
            position: .unspecified
        )
        return try resolve(
            coreAudioUID: coreAudioUID,
            availableCaptureDeviceUIDs: session.devices.map(\.uniqueID)
        )
    }
}

struct LiveMicrophoneConfiguration: Equatable {
    let sampleRate: Int
    let channelCount: Int
    let capturesAudio: Bool
    let capturesMicrophone: Bool
    let microphoneUID: String?
    let pixelFormat: OSType
}

struct MicrophoneSwitchPlan: Equatable {
    let configuration: LiveMicrophoneConfiguration
    let rollbackConfiguration: LiveMicrophoneConfiguration
    let requiresOutputReattach = false

    init(previous: LiveMicrophoneConfiguration, requestedUID: String?) {
        rollbackConfiguration = previous
        configuration = LiveMicrophoneConfiguration(
            sampleRate: previous.sampleRate,
            channelCount: previous.channelCount,
            capturesAudio: previous.capturesAudio,
            capturesMicrophone: previous.capturesMicrophone,
            microphoneUID: requestedUID,
            pixelFormat: previous.pixelFormat
        )
    }
}

protocol MicrophoneConfigurationUpdating {
    func update(_ configuration: LiveMicrophoneConfiguration) throws
}

enum MicrophoneSwitchConfigurationOperation {
    static func apply(
        _ plan: MicrophoneSwitchPlan,
        updater: MicrophoneConfigurationUpdating
    ) -> MicrophoneSwitchOutcome {
        do {
            try updater.update(plan.configuration)
            return .switched(previousUID: plan.rollbackConfiguration.microphoneUID, currentUID: plan.configuration.microphoneUID)
        } catch {
            do {
                try updater.update(plan.rollbackConfiguration)
            } catch {
                return .failed(requestedUID: plan.configuration.microphoneUID, message: "Microphone configuration update failed")
            }
            return .failed(requestedUID: plan.configuration.microphoneUID, message: "Microphone configuration update failed")
        }
    }
}

struct LiveMicrophoneSwitchLifecycle {
    private var pending: (token: MicrophoneSwitchLifecycleToken, requestedUID: String?)?

    mutating func begin(_ token: MicrophoneSwitchLifecycleToken, requestedUID: String?) {
        pending = (token, requestedUID)
    }

    mutating func commitFirstFrame(for token: MicrophoneSwitchLifecycleToken) -> String? {
        guard pending?.token == token else { return nil }
        defer { pending = nil }
        return pending?.requestedUID
    }
}

enum MicrophoneSwitchAdmission {
    static func admit(requestedUID: String?, availableUIDs: [String]) -> MicrophoneSwitchOutcome {
        guard let requestedUID else { return .unchanged(currentUID: nil) }
        return availableUIDs.contains(requestedUID)
            ? .unchanged(currentUID: requestedUID)
            : .unavailable(requestedUID: requestedUID, reason: .deviceMissing)
    }
}

struct CaptureSessionToken: Equatable {
    let generation: UInt64
    let streamIdentity: ObjectIdentifier
}

struct CaptureStartReservation: Equatable {
    fileprivate let generation: UInt64
}

struct CaptureLifecycleCoordinator {
    private enum State: Equatable {
        case idle
        case starting(CaptureStartReservation)
        case cancellingStart(CaptureStartReservation)
        case active(CaptureSessionToken)
        case stopping(CaptureSessionToken)
    }

    private var state: State = .idle
    private var nextReservationGeneration: UInt64 = 0

    mutating func reserveStart() throws -> CaptureStartReservation {
        guard state == .idle else {
            throw CaptureSourceError.streamAlreadyRunning
        }
        nextReservationGeneration &+= 1
        let reservation = CaptureStartReservation(
            generation: nextReservationGeneration
        )
        state = .starting(reservation)
        return reservation
    }

    mutating func activate(
        reservation: CaptureStartReservation,
        token: CaptureSessionToken
    ) -> Bool {
        guard state == .starting(reservation) else {
            return false
        }
        state = .active(token)
        return true
    }

    mutating func cancelStart(_ reservation: CaptureStartReservation) {
        guard state == .starting(reservation) ||
                state == .cancellingStart(reservation) else {
            return
        }
        state = .idle
    }

    mutating func cancelCurrentStart() {
        guard case let .starting(reservation) = state else { return }
        state = .cancellingStart(reservation)
    }

    mutating func beginStop(
        expected token: CaptureSessionToken?
    ) -> CaptureSessionToken? {
        guard case let .active(activeToken) = state,
              token == nil || token == activeToken else {
            return nil
        }
        state = .stopping(activeToken)
        return activeToken
    }

    @discardableResult
    mutating func finishStop(_ token: CaptureSessionToken) -> Bool {
        guard state == .stopping(token) else { return false }
        state = .idle
        return true
    }

    func isActive(_ token: CaptureSessionToken) -> Bool {
        state == .active(token)
    }

    func isStarting(_ reservation: CaptureStartReservation) -> Bool {
        state == .starting(reservation)
    }
}

struct CaptureSessionEventState {
    private var lastMicrophoneAudioAt: Date?
    private var hasReportedMicrophoneSilence = false
    private var hasReportedMicrophoneDisconnect = false
    private var hasReportedSelectedApplicationDisconnect = false

    mutating func markSelectedApplicationDisconnected() -> Bool {
        guard !hasReportedSelectedApplicationDisconnect else {
            return false
        }
        hasReportedSelectedApplicationDisconnect = true
        return true
    }

    mutating func clearSelectedApplicationDisconnect() {
        hasReportedSelectedApplicationDisconnect = false
    }

    mutating func recordMicrophoneAudio(at date: Date = Date()) {
        lastMicrophoneAudioAt = date
        hasReportedMicrophoneSilence = false
    }

    mutating func microphoneHealthEvent(
        now: Date,
        silenceThreshold: TimeInterval,
        isDeviceAvailable: Bool
    ) -> CaptureEvent? {
        guard isDeviceAvailable else {
            guard !hasReportedMicrophoneDisconnect else { return nil }
            hasReportedMicrophoneDisconnect = true
            return .microphoneUnavailable
        }

        guard let lastMicrophoneAudioAt,
              now.timeIntervalSince(lastMicrophoneAudioAt) >= silenceThreshold,
              !hasReportedMicrophoneSilence else {
            return nil
        }
        hasReportedMicrophoneSilence = true
        return .microphoneSilence
    }
}

struct SelectedApplicationLivenessSnapshot: Equatable {
    let filterGeneration: UInt64
    let application: CaptureApplication
}

struct SelectedApplicationReconnectUpdate: Equatable {
    let filterGeneration: UInt64
    let application: CaptureApplication
}

let captureLog = Logger(subsystem: Bundle.main.bundleIdentifier ?? "LocalMeetingRecorder",
                                category: "AudioContinuity")

enum SelectedProcessStatus { case original, ended, unknown }

struct SelectedApplicationSessionState {
    private var consecutiveMisses = 0
    private var wasListed = true

    mutating func observeLiveness(for snapshot: SelectedApplicationLivenessSnapshot,
                                  listed: Bool, process: SelectedProcessStatus) -> CaptureEvent? {
        guard snapshot.filterGeneration == filterGeneration, snapshot.application == application,
              !isDisconnected else { return nil }
        guard application.bundleIdentifier == "com.microsoft.teams2" else {
            return listed ? nil : markDisconnected(for: snapshot)
        }
        // An SCShareableContent snapshot is not a process exit notification. The
        // existing filter stays pinned to the selected process, even if hidden.
        if process == .ended {
            captureLog.error("Original Teams process exited. Explicit reconnect required.")
            return markDisconnected(for: snapshot)
        }
        if wasListed != listed {
            wasListed = listed
            if listed { captureLog.notice("Teams enumeration recovered.") }
            else { captureLog.notice("Teams missing from capture enumeration. Checking original process.") }
        }
        if listed || process == .original {
            consecutiveMisses = 0
            return nil
        }
        consecutiveMisses += 1
        guard consecutiveMisses >= 3 else { return nil }
        captureLog.error("Teams identity unavailable across repeated scans.")
        return markDisconnected(for: snapshot)
    }

    private(set) var application: CaptureApplication
    private(set) var isDisconnected = false
    private var filterGeneration: UInt64 = 1
    private var reconnectUpdate: SelectedApplicationReconnectUpdate?

    init(application: CaptureApplication) {
        self.application = application
    }

    var livenessSnapshot: SelectedApplicationLivenessSnapshot? {
        SelectedApplicationLivenessSnapshot(
            filterGeneration: filterGeneration,
            application: application
        )
    }

    mutating func markDisconnected(
        for snapshot: SelectedApplicationLivenessSnapshot
    ) -> CaptureEvent? {
        guard snapshot.filterGeneration == filterGeneration,
              snapshot.application == application,
              !isDisconnected else {
            return nil
        }
        isDisconnected = true
        return .applicationDisconnected(application.name)
    }

    mutating func beginReconnect(
        to application: CaptureApplication
    ) -> SelectedApplicationReconnectUpdate? {
        guard isDisconnected,
              self.application.webinarWindow == nil, application.webinarWindow == nil,
              reconnectUpdate == nil,
              application.bundleIdentifier == self.application.bundleIdentifier else {
            return nil
        }
        let update = SelectedApplicationReconnectUpdate(
            filterGeneration: filterGeneration,
            application: application
        )
        reconnectUpdate = update
        return update
    }

    mutating func completeReconnect(
        _ update: SelectedApplicationReconnectUpdate
    ) -> Bool {
        guard reconnectUpdate == update,
              update.filterGeneration == filterGeneration else {
            return false
        }
        application = update.application
        wasListed = true
        consecutiveMisses = 0
        filterGeneration &+= 1
        isDisconnected = false
        reconnectUpdate = nil
        return true
    }

    mutating func failReconnect(_ update: SelectedApplicationReconnectUpdate) {
        guard reconnectUpdate == update else { return }
        reconnectUpdate = nil
    }

    func accepts(_ snapshot: SelectedApplicationLivenessSnapshot) -> Bool {
        snapshot.filterGeneration == filterGeneration &&
            snapshot.application == application &&
            isDisconnected
    }
}

enum SelectedApplicationFilterPlan {
    static func includedProcessIDs(
        selected: CaptureApplication,
        applications: [CaptureApplication],
        recorderProcessID: pid_t
    ) throws -> [pid_t] {
        guard applications.contains(where: {
            $0.processID == selected.processID &&
                $0.bundleIdentifier == selected.bundleIdentifier
        }), applications.contains(where: {
            $0.processID == recorderProcessID
        }) else {
            throw CaptureSourceError.selectedApplicationUnavailable
        }
        return [selected.processID, recorderProcessID]
    }
}

enum SelectedTeamsScreenTargetPlan {
    static func accepts(
        _ target: TeamsWindowIdentity?,
        selected: CaptureApplication
    ) -> Bool {
        guard selected.bundleIdentifier == ScreenCaptureRoutingPlan.teamsBundleIdentifier else {
            return false
        }
        return target.map { $0.processID == selected.processID } ?? true
    }
}

enum TeamsWindowFilterMatchPlan {
    static func accepts(
        _ identity: TeamsWindowIdentity,
        windowID: CGWindowID,
        ownerProcessID: pid_t?,
        ownerBundleIdentifier: String?
    ) -> Bool {
        windowID == identity.windowID &&
            ownerProcessID == identity.processID &&
            ownerBundleIdentifier == ScreenCaptureRoutingPlan.teamsBundleIdentifier
    }
}

final class CaptureSessionGate {
    private let lock = NSLock()
    private var nextGeneration: UInt64 = 0
    private var activeToken: CaptureSessionToken?

    func issueToken(streamIdentity: ObjectIdentifier) -> CaptureSessionToken {
        lock.lock()
        defer { lock.unlock() }
        nextGeneration &+= 1
        return CaptureSessionToken(
            generation: nextGeneration,
            streamIdentity: streamIdentity
        )
    }

    func activate(_ token: CaptureSessionToken) {
        lock.lock()
        activeToken = token
        lock.unlock()
    }

    func activate(streamIdentity: ObjectIdentifier) -> CaptureSessionToken {
        let token = issueToken(streamIdentity: streamIdentity)
        activate(token)
        return token
    }

    func deactivate(_ token: CaptureSessionToken) {
        lock.lock()
        if activeToken == token {
            activeToken = nil
        }
        lock.unlock()
    }

    func accepts(
        _ token: CaptureSessionToken,
        streamIdentity: ObjectIdentifier
    ) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return activeToken == token && token.streamIdentity == streamIdentity
    }
}

final class SerialCaptureDelivery {
    private let token: CaptureSessionToken
    private let gate: CaptureSessionGate
    private let queue: DispatchQueue

    init(
        token: CaptureSessionToken,
        gate: CaptureSessionGate,
        label: String
    ) {
        self.token = token
        self.gate = gate
        self.queue = DispatchQueue(label: label, qos: .userInitiated)
    }

    func enqueue(
        streamIdentity: ObjectIdentifier,
        _ work: @escaping () -> Void
    ) {
        queue.async { [gate, token] in
            guard gate.accepts(token, streamIdentity: streamIdentity) else {
                return
            }
            work()
        }
    }

    func isActive(streamIdentity: ObjectIdentifier) -> Bool {
        gate.accepts(token, streamIdentity: streamIdentity)
    }

    func drain() {
        queue.sync {}
    }
}

final class ScreenCaptureSource: NSObject {
    typealias AudioHandler = (AudioFrameBlock) -> Void
    typealias VideoHandler = (ScreenVideoFrame) -> Void
    typealias EventHandler = (CaptureEvent) -> Void
    private static let blackBackgroundColor = CGColor(gray: 0, alpha: 1)

    private final class ActiveSession {
        final class PendingMicrophoneSwitch {
            let lifecycle: MicrophoneSwitchLifecycleToken
            let previousUID: String?
            let requestedUID: String?
            let continuation: CheckedContinuation<MicrophoneSwitchOutcome, Never>
            var configurationApplied = false
            var timeoutTask: Task<Void, Never>?

            init(lifecycle: MicrophoneSwitchLifecycleToken, previousUID: String?, requestedUID: String?, continuation: CheckedContinuation<MicrophoneSwitchOutcome, Never>) {
                self.lifecycle = lifecycle
                self.previousUID = previousUID
                self.requestedUID = requestedUID
                self.continuation = continuation
            }
        }
        let configurationGate = CaptureConfigurationGate()
        var microphoneConfigurationUncertain = false
        let stream: SCStream
        let output: ScreenCaptureStreamOutput
        let token: CaptureSessionToken
        let eventHandler: EventHandler
        let videoHandler: VideoHandler
        let videoQueue: DispatchQueue
        let routingPlan: ScreenCaptureRoutingPlan
        let screenPixelFormat: OSType
        // Retain the original process object so PID reuse cannot validate a restart.
        var teamsProcess: NSRunningApplication?
        static func pinTeams(_ application: CaptureApplication?) -> NSRunningApplication? {
            guard let application, application.bundleIdentifier == "com.microsoft.teams2",
                  let process = NSRunningApplication(processIdentifier: application.processID),
                  process.bundleIdentifier == application.bundleIdentifier else { return nil }
            return process
        }

        var selectedApplication: CaptureApplication? { selectedApplicationState?.application }
        var selectedApplicationState: SelectedApplicationSessionState?
        var selectedMicrophoneUID: String?
        var microphoneSwitchLifecycle = LiveMicrophoneSwitchLifecycle()
        var microphoneSwitchLineage: (sourceSessionID: UUID, recordingEpoch: UInt64, generation: UInt64)?
        var pendingMicrophoneSwitch: PendingMicrophoneSwitch?
        var eventState = CaptureSessionEventState()
        var livenessTask: Task<Void, Never>?
        var screenTargetLivenessTask: Task<Void, Never>?
        var filterCoordinator: CaptureFilterCoordinator
        var routingState: ScreenCaptureRoutingState
        var committedFilterRevision: CaptureFilterRevision?
        var committedFilterIntent: CaptureStreamIntent?
        var committedScreenTarget: TeamsWindowIdentity?
        var filterWaiters = CaptureFilterWaiterRegistry()
        var filterWaiterContinuations: [UUID: CheckedContinuation<CaptureFilterRevision, Error>] = [:]

        init(
            stream: SCStream,
            output: ScreenCaptureStreamOutput,
            token: CaptureSessionToken,
            eventHandler: @escaping EventHandler,
            videoHandler: @escaping VideoHandler,
            routingPlan: ScreenCaptureRoutingPlan,
            screenPixelFormat: OSType,
            selectedApplication: CaptureApplication?,
            selectedMicrophoneUID: String?
        ) {
            self.stream = stream
            self.output = output
            self.token = token
            self.eventHandler = eventHandler
            self.videoHandler = videoHandler
            self.routingPlan = routingPlan
            self.screenPixelFormat = screenPixelFormat
            self.videoQueue = DispatchQueue(
                label: "\(routingPlan.videoQueueLabel).\(token.generation)",
                qos: .userInitiated
            )
            self.teamsProcess = Self.pinTeams(selectedApplication)
            self.selectedApplicationState = selectedApplication.map(
                SelectedApplicationSessionState.init(application:)
            )
            self.selectedMicrophoneUID = selectedMicrophoneUID
            self.committedScreenTarget = selectedApplication?.webinarWindow?.identity
            let initialIntent = selectedApplication.map {
                CaptureStreamIntent(filter: .application($0), cadence: $0.webinarWindow == nil ? .idle : .enabled)
            }
            let initialRevision = initialIntent.map { _ in
                CaptureFilterCoordinator.startupRevision
            }
            self.filterCoordinator = CaptureFilterCoordinator(initialIntent: initialIntent)
            self.routingState = ScreenCaptureRoutingState(initialRevision: initialRevision)
            self.committedFilterRevision = initialRevision
            self.committedFilterIntent = initialIntent
        }
    }

    private let stateLock = NSLock()
    private let sessionGate = CaptureSessionGate()
    private let systemAudioQueue = DispatchQueue(
        label: "local-meeting-recorder.capture.system",
        qos: .userInitiated
    )
    private let microphoneQueue = DispatchQueue(
        label: "local-meeting-recorder.capture.microphone",
        qos: .userInitiated
    )
    private var activeSession: ActiveSession?
    private var lifecycle = CaptureLifecycleCoordinator()

    var screenVideoFormat: ScreenVideoFormat {
        stateLock.lock()
        let pixelFormat = activeSession?.screenPixelFormat
        stateLock.unlock()
        return ScreenVideoFormat(
            width: 1_600,
            height: 900,
            pixelFormat: pixelFormat ?? kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        )
    }

    /// Configuration transactions are serialized with screen updates. Physical
    /// device continuity remains a release UAT requirement for this candidate.
    var supportsLiveMicrophoneSwitch: Bool { true }

    func switchMicrophone(
        to microphoneUID: String?,
        lifecycle token: MicrophoneSwitchLifecycleToken
    ) async -> MicrophoneSwitchOutcome {
        guard let session = currentSession(), session.routingPlan.outputs.contains(.microphone) else {
            return .unavailable(requestedUID: microphoneUID, reason: .streamStopped)
        }
        do {
            return try await session.configurationGate.withLock { [self] in
                guard isSessionActive(session) else {
                    return .unavailable(requestedUID: microphoneUID, reason: .streamStopped)
                }
                return await switchMicrophoneExclusively(to: microphoneUID, lifecycle: token, session: session)
            }
        } catch {
            return .superseded(requestedUID: microphoneUID)
        }
    }

    private func switchMicrophoneExclusively(
        to microphoneUID: String?, lifecycle token: MicrophoneSwitchLifecycleToken,
        session: ActiveSession
    ) async -> MicrophoneSwitchOutcome {
        if !session.microphoneConfigurationUncertain, session.selectedMicrophoneUID == microphoneUID {
            return .unchanged(currentUID: microphoneUID)
        }
        let requestedUID: String?
        do {
            requestedUID = try MicrophoneDeviceResolver.resolveCurrentCaptureDeviceUID(coreAudioUID: microphoneUID)
        } catch {
            return .unavailable(requestedUID: microphoneUID, reason: .deviceMissing)
        }
        let plan = MicrophoneSwitchPlan(
            previous: LiveMicrophoneConfiguration(
                sampleRate: Int(SampleBufferConverter.outputSampleRate), channelCount: 2,
                capturesAudio: true, capturesMicrophone: true,
                microphoneUID: session.selectedMicrophoneUID, pixelFormat: session.screenPixelFormat
            ),
            requestedUID: requestedUID
        )
        let oldConfiguration = Self.liveConfiguration(
            cadence: session.committedFilterIntent?.cadence ?? .idle,
            microphoneUID: session.selectedMicrophoneUID,
            pixelFormat: session.screenPixelFormat
        )
        let newConfiguration = Self.liveConfiguration(
            cadence: session.committedFilterIntent?.cadence ?? .idle,
            microphoneUID: plan.configuration.microphoneUID,
            pixelFormat: session.screenPixelFormat
        )
        return await withCheckedContinuation { continuation in
            stateLock.lock()
            guard activeSession === session,
                  lifecycle.isActive(session.token),
                  session.pendingMicrophoneSwitch == nil,
                  acceptsMicrophoneSwitchToken(token, for: session) else {
                stateLock.unlock()
                continuation.resume(returning: .superseded(requestedUID: microphoneUID))
                return
            }
            let pending = ActiveSession.PendingMicrophoneSwitch(
                lifecycle: token,
                previousUID: session.selectedMicrophoneUID,
                requestedUID: requestedUID,
                continuation: continuation
            )
            session.pendingMicrophoneSwitch = pending
            session.microphoneSwitchLifecycle.begin(token, requestedUID: requestedUID)
            session.microphoneSwitchLineage = (token.sourceSessionID, token.recordingEpoch, token.generation)
            stateLock.unlock()
            Task { [weak self, weak session] in
                guard let self, let session else { return }
                do {
                    try await session.stream.updateConfiguration(newConfiguration)
                    self.microphoneQueue.sync {}
                    session.output.drain()
                    guard self.markMicrophoneConfigurationApplied(session, pending: pending) else {
                        self.finishMicrophoneSwitch(session, pending: pending, outcome: .superseded(requestedUID: microphoneUID))
                        return
                    }
                    pending.timeoutTask = Task { [weak self, weak session, weak pending] in
                        try? await Task.sleep(for: .seconds(2))
                        guard let self, let session, let pending else { return }
                        await self.timeoutMicrophoneSwitch(session, pending: pending, rollback: oldConfiguration)
                    }
                } catch {
                    await self.rollbackMicrophoneSwitch(session, pending: pending, configuration: oldConfiguration,
                        outcome: .failed(requestedUID: microphoneUID, message: "Microphone configuration update failed"))
                }
            }
        }
    }

    private func markMicrophoneConfigurationApplied(
        _ session: ActiveSession,
        pending: ActiveSession.PendingMicrophoneSwitch
    ) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard activeSession === session,
              lifecycle.isActive(session.token),
              session.pendingMicrophoneSwitch === pending else {
            return false
        }
        pending.configurationApplied = true
        return true
    }

    /// Called while stateLock is held, before any SCStream configuration update begins.
    private func acceptsMicrophoneSwitchToken(
        _ token: MicrophoneSwitchLifecycleToken,
        for session: ActiveSession
    ) -> Bool {
        guard let lineage = session.microphoneSwitchLineage else { return true }
        return lineage.sourceSessionID == token.sourceSessionID &&
            lineage.recordingEpoch == token.recordingEpoch &&
            token.generation > lineage.generation
    }

    private func timeoutMicrophoneSwitch(_ session: ActiveSession, pending: ActiveSession.PendingMicrophoneSwitch, rollback: SCStreamConfiguration) async {
        await rollbackMicrophoneSwitch(session, pending: pending, configuration: rollback,
            outcome: .unavailable(requestedUID: pending.requestedUID, reason: .firstFrameTimeout))
    }

    private func beginMicrophoneRollback(_ session: ActiveSession, pending: ActiveSession.PendingMicrophoneSwitch) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard activeSession === session, lifecycle.isActive(session.token),
              session.pendingMicrophoneSwitch === pending else { return false }
        // Keep ownership through rollback, but no late frame can commit it.
        pending.configurationApplied = false
        return true
    }

    private func rollbackMicrophoneSwitch(
        _ session: ActiveSession, pending: ActiveSession.PendingMicrophoneSwitch,
        configuration: SCStreamConfiguration, outcome: MicrophoneSwitchOutcome
    ) async {
        guard beginMicrophoneRollback(session, pending: pending) else {
            finishMicrophoneSwitch(session, pending: pending,
                outcome: .unavailable(requestedUID: pending.requestedUID, reason: .streamStopped))
            return
        }
        do {
            try await session.stream.updateConfiguration(configuration)
            finishMicrophoneSwitch(session, pending: pending, outcome: isSessionActive(session)
                ? outcome : .unavailable(requestedUID: pending.requestedUID, reason: .streamStopped))
        } catch {
            markMicrophoneUncertain(session, pending: pending)
            finishMicrophoneSwitch(session, pending: pending, outcome: isSessionActive(session)
                ? .configurationUncertain(requestedUID: pending.requestedUID)
                : .unavailable(requestedUID: pending.requestedUID, reason: .streamStopped))
        }
    }

    private func markMicrophoneUncertain(_ session: ActiveSession, pending: ActiveSession.PendingMicrophoneSwitch) {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard activeSession === session, session.pendingMicrophoneSwitch === pending else { return }
        session.microphoneConfigurationUncertain = true
    }

    private func claimMicrophoneSwitch(_ session: ActiveSession, pending: ActiveSession.PendingMicrophoneSwitch) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard activeSession === session, session.pendingMicrophoneSwitch === pending else { return false }
        session.pendingMicrophoneSwitch = nil
        pending.timeoutTask?.cancel()
        return true
    }

    private func finishMicrophoneSwitch(_ session: ActiveSession, pending: ActiveSession.PendingMicrophoneSwitch, outcome: MicrophoneSwitchOutcome) {
        guard claimMicrophoneSwitch(session, pending: pending) else { return }
        pending.continuation.resume(returning: outcome)
    }

    func refreshContent() async throws -> [CaptureApplication] {
        let content = try await SCShareableContent.excludingDesktopWindows(
            false,
            onScreenWindowsOnly: false
        )
        return Self.captureApplications(from: content)
    }

    func refreshTeamsWindows() async throws -> [TeamsWindowSnapshot] {
        let content = try await SCShareableContent.excludingDesktopWindows(
            false,
            onScreenWindowsOnly: false
        )
        return content.windows.compactMap { window in
            guard let owner = window.owningApplication,
                  owner.bundleIdentifier == ScreenCaptureRoutingPlan.teamsBundleIdentifier else { return nil }
            return TeamsWindowSnapshot(
                identity: TeamsWindowIdentity(processID: owner.processID, windowID: window.windowID),
                title: window.title ?? "",
                frame: window.frame,
                isOnScreen: window.isOnScreen,
                layer: window.windowLayer
            )
        }
    }

    /// Only reapply the original, audio-only Teams filter. Never change the
    /// microphone configuration, video target, or fall back to all-system audio.
    @MainActor func refreshTeamsAudio(_ application: CaptureApplication) async -> Bool {
        guard application.bundleIdentifier == "com.microsoft.teams2",
              let session = currentSession(), let snapshot = livenessSnapshot(for: session),
              snapshot.application == application,
              await teamsAudioActivity(processID: application.processID) == .duplex,
              !Task.isCancelled else { return false }
        let intent = CaptureStreamIntent(filter: .application(application), cadence: .idle)
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            guard let display = Self.mainDisplay(in: content) else { return false }
            let filter = try Self.makeFilter(intent: intent, content: content, display: display)
            return try await session.configurationGate.withLock { [self] in
                let process = stateLock.withLock { () -> NSRunningApplication? in
                    guard activeSession === session, lifecycle.isActive(session.token),
                          session.selectedApplicationState?.livenessSnapshot == snapshot,
                          session.selectedApplicationState?.isDisconnected == false,
                          session.pendingMicrophoneSwitch == nil,
                          session.filterCoordinator.isCommittedAndIdle(intent) else { return nil }
                    return session.teamsProcess
                }
                guard let process, !process.isTerminated, !Task.isCancelled else { return false }
                do {
                    try await session.stream.updateContentFilter(filter)
                    captureLog.notice("Reapplied original Teams audio filter after signal loss.")
                } catch {
                    captureLog.error("Teams audio filter refresh failed.")
                }
                return true
            }
        } catch {
            return false
        }
    }

    func reconnect(selection: ResolvedCaptureSelection) async throws {
        guard case let .application(application) = selection,
              let session = currentSession(),
              let update = beginReconnect(session, to: application) else {
            throw CaptureSourceError.selectedApplicationUnavailable
        }

        do {
            let intent = CaptureStreamIntent(
                filter: .application(application),
                cadence: .idle
            )
            let process = ActiveSession.pinTeams(application)
            _ = try await awaitFilterIntent(session, intent: intent)
            guard process?.isTerminated != true,
                  completeReconnect(session, update: update, process: process) else {
                throw CaptureSourceError.streamStartCancelled
            }
        } catch let error as CaptureSourceError {
            failReconnect(session, update: update)
            throw error
        } catch {
            failReconnect(session, update: update)
            throw CaptureErrorMapper.sourceError(
                for: CaptureErrorMapper.event(for: error as NSError)
            )
        }
    }

    func updateVideoTarget(
        _ target: TeamsWindowIdentity?
    ) async throws -> CaptureFilterRevision {
        guard let session = currentSession(),
              let application = stateLock.withLock({ session.selectedApplication }),
              SelectedTeamsScreenTargetPlan.accepts(target, selected: application) else {
            throw CaptureSourceError.selectedApplicationUnavailable
        }
        let intent = CaptureStreamIntent(
            filter: target.map(CaptureFilterIntent.teamsWindow) ?? .application(application),
            cadence: target == nil ? .idle : .enabled
        )
        return try await awaitFilterIntent(session, intent: intent)
    }

    private func requestFilterUpdate(
        _ session: ActiveSession,
        intent: CaptureStreamIntent
    ) -> CaptureFilterUpdate? {
        stateLock.lock()
        guard activeSession === session, lifecycle.isActive(session.token) else {
            stateLock.unlock()
            return nil
        }
        let update = session.filterCoordinator.request(intent)
        let resumes = takeFilterWaiterResumes(
            session.filterWaiters.supersedeWaiters(except: intent),
            from: session
        )
        stateLock.unlock()
        resumeFilterWaiters(resumes)
        return update
    }

    private func committedRevision(for session: ActiveSession) -> CaptureFilterRevision? {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard activeSession === session, lifecycle.isActive(session.token) else { return nil }
        return session.committedFilterRevision
    }

    private func awaitFilterIntent(
        _ session: ActiveSession,
        intent: CaptureStreamIntent
    ) async throws -> CaptureFilterRevision {
        let id = UUID()
        guard prepareFilterWaiter(id: id, session: session) else {
            throw CaptureSourceError.streamStartCancelled
        }
        return try await withTaskCancellationHandler(operation: {
            if Task.isCancelled {
                discardFilterWaiterCancellation(id: id, session: session)
                throw CaptureSourceError.streamStartCancelled
            }
            return try await withCheckedThrowingContinuation { continuation in
                stateLock.lock()
                guard activeSession === session, lifecycle.isActive(session.token) else {
                    session.filterWaiters.discardUnregisteredCancellation(id)
                    stateLock.unlock()
                    continuation.resume(throwing: CaptureSourceError.streamStartCancelled)
                    return
                }
                if session.filterCoordinator.hasTerminalFailure(for: intent) {
                    session.filterWaiters.discardUnregisteredCancellation(id)
                    stateLock.unlock()
                    continuation.resume(throwing: CaptureSourceError.streamFailure)
                    return
                }
                let update = session.filterCoordinator.request(intent)
                let superseded = session.filterWaiters.supersedeWaiters(except: intent)
                session.filterWaiterContinuations[id] = continuation
                let registration = session.filterWaiters.register(id, for: intent)
                let immediate: [CaptureFilterWaiterAction]
                if session.filterCoordinator.isCommittedAndIdle(intent),
                   let revision = session.committedFilterRevision {
                    immediate = session.filterWaiters.resolveWaiters(
                        for: intent,
                        result: .success(revision)
                    )
                } else {
                    immediate = []
                }
                let resumes = takeFilterWaiterResumes(superseded + registration + immediate, from: session)
                stateLock.unlock()
                resumeFilterWaiters(resumes)
                if let update {
                    Task { [weak self, weak session] in
                        guard let self, let session else { return }
                        _ = try? await self.applyFilterUpdate(update, to: session)
                    }
                }
            }
        }, onCancel: { [weak self, weak session] in
            self?.cancelFilterWaiter(id: id, session: session)
        })
    }

    private func cancelFilterWaiter(id: UUID, session: ActiveSession?) {
        guard let session else { return }
        stateLock.lock()
        let resumes = takeFilterWaiterResumes(session.filterWaiters.cancel(id), from: session)
        stateLock.unlock()
        resumeFilterWaiters(resumes)
    }

    private func prepareFilterWaiter(id: UUID, session: ActiveSession) -> Bool {
        stateLock.lock()
        guard activeSession === session, lifecycle.isActive(session.token) else {
            stateLock.unlock()
            return false
        }
        session.filterWaiters.prepare(id)
        stateLock.unlock()
        return true
    }

    private func discardFilterWaiterCancellation(id: UUID, session: ActiveSession) {
        stateLock.lock()
        session.filterWaiters.discardUnregisteredCancellation(id)
        stateLock.unlock()
    }

    private func applyFilterUpdate(_ update: CaptureFilterUpdate, to session: ActiveSession) async throws {
        let (next, failure) = try await session.configurationGate.withLock { [self] in
            try await applyOneFilterUpdate(update, to: session)
        }
        if let next { try await applyFilterUpdate(next, to: session) }
        if let failure { throw failure }
    }

    private func applyOneFilterUpdate(
        _ update: CaptureFilterUpdate,
        to session: ActiveSession
    ) async throws -> (CaptureFilterUpdate?, CaptureSourceError?) {
        guard beginVideoTransition(session) else {
            throw CaptureSourceError.streamStartCancelled
        }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(
                false,
                onScreenWindowsOnly: false
            )
            guard let display = Self.mainDisplay(in: content) else {
                throw CaptureSourceError.noDisplay
            }
            let filter = try Self.makeFilter(intent: update.intent, content: content, display: display)
            let configuration = Self.screenConfiguration(
                for: update.intent,
                microphoneUID: session.selectedMicrophoneUID,
                pixelFormat: session.screenPixelFormat
            )
            try await session.stream.updateContentFilter(filter)
            try await session.stream.updateConfiguration(configuration)
            session.videoQueue.sync {}
            guard finishVideoTransition(session, revision: update.revision) else {
                throw CaptureSourceError.streamStartCancelled
            }
            let next = completeFilterUpdate(session, update: update, result: .success(()))
            startScreenTargetLiveness(for: session)
            return (next, nil)
        } catch {
            let sourceError = error as? CaptureSourceError ?? .streamFailure
            let restored = await restoreCommittedFilter(for: session)
            let next = completeFilterUpdate(session, update: update, result: .failure(sourceError))
            session.output.enqueue(event: .screenCaptureFailed)
            return (next, restored ? sourceError : .streamFailure)
        }
    }

    private func completeFilterUpdate(
        _ session: ActiveSession,
        update: CaptureFilterUpdate,
        result: Result<Void, CaptureSourceError>
    ) -> CaptureFilterUpdate? {
        stateLock.lock()
        guard activeSession === session, lifecycle.isActive(session.token) else {
            stateLock.unlock()
            return nil
        }
        let next = session.filterCoordinator.complete(update, result: result)
        var actions: [CaptureFilterWaiterAction] = []
        if case .success = result {
            session.committedFilterRevision = update.revision
            session.committedFilterIntent = update.intent
            if case let .teamsWindow(target) = update.intent.filter {
                session.committedScreenTarget = target
            } else {
                session.committedScreenTarget = nil
            }
            actions = session.filterWaiters.resolveWaiters(
                for: update.intent,
                result: .success(update.revision)
            )
        } else if next == nil {
            let error: CaptureSourceError
            if case let .failure(failure) = result {
                error = failure
            } else {
                error = .streamFailure
            }
            actions = session.filterWaiters.resolveWaiters(
                for: update.intent,
                result: .failure(error)
            )
        }
        let resumes = takeFilterWaiterResumes(actions, from: session)
        stateLock.unlock()
        resumeFilterWaiters(resumes)
        return next
    }

    private func beginVideoTransition(_ session: ActiveSession) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard activeSession === session, lifecycle.isActive(session.token) else { return false }
        session.routingState.beginTransition()
        return true
    }

    private func finishVideoTransition(
        _ session: ActiveSession,
        revision: CaptureFilterRevision
    ) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard activeSession === session, lifecycle.isActive(session.token) else { return false }
        session.routingState.publishAfterVideoBarrier(revision)
        return true
    }

    private func restoreCommittedFilter(for session: ActiveSession) async -> Bool {
        let intent: CaptureStreamIntent? = {
            stateLock.lock()
            defer { stateLock.unlock() }
            guard activeSession === session, lifecycle.isActive(session.token) else { return nil }
            return session.committedFilterIntent
        }()
        guard let intent,
              let content = try? await SCShareableContent.excludingDesktopWindows(
                  false,
                  onScreenWindowsOnly: false
              ),
              let display = Self.mainDisplay(in: content),
              let filter = try? Self.makeFilter(intent: intent, content: content, display: display) else {
            return false
        }
        do {
            try await session.stream.updateContentFilter(filter)
            try await session.stream.updateConfiguration(
            Self.screenConfiguration(
                for: intent,
                microphoneUID: session.selectedMicrophoneUID,
                pixelFormat: session.screenPixelFormat
            )
            )
            session.videoQueue.sync {}
            restoreVideoRevisionAfterBarrier(for: session)
            return true
        } catch {
            return false
        }
    }

    private func restoreVideoRevisionAfterBarrier(for session: ActiveSession) {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard activeSession === session, lifecycle.isActive(session.token) else { return }
        session.routingState.restoreAfterVideoBarrier()
    }

    func start(
        selection: ResolvedCaptureSelection,
        microphoneUID: String?,
        onAudio: @escaping AudioHandler,
        onVideo: @escaping VideoHandler,
        onEvent: @escaping EventHandler
    ) async throws {
        let reservation = try reserveStart()
        var pendingSession: ActiveSession?
        var didInstallSession = false
        do {
            let isWebinar = selection.webinarWindow != nil
            if let permissionError = CapturePermissionPreflight.error(
                screenCaptureAllowed: CGPreflightScreenCaptureAccess(),
                microphoneAuthorization: CaptureMicrophoneAuthorization(
                    AVCaptureDevice.authorizationStatus(for: .audio)
                ), requiresMicrophone: !isWebinar
            ) {
                throw CaptureErrorMapper.sourceError(for: permissionError)
            }

            let content = try await SCShareableContent.excludingDesktopWindows(
                false,
                onScreenWindowsOnly: false
            )
            guard let display = Self.mainDisplay(in: content) else {
                throw CaptureSourceError.noDisplay
            }
            let filter = try Self.makeFilter(
                selection: selection,
                content: content,
                display: display
            )
            let captureDeviceUID = isWebinar ? nil : try MicrophoneDeviceResolver.resolveCurrentCaptureDeviceUID(
                coreAudioUID: microphoneUID
            )

            let routingPlan = ScreenCaptureRoutingPlan(
                application: Self.selectedApplication(in: selection)
            )
            var pixelFormat = ScreenCaptureStartupPixelFormat.nv12
            while !didInstallSession {
                guard isStartReservationCurrent(reservation) else {
                    throw CaptureSourceError.streamStartCancelled
                }
                let configuration = Self.startupConfiguration(
                    pixelFormat: pixelFormat,
                    microphoneUID: captureDeviceUID,
                    isWebinar: isWebinar
                )
                let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
                let token = sessionGate.issueToken(streamIdentity: ObjectIdentifier(stream))
                let output = ScreenCaptureStreamOutput(
                    token: token,
                    gate: sessionGate,
                    onAudio: { [weak self] block in
                        if block.source == .microphone { self?.recordMicrophoneAudio(for: token) }
                        onAudio(block)
                    },
                    onVideo: { [weak self] frame in self?.deliverVideo(frame, for: token) },
                    videoRevision: { [weak self] in self?.currentVideoRevision(for: token) },
                    screenTargetActive: { [weak self] in self?.hasActiveScreenTarget(for: token) ?? false },
                    videoPixelFormat: { pixelFormat.coreVideoValue },
                    onEvent: onEvent
                )
                let session = ActiveSession(
                    stream: stream,
                    output: output,
                    token: token,
                    eventHandler: onEvent,
                    videoHandler: onVideo,
                    routingPlan: routingPlan,
                    screenPixelFormat: pixelFormat.coreVideoValue,
                    selectedApplication: Self.selectedApplication(in: selection),
                    selectedMicrophoneUID: captureDeviceUID
                )
                session.routingState.adoptStartupFormat(pixelFormat)
                pendingSession = session
                do {
                    try addOutputs(for: session)
                } catch {
                    await discardPendingSession(session)
                    pendingSession = nil
                    throw error
                }
                do {
                    try await stream.startCapture()
                } catch {
                    await discardPendingSession(session)
                    pendingSession = nil
                    if let fallback = ScreenCaptureStartupRetryPolicy.fallback(
                        after: error as NSError,
                        stage: .streamStart,
                        attemptedPixelFormat: pixelFormat
                    ) {
                        pixelFormat = fallback
                        continue
                    }
                    throw error
                }
                guard install(reservation: reservation, session: session) else {
                    await discardPendingSession(session)
                    pendingSession = nil
                    throw CaptureSourceError.streamStartCancelled
                }
                didInstallSession = true
                guard isSessionActive(session) else {
                    await stop(expected: session)
                    throw CaptureSourceError.streamStartCancelled
                }
                startSelectedApplicationLiveness(for: session)
            }
        } catch {
            if didInstallSession, let pendingSession {
                await stop(expected: pendingSession)
            } else if let pendingSession {
                await discardPendingSession(pendingSession)
                cancelStartReservation(reservation)
            } else {
                cancelStartReservation(reservation)
            }
            if let sourceError = error as? CaptureSourceError {
                throw sourceError
            }
            throw CaptureErrorMapper.sourceError(
                for: CaptureErrorMapper.event(for: error as NSError)
            )
        }
    }

    func stop() async {
        await stop(expected: nil)
    }

    /// Checks the original process identity. A restarted app requires an explicit caller-led reconnect.
    func refreshSelectedApplicationLiveness() async {
        guard let session = currentSession() else { return }
        await refreshSelectedApplicationLiveness(for: session)
    }

    private func refreshSelectedApplicationLiveness(
        for session: ActiveSession
    ) async {
        guard let snapshot = livenessSnapshot(for: session) else { return }
        guard let content = try? await SCShareableContent.excludingDesktopWindows(
            false,
            onScreenWindowsOnly: false
        ) else {
            return
        }
        if let target = snapshot.application.webinarWindow {
            guard target.resolve(in: content) == nil,
                  observeSelectedApplication(session, snapshot: snapshot, listed: false, process: .unknown) != nil
            else { return }
            // Never apply the Teams app-wide fallback to a lost webinar window.
            session.output.enqueue(event: .screenTargetLost(CaptureFilterCoordinator.startupRevision))
            return
        }
        let isCurrentProcessPresent = content.applications.contains {
            $0.processID == snapshot.application.processID &&
                $0.bundleIdentifier == snapshot.application.bundleIdentifier
        }
        let process = stateLock.withLock { session.teamsProcess }
        let status: SelectedProcessStatus = process.map { $0.isTerminated ? .ended : .original } ?? .unknown
        guard let event = observeSelectedApplication(session, snapshot: snapshot,
                                                     listed: isCurrentProcessPresent, process: status) else {
            return
        }
        session.output.enqueue(event: event) { [weak self, weak session] in
            guard let self, let session else { return false }
            return self.acceptsDisconnectedSnapshot(session, snapshot: snapshot)
        }
    }

    /// The caller controls refresh cadence; this method never changes the selected microphone.
    func refreshMicrophoneHealth(
        now: Date = Date(),
        silenceThreshold: TimeInterval = 2
    ) {
        guard let (session, event) = microphoneHealthEvent(
            now: now,
            silenceThreshold: silenceThreshold
        ) else {
            return
        }
        session.output.enqueue(event: event)
    }

    private func handleStreamStopped(
        _ stoppedStream: SCStream,
        error: Error
    ) {
        guard let session = beginStop(for: stoppedStream) else {
            return
        }
        if let pending = session.pendingMicrophoneSwitch {
            finishMicrophoneSwitch(session, pending: pending, outcome: .unavailable(requestedUID: pending.requestedUID, reason: .streamStopped))
        }
        resumeFilterWaiters(session, error: CaptureSourceError.streamStartCancelled)
        session.output.drain()
        removeOutputs(for: session, reportErrors: false)
        captureLog.error("Stream stopped and outputs removed. Error code \((error as NSError).code, privacy: .public)")
        session.eventHandler(CaptureStreamStopClassifier.event(for: error as NSError))
        finishStop(session)
    }

    private static func captureApplications(
        from content: SCShareableContent
    ) -> [CaptureApplication] {
        var seenBundleIdentifiers = Set<String>()
        return content.applications.compactMap { application in
            let bundleIdentifier = application.bundleIdentifier
            guard !bundleIdentifier.isEmpty,
                  application.processID != getpid(),
                  seenBundleIdentifiers.insert(bundleIdentifier).inserted else {
                return nil
            }
            return CaptureApplication(
                processID: application.processID,
                bundleIdentifier: bundleIdentifier,
                name: application.applicationName
            )
        }
        .sorted {
            let nameOrder = $0.name.localizedCaseInsensitiveCompare($1.name)
            return nameOrder == .orderedSame
                ? $0.bundleIdentifier < $1.bundleIdentifier
                : nameOrder == .orderedAscending
        }
    }

    func pinnedTeamsProcess(for app: CaptureApplication) -> NSRunningApplication? {
        stateLock.withLock {
            guard let session = activeSession, lifecycle.isActive(session.token),
                  session.selectedApplication == app, session.selectedApplicationState?.isDisconnected == false
            else { return nil }
            return session.teamsProcess
        }
    }

    static func mainDisplay(in content: SCShareableContent) -> SCDisplay? {
        content.displays.first {
            $0.displayID == CGMainDisplayID()
        } ?? content.displays.first
    }

    static func makeFilter(
        selection: ResolvedCaptureSelection,
        content: SCShareableContent,
        display: SCDisplay
    ) throws -> SCContentFilter {
        switch selection {
        case .allSystemAudio:
            let recorderApplication = content.applications.filter {
                $0.processID == getpid()
            }
            return SCContentFilter(
                display: display,
                excludingApplications: recorderApplication,
                exceptingWindows: []
            )
        case let .application(selected):
            if let target = selected.webinarWindow {
                guard target.application == selected, let window = target.resolve(in: content),
                      window.isOnScreen, !window.frame.isEmpty else {
                    throw CaptureSourceError.selectedApplicationUnavailable
                }
                // ScreenCaptureKit scopes video to this window and audio to
                // the owning app, including audio attributed to it by macOS.
                return SCContentFilter(desktopIndependentWindow: window)
            }
            guard let currentApplication = content.applications.first(where: {
                $0.processID == selected.processID &&
                    $0.bundleIdentifier == selected.bundleIdentifier
            }), let recorderApplication = content.applications.first(where: {
                $0.processID == getpid()
            }) else {
                throw CaptureSourceError.selectedApplicationUnavailable
            }
            let availableApplications = content.applications.map {
                CaptureApplication(
                    processID: $0.processID,
                    bundleIdentifier: $0.bundleIdentifier,
                    name: $0.applicationName
                )
            }
            _ = try SelectedApplicationFilterPlan.includedProcessIDs(
                selected: selected,
                applications: availableApplications,
                recorderProcessID: getpid()
            )
            // The recorder keeps the filter context alive after the target exits.
            // excludesCurrentProcessAudio prevents recorder audio from entering the stream.
            return SCContentFilter(
                display: display,
                including: [currentApplication, recorderApplication],
                exceptingWindows: []
            )
        case .disconnected:
            throw CaptureSourceError.selectedApplicationUnavailable
        }
    }

    private static func makeFilter(
        intent: CaptureStreamIntent,
        content: SCShareableContent,
        display: SCDisplay
    ) throws -> SCContentFilter {
        switch intent.filter {
        case let .application(application):
            return try makeFilter(
                selection: .application(application),
                content: content,
                display: display
            )
        case let .teamsWindow(identity):
            guard let window = content.windows.first(where: {
                TeamsWindowFilterMatchPlan.accepts(
                    identity,
                    windowID: $0.windowID,
                    ownerProcessID: $0.owningApplication?.processID,
                    ownerBundleIdentifier: $0.owningApplication?.bundleIdentifier
                )
            }) else {
                throw CaptureSourceError.selectedApplicationUnavailable
            }
            return SCContentFilter(desktopIndependentWindow: window)
        }
    }

    private static func screenConfiguration(
        for intent: CaptureStreamIntent,
        microphoneUID: String?,
        pixelFormat: OSType
    ) -> SCStreamConfiguration {
        let configuration = SCStreamConfiguration()
        configuration.capturesAudio = true
        configuration.captureMicrophone = true
        configuration.sampleRate = Int(SampleBufferConverter.outputSampleRate)
        configuration.channelCount = 2
        configuration.excludesCurrentProcessAudio = true
        configuration.microphoneCaptureDeviceID = microphoneUID
        configureScreenFrames(configuration, cadence: intent.cadence)
        configuration.pixelFormat = pixelFormat
        return configuration
    }

    private static func liveConfiguration(
        cadence: ScreenFrameCadence,
        microphoneUID: String?,
        pixelFormat: OSType
    ) -> SCStreamConfiguration {
        let configuration = SCStreamConfiguration()
        configuration.capturesAudio = true
        configuration.captureMicrophone = true
        configuration.sampleRate = Int(SampleBufferConverter.outputSampleRate)
        configuration.channelCount = 2
        configuration.excludesCurrentProcessAudio = true
        configuration.microphoneCaptureDeviceID = microphoneUID
        configureScreenFrames(configuration, cadence: cadence)
        configuration.pixelFormat = pixelFormat
        return configuration
    }

    private static func startupConfiguration(
        pixelFormat: ScreenCaptureStartupPixelFormat,
        microphoneUID: String?,
        isWebinar: Bool
    ) -> SCStreamConfiguration {
        let configuration = SCStreamConfiguration()
        configuration.capturesAudio = true
        configuration.captureMicrophone = !isWebinar
        configuration.sampleRate = Int(SampleBufferConverter.outputSampleRate)
        configuration.channelCount = 2
        configuration.excludesCurrentProcessAudio = true
        configuration.microphoneCaptureDeviceID = microphoneUID
        configureScreenFrames(configuration, cadence: isWebinar ? .enabled : .idle)
        configuration.pixelFormat = pixelFormat.coreVideoValue
        return configuration
    }

    private func addOutputs(for session: ActiveSession) throws {
        for output in session.routingPlan.outputs {
            switch output {
            case .audio:
                try session.stream.addStreamOutput(
                    session.output,
                    type: .audio,
                    sampleHandlerQueue: systemAudioQueue
                )
            case .microphone:
                try session.stream.addStreamOutput(
                    session.output,
                    type: .microphone,
                    sampleHandlerQueue: microphoneQueue
                )
            case .screen:
                try session.stream.addStreamOutput(
                    session.output,
                    type: .screen,
                    sampleHandlerQueue: session.videoQueue
                )
            }
        }
    }

    private static func configureScreenFrames(
        _ configuration: SCStreamConfiguration,
        cadence: ScreenFrameCadence
    ) {
        configuration.width = 1_600
        configuration.height = 900
        configuration.minimumFrameInterval = CMTime(
            value: cadence == .enabled ? 1 : 1,
            timescale: cadence == .enabled ? 10 : 1
        )
        configuration.queueDepth = 3
        configuration.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        configuration.scalesToFit = true
        configuration.preservesAspectRatio = true
        configuration.backgroundColor = blackBackgroundColor
        configuration.showsCursor = false
    }

    private static func selectedApplication(
        in selection: ResolvedCaptureSelection
    ) -> CaptureApplication? {
        guard case let .application(application) = selection else {
            return nil
        }
        return application
    }

    private func reserveStart() throws -> CaptureStartReservation {
        stateLock.lock()
        defer { stateLock.unlock() }
        return try lifecycle.reserveStart()
    }

    private func isStartReservationCurrent(_ reservation: CaptureStartReservation) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return lifecycle.isStarting(reservation)
    }

    private func install(
        reservation: CaptureStartReservation,
        session: ActiveSession
    ) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard activeSession == nil,
              lifecycle.activate(
                  reservation: reservation,
                  token: session.token
              ) else {
            return false
        }
        activeSession = session
        sessionGate.activate(session.token)
        return true
    }

    private func startSelectedApplicationLiveness(for session: ActiveSession) {
        stateLock.lock()
        guard activeSession === session,
              lifecycle.isActive(session.token),
              session.selectedApplicationState != nil,
              session.livenessTask == nil else {
            stateLock.unlock()
            return
        }
        let task = Task { [weak self, weak session] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self, let session else { return }
                await self.refreshSelectedApplicationLiveness(for: session)
            }
        }
        session.livenessTask = task
        stateLock.unlock()
    }

    private func startScreenTargetLiveness(for session: ActiveSession) {
        stateLock.lock()
        guard activeSession === session,
              lifecycle.isActive(session.token),
              session.committedScreenTarget != nil,
              session.screenTargetLivenessTask == nil else {
            stateLock.unlock()
            return
        }
        let task = Task { [weak self, weak session] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self, let session else { return }
                await self.refreshScreenTargetLiveness(for: session)
            }
        }
        session.screenTargetLivenessTask = task
        stateLock.unlock()
    }

    private func refreshScreenTargetLiveness(for session: ActiveSession) async {
        guard let snapshot = screenTargetSnapshot(for: session) else { return }
        guard let windows = try? await refreshTeamsWindows(),
              !windows.contains(where: { $0.identity == snapshot.target }) else {
            return
        }
        guard let update = requestWindowFallback(session, snapshot: snapshot) else { return }
        session.output.enqueue(event: .screenTargetLost(snapshot.revision))
        _ = try? await applyFilterUpdate(update, to: session)
    }

    private func screenTargetSnapshot(
        for session: ActiveSession
    ) -> (target: TeamsWindowIdentity, revision: CaptureFilterRevision, application: CaptureApplication)? {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard activeSession === session,
              lifecycle.isActive(session.token),
              let target = session.committedScreenTarget,
              let revision = session.committedFilterRevision,
              let application = session.selectedApplication else {
            return nil
        }
        return (target, revision, application)
    }

    private func requestWindowFallback(
        _ session: ActiveSession,
        snapshot: (target: TeamsWindowIdentity, revision: CaptureFilterRevision, application: CaptureApplication)
    ) -> CaptureFilterUpdate? {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard activeSession === session,
              lifecycle.isActive(session.token),
              session.committedScreenTarget == snapshot.target,
              session.committedFilterRevision == snapshot.revision else {
            return nil
        }
        return session.filterCoordinator.requestFallback(
            CaptureStreamIntent(filter: .application(snapshot.application), cadence: .idle),
            matching: snapshot.revision
        )
    }

    private func deliverVideo(
        _ frame: ScreenVideoFrame,
        for token: CaptureSessionToken
    ) {
        stateLock.lock()
        guard let session = activeSession,
              session.token == token,
              lifecycle.isActive(token),
              session.routingState.videoRevision == frame.filterRevision else {
            stateLock.unlock()
            return
        }
        let handler = session.videoHandler
        stateLock.unlock()
        handler(frame)
    }

    private func currentVideoRevision(
        for token: CaptureSessionToken
    ) -> CaptureFilterRevision? {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard let session = activeSession,
              session.token == token,
              lifecycle.isActive(token) else {
            return nil
        }
        return session.routingState.videoRevision
    }

    private func hasActiveScreenTarget(for token: CaptureSessionToken) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard let session = activeSession,
              session.token == token,
              lifecycle.isActive(token) else {
            return false
        }
        return session.committedScreenTarget != nil
    }

    private func cancelStartReservation(
        _ reservation: CaptureStartReservation
    ) {
        stateLock.lock()
        lifecycle.cancelStart(reservation)
        stateLock.unlock()
    }

    private func discardPendingSession(_ session: ActiveSession) async {
        sessionGate.deactivate(session.token)
        session.output.drain()
        removeOutputs(for: session, reportErrors: false)
        try? await session.stream.stopCapture()
    }

    private func stop(expected expectedSession: ActiveSession?) async {
        guard let session = beginStop(expected: expectedSession) else {
            return
        }
        if let pending = session.pendingMicrophoneSwitch {
            finishMicrophoneSwitch(session, pending: pending, outcome: .unavailable(requestedUID: pending.requestedUID, reason: .streamStopped))
        }
        resumeFilterWaiters(session, error: CaptureSourceError.streamStartCancelled)
        session.output.drain()
        removeOutputs(for: session, reportErrors: true)
        do {
            try await session.stream.stopCapture()
        } catch {
            session.eventHandler(CaptureErrorMapper.event(for: error as NSError))
        }
        finishStop(session)
    }

    private func beginStop(
        expected expectedSession: ActiveSession?
    ) -> ActiveSession? {
        stateLock.lock()
        defer { stateLock.unlock() }

        guard let session = activeSession else {
            if expectedSession == nil {
                lifecycle.cancelCurrentStart()
            }
            return nil
        }
        if let expectedSession, session !== expectedSession {
            return nil
        }
        guard lifecycle.beginStop(expected: expectedSession?.token) == session.token else {
            return nil
        }
        session.livenessTask?.cancel()
        session.livenessTask = nil
        session.screenTargetLivenessTask?.cancel()
        session.screenTargetLivenessTask = nil
        session.filterCoordinator.stop()
        sessionGate.deactivate(session.token)
        return session
    }

    private func beginStop(for stoppedStream: SCStream) -> ActiveSession? {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard let session = activeSession,
              session.stream === stoppedStream,
              lifecycle.beginStop(expected: session.token) == session.token else {
            return nil
        }
        session.livenessTask?.cancel()
        session.livenessTask = nil
        session.screenTargetLivenessTask?.cancel()
        session.screenTargetLivenessTask = nil
        session.filterCoordinator.stop()
        sessionGate.deactivate(session.token)
        return session
    }

    private func finishStop(_ session: ActiveSession) {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard activeSession === session,
              lifecycle.finishStop(session.token) else {
            return
        }
        session.microphoneSwitchLineage = nil
        activeSession = nil
    }

    private func resumeFilterWaiters(_ session: ActiveSession, error: CaptureSourceError) {
        stateLock.lock()
        let resumes = takeFilterWaiterResumes(
            session.filterWaiters.drain(error: error),
            from: session
        )
        stateLock.unlock()
        resumeFilterWaiters(resumes)
    }

    private func takeFilterWaiterResumes(
        _ actions: [CaptureFilterWaiterAction],
        from session: ActiveSession
    ) -> [(CheckedContinuation<CaptureFilterRevision, Error>, Result<CaptureFilterRevision, CaptureSourceError>)] {
        actions.compactMap { action in
            guard case let .resume(id, result) = action,
                  let continuation = session.filterWaiterContinuations.removeValue(forKey: id) else {
                return nil
            }
            return (continuation, result)
        }
    }

    private func resumeFilterWaiters(
        _ resumes: [(CheckedContinuation<CaptureFilterRevision, Error>, Result<CaptureFilterRevision, CaptureSourceError>)]
    ) {
        for (continuation, result) in resumes {
            switch result {
            case let .success(revision): continuation.resume(returning: revision)
            case let .failure(error): continuation.resume(throwing: error)
            }
        }
    }

    private func removeOutputs(
        for session: ActiveSession,
        reportErrors: Bool
    ) {
        if session.routingPlan.drainsVideoBeforeRemovingOutputs {
            session.videoQueue.sync {}
        }
        for output in session.routingPlan.outputsToRemoveOnStop {
            do {
                switch output {
                case .audio:
                    try session.stream.removeStreamOutput(session.output, type: .audio)
                case .microphone:
                    try session.stream.removeStreamOutput(session.output, type: .microphone)
                case .screen:
                    try session.stream.removeStreamOutput(session.output, type: .screen)
                }
            } catch {
                if reportErrors {
                    session.eventHandler(output == .screen
                        ? .screenCaptureFailed
                        : CaptureErrorMapper.event(for: error as NSError))
                }
            }
        }
    }

    private func isSessionActive(_ session: ActiveSession) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return activeSession === session &&
            lifecycle.isActive(session.token) &&
            sessionGate.accepts(
                session.token,
                streamIdentity: session.token.streamIdentity
            )
    }

    private func currentSession() -> ActiveSession? {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard let session = activeSession,
              lifecycle.isActive(session.token) else {
            return nil
        }
        return session
    }

    private func livenessSnapshot(
        for session: ActiveSession
    ) -> SelectedApplicationLivenessSnapshot? {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard activeSession === session,
              lifecycle.isActive(session.token) else {
            return nil
        }
        return session.selectedApplicationState?.livenessSnapshot
    }

    private func observeSelectedApplication(
        _ session: ActiveSession,
        snapshot: SelectedApplicationLivenessSnapshot,
        listed: Bool,
        process: SelectedProcessStatus
    ) -> CaptureEvent? {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard activeSession === session,
              lifecycle.isActive(session.token) else {
            return nil
        }
        return session.selectedApplicationState?.observeLiveness(for: snapshot, listed: listed, process: process)
    }

    private func acceptsDisconnectedSnapshot(
        _ session: ActiveSession,
        snapshot: SelectedApplicationLivenessSnapshot
    ) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return activeSession === session &&
            lifecycle.isActive(session.token) &&
            session.selectedApplicationState?.accepts(snapshot) == true
    }

    private func beginReconnect(
        _ session: ActiveSession,
        to application: CaptureApplication
    ) -> SelectedApplicationReconnectUpdate? {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard activeSession === session,
              lifecycle.isActive(session.token) else {
            return nil
        }
        return session.selectedApplicationState?.beginReconnect(to: application)
    }

    private func completeReconnect(
        _ session: ActiveSession,
        update: SelectedApplicationReconnectUpdate,
        process: NSRunningApplication?
    ) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard activeSession === session,
              lifecycle.isActive(session.token) else {
            return false
        }
        guard session.selectedApplicationState?.completeReconnect(update) == true else { return false }
        session.teamsProcess = process
        return true
    }

    private func failReconnect(
        _ session: ActiveSession,
        update: SelectedApplicationReconnectUpdate
    ) {
        stateLock.lock()
        if activeSession === session {
            session.selectedApplicationState?.failReconnect(update)
        }
        stateLock.unlock()
    }

    private func recordMicrophoneAudio(
        for token: CaptureSessionToken
    ) {
        stateLock.lock()
        guard let session = activeSession,
              session.token == token,
              lifecycle.isActive(token) else {
            stateLock.unlock()
            return
        }
        session.eventState.recordMicrophoneAudio()
        guard let pending = session.pendingMicrophoneSwitch,
              pending.configurationApplied else {
            stateLock.unlock()
            return
        }
        guard session.microphoneSwitchLifecycle.commitFirstFrame(for: pending.lifecycle) == pending.requestedUID else {
            stateLock.unlock()
            return
        }
        session.pendingMicrophoneSwitch = nil
        session.selectedMicrophoneUID = pending.requestedUID
        session.microphoneConfigurationUncertain = false
        pending.timeoutTask?.cancel()
        stateLock.unlock()
        pending.continuation.resume(returning: .switched(
            previousUID: pending.previousUID,
            currentUID: pending.requestedUID
        ))
    }

    private func microphoneHealthEvent(
        now: Date,
        silenceThreshold: TimeInterval
    ) -> (ActiveSession, CaptureEvent)? {
        stateLock.lock()
        guard let session = activeSession, session.routingPlan.outputs.contains(.microphone),
              lifecycle.isActive(session.token) else {
            stateLock.unlock()
            return nil
        }
        let selectedMicrophoneUID = session.selectedMicrophoneUID
        stateLock.unlock()

        let isDeviceAvailable: Bool
        if let selectedMicrophoneUID {
            let availableUIDs = AVCaptureDevice.DiscoverySession(
                deviceTypes: [.microphone],
                mediaType: .audio,
                position: .unspecified
            ).devices.map(\.uniqueID)
            isDeviceAvailable = availableUIDs.contains(selectedMicrophoneUID)
        } else {
            isDeviceAvailable = true
        }

        stateLock.lock()
        defer { stateLock.unlock() }
        guard activeSession === session,
              lifecycle.isActive(session.token),
              let event = session.eventState.microphoneHealthEvent(
                  now: now,
                  silenceThreshold: silenceThreshold,
                  isDeviceAvailable: isDeviceAvailable
              ) else {
            return nil
        }
        return (session, event)
    }
}

extension ScreenCaptureSource: SCStreamDelegate {
    func stream(_ stream: SCStream, didStopWithError error: Error) {
        handleStreamStopped(stream, error: error)
    }
}

private final class ScreenCaptureStreamOutput: NSObject, SCStreamOutput {
    private let token: CaptureSessionToken
    private let gate: CaptureSessionGate
    private let delivery: SerialCaptureDelivery
    private let onAudio: (AudioFrameBlock) -> Void
    private let onVideo: (ScreenVideoFrame) -> Void
    private let videoRevision: () -> CaptureFilterRevision?
    private let screenTargetActive: () -> Bool
    private let videoPixelFormat: () -> OSType
    private let onEvent: (CaptureEvent) -> Void
    private let systemResampler = PersistentAudioResampler(source: .system)
    private let microphoneResampler = PersistentAudioResampler(source: .microphone)
    private var screenFrameContinuity = ScreenVideoFrameContinuity()
    private var screenSourceUnavailableTracker = ScreenSourceUnavailableTracker()

    init(
        token: CaptureSessionToken,
        gate: CaptureSessionGate,
        onAudio: @escaping (AudioFrameBlock) -> Void,
        onVideo: @escaping (ScreenVideoFrame) -> Void,
        videoRevision: @escaping () -> CaptureFilterRevision?,
        screenTargetActive: @escaping () -> Bool,
        videoPixelFormat: @escaping () -> OSType,
        onEvent: @escaping (CaptureEvent) -> Void
    ) {
        self.token = token
        self.gate = gate
        self.delivery = SerialCaptureDelivery(
            token: token,
            gate: gate,
            label: "local-meeting-recorder.capture.session.\(token.generation)"
        )
        self.onAudio = onAudio
        self.onVideo = onVideo
        self.videoRevision = videoRevision
        self.screenTargetActive = screenTargetActive
        self.videoPixelFormat = videoPixelFormat
        self.onEvent = onEvent
    }

    func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of type: SCStreamOutputType
    ) {
        if type == .screen {
            deliverScreenFrame(sampleBuffer)
            return
        }

        let source: AudioSourceKind
        switch type {
        case .audio:
            source = .system
        case .microphone:
            source = .microphone
        default:
            return
        }

        let streamIdentity = ObjectIdentifier(stream)
        guard gate.accepts(token, streamIdentity: streamIdentity) else {
            return
        }

        let copiedResult: Result<OwnedAudioPacket, CaptureEvent>
        do {
            copiedResult = .success(try SampleBufferConverter.copy(sampleBuffer))
        } catch SampleBufferConverterError.invalidSampleBuffer {
            copiedResult = .failure(.invalidSampleBuffer(source))
        } catch {
            copiedResult = .failure(.conversionFailed(source))
        }

        delivery.enqueue(streamIdentity: streamIdentity) { [weak self] in
            guard let self else { return }
            switch copiedResult {
            case let .failure(event):
                if delivery.isActive(streamIdentity: streamIdentity) {
                    onEvent(event)
                }
            case let .success(packet):
                do {
                    let resampler = source == .system
                        ? systemResampler
                        : microphoneResampler
                    if let block = try resampler.process(packet),
                       delivery.isActive(streamIdentity: streamIdentity) {
                        onAudio(block)
                    }
                } catch {
                    if delivery.isActive(streamIdentity: streamIdentity) {
                        onEvent(.conversionFailed(source))
                    }
                }
            }
        }
    }

    private func deliverScreenFrame(_ sampleBuffer: CMSampleBuffer) {
        guard let revision = videoRevision() else { return }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(
            sampleBuffer,
            createIfNecessary: false
        ) as? [[SCStreamFrameInfo: Any]]
        guard let rawStatus = attachments?.first?[.status] as? Int,
              let status = SCFrameStatus(rawValue: rawStatus) else {
            return
        }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard let frame = screenFrameContinuity.makeFrame(
            status: status,
            pixelBuffer: CMSampleBufferGetImageBuffer(sampleBuffer),
            sourcePTS: pts,
            filterRevision: revision,
            expectedPixelFormat: videoPixelFormat()
        ) else {
            if status.indicatesUnavailableScreenSource,
               screenTargetActive(),
               screenSourceUnavailableTracker.shouldEmitUnavailable(for: revision) {
                onEvent(.screenFrameUnavailable(revision))
            }
            return
        }
        screenSourceUnavailableTracker.markAvailable(for: revision)
        onVideo(frame)
    }

    func enqueue(
        event: CaptureEvent,
        ifCurrent: @escaping () -> Bool = { true }
    ) {
        let streamIdentity = token.streamIdentity
        delivery.enqueue(streamIdentity: streamIdentity) { [weak self] in
            guard let self,
                  delivery.isActive(streamIdentity: streamIdentity),
                  ifCurrent() else {
                return
            }
            onEvent(event)
        }
    }

    func drain() {
        delivery.drain()
    }
}
