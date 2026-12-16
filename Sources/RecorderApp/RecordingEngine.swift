import CoreVideo
import OSLog
import Foundation

typealias RecordingMediaCoordinatorFactory = (
    RecordingOutputURLs,
    UUID,
    UInt64,
    CaptureFilterRevision,
    OSType
) throws -> RecordingMediaCoordinating
typealias RecordingMetadataWriter = (RecordingSessionMetadata, RecordingPendingSession) throws -> Void

enum MicrophoneSwitchOutcome: Equatable, Sendable {
    case unchanged(currentUID: String?)
    case switched(previousUID: String?, currentUID: String?)
    case unavailable(requestedUID: String?, reason: MicrophoneSwitchUnavailableReason)
    case failed(requestedUID: String?, message: String)
    case superseded(requestedUID: String?)
    case configurationUncertain(requestedUID: String?)
}

enum MicrophoneSwitchUnavailableReason: Equatable, Sendable {
    case unsupported
    case notRecording
    case deviceMissing
    case firstFrameTimeout
    case streamStopped
}

struct MicrophoneSwitchLifecycleToken: Equatable, Sendable {
    let sourceSessionID: UUID
    let recordingEpoch: UInt64
    let generation: UInt64
}

protocol CaptureSourceProtocol: AnyObject {
    var screenVideoFormat: ScreenVideoFormat { get }
    var supportsLiveMicrophoneSwitch: Bool { get }
    func refreshContent() async throws -> [CaptureApplication]
    func refreshTeamsWindows() async throws -> [TeamsWindowSnapshot]
    func teamsAudioActivity(processID: pid_t) async -> TeamsProcessAudioActivity
    @MainActor func refreshTeamsAudio(_ application: CaptureApplication) async -> Bool
    func reconnect(selection: ResolvedCaptureSelection) async throws
    func updateVideoTarget(_ target: TeamsWindowIdentity?) async throws -> CaptureFilterRevision
    func switchMicrophone(
        to microphoneUID: String?,
        lifecycle: MicrophoneSwitchLifecycleToken
    ) async -> MicrophoneSwitchOutcome
    func start(
        selection: ResolvedCaptureSelection,
        microphoneUID: String?,
        onAudio: @escaping (AudioFrameBlock) -> Void,
        onVideo: @escaping (ScreenVideoFrame) -> Void,
        onEvent: @escaping (CaptureEvent) -> Void
    ) async throws
    func stop() async
}

extension CaptureSourceProtocol {
    @MainActor func refreshTeamsAudio(_ application: CaptureApplication) async -> Bool { false }
    func teamsAudioActivity(processID: pid_t) async -> TeamsProcessAudioActivity { .unknown }
    var supportsLiveMicrophoneSwitch: Bool { false }

    func switchMicrophone(
        to microphoneUID: String?,
        lifecycle: MicrophoneSwitchLifecycleToken
    ) async -> MicrophoneSwitchOutcome {
        .unavailable(requestedUID: microphoneUID, reason: .unsupported)
    }
}

extension ScreenCaptureSource: CaptureSourceProtocol {
    func teamsAudioActivity(processID: pid_t) async -> TeamsProcessAudioActivity {
        await Task.detached(priority: .utility) { TeamsProcessAudioActivity.read(for: processID) }.value
    }
}

struct RecordingContinuitySnapshot: Equatable {
    let sourceSessionID: UUID?
    let recordingEpoch: UInt64?
    let recordingURL: URL?
    let outputFolder: URL?
    let startedAt: Date?
    let microphoneUID: String?
}

struct CaptureConnectionSnapshot: Equatable {
    let sourceSessionID: UUID?
    let activeSelection: ResolvedCaptureSelection?
    let isMonitoring: Bool
    let isSystemCaptureConnected: Bool

    static let idle = CaptureConnectionSnapshot(
        sourceSessionID: nil,
        activeSelection: nil,
        isMonitoring: false,
        isSystemCaptureConnected: true
    )
}

enum TeamsWindowObservationMode: Equatable, Sendable {
    case authoritativeMeeting(isActive: Bool)
    case localDetection
}

enum TeamsWindowRefreshOutcome: Equatable, Sendable {
    case resolved(TeamsWindowResolution, windows: [TeamsWindowSnapshot], audio: TeamsProcessAudioActivity)
    case unknown
}

@MainActor
final class RecordingEngine: ObservableObject {
    @Published private(set) var isRecording = false
    private(set) var openingAudioDuration: TimeInterval = 0
    @Published private(set) var isMonitoring = false
    @Published private(set) var startedAt: Date?
    @Published private(set) var outputFolder: URL?
    /// Descriptor-bound admission captured while creating the pending child.
    private var admittedPendingSession: RecordingPendingSession?

    func copyAdmittedPendingSession() -> RecordingPendingSession? {
        guard let admittedPendingSession else { return nil }
        return try? RecordingPendingStore(root: admittedPendingSession.displayURL.deletingLastPathComponent())
            .duplicateRetainedSession(admittedPendingSession)
    }
    @Published private(set) var systemLevel = LevelSnapshot()
    @Published private(set) var micLevel = LevelSnapshot()
    @Published private(set) var clippingEventCount = 0
    @Published private(set) var micMuted = false
    @Published private(set) var isSystemCaptureConnected = true
    @Published private(set) var isMicrophoneCaptureConnected = true
    @Published private(set) var captureStatus: CaptureStatus?
    @Published private(set) var captureConnectionSnapshot: CaptureConnectionSnapshot = .idle
    @Published private(set) var virtualMicPublisherState: VirtualMicPublisherState = .stopped
    @Published private(set) var screenThumbnail: CGImage?
    @Published private(set) var meetingScreenCaptureState: MeetingScreenCaptureState = .unavailable {
        didSet { if oldValue != meetingScreenCaptureState { refreshScreenThumbnailTarget() } }
    }
    @Published private(set) var teamsWindowCandidates: [TeamsWindowDescriptor] = []

    private let captureSource: CaptureSourceProtocol
    private let coordinatorFactory: RecordingMediaCoordinatorFactory
    private let metadataWriter: RecordingMetadataWriter
    private let sessionDateProvider: () -> Date
    let silenceClock: @Sendable () -> TimeInterval
    var onUnexpectedStopRequested: ((CaptureEvent) -> Void)?
    private let onRecordingStopped: (RecordingResult?) -> Void
    private let callbackGate = RecordingCallbackGate()
    nonisolated private let microphoneAudioPaths: MicrophoneAudioPaths
    nonisolated private let videoIngress = VideoIngress()
    nonisolated private let screenThumbnailRenderer = ScreenThumbnailRenderer()

    private var mediaCoordinator: RecordingMediaCoordinating?
    private var sourceSessionID: UUID?
    private var recordingEpoch: UInt64?
    private var nextRecordingEpoch: UInt64 = 0
    private var microphoneSwitchGeneration: UInt64 = 0
    private var microphoneSwitchTransition: MicrophoneSwitchTransition?
    private var openingMonitorLease: UUID?
    private var openingMonitorStop: Task<Void, Never>?
    private var activeSelection: ResolvedCaptureSelection?
    private var activeMicrophoneUID: String?
    @Published private(set) var isStopping = false {
        didSet { if oldValue != isStopping { refreshScreenThumbnailTarget() } }
    }
    private var currentRecordingURL: URL?
    private var currentHealth = RecordingHealthReport()
    var protectTeamsAudio = false
    private var protection: RecordingProtection?
    @Published private(set) var audioHistory: [CaptureHealthEntry] = []
    private var teamsSignalReferenceTime: TimeInterval = 0
    private var heardTeamsAudio = false
    private var reportedTeamsGap = false
    private var teamsRefresh: Task<Void, Never>?
    private var nextTeamsRefreshCheck: TimeInterval = 0
    private var latestSystemLevel = LevelSnapshot()
    private var latestMicLevel = LevelSnapshot()
    private var rollingSystemSamples = MeterWaveformHistory(count: 160)
    private var rollingMicSamples = MeterWaveformHistory(count: 160)
    private var meterTimer: Timer?
    private var captionGeneration: UInt64 = 0
    private var monitoringTransition: MonitoringTransition?
    private var recordingStartTransition: RecordingStartTransition?
    private var reconnectTransition: ReconnectTransition?
    private var teamsWindowResolver = TeamsMeetingWindowResolver()
    private var teamsSourceProcessID: pid_t?
    private var teamsMeetingActive = false
    private var teamsManualWindowOverride: TeamsWindowIdentity?
    private var screenCaptureRequested = false {
        didSet { if oldValue != screenCaptureRequested { refreshScreenThumbnailTarget() } }
    }
    private var screenTarget: TeamsWindowDescriptor?
    private(set) var resolvedTeamsManualWindowIdentity: TeamsWindowIdentity?
    private var activeFilterRevision = CaptureFilterRevision(sessionGeneration: 0, revision: 0)
    private var activeScreenFilterRevision: CaptureFilterRevision? {
        didSet { if oldValue != activeScreenFilterRevision { refreshScreenThumbnailTarget() } }
    }
    private var screenToggleGeneration: UInt64 = 0
    private var hasHardScreenFailure = false
    private var hasCountedMuxFallback = false

    init(
        captureSource: CaptureSourceProtocol = ScreenCaptureSource(),
        writerFactory: MixedAudioWriterFactory? = nil,
        coordinatorFactory: RecordingMediaCoordinatorFactory? = nil,
        metadataWriter: @escaping RecordingMetadataWriter = { metadata, session in
            try RecordingPendingStore(root: session.displayURL.deletingLastPathComponent())
                .saveRecordingMetadata(metadata, in: session)
        },
        mixerBlockFrames: Int = 960,
        sessionDateProvider: @escaping () -> Date = Date.init,
        silenceClock: @escaping @Sendable () -> TimeInterval = { RecordingSilenceClock.now },
        virtualMicPublisher: VirtualMicPublishing = VirtualMicPublisher(),
        onRecordingStopped: @escaping (RecordingResult?) -> Void = { _ in }
    ) {
        self.captureSource = captureSource
        self.metadataWriter = metadataWriter
        self.sessionDateProvider = sessionDateProvider
        self.silenceClock = silenceClock
        self.onRecordingStopped = onRecordingStopped
        if let coordinatorFactory {
            self.coordinatorFactory = coordinatorFactory
        } else if let writerFactory {
            // Compatibility injection retained for the pre-media-pipeline test seam.
            self.coordinatorFactory = { outputs, _, _, _, _ in
                try LegacyMediaCoordinator(writer: writerFactory(outputs.folder.appendingPathComponent("recording.m4a")), outputs: outputs)
            }
        } else {
            self.coordinatorFactory = { outputs, sourceSessionID, epoch, revision, pixelFormat in
                try RecordingMediaCoordinator(
                    outputs: outputs,
                    sourceSessionID: sourceSessionID,
                    recordingEpoch: epoch,
                    activeFilterRevision: revision,
                    pixelFormat: pixelFormat
                )
            }
        }
        microphoneAudioPaths = MicrophoneAudioPaths(publisher: virtualMicPublisher, blockFrames: mixerBlockFrames, silenceClock: silenceClock)
    }

    var continuitySnapshot: RecordingContinuitySnapshot {
        RecordingContinuitySnapshot(
            sourceSessionID: sourceSessionID,
            recordingEpoch: recordingEpoch,
            recordingURL: currentRecordingURL,
            outputFolder: outputFolder,
            startedAt: startedAt,
            microphoneUID: activeMicrophoneUID
        )
    }

    var currentRecordingEpoch: UInt64? { recordingEpoch }

    var supportsLiveMicrophoneSwitch: Bool {
        activeSelection?.webinarWindow == nil && captureSource.supportsLiveMicrophoneSwitch
    }

    func switchMicrophone(to microphoneUID: String?) async -> MicrophoneSwitchOutcome {
        guard isRecording,
              !isStopping,
              let sourceSessionID,
              let recordingEpoch else {
            return .unavailable(requestedUID: microphoneUID, reason: .notRecording)
        }
        guard supportsLiveMicrophoneSwitch else {
            return .unavailable(requestedUID: microphoneUID, reason: .unsupported)
        }

        microphoneAudioPaths.resetSilenceInterval()
        microphoneSwitchGeneration &+= 1
        let token = MicrophoneSwitchLifecycleToken(
            sourceSessionID: sourceSessionID,
            recordingEpoch: recordingEpoch,
            generation: microphoneSwitchGeneration
        )
        while let transition = microphoneSwitchTransition {
            _ = await transition.task.value
            if microphoneSwitchTransition?.token == transition.token {
                microphoneSwitchTransition = nil
            }
            guard token.generation == microphoneSwitchGeneration else {
                return .superseded(requestedUID: microphoneUID)
            }
        }

        let task = Task { @MainActor [weak self, captureSource] in
            let outcome = await captureSource.switchMicrophone(to: microphoneUID, lifecycle: token)
            guard let self, self.sourceSessionID == token.sourceSessionID,
                  self.recordingEpoch == token.recordingEpoch,
                  self.isRecording, !self.isStopping else {
                return MicrophoneSwitchOutcome.superseded(requestedUID: microphoneUID)
            }
            let previousUID = self.activeMicrophoneUID
            // Commit physical state before releasing the transition to a queued
            // request, even if this request's UI result has been superseded.
            switch outcome {
            case .switched(_, let currentUID):
                self.activeMicrophoneUID = currentUID
                return .switched(previousUID: previousUID, currentUID: currentUID)
            case .unchanged(let currentUID): self.activeMicrophoneUID = currentUID
            case .configurationUncertain: self.activeMicrophoneUID = nil
            default: break
            }
            return outcome
        }
        microphoneSwitchTransition = MicrophoneSwitchTransition(token: token, task: task)
        let outcome = await task.value
        if microphoneSwitchTransition?.token == token {
            microphoneSwitchTransition = nil
        }
        guard token.generation == microphoneSwitchGeneration,
              self.sourceSessionID == token.sourceSessionID,
              self.recordingEpoch == token.recordingEpoch,
              isRecording, !isStopping else {
            return .superseded(requestedUID: microphoneUID)
        }
        return outcome
    }

    func startMonitoring(
        selection: ResolvedCaptureSelection,
        microphoneUID: String?,
        forTeamsOpening: Bool = false
    ) async throws {
        // A normal monitor or recording takes ownership if a speculative monitor
        // is starting, or waits for its asynchronous stop before starting again.
        if !forTeamsOpening { openingMonitorLease = nil }
        if let openingMonitorStop {
            await openingMonitorStop.value
            if !forTeamsOpening { openingMonitorLease = nil }
        }
        if forTeamsOpening, !isMonitoring, monitoringTransition == nil {
            openingMonitorLease = UUID()
        }
        let microphoneUID = selection.webinarWindow == nil ? microphoneUID : nil
        let request = MonitoringRequest(
            selection: selection,
            microphoneUID: microphoneUID
        )

        while true {
            if isMonitoring,
               activeSelection == selection,
               activeMicrophoneUID == microphoneUID,
               monitoringTransition == nil {
                return
            }
            guard !isRecording else { return }

            if let transition = monitoringTransition {
                let isSameRequest = transition.request == request
                do {
                    try await transition.task.value
                    clearMonitoringTransition(id: transition.id)
                    if isSameRequest, isMonitoring { return }
                } catch {
                    clearMonitoringTransition(id: transition.id)
                    if isSameRequest { throw error }
                }
                continue
            }

            let transitionID = UUID()
            let task = Task { @MainActor in
                try await self.performStartMonitoring(request)
            }
            monitoringTransition = MonitoringTransition(
                id: transitionID,
                request: request,
                task: task
            )
            do {
                try await task.value
                clearMonitoringTransition(id: transitionID)
                return
            } catch {
                clearMonitoringTransition(id: transitionID)
                throw error
            }
        }
    }

    private func performStartMonitoring(_ request: MonitoringRequest) async throws {
        if isMonitoring,
           activeSelection == request.selection,
           activeMicrophoneUID == request.microphoneUID {
            return
        }
        guard !isRecording else { return }

        await stopActiveSourceSession()
        resetMonitoringState()

        let sessionID = UUID()
        callbackGate.activate(sessionID: sessionID, recordingEpoch: nil)
        sourceSessionID = sessionID
        activeSelection = request.selection
        activeMicrophoneUID = request.microphoneUID
        let isWebinar = request.selection.webinarWindow != nil
        if isWebinar {
            isMicrophoneCaptureConnected = false
        } else {
            virtualMicPublisherState = microphoneAudioPaths.start(sessionID: sessionID)
        }

        do {
            try await captureSource.start(
                selection: request.selection,
                microphoneUID: request.microphoneUID,
                onAudio: { [weak self, callbackGate, microphoneAudioPaths] block in
                    guard !isWebinar || block.source == .system else { return }
                    guard let ticket = callbackGate.begin(sessionID: sessionID) else { return }
                    let source = block.source
                    microphoneAudioPaths.process(block, ticket: ticket) { [weak self] update in
                        DispatchQueue.main.async { [weak self] in
                            defer { callbackGate.finish(ticket) }
                            self?.receive(update, source: source, ticket: ticket)
                        }
                    }
                },
                onVideo: { [weak self, callbackGate, videoIngress, screenThumbnailRenderer] frame in
                    guard let ticket = callbackGate.begin(sessionID: sessionID) else { return }
                    defer { callbackGate.finish(ticket) }
                    videoIngress.enqueue(frame, ticket: ticket)
                    screenThumbnailRenderer.submit(frame) { [weak self] image, token in
                        Task { @MainActor [weak self] in
                            guard let self, self.isRecording, !self.isStopping,
                                  self.sourceSessionID == ticket.sourceSessionID,
                                  self.recordingEpoch == ticket.recordingEpoch,
                                  self.screenThumbnailRenderer.isCurrent(token) else { return }
                            self.screenThumbnail = image
                        }
                    }
                },
                onEvent: { [weak self, callbackGate] event in
                    guard let ticket = callbackGate.begin(sessionID: sessionID) else { return }
                    Task { @MainActor [weak self, callbackGate] in
                        defer { callbackGate.finish(ticket) }
                        self?.receive(event, ticket: ticket)
                    }
                }
            )
            guard sourceSessionID == sessionID,
                  callbackGate.isActive(sessionID: sessionID) else {
                throw RecordingEngineError.captureStartFailed(
                    "Capture session stopped during startup."
                )
            }
            isMonitoring = true
            publishConnectionSnapshot()
            startMeterTimer()
        } catch {
            let shouldApplyFailure = sourceSessionID == sessionID
                && callbackGate.isActive(sessionID: sessionID)
            await captureSource.stop()
            callbackGate.deactivate(sessionID: sessionID)
            await callbackGate.waitForIdle(sessionID: sessionID)
            virtualMicPublisherState = microphoneAudioPaths.stop()
            clearSourceSession(sessionID: sessionID)
            if shouldApplyFailure {
                applyStartFailure(error)
            }
            if let engineError = error as? RecordingEngineError {
                throw engineError
            }
            throw RecordingEngineError.captureStartFailed(error.localizedDescription)
        }
    }

    func armTeamsOpeningAudio(selection: ResolvedCaptureSelection, microphoneUID: String?, includeCaptions: Bool = false) {
        guard isMonitoring, !isRecording, !isStopping, monitoringTransition == nil,
              activeSelection == selection, activeMicrophoneUID == microphoneUID,
              isSystemCaptureConnected, isMicrophoneCaptureConnected else {
            discardTeamsOpeningAudio()
            return
        }
        microphoneAudioPaths.armOpeningAudio(includeCaptions: includeCaptions || (protectTeamsAudio && monitorsTeamsMix))
    }

    func takeOpeningCaptionAudio() -> CaptionAudioBlock? { microphoneAudioPaths.takeOpeningCaptionAudio() }

    var needsTeamsOpeningMonitorStartup: Bool { !isMonitoring || openingMonitorStop != nil }

    func discardTeamsOpeningAudio(keepingMonitor: Bool = false) {
        microphoneAudioPaths.discardOpeningAudio()
        guard !keepingMonitor, let lease = openingMonitorLease, openingMonitorStop == nil else { return }
        let startup = monitoringTransition?.task
        openingMonitorStop = Task { @MainActor [weak self] in
            _ = try? await startup?.value
            guard let self else { return }
            if self.openingMonitorLease == lease, !self.isRecording {
                self.openingMonitorLease = nil
                await self.stopMonitoring()
            }
            self.openingMonitorStop = nil
        }
    }

    func stopMonitoring() async {
        guard !isRecording else { return }
        await stopActiveSourceSession()
        resetMonitoringState()
    }

    func refreshCaptureApplications() async throws -> [CaptureApplication] {
        try await captureSource.refreshContent()
    }

    func reconnect(selection: ResolvedCaptureSelection) async throws {
        guard isMonitoring,
              let sourceSessionID,
              !isSystemCaptureConnected,
              case let .application(targetApplication) = selection,
              case let .application(activeApplication) = activeSelection,
              targetApplication.webinarWindow == nil, activeApplication.webinarWindow == nil,
              targetApplication.bundleIdentifier == activeApplication.bundleIdentifier else {
            throw CaptureSourceError.selectedApplicationUnavailable
        }
        let request = ReconnectRequest(
            sourceSessionID: sourceSessionID,
            application: targetApplication
        )

        if let transition = reconnectTransition {
            guard transition.request == request else {
                throw CaptureSourceError.selectedApplicationUnavailable
            }
            return try await transition.task.value
        }

        let transitionID = UUID()
        let task = Task { @MainActor [weak self] in
            guard let self else { throw CaptureSourceError.streamStartCancelled }
            try await self.captureSource.reconnect(selection: selection)
            guard self.sourceSessionID == sourceSessionID,
                  self.callbackGate.isActive(sessionID: sourceSessionID),
                  self.isMonitoring,
                  !self.isStopping else {
                throw CaptureSourceError.streamStartCancelled
            }
            self.activeSelection = selection
            self.isSystemCaptureConnected = true
            self.resetTeamsAudioWatch()
            if let source = self.captureSource as? ScreenCaptureSource {
                self.protection?.connect(source, application: targetApplication)
            }
            self.microphoneAudioPaths.setConnected(.system, true)
            self.captureStatus = nil
            self.publishConnectionSnapshot()
        }
        reconnectTransition = ReconnectTransition(
            id: transitionID,
            request: request,
            task: task
        )

        do {
            try await task.value
            clearReconnectTransition(id: transitionID)
        } catch {
            clearReconnectTransition(id: transitionID)
            if self.sourceSessionID == sourceSessionID {
                disconnectSystemCapture()
            }
            throw error
        }
    }

    @discardableResult
    func start(
        selection: ResolvedCaptureSelection,
        microphoneUID: String?,
        baseFolder: URL,
        folderPrefix: String = "meeting",
        includeOpeningAudio: @escaping () -> Bool = { false },
        onAdmission: ((RecordingPendingSession) throws -> Void)? = nil
    ) async throws -> URL {
        if isRecording {
            return outputFolder ?? baseFolder
        }

        if let transition = recordingStartTransition {
            return try await transition.task.value
        }

        let transitionID = UUID()
        let task = Task { @MainActor in
            try await self.performRecordingStart(
                selection: selection,
                microphoneUID: microphoneUID,
                baseFolder: baseFolder,
                folderPrefix: folderPrefix, includeOpeningAudio: includeOpeningAudio, onAdmission: onAdmission
            )
        }
        recordingStartTransition = RecordingStartTransition(
            id: transitionID,
            task: task
        )
        do {
            let folder = try await task.value
            clearRecordingStartTransition(id: transitionID)
            return folder
        } catch {
            discardTeamsOpeningAudio()
            clearRecordingStartTransition(id: transitionID)
            throw error
        }
    }

    private func performRecordingStart(
        selection: ResolvedCaptureSelection,
        microphoneUID: String?,
        baseFolder: URL,
        folderPrefix: String, includeOpeningAudio: () -> Bool, onAdmission: ((RecordingPendingSession) throws -> Void)?
    ) async throws -> URL {
        if isRecording {
            return outputFolder ?? baseFolder
        }

        try await startMonitoring(selection: selection, microphoneUID: microphoneUID)
        if isRecording {
            return outputFolder ?? baseFolder
        }
        guard let sourceSessionID, activeSelection == selection else {
            throw RecordingEngineError.captureStartFailed("Capture session did not start.")
        }

        let folder = baseFolder.appendingPathComponent(
            "\(folderPrefix)-\(Self.folderStamp.string(from: sessionDateProvider()))-\(UUID().uuidString)",
            isDirectory: true
        )
        do {
            let admittedSession = try RecordingPendingStore(root: baseFolder)
                .createSession(named: folder.lastPathComponent)
            admittedPendingSession = admittedSession
        } catch {
            await rollbackFailedStart(removeFolderIfEmpty: false)
            throw RecordingEngineError.cannotCreateFolder
        }
        guard let admittedSession = admittedPendingSession else { throw RecordingEngineError.cannotCreateFolder }
        let pendingStore = RecordingPendingStore(root: baseFolder)

        if selection.webinarWindow != nil {
            activeFilterRevision = CaptureFilterCoordinator.startupRevision
        }
        let outputs = RecordingOutputURLs(folder: folder)
        nextRecordingEpoch &+= 1
        let epoch = nextRecordingEpoch
        do {
            try pendingStore.validateRetainedSession(admittedSession)
            let coordinator = try coordinatorFactory(
                outputs,
                sourceSessionID,
                epoch,
                activeFilterRevision,
                captureSource.screenVideoFormat.pixelFormat
            )
            try pendingStore.validateRetainedSession(admittedSession)
            if let onAdmission {
                guard flock(admittedSession.fileDescriptor, LOCK_EX | LOCK_NB) == 0 else {
                    throw RecordingEngineError.cannotCreateFolder
                }
                try onAdmission(admittedSession)
            }
            coordinator.setVideoEventHandler { [weak self] event in
                Task { @MainActor [weak self] in self?.receive(videoEvent: event) }
            }
            mediaCoordinator = coordinator
        } catch {
            await rollbackFailedStart(
                removeFolderIfEmpty: true
            )
            throw RecordingEngineError.writerFailed(error.localizedDescription)
        }

        recordingEpoch = epoch
        audioHistory = []
        if protectTeamsAudio, monitorsTeamsMix, folderPrefix != "test" {
            protection = RecordingProtection(session: admittedSession, now: silenceClock()) {
                [weak self, callbackGate, microphoneAudioPaths] block in
                guard let ticket = callbackGate.begin(sessionID: sourceSessionID) else { return }
                microphoneAudioPaths.process(block, ticket: ticket, spare: true) { [weak self] update in
                    DispatchQueue.main.async { [weak self] in
                        defer { callbackGate.finish(ticket) }
                        self?.receive(update, source: .system, ticket: ticket)
                    }
                }
            }
        }
        openingAudioDuration = microphoneAudioPaths.beginRecording(
            epoch, coordinator: mediaCoordinator, protection: protection?.files, includeOpening: includeOpeningAudio(),
            systemConnected: isSystemCaptureConnected, microphoneConnected: isMicrophoneCaptureConnected
        ) { callbackGate.setRecordingEpoch(epoch, for: sourceSessionID) }
        let recordingStart = Date().addingTimeInterval(-openingAudioDuration)
        protection?.opening = openingAudioDuration
        if let source = captureSource as? ScreenCaptureSource, case let .application(app) = activeSelection {
            protection?.connect(source, application: app)
        }
        resetTeamsAudioWatch()
        currentHealth = RecordingHealthReport(startedAt: recordingStart)
        clippingEventCount = 0
        currentRecordingURL = outputs.finalMP4
        outputFolder = folder
        startedAt = recordingStart
        isRecording = true
        _ = microphoneAudioPaths.takeOpeningCaptionAudio()
        isStopping = false
        screenCaptureRequested = false
        screenTarget = nil
        meetingScreenCaptureState = .off
        hasHardScreenFailure = false
        hasCountedMuxFallback = false
        if let window = selection.webinarWindow {
            screenToggleGeneration &+= 1
            let descriptor = TeamsWindowDescriptor(identity: window.identity, title: window.title, frame: .zero,
                                                   isOnScreen: true, layer: 0, firstSeenAt: recordingStart, lastSurfacedAt: nil)
            screenTarget = descriptor
            screenCaptureRequested = true
            activeScreenFilterRevision = activeFilterRevision
            mediaCoordinator?.setScreenCaptureRequested(true, expectedRevision: activeFilterRevision,
                window: .init(processID: window.identity.processID, windowID: window.identity.windowID, title: window.title))
            meetingScreenCaptureState = .awaitingFrames(descriptor)
        }
        videoIngress.activate(sessionID: sourceSessionID, epoch: epoch, coordinator: mediaCoordinator)
        return folder
    }

    func stop() async -> RecordingResult? {
        guard isRecording, !isStopping,
              let activeEpoch = recordingEpoch else {
            return nil
        }
        isStopping = true
        protection?.stopStream()
        resetTeamsAudioWatch()
        microphoneSwitchGeneration &+= 1
        screenToggleGeneration &+= 1
        let recordingFolder = outputFolder
        let recordingSession = admittedPendingSession
        let sourceSessionID = sourceSessionID

        if let sourceSessionID {
            await captureSource.stop()
            callbackGate.deactivate(sessionID: sourceSessionID)
            await callbackGate.waitForIdle(sessionID: sourceSessionID)
        }
        currentHealth.videoInvalidTimestamps += videoIngress.takeInvalidTimestampCount(
            sessionID: sourceSessionID,
            epoch: activeEpoch
        )
        videoIngress.deactivate()
        virtualMicPublisherState = microphoneAudioPaths.stop()

        guard recordingEpoch == activeEpoch else {
            return nil
        }

        let tail = microphoneAudioPaths.finishRecording()
        deliver(tail)
        currentHealth.lateFrames += tail.lateFrames
        currentHealth.timelineDiscontinuities = max(currentHealth.timelineDiscontinuities, tail.discontinuities)

        let coordinator = mediaCoordinator
        var outcome: RecordingMediaOutcome?
        do {
            outcome = try await coordinator?.finish()
        } catch {
            currentHealth.streamFailures += 1
            captureStatus = .error("Recording file could not be finalized")
        }
        if let protection {
            audioHistory = await protection.finish(at: silenceClock())
            self.protection = nil
        }
        coordinator?.setVideoEventHandler(nil)
        mediaCoordinator = nil

        currentHealth.endedAt = Date()
        if let outcome {
            currentHealth.videoDroppedFrames = max(
                currentHealth.videoDroppedFrames,
                outcome.videoDroppedFrames
            )
            if let warning = outcome.videoFailureDescription {
                recordMuxFallbackIfNeeded()
                captureStatus = .warning(warning)
            }
            if let recordingSession {
                do {
                    try metadataWriter(
                        RecordingSessionMetadata(
                            mediaKind: outcome.mediaKind,
                            screenIntervals: outcome.screenIntervals,
                            capturedTeamsWindow: outcome.capturedWindow,
                            recoveryState: outcome.recoveryState,
                            source: activeSelection?.webinarWindow != nil ? .webinar : .manual
                        ),
                        recordingSession
                    )
                } catch {
                    currentHealth.metadataWriteFailures += 1
                    captureStatus = .warning("Recording saved, but metadata could not be written")
                }
            }
        }
        // Publish only after the recognizer has drained the final mixed frames
        // and its draft is closed in this recording's pending directory.
        if let finish = finalizeSubtitles {
            finalizeSubtitles = nil
            await finish()
        }
        let result = recordingFolder.flatMap { folder in
            outcome.map {
                RecordingResult(
                    folderURL: folder,
                    recordingURL: $0.finalURL,
                    health: currentHealth,
                    mediaKind: $0.mediaKind,
                    screenIntervals: $0.screenIntervals,
                    capturedWindow: $0.capturedWindow,
                    recoveryState: $0.recoveryState,
                    warning: currentHealth.metadataWriteFailures > 0
                        ? "Recording saved, but metadata could not be written"
                        : $0.safetyCleanupDiagnostic ?? $0.videoFailureDescription
                )
            }
        }
        recordingEpoch = nil
        currentRecordingURL = nil
        if let recordingSession { _ = flock(recordingSession.fileDescriptor, LOCK_UN) }
        admittedPendingSession = nil
        startedAt = nil
        isRecording = false
        isStopping = false
        screenCaptureRequested = false
        screenTarget = nil
        meetingScreenCaptureState = .off
        if let sourceSessionID {
            clearSourceSession(sessionID: sourceSessionID)
        }
        resetMonitoringState()
        onRecordingStopped(result)
        return result
    }

    @discardableResult
    func refreshTeamsWindows(
        selectedTeamsProcessID: pid_t,
        mode: TeamsWindowObservationMode,
        includeAudioActivity: Bool = false,
        manualOverride: TeamsWindowIdentity?
    ) async -> TeamsWindowRefreshOutcome {
        guard activeSelection?.webinarWindow == nil else { return .unknown }
        screenToggleGeneration &+= 1
        let generation = screenToggleGeneration
        let previousManualOverride = teamsManualWindowOverride
        teamsSourceProcessID = selectedTeamsProcessID
        let meetingActive: Bool
        switch mode {
        case .authoritativeMeeting(let isActive):
            meetingActive = isActive
        case .localDetection:
            meetingActive = true
        }
        teamsMeetingActive = meetingActive
        teamsManualWindowOverride = manualOverride
        if manualOverride == nil || manualOverride != previousManualOverride {
            resolvedTeamsManualWindowIdentity = nil
        }
        teamsWindowResolver.selectManualOverride(manualOverride)
        do {
            let windows = try await captureSource.refreshTeamsWindows().filter {
                $0.identity.processID == selectedTeamsProcessID
            }
            let activity = includeAudioActivity ? await captureSource.teamsAudioActivity(processID: selectedTeamsProcessID) : .unknown
            guard generation == screenToggleGeneration else { return .unknown }
            let now = Date()
            teamsWindowCandidates = windows.compactMap { window in
                guard window.isOnScreen,
                      TeamsMeetingWindowResolver.rejectionReasons(
                        for: window,
                        allowingMeetingJoin: true
                      ).isEmpty else { return nil }
                return TeamsWindowDescriptor(
                    identity: window.identity, title: window.title, frame: window.frame,
                    isOnScreen: window.isOnScreen, layer: window.layer,
                    firstSeenAt: now, lastSurfacedAt: window.isOnScreen ? now : nil
                )
            }
            let previousState = meetingScreenCaptureState
            let previousTarget = screenTarget
            let resolution: TeamsWindowResolution
            switch mode {
            case .authoritativeMeeting:
                resolution = teamsWindowResolver.observe(
                    windows,
                    meetingActive: meetingActive,
                    now: now
                )
            case .localDetection:
                resolution = teamsWindowResolver.observeLocal(windows, now: now)
            }
            switch resolution {
            case let .ready(match):
                if manualOverride != nil {
                    teamsManualWindowOverride = match.window.identity
                    resolvedTeamsManualWindowIdentity = match.window.identity
                }
                screenTarget = match.window
                if screenCaptureRequested {
                    await applyScreenTarget(
                        match.window,
                        generation: generation,
                        previousState: previousState
                    )
                } else {
                    meetingScreenCaptureState = .ready(match.window)
                }
            case let .ambiguous(descriptors):
                screenTarget = nil
                meetingScreenCaptureState = .waiting(descriptors)
                if screenCaptureRequested {
                    await applyWaitingScreenTarget(generation: generation)
                }
            case .waiting:
                screenTarget = nil
                let previousLostTarget: TeamsWindowDescriptor?
                if case let .targetLost(target) = previousState {
                    previousLostTarget = target
                } else {
                    previousLostTarget = nil
                }
                if screenCaptureRequested,
                   previousTarget != nil || previousLostTarget != nil {
                    meetingScreenCaptureState = .targetLost(previousLostTarget ?? previousTarget)
                } else {
                    meetingScreenCaptureState = .waiting([])
                }
                if screenCaptureRequested {
                    await applyWaitingScreenTarget(generation: generation)
                }
            }
            guard generation == screenToggleGeneration else { return .unknown }
            return .resolved(resolution, windows: windows, audio: activity)
        } catch {
            guard generation == screenToggleGeneration else { return .unknown }
            meetingScreenCaptureState = .failed(error.localizedDescription)
            currentHealth.videoFilterFailures += 1
            return .unknown
        }
    }

    func refreshTeamsWindows(
        selectedTeamsProcessID: pid_t,
        meetingActive: Bool,
        manualOverride: TeamsWindowIdentity?
    ) async {
        _ = await refreshTeamsWindows(
            selectedTeamsProcessID: selectedTeamsProcessID,
            mode: .authoritativeMeeting(isActive: meetingActive),
            manualOverride: manualOverride
        )
    }

    func resetTeamsWindowResolution() {
        guard activeSelection?.webinarWindow == nil else { return }
        screenToggleGeneration &+= 1
        teamsWindowResolver.resetForApplicationRestart()
        teamsSourceProcessID = nil
        teamsMeetingActive = false
        teamsManualWindowOverride = nil
        resolvedTeamsManualWindowIdentity = nil
        teamsWindowCandidates = []
        screenTarget = nil
        activeScreenFilterRevision = nil
        if !isRecording {
            meetingScreenCaptureState = .off
        }
    }

    func setScreenCaptureRequested(_ requested: Bool) async {
        guard activeSelection?.webinarWindow == nil, isRecording, let coordinator = mediaCoordinator else { return }
        screenToggleGeneration &+= 1
        let generation = screenToggleGeneration
        screenCaptureRequested = requested
        if !requested {
            coordinator.setScreenCaptureRequested(false, expectedRevision: nil, window: nil)
            do {
                let revision = try await captureSource.updateVideoTarget(nil)
                guard generation == screenToggleGeneration else { return }
                activeFilterRevision = revision
                activeScreenFilterRevision = nil
                screenTarget = nil
                meetingScreenCaptureState = .off
            } catch {
                guard generation == screenToggleGeneration else { return }
                meetingScreenCaptureState = .failed(error.localizedDescription)
                currentHealth.videoFilterFailures += 1
            }
            return
        }

        if let screenTarget {
            await applyScreenTarget(screenTarget, generation: generation)
        } else {
            guard let teamsSourceProcessID else {
                meetingScreenCaptureState = .waiting([])
                await applyWaitingScreenTarget(generation: generation)
                return
            }
            await refreshTeamsWindows(
                selectedTeamsProcessID: teamsSourceProcessID,
                meetingActive: teamsMeetingActive,
                manualOverride: teamsManualWindowOverride
            )
        }
    }

    private func applyScreenTarget(
        _ target: TeamsWindowDescriptor,
        generation: UInt64,
        previousState: MeetingScreenCaptureState? = nil
    ) async {
        guard let coordinator = mediaCoordinator,
              isRecording,
              !isStopping else { return }
        do {
            let previousRevision = activeFilterRevision
            let revision = try await captureSource.updateVideoTarget(target.identity)
            guard generation == screenToggleGeneration,
                  screenCaptureRequested,
                  isRecording,
                  !isStopping else { return }
            activeFilterRevision = revision
            activeScreenFilterRevision = revision
            coordinator.setScreenCaptureRequested(
                true,
                expectedRevision: revision,
                window: RecordedTeamsWindowIdentity(
                    processID: target.identity.processID,
                    windowID: target.identity.windowID,
                    title: target.title
                )
            )
            if revision == previousRevision {
                switch previousState {
                case let .frameUnavailable(previousTarget)
                    where previousTarget.identity == target.identity:
                    meetingScreenCaptureState = .frameUnavailable(target)
                case let .capturing(previousTarget)
                    where previousTarget.identity == target.identity:
                    meetingScreenCaptureState = .capturing(target)
                case let .awaitingFrames(previousTarget)
                    where previousTarget.identity == target.identity:
                    meetingScreenCaptureState = .awaitingFrames(target)
                default:
                    meetingScreenCaptureState = .awaitingFrames(target)
                }
            } else {
                meetingScreenCaptureState = .awaitingFrames(target)
            }
        } catch {
            guard generation == screenToggleGeneration else { return }
            meetingScreenCaptureState = .failed(error.localizedDescription)
            currentHealth.videoFilterFailures += 1
        }
    }

    private func applyWaitingScreenTarget(generation: UInt64) async {
        guard let coordinator = mediaCoordinator,
              isRecording,
              !isStopping else { return }
        activeScreenFilterRevision = nil
        do {
            let revision = try await captureSource.updateVideoTarget(nil)
            guard generation == screenToggleGeneration,
                  screenCaptureRequested,
                  isRecording,
                  !isStopping else { return }
            activeFilterRevision = revision
            coordinator.setScreenCaptureRequested(true, expectedRevision: nil, window: nil)
        } catch {
            guard generation == screenToggleGeneration else { return }
            meetingScreenCaptureState = .failed(error.localizedDescription)
            currentHealth.videoFilterFailures += 1
        }
    }

    func toggleMicMute() {
        let muted = !micMuted
        applyInputMuteToAudioPaths(muted)
        updateMicMuteDisplay(muted)
    }

    nonisolated func applyInputMuteToAudioPaths(_ muted: Bool) {
        _ = microphoneAudioPaths.setMuted(muted)
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.virtualMicPublisherState = self.microphoneAudioPaths.currentPublisherState()
        }
    }

    func checkProtection(at now: TimeInterval, teamsWarning: RecordingLiveHealthWarning?) -> RecordingLiveHealthWarning? {
        guard isRecording, !isStopping else { return nil }
        return protection?.tick(at: now, teamsWarning: teamsWarning)
    }

    private func resetTeamsAudioWatch() {
        teamsRefresh?.cancel()
        teamsRefresh = nil
        nextTeamsRefreshCheck = 0
        teamsSignalReferenceTime = silenceClock()
        heardTeamsAudio = false
        reportedTeamsGap = false
    }

    var monitorsTeamsMix: Bool {
        guard case let .application(app) = activeSelection else { return false }
        return app.bundleIdentifier == "com.microsoft.teams2"
    }

    /// Driven by the recording health tick, independent of captions or mic mute.
    func checkTeamsAudio(at now: TimeInterval) -> RecordingLiveHealthWarning? {
        guard isRecording, !isStopping, case let .application(app) = activeSelection,
              app.bundleIdentifier == "com.microsoft.teams2" else { return nil }
        guard isSystemCaptureConnected else {
            return .init(code: .systemAudioDisconnected, message: "Teams disconnected. Reconnect to record meeting audio.")
        }
        let gap = now - teamsSignalReferenceTime
        let backupDuration = protection?.files.backupSince.map { now - $0 } ?? 0
        guard gap >= 10 || backupDuration >= 15 else { return nil }
        if gap >= 10, !reportedTeamsGap {
            captureLog.notice("Teams mix has no nonzero samples for ten seconds.")
            reportedTeamsGap = true
        }
        // One actual filter submission per gap, with a two-minute cooldown.
        // A transient failure to verify Teams must not consume that attempt.
        if max(gap, backupDuration) >= 15, heardTeamsAudio, teamsRefresh == nil, !screenCaptureRequested,
           microphoneSwitchTransition == nil, now >= nextTeamsRefreshCheck {
            // Reserve the cooldown before awaiting. Audio can resume while
            // ScreenCaptureKit is still completing the filter update.
            nextTeamsRefreshCheck = now + 120
            teamsRefresh = Task { [weak self] in
                guard let self, !Task.isCancelled else { return }
                var submitted = false
                if !self.screenCaptureRequested && self.microphoneSwitchTransition == nil {
                    submitted = await self.captureSource.refreshTeamsAudio(app)
                }
                // Signal recovery, disconnect, stop and a new epoch cancel the old task.
                guard !Task.isCancelled else { return }
                if !submitted {
                    self.nextTeamsRefreshCheck = now + 5
                    self.teamsRefresh = nil
                }
            }
        }
        guard gap >= 10 else { return nil }
        return .init(code: .systemAudioSilent, message: "No Teams audio for 10s. Check the meeting sound.")
    }

    func setSilenceObservationEnabled(_ enabled: Bool) {
        microphoneAudioPaths.setSilenceObservationEnabled(enabled)
    }

    func silenceEpisode(at now: TimeInterval) -> RecordingSilenceEpisode? {
        guard isRecording, !isStopping, microphoneSwitchTransition == nil, !micMuted, isSystemCaptureConnected,
              isMicrophoneCaptureConnected, let recordingEpoch,
              let since = microphoneAudioPaths.quietSince(epoch: recordingEpoch, at: now) else { return nil }
        return .init(epoch: recordingEpoch, quietSince: since)
    }

    func updateMicMuteDisplay(_ muted: Bool) {
        micMuted = muted
    }

    private func receive(_ update: AudioCaptureUpdate, source: AudioSourceKind, ticket: RecordingCallbackTicket) {
        guard ticket.sourceSessionID == sourceSessionID, let snapshot = update.level else { return }
        if source == .system {
            guard isSystemCaptureConnected else { return }
            latestSystemLevel = snapshot
        } else {
            latestMicLevel = snapshot
            virtualMicPublisherState = microphoneAudioPaths.currentPublisherState()
        }
        guard let epoch = update.recordingEpoch, epoch == recordingEpoch else { return }
        if update.emittedSystemSignal, isSystemCaptureConnected, !isStopping, monitorsTeamsMix {
            if reportedTeamsGap {
                captureLog.notice("Teams signal restored in mixer.")
                reportedTeamsGap = false
            }
            teamsSignalReferenceTime = silenceClock()
            heardTeamsAudio = true
            if protection?.files.backupSince == nil {
                teamsRefresh?.cancel()
                teamsRefresh = nil
            }
        }
        updateHealth(with: snapshot, source: source, microphoneMuted: update.muted)
        currentHealth.lateFrames += update.lateFrames
        currentHealth.timelineDiscontinuities = max(currentHealth.timelineDiscontinuities, update.discontinuities)
        deliver(update)
    }

    private func deliver(_ update: AudioCaptureUpdate) {
        guard update.captionGeneration == captionGeneration, let subtitleAudio else { return }
        update.captions.forEach(subtitleAudio)
    }

    private func receive(_ event: CaptureEvent, ticket: RecordingCallbackTicket) {
        guard ticket.sourceSessionID == sourceSessionID else { return }
        switch event {
        case let .screenTargetLost(revision), let .screenFrameUnavailable(revision):
            guard isRecording,
                  ticket.recordingEpoch == recordingEpoch,
                  screenCaptureRequested,
                  activeScreenFilterRevision == revision else {
                return
            }
        default:
            break
        }
        captureStatus = CaptureStatusMapper.status(for: event, isWebinar: activeSelection?.webinarWindow != nil)

        switch event {
        case .applicationDisconnected, .selectedApplicationRequiresReconnect,
             .screenRecordingPermissionDenied, .systemAudioCaptureFailed:
            disconnectSystemCapture()
        case .microphonePermissionDenied, .microphoneUnavailable,
             .microphoneDisconnected, .microphoneCaptureFailed:
            disconnectMicrophoneCapture()
        case .invalidSampleBuffer, .conversionFailed:
            if isRecording, ticket.recordingEpoch == recordingEpoch {
                currentHealth.conversionFailures += 1
                currentHealth.droppedBuffers += 1
            }
        case .streamStoppedByUser, .streamStoppedBySystem, .streamFailed,
             .missingCaptureEntitlements:
            if isRecording, ticket.recordingEpoch == recordingEpoch {
                currentHealth.streamFailures += 1
                if event != .streamStoppedByUser, protection != nil {
                    RecordingAlerts.notify(stopped: true)
                }
                if let onUnexpectedStopRequested {
                    onUnexpectedStopRequested(event)
                } else {
                    Task { @MainActor [weak self] in _ = await self?.stop() }
                }
                return
            }
            terminateSourceSession(sessionID: ticket.sourceSessionID)
        case .microphoneSilence:
            break
        case let .screenTargetLost(revision):
            if isRecording,
               ticket.recordingEpoch == recordingEpoch,
               screenCaptureRequested,
               activeFilterRevision == revision {
                mediaCoordinator?.markScreenSourceUnavailable()
                meetingScreenCaptureState = .targetLost(screenTarget)
                if activeSelection?.webinarWindow != nil, !isStopping {
                    hasHardScreenFailure = true
                    if let onUnexpectedStopRequested {
                        onUnexpectedStopRequested(event)
                    } else {
                        Task { @MainActor [weak self] in _ = await self?.stop() }
                    }
                }
            }
        case let .screenFrameUnavailable(revision):
            if isRecording,
               ticket.recordingEpoch == recordingEpoch,
               screenCaptureRequested,
               activeFilterRevision == revision {
                mediaCoordinator?.markScreenSourceUnavailable()
                if let screenTarget {
                    meetingScreenCaptureState = .frameUnavailable(screenTarget)
                } else {
                    meetingScreenCaptureState = .waiting([])
                }
            }
        case .screenCaptureFailed:
            if isRecording, ticket.recordingEpoch == recordingEpoch {
                mediaCoordinator?.markScreenSourceUnavailable()
                currentHealth.videoFilterFailures += 1
                hasHardScreenFailure = true
                meetingScreenCaptureState = .failed("Screen frame capture unavailable")
            }
            break
        }
    }

    private func refreshScreenThumbnailTarget() {
        screenThumbnail = nil
        let allowsPreview: Bool
        switch meetingScreenCaptureState {
        case .capturing, .awaitingFrames: allowsPreview = true
        default: allowsPreview = false
        }
        screenThumbnailRenderer.configure(
            revision: screenCaptureRequested && isRecording && !isStopping && allowsPreview
                ? activeScreenFilterRevision : nil
        )
    }

    private func receive(videoEvent: RecordingVideoEvent) {
        guard videoEvent.sourceSessionID == sourceSessionID,
              videoEvent.recordingEpoch == recordingEpoch,
              isRecording else { return }
        switch videoEvent.kind {
        case .sourceStalled, .sourceRecovered:
            guard screenCaptureRequested,
                  let revision = videoEvent.filterRevision,
                  revision == activeScreenFilterRevision,
                  videoEvent.acceptedFrameRevision == nil
                    || videoEvent.acceptedFrameRevision == revision else {
                return
            }
        case .droppedFrames, .muxFailed:
            break
        }
        switch videoEvent.kind {
        case .sourceStalled:
            currentHealth.videoStallEvents += 1
            if !hasHardScreenFailure, let screenTarget {
                meetingScreenCaptureState = .frameUnavailable(screenTarget)
            }
        case .sourceRecovered:
            if !hasHardScreenFailure, let screenTarget {
                meetingScreenCaptureState = .capturing(screenTarget)
            }
        case let .droppedFrames(count):
            currentHealth.videoDroppedFrames = max(currentHealth.videoDroppedFrames, count)
        case let .muxFailed(description):
            hasHardScreenFailure = true
            recordMuxFallbackIfNeeded()
            meetingScreenCaptureState = .failed(description)
        }
    }

    private func recordMuxFallbackIfNeeded() {
        guard !hasCountedMuxFallback else { return }
        hasCountedMuxFallback = true
        currentHealth.muxFallbackEvents += 1
    }

    private func disconnectSystemCapture(publishSnapshot: Bool = true) {
        guard isSystemCaptureConnected else { return }
        isSystemCaptureConnected = false
        protection?.disconnect()
        resetTeamsAudioWatch()
        latestSystemLevel = LevelSnapshot()
        microphoneAudioPaths.setConnected(.system, false)
        if isRecording { currentHealth.systemDisconnects += 1 }
        if publishSnapshot {
            publishConnectionSnapshot()
        }
    }

    private func disconnectMicrophoneCapture() {
        guard isMicrophoneCaptureConnected else { return }
        isMicrophoneCaptureConnected = false
        microphoneAudioPaths.setConnected(.microphone, false)
        virtualMicPublisherState = microphoneAudioPaths.stop()
        if isRecording { currentHealth.microphoneDisconnects += 1 }
    }

    private func updateHealth(
        with snapshot: LevelSnapshot,
        source: AudioSourceKind,
        microphoneMuted: Bool
    ) {
        switch source {
        case .system:
            currentHealth.systemSignalSeen = currentHealth.systemSignalSeen || snapshot.rms > -55
        case .microphone:
            currentHealth.micSignalSeen = currentHealth.micSignalSeen
                || (!microphoneMuted && snapshot.rms > -55)
        }
        if snapshot.isClipping {
            currentHealth.clippingEvents += 1
            clippingEventCount = currentHealth.clippingEvents
        }
    }

    private(set) var captionFeedCoveredLiveStart = false
    var subtitleAudio: ((CaptionAudioBlock) -> Void)? {
        didSet {
            captionGeneration &+= 1
            captionFeedCoveredLiveStart = microphoneAudioPaths.setCaptions(enabled: subtitleAudio != nil, generation: captionGeneration)
        }
    }
    var finalizeSubtitles: (() async -> Void)?

    private func stopActiveSourceSession() async {
        guard let sourceSessionID else { return }
        await captureSource.stop()
        callbackGate.deactivate(sessionID: sourceSessionID)
        await callbackGate.waitForIdle(sessionID: sourceSessionID)
        virtualMicPublisherState = microphoneAudioPaths.stop()
        clearSourceSession(sessionID: sourceSessionID)
    }

    private func terminateSourceSession(sessionID: UUID) {
        guard sourceSessionID == sessionID else { return }
        let terminalSelection = activeSelection
        disconnectSystemCapture(publishSnapshot: false)
        disconnectMicrophoneCapture()
        callbackGate.deactivate(sessionID: sessionID)
        isMonitoring = false
        captureConnectionSnapshot = CaptureConnectionSnapshot(
            sourceSessionID: sessionID,
            activeSelection: terminalSelection,
            isMonitoring: false,
            isSystemCaptureConnected: false
        )
        sourceSessionID = nil
        activeSelection = nil
        activeMicrophoneUID = nil
        virtualMicPublisherState = microphoneAudioPaths.stop()
        stopMeterTimer()
    }

    private func clearSourceSession(sessionID: UUID) {
        guard self.sourceSessionID == sessionID else { return }
        self.sourceSessionID = nil
        activeSelection = nil
        activeMicrophoneUID = nil
        isMonitoring = false
        stopMeterTimer()
    }

    private func resetMonitoringState() {
        microphoneAudioPaths.resetRecording()
        isSystemCaptureConnected = true
        isMicrophoneCaptureConnected = true
        captureStatus = nil
        latestSystemLevel = LevelSnapshot()
        latestMicLevel = LevelSnapshot()
        rollingSystemSamples = MeterWaveformHistory(count: 160)
        rollingMicSamples = MeterWaveformHistory(count: 160)
        systemLevel = LevelSnapshot()
        micLevel = LevelSnapshot()
        publishConnectionSnapshot()
    }

    private func rollbackFailedStart(
        removeFolderIfEmpty: Bool
    ) async {
        let retainedSession = admittedPendingSession
        mediaCoordinator?.setVideoEventHandler(nil)
        mediaCoordinator = nil
        videoIngress.deactivate()
        recordingEpoch = nil
        currentRecordingURL = nil
        outputFolder = nil
        startedAt = nil
        isRecording = false
        isStopping = false
        screenCaptureRequested = false
        screenTarget = nil
        meetingScreenCaptureState = .off
        hasHardScreenFailure = false
        hasCountedMuxFallback = false

        await stopActiveSourceSession()
        resetMonitoringState()

        if removeFolderIfEmpty, let retainedSession {
            try? RecordingPendingStore(root: retainedSession.displayURL.deletingLastPathComponent())
                .removeRetainedSession(retainedSession)
        }
        admittedPendingSession = nil
    }

    private func clearMonitoringTransition(id: UUID) {
        guard monitoringTransition?.id == id else { return }
        monitoringTransition = nil
    }

    private func clearRecordingStartTransition(id: UUID) {
        guard recordingStartTransition?.id == id else { return }
        recordingStartTransition = nil
    }

    private func clearReconnectTransition(id: UUID) {
        guard reconnectTransition?.id == id else { return }
        reconnectTransition = nil
    }

    private func applyStartFailure(_ error: Error) {
        if let sourceError = error as? CaptureSourceError {
            switch sourceError {
            case .microphoneDeviceUnavailable, .microphonePermissionDenied,
                 .microphoneCaptureFailed:
                isMicrophoneCaptureConnected = false
            default:
                isSystemCaptureConnected = false
            }
        }
        captureStatus = .error(error.localizedDescription)
        publishConnectionSnapshot()
    }

    private func publishConnectionSnapshot() {
        captureConnectionSnapshot = CaptureConnectionSnapshot(
            sourceSessionID: sourceSessionID,
            activeSelection: activeSelection,
            isMonitoring: isMonitoring,
            isSystemCaptureConnected: isSystemCaptureConnected
        )
    }

    private func startMeterTimer() {
        stopMeterTimer()
        meterTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            // This timer is installed on the main run loop.
            MainActor.assumeIsolated {
                guard let self else { return }
                let systemSamples = self.rollingSystemSamples.append(Self.waveformSample(from: self.latestSystemLevel))
                let micSamples = self.rollingMicSamples.append(self.micMuted ? 0 : Self.waveformSample(from: self.latestMicLevel))
                self.systemLevel = Self.smoothedLevel(
                    current: self.systemLevel,
                    target: self.latestSystemLevel,
                    samples: systemSamples
                )
                let displayedMicLevel = self.micMuted ? LevelSnapshot() : self.latestMicLevel
                self.micLevel = Self.smoothedLevel(
                    current: self.micLevel,
                    target: displayedMicLevel,
                    samples: micSamples
                )
            }
        }
    }

    private func stopMeterTimer() {
        meterTimer?.invalidate()
        meterTimer = nil
    }

    nonisolated private static func waveformSample(from snapshot: LevelSnapshot) -> Float {
        if let peak = snapshot.samples.max(), peak > 0 { return min(1, max(0, peak)) }
        guard snapshot.rms > -90 else { return 0 }
        return min(1, max(0, pow(10, snapshot.rms / 20)))
    }

    nonisolated private static func smoothedLevel(
        current: LevelSnapshot,
        target: LevelSnapshot,
        samples: [Float]
    ) -> LevelSnapshot {
        func smooth(_ current: Float, _ target: Float) -> Float {
            let coefficient: Float = target > current ? 0.42 : 0.16
            return current + (target - current) * coefficient
        }
        return LevelSnapshot(
            rms: smooth(current.rms, target.rms),
            peak: smooth(current.peak, target.peak),
            samples: samples
        )
    }

    private static let folderStamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        return formatter
    }()
}

private struct AudioCaptureUpdate {
    var emittedSystemSignal = false
    var recordingEpoch: UInt64?
    var level: LevelSnapshot?
    var muted = false
    var captions: [CaptionAudioBlock] = []
    var captionGeneration: UInt64 = 0
    var lateFrames = 0
    var discontinuities = 0
}

private final class MicrophoneAudioPaths: @unchecked Sendable {
    private let lock = NSLock()
    private let publisher: VirtualMicPublishing
    private let blockFrames: Int
    private var mixer: TimestampedAudioMixer
    private var publisherSession: UUID?
    private var recordingEpoch: UInt64?
    private weak var coordinator: RecordingMediaCoordinating?
    private var isMuted = false
    private var protection: ProtectionFiles?
    private var route = TeamsAudioRoute()
    private var latestInputEnd: Int64?
    private var previousOutputEnd: Int64?
    private var boundaryDiscontinuities = 0
    private var captionsEnabled = false
    private var captionGeneration: UInt64 = 0
    private var openingBuffer: TeamsOpeningAudioBuffer?
    private var openingArmedAt: UInt64 = 0
    private var openingCaptionBuffer: TeamsOpeningAudioBuffer?
    private var admittedCaptionAudio: CaptionAudioBlock?
    private var lastOpeningUptime: UInt64?
    private var continuedTicketsSince: UInt64?
    private var emittedCaptions: [CaptionAudioBlock] = []
    private var silenceEvidence: RecordingSilenceEvidence?

    func setSilenceObservationEnabled(_ enabled: Bool) {
        lock.withLock { silenceEvidence = enabled ? RecordingSilenceEvidence() : nil }
    }

    func resetSilenceInterval() {
        lock.withLock {
            if silenceEvidence != nil { silenceEvidence = RecordingSilenceEvidence() }
        }
    }

    func quietSince(epoch: UInt64, at now: TimeInterval) -> TimeInterval? {
        lock.withLock {
            guard recordingEpoch == epoch, !isMuted,
                  mixer.isSystemSourceConnected, mixer.isMicrophoneSourceConnected else { return nil }
            return silenceEvidence?.quietSince(at: now)
        }
    }

    private let silenceClock: @Sendable () -> TimeInterval

    init(publisher: VirtualMicPublishing, blockFrames: Int, silenceClock: @escaping @Sendable () -> TimeInterval) {
        self.silenceClock = silenceClock
        self.publisher = publisher
        self.blockFrames = blockFrames
        mixer = try! TimestampedAudioMixer(sampleRate: 48_000, blockFrames: blockFrames)
    }

    func start(sessionID: UUID) -> VirtualMicPublisherState {
        lock.withLock {
            publisherSession = sessionID
            publisher.start()
            return publisher.state
        }
    }

    func setMuted(_ muted: Bool) -> VirtualMicPublisherState {
        lock.withLock {
            if isMuted != muted, silenceEvidence != nil { silenceEvidence = RecordingSilenceEvidence() }
            isMuted = muted
            publisher.setMuted(muted)
            return publisher.state
        }
    }

    func currentPublisherState() -> VirtualMicPublisherState { lock.withLock { publisher.state } }

    func takeOpeningCaptionAudio() -> CaptionAudioBlock? {
        lock.withLock {
            defer { admittedCaptionAudio = nil }
            return admittedCaptionAudio
        }
    }

    func armOpeningAudio(includeCaptions: Bool) {
        lock.withLock {
            guard recordingEpoch == nil, publisherSession != nil else { return }
            if openingBuffer != nil {
                if includeCaptions != (openingCaptionBuffer != nil) {
                    openingCaptionBuffer = includeCaptions ? TeamsOpeningAudioBuffer() : nil
                    configureCaptions()
                }
                return
            }
            resetMixer()
            mixer.subtitleAudio = nil
            openingArmedAt = DispatchTime.now().uptimeNanoseconds
            openingBuffer = TeamsOpeningAudioBuffer()
            openingCaptionBuffer = includeCaptions ? TeamsOpeningAudioBuffer() : nil
            configureCaptions()
        }
    }

    func discardOpeningAudio() {
        lock.withLock { if openingBuffer != nil { resetMixer() } }
    }

    func beginRecording(_ epoch: UInt64, coordinator: RecordingMediaCoordinating?, protection: ProtectionFiles?, includeOpening: Bool,
                        systemConnected: Bool, microphoneConnected: Bool,
                        activateCallbacks: () -> Void) -> TimeInterval {
        lock.withLock {
            var prefix: MixedAudioBlock?
            var captionPrefix: CaptionAudioBlock?
            let cutoff = includeOpening && openingBuffer != nil ? openingArmedAt : nil
            if includeOpening, let openingBuffer, let end = latestInputEnd, let lastOpeningUptime {
                mixer.isMicrophoneMuted = isMuted
                let tail = mixer.flushThrough(frame: end)
                bufferOpening(tail)
                let age = DispatchTime.now().uptimeNanoseconds - lastOpeningUptime
                let remaining = TeamsOpeningAudioBuffer.maximumFrames - Int(min(age, 12_000_000_000) * 48_000 / 1_000_000_000)
                prefix = openingBuffer.snapshot(maximumFrames: remaining)
                if let prefix, let channels = openingCaptionBuffer?.snapshot(maximumFrames: remaining),
                   channels.startFrame == prefix.startFrame, channels.left.count == prefix.left.count {
                    captionPrefix = .init(microphone: channels.left, system: channels.right)
                }
            }
            resetMixer()
            self.coordinator = coordinator
            self.protection = protection
            route = TeamsAudioRoute()
            if let protection {
                if let prefix {
                    protection.submit(.init(startFrame: prefix.startFrame,
                        left: captionPrefix?.system ?? Array(repeating: 0, count: prefix.left.count),
                        right: captionPrefix?.microphone ?? Array(repeating: 0, count: prefix.right.count)), to: .split)
                }
                mixer.splitAudio = { [weak protection] in protection?.submit($0, to: .split) }
            }
            recordingEpoch = epoch
            continuedTicketsSince = cutoff
            admittedCaptionAudio = captionPrefix
            mixer.setSystemSourceConnected(systemConnected)
            mixer.setMicrophoneSourceConnected(microphoneConnected)
            if let prefix {
                previousOutputEnd = prefix.startFrame + Int64(prefix.left.count)
                mixer.resumeAtFrame(prefix.startFrame + Int64(prefix.left.count))
                coordinator?.enqueueAudio(prefix)
            }
            activateCallbacks()
            return Double(prefix?.left.count ?? 0) / 48_000
        }
    }

    func resetRecording() { lock.withLock { resetMixer() } }

    private func resetMixer() {
        protection = nil
        openingBuffer = nil
        openingCaptionBuffer = nil
        admittedCaptionAudio = nil
        emittedCaptions.removeAll()
        lastOpeningUptime = nil
        continuedTicketsSince = nil
        silenceEvidence = nil
        recordingEpoch = nil
        coordinator = nil
        latestInputEnd = nil
        previousOutputEnd = nil
        boundaryDiscontinuities = 0
        mixer = try! TimestampedAudioMixer(sampleRate: 48_000, blockFrames: blockFrames)
        configureCaptions()
    }

    func setCaptions(enabled: Bool, generation: UInt64) -> Bool {
        lock.withLock {
            captionsEnabled = enabled
            captionGeneration = generation
            configureCaptions()
            return enabled && recordingEpoch != nil && latestInputEnd == nil
        }
    }

    private func configureCaptions() {
        mixer.captionStartFrame = openingBuffer == nil ? latestInputEnd : nil
        let needsChannels = openingBuffer == nil ? captionsEnabled : openingCaptionBuffer != nil
        mixer.subtitleAudio = needsChannels ? { [weak self] in self?.emittedCaptions.append($0) } : nil
    }

    func setConnected(_ source: AudioSourceKind, _ connected: Bool) {
        lock.withLock {
            if !connected, openingBuffer != nil { resetMixer() }
            if silenceEvidence != nil { silenceEvidence = RecordingSilenceEvidence() }
            switch source {
            case .system:
                route = TeamsAudioRoute()
                mixer.setSystemSourceConnected(connected)
            case .microphone: mixer.setMicrophoneSourceConnected(connected)
            }
        }
    }

    // Capture sources already deliver on audio queues. Serialize their callbacks
    // with mute, start and stop boundaries, including writing in timeline order.
    func process(_ block: AudioFrameBlock, ticket: RecordingCallbackTicket, spare: Bool = false, report: (AudioCaptureUpdate) -> Void) {
        lock.withLock {
            // Monitoring callbacks already waiting on this lock transfer exactly once at admission.
            let transferred = ticket.recordingEpoch == nil && publisherSession == ticket.sourceSessionID
                && continuedTicketsSince.map { ticket.uptime >= $0 } == true
            let recording = recordingEpoch != nil && (recordingEpoch == ticket.recordingEpoch || transferred)
            guard publisherSession == ticket.sourceSessionID || recording else { report(.init()); return }
            if spare && (!recording || protection == nil || !mixer.isSystemSourceConnected) {
                report(.init())
                return
            }
            if recording, let protection, block.source == .system {
                if spare {
                    protection.submit(.init(startFrame: block.startFrame, left: block.left, right: block.right), to: .spare)
                }
                let now = silenceClock()
                let signal = block.left.contains { $0 != 0 } || block.right.contains { $0 != 0 }
                let use = route.accept(spare: spare, signal: signal, at: now)
                protection.observe(spare: spare, usingSpare: route.usingSpare, at: now)
                if !use { report(.init()); return }
            }
            let snapshot = Self.levelSnapshot(for: block)
            if publisherSession == ticket.sourceSessionID, block.source == .microphone {
                publisher.publishMicrophone(left: block.left, right: block.right)
            }
            var update = AudioCaptureUpdate(level: snapshot, muted: isMuted, captionGeneration: captionGeneration)
            if !recording, openingBuffer != nil, ticket.uptime >= openingArmedAt {
                latestInputEnd = max(latestInputEnd ?? block.startFrame, block.startFrame + Int64(block.frameCount))
                lastOpeningUptime = max(lastOpeningUptime ?? ticket.uptime, ticket.uptime)
                mixer.isMicrophoneMuted = isMuted
                let mixed = mixer.push(block)
                bufferOpening(mixed)
            }
            if recording {
                update.recordingEpoch = recordingEpoch
                if silenceEvidence != nil, !isMuted, mixer.isSystemSourceConnected, mixer.isMicrophoneSourceConnected {
                    silenceEvidence?.observe(block, at: silenceClock())
                }
                latestInputEnd = max(latestInputEnd ?? block.startFrame, block.startFrame + Int64(block.frameCount))
                mixer.isMicrophoneMuted = isMuted
                let oldLateFrames = mixer.lateFrameCount
                let blocks = mixer.push(block)
                update.emittedSystemSignal = mixer.emittedSystemSignal
                write(blocks, into: &update, oldLateFrames: oldLateFrames)
            }
            report(update)
        }
    }

    private func bufferOpening(_ blocks: [MixedAudioBlock]) {
        for block in blocks { openingBuffer?.append(block) }
        if let openingCaptionBuffer {
            for (mixed, channels) in zip(blocks, emittedCaptions) {
                openingCaptionBuffer.append(.init(startFrame: mixed.startFrame, left: channels.microphone, right: channels.system))
            }
        }
        emittedCaptions.removeAll(keepingCapacity: true)
    }

    func finishRecording() -> AudioCaptureUpdate {
        lock.withLock {
            var update = AudioCaptureUpdate(captionGeneration: captionGeneration)
            if let frame = latestInputEnd {
                mixer.isMicrophoneMuted = isMuted
                let oldLateFrames = mixer.lateFrameCount
                let blocks = mixer.flushThrough(frame: frame)
                write(blocks, into: &update, oldLateFrames: oldLateFrames)
            }
            admittedCaptionAudio = nil
            recordingEpoch = nil
            protection = nil
            mixer.splitAudio = nil
            coordinator = nil
            return update
        }
    }

    private func write(_ blocks: [MixedAudioBlock], into update: inout AudioCaptureUpdate, oldLateFrames: Int) {
        for block in blocks {
            if let end = previousOutputEnd, end != block.startFrame { boundaryDiscontinuities += 1 }
            previousOutputEnd = block.startFrame + Int64(block.left.count)
            coordinator?.enqueueAudio(block)
        }
        update.lateFrames = mixer.lateFrameCount - oldLateFrames
        update.discontinuities = max(boundaryDiscontinuities, mixer.timelineDiscontinuityCount)
        update.captions = emittedCaptions
        emittedCaptions = []
    }

    func stop() -> VirtualMicPublisherState {
        lock.withLock {
            if openingBuffer != nil { resetMixer() }
            publisherSession = nil
            publisher.stop()
            return publisher.state
        }
    }

    nonisolated private static func levelSnapshot(for block: AudioFrameBlock) -> LevelSnapshot {
        guard !block.left.isEmpty else { return LevelSnapshot() }
        return block.left.withUnsafeBufferPointer {
            LevelAnalyzer.snapshot(samples: $0.baseAddress!, frameCount: block.left.count)
        }
    }

}

private struct MonitoringRequest: Equatable {
    let selection: ResolvedCaptureSelection
    let microphoneUID: String?
}

private struct MonitoringTransition {
    let id: UUID
    let request: MonitoringRequest
    let task: Task<Void, Error>
}

private struct RecordingStartTransition {
    let id: UUID
    let task: Task<URL, Error>
}

private struct ReconnectTransition {
    let id: UUID
    let request: ReconnectRequest
    let task: Task<Void, Error>
}

private struct MicrophoneSwitchTransition {
    let token: MicrophoneSwitchLifecycleToken
    let task: Task<MicrophoneSwitchOutcome, Never>
}

private struct ReconnectRequest: Equatable {
    let sourceSessionID: UUID
    let application: CaptureApplication
}

private struct RecordingCallbackTicket {
    let uptime = DispatchTime.now().uptimeNanoseconds
    let sourceSessionID: UUID
    let recordingEpoch: UInt64?
}

private final class RecordingCallbackGate: @unchecked Sendable {
    private let lock = NSLock()
    private var activeSourceSessionID: UUID?
    private var activeRecordingEpoch: UInt64?
    private var inFlight: [UUID: Int] = [:]
    private var waiters: [UUID: [CheckedContinuation<Void, Never>]] = [:]

    func activate(sessionID: UUID, recordingEpoch: UInt64?) {
        lock.lock()
        activeSourceSessionID = sessionID
        activeRecordingEpoch = recordingEpoch
        lock.unlock()
    }

    func setRecordingEpoch(_ recordingEpoch: UInt64?, for sessionID: UUID) {
        lock.lock()
        if activeSourceSessionID == sessionID {
            activeRecordingEpoch = recordingEpoch
        }
        lock.unlock()
    }

    func begin(sessionID: UUID) -> RecordingCallbackTicket? {
        lock.lock()
        defer { lock.unlock() }
        guard activeSourceSessionID == sessionID else { return nil }
        inFlight[sessionID, default: 0] += 1
        return RecordingCallbackTicket(
            sourceSessionID: sessionID,
            recordingEpoch: activeRecordingEpoch
        )
    }

    func finish(_ ticket: RecordingCallbackTicket) {
        lock.lock()
        let remaining = max(0, (inFlight[ticket.sourceSessionID] ?? 1) - 1)
        inFlight[ticket.sourceSessionID] = remaining
        let continuations = remaining == 0 ? waiters.removeValue(forKey: ticket.sourceSessionID) ?? [] : []
        lock.unlock()
        continuations.forEach { $0.resume() }
    }

    func deactivate(sessionID: UUID) {
        lock.lock()
        if activeSourceSessionID == sessionID {
            activeSourceSessionID = nil
            activeRecordingEpoch = nil
        }
        lock.unlock()
    }

    func isActive(sessionID: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return activeSourceSessionID == sessionID
    }

    func waitForIdle(sessionID: UUID) async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if inFlight[sessionID, default: 0] == 0 {
                lock.unlock()
                continuation.resume()
            } else {
                waiters[sessionID, default: []].append(continuation)
                lock.unlock()
            }
        }
    }
}

private final class VideoIngress: @unchecked Sendable {
    private let lock = NSLock()
    private weak var coordinator: RecordingMediaCoordinating?
    private var sessionID: UUID?
    private var epoch: UInt64?
    private var invalidTimestampCount = 0

    func activate(sessionID: UUID, epoch: UInt64, coordinator: RecordingMediaCoordinating?) {
        lock.lock()
        self.sessionID = sessionID
        self.epoch = epoch
        self.coordinator = coordinator
        invalidTimestampCount = 0
        lock.unlock()
    }

    func deactivate() {
        lock.lock()
        sessionID = nil
        epoch = nil
        coordinator = nil
        lock.unlock()
    }

    func enqueue(_ frame: ScreenVideoFrame, ticket: RecordingCallbackTicket) {
        lock.lock()
        guard ticket.sourceSessionID == sessionID, ticket.recordingEpoch == epoch else {
            lock.unlock()
            return
        }
        guard frame.sourcePTS.isValid, frame.sourcePTS.isNumeric, frame.sourcePTS >= .zero else {
            invalidTimestampCount += 1
            lock.unlock()
            return
        }
        let target = coordinator
        lock.unlock()
        target?.enqueueVideo(frame)
    }

    func takeInvalidTimestampCount(sessionID: UUID?, epoch: UInt64) -> Int {
        lock.lock()
        defer { lock.unlock() }
        guard self.sessionID == sessionID, self.epoch == epoch else { return 0 }
        let count = invalidTimestampCount
        invalidTimestampCount = 0
        return count
    }
}

private final class LegacyMediaCoordinator: RecordingMediaCoordinating {
    private let writer: MixedAudioWriting
    private let outputs: RecordingOutputURLs

    init(writer: MixedAudioWriting, outputs: RecordingOutputURLs) {
        self.writer = writer
        self.outputs = outputs
    }

    func setVideoEventHandler(_: (@Sendable (RecordingVideoEvent) -> Void)?) {}
    func enqueueVideo(_: ScreenVideoFrame) {}
    func setScreenCaptureRequested(_: Bool, expectedRevision _: CaptureFilterRevision?, window _: RecordedTeamsWindowIdentity?) {}
    func markScreenSourceUnavailable() {}

    func enqueueAudio(_ block: MixedAudioBlock) {
        try? writer.write(block)
    }

    func finish() async throws -> RecordingMediaOutcome {
        try writer.close()
        return RecordingMediaOutcome(
            finalURL: outputs.folder.appendingPathComponent("recording.m4a"),
            mediaKind: .audio,
            screenIntervals: [],
            capturedWindow: nil,
            recoveryState: .none,
            videoDroppedFrames: 0,
            videoFailureDescription: nil,
            safetyCleanupDiagnostic: nil
        )
    }
}


// The published snapshot can retain the previous frame. Fill a second buffer and
// swap them so normal ticks reuse storage while retained snapshots keep value semantics.
struct MeterWaveformHistory {
    private var previous: [Float]
    private var next: [Float]

    init(count: Int) {
        precondition(count > 0)
        previous = Array(repeating: 0, count: count)
        next = Array(repeating: 0, count: count)
    }

    mutating func append(_ sample: Float) -> [Float] {
        previous.withUnsafeBufferPointer { source in
            next.withUnsafeMutableBufferPointer { destination in
                let last = destination.count - 1
                destination.baseAddress!.update(from: source.baseAddress! + 1, count: last)
                destination[last] = sample
            }
        }
        swap(&previous, &next)
        return previous
    }
}
