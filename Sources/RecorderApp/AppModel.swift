import AVFoundation
import Combine
import Foundation
import SwiftUI
import UniformTypeIdentifiers

enum RecordingOwnership: Equatable {
    case manual
    case teamsAutomatic
    case webinar

    var source: RecordingSource {
        switch self {
        case .manual: .manual
        case .teamsAutomatic: .teamsAutomatic
        case .webinar: .webinar
        }
    }
}

enum RecorderControlActionOutcome: Equatable {
    case accepted
    case noOp
    case rejected(code: String, message: String)
}

private struct ActiveRecordingPublicationContext {
    let id: UUID
    let destinationIdentity: RecordingDestinationIdentity
    let workspaceFence: WorkspacePublicationFence
    let retainedSession: RecordingPendingSession
}

private struct TestRecordingAutoplayIntent {
    let destinationIdentity: RecordingDestinationIdentity
    let workspaceFence: WorkspacePublicationFence
}

@MainActor
final class AppModel: ObservableObject {
    private static let transcriptionRequestBusyStatus =
        "Another transcription request is already in progress."
    static let supportedRetentionClasses: Set<RetainableArtifactClass> = [
        .transcriptionLog,
        .transcriptionFailureDiagnostic,
        .transcriptionBackup
    ]
    typealias TranscriptionFeatureFactory = (
        any OpenAICompatibleProviderManaging,
        any TranscriptionAudioPreparing,
        any TranscriptionServicing,
        RecordingSessionMutationGate,
        any ThirdPartyProcessingAdmitting
    ) -> TranscriptionFeatureModel
    typealias TranscriptionArtifactPublisherFactory = (
        RecordingSessionMutationGate,
        @escaping () -> RecordingDataLifecyclePolicy
    ) -> TranscriptionArtifactPublisher
    typealias RecordingSourceMetadataUpdater = (
        RecordingSource,
        RecordingPendingSession,
        RecordingSessionMutationGate
    ) throws -> Void
    @Published var devices: [AudioDevice] = []
    @Published var selectedMicDevice: AudioDevice?
    @Published private(set) var selectedMicrophoneUID: String?
    @Published private(set) var isMicrophoneSwitchPending = false
    @Published private(set) var microphoneSwitchMessage: String?
    private var microphoneSwitchGeneration: UInt64 = 0
    @Published var availableCaptureApplications: [CaptureApplication] = []
    @Published private(set) var lastWebinarPreview: URL?
    @Published private(set) var webinarSchedule: WebinarSchedule?
    @Published private(set) var webinarWindow: WebinarWindow?
    @Published private(set) var webinarIssue: String?
    private(set) var webinarPreview = false
    private var webinarTimer: Task<Void, Never>?
    private var webinarActivity: WebinarActivity?
    @Published var captureSelection = CaptureSelection()
    @Published var resolvedCaptureSelection: ResolvedCaptureSelection = .allSystemAudio
    @Published var systemAudioPermission: CapturePermissionState = .notDetermined
    @Published var microphonePermission: CapturePermissionState = .notDetermined
    @Published private(set) var captureConnectionState: CaptureConnectionState = .connected
    @Published private(set) var outputFolder: URL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first ?? URL(fileURLWithPath: "\(NSHomeDirectory())/Downloads")
    @Published private(set) var recordingDestinationState: RecordingDestinationState = .ready
    @Published private(set) var recordingPublicationPresentation = RecordingPublicationPresentation(stateText: "Up to date", pendingCount: 0, waitingCount: 0, needsAttentionCount: 0)
    @Published private(set) var recoveryCenterSnapshot = RecoveryCenterSnapshot(
        presentation: .init(
            stateText: "Up to date",
            pendingCount: 0,
            waitingCount: 0,
            needsAttentionCount: 0
        ),
        items: []
    )
    @Published private(set) var privacyModeEnabled: Bool
    @Published private(set) var recordingDataLifecyclePolicy: RecordingDataLifecyclePolicy
    @Published private(set) var retentionEnableConfirmationRequired = false
    @Published private(set) var retentionScanAggregate = RecordingRetentionAggregate()
    @Published private(set) var localRecorderControlEnabled: Bool
    @Published var statusMessage = "Ready"
    @Published private(set) var isImportingAudioForTranscription = false
    @Published private(set) var transcriptionRequestDraft: TranscriptionRequestDraft?
    @Published var lastHealthReport: RecordingHealthReport?
    @Published private(set) var lastRecordingSavedAsAudioFallback = false
    @Published var isRunningTestRecording = false
    @Published private(set) var inputMuteControlAvailable = false
    @Published private(set) var virtualMicInstallationState: VirtualMicInstallationState = .absent
    @Published private(set) var teamsAutoLiveTranscriptEnabled: Bool
    private var recognizedTeamsMeetingSubject: String?
    @Published private(set) var teamsPreRollEnabled: Bool
    private var openingWindow: TeamsWindowIdentity?
    @Published private(set) var teamsAutoMeetingEnabled: Bool
    @Published private(set) var teamsAutoMeetingState: TeamsAutoMeetingState
    @Published private(set) var teamsLocalMeetingDetectionState:
        TeamsLocalMeetingDetectionState = .waiting
    @Published private(set) var localMicMuted = false
    @Published private(set) var nativeInputMicMuted = false
    @Published private(set) var isScreenCaptureAllowedByStorage = true
    @Published private(set) var screenCaptureStorageRestrictionReason: String?
    @Published private(set) var storageWarningMessage: String?
    @Published private(set) var recordingPreflightState: RecordingPreflightState = .idle
    @Published private(set) var activeRecordingReadinessWarnings: [RecordingReadinessIssue] = []
    @Published private(set) var liveRecordingWarnings: [RecordingLiveHealthWarning] = []
    @Published var silenceReminderEnabled: Bool {
        didSet {
            guard oldValue != silenceReminderEnabled else { return }
            defaults.set(silenceReminderEnabled, forKey: "silenceReminderEnabled")
            resetSilenceMonitoring()
        }
    }
    @Published var silenceReminderMinutes: Int {
        didSet {
            guard oldValue != silenceReminderMinutes else { return }
            silenceReminderMinutes = silenceReminderMinutes == 10 ? 10 : 5
            defaults.set(silenceReminderMinutes, forKey: "silenceReminderMinutes")
            resetSilenceMonitoring()
        }
    }
    @Published var silenceAutoStopEnabled: Bool {
        didSet {
            guard oldValue != silenceAutoStopEnabled else { return }
            defaults.set(silenceAutoStopEnabled, forKey: "silenceAutoStopEnabled")
            resetSilenceMonitoring()
        }
    }
    @Published private(set) var silenceReminder: RecordingSilenceReminder?
    private var silenceMonitor = RecordingSilenceMonitor()
    var isSilenceReminderVisible: ((RecordingSilenceReminder) -> Bool)?

    @Published private(set) var isTeamsScreenCaptureRequested = false
    @Published private(set) var teamsManualWindowIdentity: TeamsWindowIdentity?
    @Published private(set) var teamsScreenCaptureCandidates: [TeamsWindowDescriptor] = []

    @Published private(set) var teamsPostMeetingEnabled: Bool
    @Published private(set) var codexPostCallSince: Double?
    @Published private(set) var autoDotSince: Double?
    var codexPostCallEnabled: Bool { codexPostCallSince != nil }
    @Published private(set) var postMeetingJobs: [TeamsPostMeetingJob] = []
    @Published var housekeepingInstructions: String {
        didSet { defaults.set(housekeepingInstructions, forKey: "teamsHousekeepingInstructions") }
    }
    @Published private(set) var autoTeamsNotesEnabled = false
    @Published var teamsNotesTemplate = TeamsNotesTemplate.internalMeeting {
        didSet { defaults.set(teamsNotesTemplate.rawValue, forKey: "teamsNotesTemplate") }
    }
    @Published private(set) var notesRunningID: UUID?
    private var notesTask: Task<Void, Never>?
    var notesGenerator: TeamsNotesGenerator = { source, language, template, privacy in
        var runner = try CodexCaptionReviewer.installed()
        runner.timeout = .seconds(120)
        return try await runner.meetingNotes(source, language: language, template: template, privacy: privacy)
    }
    let dsh: DSHDelivery
    private var handoffSince: Double? { [autoDotSince, dsh.state.since].compactMap { $0 }.min() }
    private let postMeetingQueue: TeamsPostMeetingQueue
    private var postMeetingRunning: TeamsPostMeetingJob?
    private var reportedProcessingFailures = Set<UUID>()
    private var postMeetingCommittedRevision: TranscriptDocumentRevision?
    private var postMeetingTask: Task<Void, Never>?
    private var receiptMonitor: Task<Void, Never>?
    private var confirmingPostMeeting: Set<UUID> = []

    let captions: MeetingCaptions
    let recorder: RecordingEngine
    let privacyModePolicy: PrivacyModePolicy
    let dotSharingFeature: DotSharingFeatureModel
    private let recordingDataLifecyclePolicyStore: RecordingDataLifecyclePolicyStore
    private let recordingRetentionAggregateStore: RecordingRetentionAggregateStore
    let localRecorderControlPolicy: LocalRecorderControlPolicy
    let transcriptReviewService: TranscriptReviewService
    let aiProviderSettingsModel: AIProviderSettingsModel
    private let recordingSessionCoordinator:
        RecordingSessionCoordinator
    let transcriptionFeature: TranscriptionFeatureModel
    let libraryFeature: LibraryFeatureModel
    /// Compatibility bridge until PR C: all mutable recording artifacts use
    /// the Library feature's one gate, including when that feature is injected.
    let transcriptMutationGate: RecordingSessionMutationGate
    /// PR B compatibility construction owner. AppModel retains precisely one
    /// feature boundary and deliberately mirrors none of its mutable state.
    let meetingIntelligenceFeature: MeetingIntelligenceFeatureModel
    private var prbFeatureBridge: PRBFeatureBridge?
    private let recordingSourceMetadataUpdater: RecordingSourceMetadataUpdater
    private let recordingDestinationStore: any RecordingDestinationStoring
    private let recordingPublicationCoordinator: any RecordingPublicationCoordinating
    private let pendingRecordingStore: RecordingPendingStore
    private(set) var recordingDestinationIdentity: RecordingDestinationIdentity?
    private var activeRecordingPublicationContext: ActiveRecordingPublicationContext?
    private var testRecordingAutoplayIntents: [UUID: TestRecordingAutoplayIntent] = [:]

    var isCaptureLifecycleWorking: Bool {
        recordingSessionCoordinator.isWorking
    }

    var isRecordingPreflightWorking: Bool {
        if case .checking = recordingPreflightState {
            return true
        }
        return recordingPreflightTask != nil
    }

    var pendingRecordingsFolderURL: URL {
        pendingRecordingStore.root
    }

    var recordingLifecycleOperation: CaptureLifecycleOperation? {
        recordingSessionCoordinator.activeOperation
    }

    private(set) var recordingOwnership: RecordingOwnership? {
        get { recordingSessionCoordinator.ownership }
        set { recordingSessionCoordinator.ownership = newValue }
    }

    var transcribingSessionID: RecordingSession.ID? {
        transcriptionFeature.presentation.transcribingSessionID
    }

    var transcriptionStatus: String {
        transcriptionFeature.presentation.transcriptionStatus
    }

    var lastTranscriptionSessionID: RecordingSession.ID? {
        transcriptionFeature.presentation.lastTranscriptionSessionID
    }

    var lastTranscriptionStatus: String {
        transcriptionFeature.presentation.lastTranscriptionStatus
    }

    var lastTranscriptionDidFail: Bool {
        transcriptionFeature.presentation.lastTranscriptionDidFail
    }

    var transcriptURLsBySessionID: [RecordingSession.ID: URL] {
        transcriptionFeature.presentation.transcriptURLsBySessionID
    }

    var transcriptLogURLsBySessionID: [RecordingSession.ID: URL] {
        transcriptionFeature.presentation.transcriptLogURLsBySessionID
    }

    var transcriptionStatesBySessionID:
        [RecordingSession.ID: TranscriptionState] {
        transcriptionFeature.presentation.transcriptionStatesBySessionID
    }

    var sessions: [RecordingSession] { libraryFeature.sessions }

    /// Test-only fixture bridge that preserves the same workspace/fence
    /// admission contract as production refreshes.
    func seedLibrarySessionsForTesting(_ sessions: [RecordingSession]) {
        libraryFeature.seedCanonicalSessionsForTesting(
            sessions,
            workspace: outputFolder,
            fence: workspacePublicationFence
        )
    }

    private lazy var hotKeyManager = GlobalHotKeyManager { [weak self] in
        self?.toggleRecorderMicMute(source: "Hotkey")
    }
    let playbackFeature: PlaybackFeatureModel
    private let appPaths: AppPaths
    private let capturePersistence: CaptureSelectionPersistence
    private let inputDevices: () -> [AudioDevice]
    private let defaultInputDeviceID: () -> AudioDeviceID?
    private let inputMuteController: InputMuteControlling
    private let microphoneMuteGate: MicrophoneMuteGate
    private let teamsAutoMeetingCoordinator: TeamsAutoMeetingCoordinator
    private let virtualMicStateProvider: () -> VirtualMicInstallationState
    private let permissionRequestHandler: (@MainActor (Bool, Bool) async -> Void)?
    private let volumeCapacityProvider: any VolumeCapacityProviding
    private let storagePolicy: RecordingStoragePolicy
    private let storageMonitorTick: @Sendable () async -> Void
    private let recordingHealthTick: @Sendable () async -> Void
    private let testRecordingDelay: @Sendable () async -> Void
    private let teamsScreenRefreshTick: @Sendable () async -> Void
    private let teamsScreenDisconnectCleanupScheduler: (
        @escaping @MainActor @Sendable () async -> Void
    ) -> Void
    private let defaults: UserDefaults
    private var cancellables: Set<AnyCancellable> = []
    private var teamsApplicationLifecycleCancellables:
        Set<AnyCancellable> = []
    private var captureLifecycleTask: Task<Void, Never>? {
        get { recordingSessionCoordinator.task }
        set { recordingSessionCoordinator.task = newValue }
    }
    private var pendingRecordingAttempt: RecordingStartAttempt? {
        get { recordingSessionCoordinator.pendingAttempt }
        set { recordingSessionCoordinator.pendingAttempt = newValue }
    }
    private var cancelledRecordingAttemptStops:
        [UUID: CaptureLifecycleToken] {
        get { recordingSessionCoordinator.cancelledAttemptStops }
        set {
            recordingSessionCoordinator.cancelledAttemptStops =
                newValue
        }
    }
    private var independentlyFinalizedRecordingAttempts: Set<UUID> {
        get {
            recordingSessionCoordinator
                .independentlyFinalizedAttempts
        }
        set {
            recordingSessionCoordinator
                .independentlyFinalizedAttempts = newValue
        }
    }
    private var automaticStopIntentToken: CaptureLifecycleToken? {
        get { recordingSessionCoordinator.automaticStopIntentToken }
        set {
            recordingSessionCoordinator.automaticStopIntentToken =
                newValue
        }
    }
    private var inputMuteHandlingInstalled = false
    private var storageMonitorTask: Task<Void, Never>?
    private var storageMonitorGeneration: UInt64 = 0
    private let recordingPreflightCoordinator = RecordingPreflightCoordinator()
    private var recordingPreflightTask: Task<Void, Never>?
    private var recordingPreflightGeneration: UInt64 = 0
    private var recordingHealthTask: Task<Void, Never>?
    private var recordingHealthGeneration: UInt64 = 0
    private var recordingLiveHealthTracker = RecordingLiveHealthTracker()
    private var testRecordingStopTask: Task<Void, Never>?
    private var teamsScreenRefreshTask: Task<Void, Never>?
    private var teamsScreenRefreshGeneration: UInt64 = 0
    // UI refreshes can overlap the timer within the same monitoring generation.
    private var teamsScanRevision: UInt64 = 0
    private var teamsScreenCaptureIntentGeneration: UInt64 = 0
    private var teamsLocalMeetingDetector = TeamsLocalMeetingDetector()
    private var workspacePublicationFence: WorkspacePublicationFence = .initial
    private var isShutDown = false

    private static let teamsAutoMeetingEnabledKey = "teamsAutoMeetingEnabled"

    init(
        defaults: UserDefaults = .standard,
        privacyModePolicy: PrivacyModePolicy? = nil,
        localRecorderControlPolicy: LocalRecorderControlPolicy? = nil,
        providerRepository: (any OpenAICompatibleProviderManaging)? = nil,
        appPaths: AppPaths = .forAppModel,
        recorder: RecordingEngine? = nil,
        recordingDestinationStore: (any RecordingDestinationStoring)? = nil,
        recordingPublicationCoordinator: (any RecordingPublicationCoordinating)? = nil,
        inputDevices: @escaping () -> [AudioDevice] = AudioDeviceManager.inputDevices,
        defaultInputDeviceID: @escaping () -> AudioDeviceID? = AudioDeviceManager.defaultInputDeviceID,
        performStartupWork: Bool = true,
        initialOutputFolder: URL? = nil,
        inputMuteControllerFactory: (
            (@escaping (Bool) -> Void) -> InputMuteControlling
        )? = nil,
        virtualMicStateProvider: @escaping () -> VirtualMicInstallationState = {
            VirtualMicInstallation.currentState()
        },
        recordingSessionLoader: @escaping @Sendable (URL) -> [RecordingSession] = {
            RecordingSessionStore.load(from: $0)
        },
        recordingSessionReloader: @escaping @Sendable (RecordingSession) -> RecordingSession = {
            RecordingSessionStore.session(for: $0.folderURL, recordingURL: $0.recordingURL)
        },
        recordingSearchDocumentLoader: @escaping @Sendable (
            RecordingSession
        ) -> RecordingLibrarySearchDocument = { session in
            RecordingLibrarySearchDocument.load(
                folderURL: session.folderURL,
                displayName: session.displayName,
                createdAt: session.createdAt,
                metadata: session.metadata
            )
        },
        recordingSessionRecovery: @escaping @Sendable (URL) -> Void = {
            IncompleteSessionRecovery().recover(in: $0)
        },
        recordingSessionTrashHandler: @escaping @Sendable (
            URL
        ) throws -> Bool = {
            try RecordingSessionStore.moveToTrash(folder: $0)
        },
        permissionRequestHandler: (@MainActor (Bool, Bool) async -> Void)? = nil,
        volumeCapacityProvider: any VolumeCapacityProviding = SelectedVolumeCapacityProvider(),
        storagePolicy: RecordingStoragePolicy = RecordingStoragePolicy(),
        storageMonitorTick: @escaping @Sendable () async -> Void = {
            try? await Task.sleep(for: .seconds(15))
        },
        recordingHealthTick: @escaping @Sendable () async -> Void = {
            try? await Task.sleep(for: .seconds(1))
        },
        testRecordingDelay: @escaping @Sendable () async -> Void = {
            try? await Task.sleep(for: .seconds(10))
        },
        teamsScreenRefreshTick: @escaping @Sendable () async -> Void = {
            try? await Task.sleep(for: .seconds(1))
        },
        teamsScreenDisconnectCleanupScheduler: @escaping (
            @escaping @MainActor @Sendable () async -> Void
        ) -> Void = { operation in
            Task { @MainActor in await operation() }
        },
        transcriptionAudioPreparer: any TranscriptionAudioPreparing = TranscriptionAudioPreparer(),
        transcriptionProcessLauncher: any TranscriptionProcessLaunching = FoundationTranscriptionProcessLauncher(),
        transcriptionScriptURL: URL? = nil,
        transcriptionService: (any TranscriptionServicing)? = nil,
        transcriptionArtifactPublisherFactory: @escaping TranscriptionArtifactPublisherFactory = {
            gate, policyProvider in
            TranscriptionArtifactPublisher(
                mutationGate: gate,
                lifecyclePolicyProvider: policyProvider
            )
        },
        transcriptionFeatureFactory: TranscriptionFeatureFactory? = nil,
        libraryFeature: LibraryFeatureModel? = nil,
        meetingIntelligenceFeature: MeetingIntelligenceFeatureModel? = nil,
        meetingIntelligenceFeatureFactory: MeetingIntelligenceFeatureFactory? = nil,
        playbackCoordinator: (any PlaybackCoordinating)? = nil,
        playbackFeature: PlaybackFeatureModel? = nil,
        featureBoundaries: PRBFeatureBoundaries? = nil,
        defaultFeatureBoundariesFactory: PRBFeatureBoundariesFactory? = nil,
        recordingSourceMetadataUpdater: @escaping RecordingSourceMetadataUpdater = {
            source, session, gate in
            try gate.withMutation(for: session.displayURL) {
                try RecordingPendingStore(root: session.displayURL.deletingLastPathComponent())
                    .updateRecordingSourceMetadata(source, in: session)
            }
        },
        teamsAutoMeetingCoordinator: TeamsAutoMeetingCoordinator? = nil,
        dotManualSharingClient: DotManualSharingClient? = nil
    ) {
        let activePrivacyModePolicy = privacyModePolicy
            ?? PrivacyModePolicy(defaults: defaults)
        self.privacyModePolicy = activePrivacyModePolicy
        dotSharingFeature = DotSharingFeatureModel(
            store: .init(root: appPaths.appSupportDirectory.appendingPathComponent("Your dot", isDirectory: true)),
            privacyPolicy: activePrivacyModePolicy,
            manualSharingClient: dotManualSharingClient,
            pluginHandoffAvailable: defaults.bool(forKey: "dotRetrievalConfigured"),
            astraOnly: defaults.bool(forKey: "dotAstraOnly")
        )
        privacyModeEnabled = activePrivacyModePolicy.isEnabled
        let activeLifecyclePolicyStore = RecordingDataLifecyclePolicyStore(defaults: defaults)
        recordingDataLifecyclePolicyStore = activeLifecyclePolicyStore
        let activeRetentionAggregateStore = RecordingRetentionAggregateStore(defaults: defaults)
        recordingRetentionAggregateStore = activeRetentionAggregateStore
        let activeLifecyclePolicy = activeLifecyclePolicyStore.load()
        let activeLifecyclePolicyProvider: @Sendable () -> RecordingDataLifecyclePolicy = {
            activeLifecyclePolicyStore.load()
        }
        recordingDataLifecyclePolicy = activeLifecyclePolicy
        retentionScanAggregate = activeRetentionAggregateStore.load()
        let activeLocalRecorderControlPolicy = localRecorderControlPolicy
            ?? LocalRecorderControlPolicy(defaults: defaults)
        self.localRecorderControlPolicy = activeLocalRecorderControlPolicy
        localRecorderControlEnabled = activeLocalRecorderControlPolicy.isEnabled
        let activeDestinationStore = recordingDestinationStore
            ?? RecordingDestinationStore(defaults: defaults)
        let destinationSelection: RecordingDestinationSelection
        if let initialOutputFolder {
            do {
                try activeDestinationStore.save(initialOutputFolder)
                destinationSelection = .init(
                    identity: activeDestinationStore.currentIdentity,
                    url: initialOutputFolder,
                    state: activeDestinationStore.currentIdentity == nil
                        ? .unavailable
                        : .ready
                )
            } catch {
                destinationSelection = .init(
                    identity: activeDestinationStore.currentIdentity,
                    url: initialOutputFolder,
                    state: .unavailable
                )
            }
        } else {
            let restored = activeDestinationStore.restore(
                defaultURL: appPaths.recordingsDirectory
            )
            if restored.identity != nil {
                destinationSelection = restored
            } else {
                do {
                    try activeDestinationStore.save(restored.url)
                    if let identity = activeDestinationStore.currentIdentity {
                        destinationSelection = .init(
                            identity: identity,
                            url: restored.url,
                            state: restored.state
                        )
                    } else {
                        destinationSelection = .init(
                            identity: nil,
                            url: restored.url,
                            state: .unavailable
                        )
                    }
                } catch {
                    destinationSelection = .init(
                        identity: nil,
                        url: restored.url,
                        state: .unavailable
                    )
                }
            }
        }
        outputFolder = destinationSelection.url
        recordingDestinationState = destinationSelection.state
        recordingDestinationIdentity = destinationSelection.identity
        let pendingStore = RecordingPendingStore(
            root: appPaths.pendingRecordingsDirectory,
            manifestURL: appPaths.recordingPublicationManifestURL
        )
        pendingRecordingStore = pendingStore
        self.recordingDestinationStore = activeDestinationStore
        self.recordingPublicationCoordinator = recordingPublicationCoordinator
            ?? RecordingPublicationCoordinator(
                manifestStore: RecordingPublicationManifestStore(
                    manifestURL: appPaths.recordingPublicationManifestURL
                ),
                destinationStore: activeDestinationStore,
                publisher: RecordingSessionPublisher(pendingStore: pendingStore),
                pendingStore: pendingStore
            )
        let activeRecorder = recorder ?? RecordingEngine()
        let autoCoordinator = teamsAutoMeetingCoordinator
            ?? TeamsAutoMeetingCoordinator()
        self.recorder = activeRecorder
        activeRecorder.protectTeamsAudio = defaults.object(forKey: "teamsAudioProtection") as? Bool ?? true
        recordingSessionCoordinator = RecordingSessionCoordinator()
        self.teamsAutoMeetingCoordinator = autoCoordinator
        self.inputDevices = inputDevices
        self.defaultInputDeviceID = defaultInputDeviceID
        self.defaults = defaults
        silenceReminderEnabled = defaults.bool(forKey: "silenceReminderEnabled")
        silenceReminderMinutes = defaults.integer(forKey: "silenceReminderMinutes") == 10 ? 10 : 5
        silenceAutoStopEnabled = defaults.bool(forKey: "silenceAutoStopEnabled")
        teamsPostMeetingEnabled = defaults.bool(forKey: "teamsPostMeetingEnabled")
        let codexSince = defaults.double(forKey: "teamsCodexPostCallSince")
        codexPostCallSince = defaults.bool(forKey: "teamsPostMeetingEnabled") && codexSince > 0 ? codexSince : nil
        let dotSince = defaults.double(forKey: "teamsAstraDotSince")
        autoDotSince = defaults.bool(forKey: "teamsPostMeetingEnabled") && codexSince > 0 && dotSince >= codexSince ? dotSince : nil
        autoTeamsNotesEnabled = defaults.bool(forKey: "teamsPostMeetingEnabled") && defaults.bool(forKey: "teamsAutoNotesEnabled")
        teamsNotesTemplate = defaults.string(forKey: "teamsNotesTemplate").flatMap(TeamsNotesTemplate.init(rawValue:)) ?? .internalMeeting
        housekeepingInstructions = defaults.string(forKey: "teamsHousekeepingInstructions")
            ?? "整理會議重點、已作決定、待辦事項、負責人、限期及未解決問題。未有提及的資料請留空。"
        dsh = DSHDelivery(file: appPaths.appSupportDirectory.appendingPathComponent("DSH/delivery.json"))
        postMeetingQueue = TeamsPostMeetingQueue(storeURL: appPaths.appSupportDirectory
            .appendingPathComponent("Teams Post Meeting/queue.json"))
        self.recordingSourceMetadataUpdater = recordingSourceMetadataUpdater
        let activeProviderRepository = providerRepository
            ?? OpenAICompatibleProviderRepository(
                profiles: OpenAICompatibleProviderProfileStore(defaults: defaults),
                secureStore: KeychainSecureValueStore()
            )
        let activeReviewService = TranscriptReviewService(
            repository: activeProviderRepository, privacy: activePrivacyModePolicy
        )
        transcriptReviewService = activeReviewService
        captions = MeetingCaptions(runtimeRoot: appPaths.appSupportDirectory.appendingPathComponent("Live Speech 1"), preferences: defaults, prepareReview: { source, language in
            if source == .codex {
                return try CodexCaptionReviewer.makeReviewer(privacy: activePrivacyModePolicy, language: language)
            }
            let snapshot = try activeReviewService.snapshot()
            return CaptionRevisionProvider().reviewer(snapshot: snapshot, privacy: activePrivacyModePolicy, language: language)
        })
        aiProviderSettingsModel = AIProviderSettingsModel(
            repository: activeProviderRepository,
            thirdPartyProcessingAdmission: activePrivacyModePolicy,
            loadImmediately: false
        )
        let hasIndividualFeatureInjection = transcriptionFeatureFactory != nil
            || libraryFeature != nil
            || meetingIntelligenceFeature != nil
            || meetingIntelligenceFeatureFactory != nil
            || playbackCoordinator != nil
            || playbackFeature != nil
        precondition(
            !hasIndividualFeatureInjection || (
                featureBoundaries == nil
                    && defaultFeatureBoundariesFactory == nil
            ),
            "Inject either PR B feature boundaries or individual feature seams, not both."
        )
        // The fallback is intentionally evaluated only when no aggregate was
        // supplied.  This makes aggregate injection a strict construction
        // boundary rather than a second set of parallel feature objects.
        let selectedFeatureBoundaries = featureBoundaries
            ?? defaultFeatureBoundariesFactory?(activePrivacyModePolicy)
        if let selectedFeatureBoundaries {
            precondition(
                selectedFeatureBoundaries.transcription
                    .thirdPartyProcessingAdmissionIdentity
                    == ObjectIdentifier(activePrivacyModePolicy)
                    && selectedFeatureBoundaries.meetingIntelligence
                        .thirdPartyProcessingAdmissionIdentity
                        == ObjectIdentifier(activePrivacyModePolicy)
                    && aiProviderSettingsModel.thirdPartyProcessingAdmissionIdentity
                        == ObjectIdentifier(activePrivacyModePolicy),
                "Injected feature boundaries must share AppModel's Privacy Mode policy."
            )
        }
        let transcriptMutationGate = selectedFeatureBoundaries?.library.mutationGate
            ?? libraryFeature?.mutationGate
            ?? RecordingSessionMutationGate()
        self.transcriptMutationGate = transcriptMutationGate
        if let selectedFeatureBoundaries {
            self.libraryFeature = selectedFeatureBoundaries.library
            self.transcriptionFeature = selectedFeatureBoundaries.transcription
            self.meetingIntelligenceFeature = selectedFeatureBoundaries.meetingIntelligence
            self.playbackFeature = selectedFeatureBoundaries.playback
        } else {
            let activeTranscriptionService: any TranscriptionServicing
            if let transcriptionService {
                activeTranscriptionService = transcriptionService
            } else if let transcriptionScriptURL {
                activeTranscriptionService = LegacyProcessTranscriptionService(
                    launcher: transcriptionProcessLauncher,
                    scriptURL: transcriptionScriptURL
                )
            } else {
                activeTranscriptionService = NativeOpenAICompatibleTranscriptionService(
                    publisher: transcriptionArtifactPublisherFactory(
                        transcriptMutationGate,
                        activeLifecyclePolicyProvider
                    )
                )
            }
            if let transcriptionFeatureFactory {
                self.transcriptionFeature = transcriptionFeatureFactory(
                    activeProviderRepository,
                    transcriptionAudioPreparer,
                    activeTranscriptionService,
                    transcriptMutationGate,
                    activePrivacyModePolicy
                )
            } else {
                self.transcriptionFeature = TranscriptionFeatureModel(
                    coordinator: TranscriptionJobCoordinator(
                        providerRepository: activeProviderRepository,
                        audioPreparer: transcriptionAudioPreparer,
                        service: activeTranscriptionService,
                        mutationGate: transcriptMutationGate,
                        failureDiagnosticPublisher: transcriptionArtifactPublisherFactory(
                            transcriptMutationGate,
                            activeLifecyclePolicyProvider
                        )
                    ),
                    thirdPartyProcessingAdmission: activePrivacyModePolicy
                )
            }
            precondition(
                meetingIntelligenceFeature == nil || meetingIntelligenceFeatureFactory == nil,
                "Inject either a meeting intelligence feature or feature factory, not both."
            )
            if let meetingIntelligenceFeature {
                self.meetingIntelligenceFeature = meetingIntelligenceFeature
            } else if let meetingIntelligenceFeatureFactory {
                self.meetingIntelligenceFeature = meetingIntelligenceFeatureFactory(
                    activeProviderRepository,
                    self.transcriptionFeature.publicationSourceID,
                    transcriptMutationGate,
                    activePrivacyModePolicy,
                    .init(load: activeLifecyclePolicyProvider)
                )
            } else {
                self.meetingIntelligenceFeature = MeetingIntelligenceFeatureModel(
                    coordinator: Self.makeMeetingIntelligenceCoordinator(
                        repository: activeProviderRepository,
                        expectedPublicationSourceID: self.transcriptionFeature.publicationSourceID,
                        mutationGate: transcriptMutationGate,
                        thirdPartyProcessingAdmission: activePrivacyModePolicy,
                        lifecyclePolicyProvider: activeLifecyclePolicyProvider
                    )
                )
            }
            self.libraryFeature = libraryFeature ?? LibraryFeatureModel(
                sessionLoader: recordingSessionLoader,
                sessionReloader: recordingSessionReloader,
                searchDocumentLoader: recordingSearchDocumentLoader,
                recovery: recordingSessionRecovery,
                trashHandler: recordingSessionTrashHandler,
                mutationGate: transcriptMutationGate
            )
            precondition(
                playbackCoordinator == nil || playbackFeature == nil,
                "Inject either a playback coordinator or playback feature, not both."
            )
            if let playbackFeature {
                self.playbackFeature = playbackFeature
            } else {
                self.playbackFeature = PlaybackFeatureModel(
                    coordinator: playbackCoordinator ?? PlaybackCoordinator()
                )
            }
        }
        self.appPaths = appPaths
        teamsAutoLiveTranscriptEnabled = defaults.bool(forKey: "teamsAutoLiveTranscriptEnabled")
        teamsPreRollEnabled = defaults.bool(forKey: "teamsPreRollEnabled")
        teamsAutoMeetingEnabled = defaults.bool(
            forKey: Self.teamsAutoMeetingEnabledKey
        )
        teamsAutoMeetingState = autoCoordinator.state
        self.virtualMicStateProvider = virtualMicStateProvider
        self.permissionRequestHandler = permissionRequestHandler
        self.volumeCapacityProvider = volumeCapacityProvider
        self.storagePolicy = storagePolicy
        self.storageMonitorTick = storageMonitorTick
        self.recordingHealthTick = recordingHealthTick
        self.testRecordingDelay = testRecordingDelay
        self.teamsScreenRefreshTick = teamsScreenRefreshTick
        self.teamsScreenDisconnectCleanupScheduler =
            teamsScreenDisconnectCleanupScheduler
        let microphoneMuteGate = MicrophoneMuteGate { [weak activeRecorder] muted in
            activeRecorder?.applyInputMuteToAudioPaths(muted)
        }
        self.microphoneMuteGate = microphoneMuteGate
        let applyMuteToAudioPaths: (Bool) -> Void = { muted in
            microphoneMuteGate.setNativeInputMuted(
                muted,
                ensureAudioGateIsApplied: true
            )
        }
        if let inputMuteControllerFactory {
            inputMuteController = inputMuteControllerFactory(applyMuteToAudioPaths)
        } else {
            inputMuteController = InputMuteController(
                applyMuteToAudioPaths: applyMuteToAudioPaths
            )
        }
        capturePersistence = CaptureSelectionPersistence(defaults: defaults)
        captureSelection = capturePersistence.loadSelection()
        selectedMicrophoneUID = capturePersistence.loadMicrophoneUID()
        dsh.resolve = { [weak self] item in
            guard let self, !self.isShutDown, self.teamsPostMeetingEnabled,
                  self.privacyModePolicy.admitThirdPartyProcessing() == .allowed,
                  let since = self.dsh.state.since, let codex = self.codexPostCallSince else { throw DSHFailure.authorization }
            return try self.postMeetingQueue.dshText(item, in: self.outputFolder, since: since, codex: codex)
        }
        activePrivacyModePolicy.$isEnabled
            .removeDuplicates()
            .sink { [weak self] enabled in
                guard let self else { return }
                if self.privacyModeEnabled != enabled {
                    self.privacyModeEnabled = enabled
                }
                self.captions.setPrivacyMode(enabled)
                self.dotSharingFeature.synchronizePrivacyMode(enabled: enabled)
                self.dsh.privacy(enabled)
                if !enabled && self.dsh.enabled { self.refreshPostMeetingJobs() }
                self.schedulePostMeetingWork()
                guard enabled else { return }
                if let id = self.notesRunningID { self.cancelTeamsNotes(id) }
                self.transcriptionFeature.cancelForPrivacyMode()
                self.meetingIntelligenceFeature.cancelThirdPartyProcessingForPrivacyMode()
                self.aiProviderSettingsModel.cancelForPrivacyMode()
            }
            .store(in: &cancellables)
        self.playbackFeature.onStatusMessage = { [weak self] message in
            self?.statusMessage = message
        }
        self.recorder.$screenThumbnail.dropFirst()
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        self.recorder.$isStopping.dropFirst()
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        recordingSessionCoordinator.objectWillChange
            .sink { [weak self] in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)
        self.transcriptionFeature.onManualAstraCommit = { [weak self] session, revision, sha in
            guard let self, self.handoffSince != nil else { return }
            guard let sha else {
                self.statusMessage = "Audio verification failed. Automatic sharing was stopped."
                self.reportProcessingFailure(self.postMeetingJobs.first { $0.folderURL.path == session.folderURL.path }?.id ?? UUID())
                return
            }
            self.manualAstraCommitted(session: session, revision: revision, mediaSHA: sha)
        }
        self.transcriptionFeature.onStatusMessage = { [weak self] message in
            self?.statusMessage = message
            if let self, self.lastTranscriptionDidFail, let failed = self.lastTranscriptionSessionID,
               let job = self.postMeetingJobs.first(where: { $0.folderURL == failed && $0.dotRequestID == nil }) {
                self.reportProcessingFailure(job.id)
            }
            self?.schedulePostMeetingWork()
        }
        let retainedFeatureBoundaries = PRBFeatureBoundaries(
            library: self.libraryFeature,
            transcription: self.transcriptionFeature,
            meetingIntelligence: self.meetingIntelligenceFeature,
            playback: self.playbackFeature
        )
        precondition(
            retainedFeatureBoundaries.isCompatible(
                with: activeProviderRepository.compositionIdentity,
                thirdPartyProcessingAdmissionIdentity:
                    ObjectIdentifier(activePrivacyModePolicy)
            ) && aiProviderSettingsModel.providerRepositoryIdentity
                == activeProviderRepository.compositionIdentity
                && aiProviderSettingsModel.thirdPartyProcessingAdmissionIdentity
                    == ObjectIdentifier(activePrivacyModePolicy),
            "PR B boundaries and Provider Settings must share one provider repository, one mutation gate, one Privacy Mode policy, and compatible ASR/meeting-intelligence publication sources."
        )
        let bridge = PRBFeatureBridge(
            boundaries: retainedFeatureBoundaries,
            providerSettings: aiProviderSettingsModel,
            currentWorkspace: { [weak self] in
                guard let self, !self.isShutDown else { return nil }
                return .init(
                    folder: RecordingLibraryURLIdentity.normalized(
                        self.outputFolder
                    ),
                    fence: self.workspacePublicationFence
                )
            },
            requestTranscriptionOptions: { [weak self] session in
                self?.requestImportedTranscriptionOptions(
                    sessionID: session.id
                )
            },
            reportStatus: { [weak self] message in
                self?.statusMessage = message
            }
        )
        prbFeatureBridge = bridge
        bridge.start()
        self.recordingPublicationPresentation = self.recordingPublicationCoordinator.presentation
        self.recoveryCenterSnapshot = self.recordingPublicationCoordinator.recoveryCenterSnapshot
        self.recordingPublicationCoordinator.onPresentationChange = { [weak self] presentation in
            self?.recordingPublicationPresentation = presentation
            self?.projectRecordingPublicationStatus(presentation)
        }
        self.recordingPublicationCoordinator.onRecoveryCenterSnapshotChange = { [weak self] snapshot in
            guard let self else { return }
            self.recoveryCenterSnapshot = snapshot
            for item in snapshot.items where item.source.isPostMeetingSource && item.state == .needsAttention {
                self.reportProcessingFailure(item.id)
            }
        }
        self.recordingPublicationCoordinator.onCompleted = { [weak self] completion in
            try self?.acceptRecordingPublicationCompletion(completion)
        }
        activeRecorder.onUnexpectedStopRequested = { [weak self] event in
            let reason: RecordingStopReason = event == .streamStoppedByUser ? .requested : .captureEnded
            self?.stopCaptureLifecycle(playAfterStop: false, reason: reason)
        }
        autoCoordinator.onStateChange = { [weak self] state in
            self?.teamsAutoMeetingState = state
            switch state {
            case .startCountdown, .starting: break
            default: self?.clearTeamsOpeningAudio()
            }
        }
        autoCoordinator.onCommand = { [weak self] command in
            guard let self else { return }
            switch command {
            case .startRecording:
                self.beginAutomaticRecordingPreflight()
            case .cancelAutomaticStart:
                self.cancelPendingAutomaticRecordingStart()
            case .stopRecording:
                guard self.recordingOwnership == .teamsAutomatic else {
                    return
                }
                self.stopCaptureLifecycle(
                    playAfterStop: false,
                    reason: .meetingEnded
                )
            case .transferRecordingToManual:
                if self.recordingOwnership == .teamsAutomatic {
                    self.recordingOwnership = .manual
                }
            }
        }
        autoCoordinator.setEnabled(teamsAutoMeetingEnabled)
        observeRecorderConnection()
        observeRecorderRecordingState()
        refreshDevices()
        guard performStartupWork else { return }
        refreshPostMeetingJobs()
        schedulePostMeetingWork()
        dotSharingFeature.start()
        monitorDotFailures()
        installTeamsApplicationLifecycleMonitoring()
        do {
            try LegacyTeamsIntegrationCleaner(
                secureStore: KeychainSecureValueStore(),
                defaults: defaults
            ).clean()
        } catch {
            statusMessage = "Retired Teams integration cleanup will retry next launch"
        }
        installInputMuteHandling()
        hotKeyManager.register()
        refreshPermissionPreflight()
        refreshCaptureApplications()
        refreshSessions()
        self.recordingPublicationCoordinator.resume()
        aiProviderSettingsModel.performStartupMigration(
            settingsURL: appPaths.omlxSettingsURL
        )
    }

    func setPrivacyModeEnabled(_ enabled: Bool) {
        privacyModePolicy.setEnabled(enabled)
    }

    func setOwnerOnlyForNewLocalArtifacts(_ enabled: Bool) {
        guard recordingDataLifecyclePolicy.ownerOnlyForNewLocalArtifacts != enabled else {
            return
        }
        var candidate = recordingDataLifecyclePolicy
        candidate.ownerOnlyForNewLocalArtifacts = enabled
        guard (try? recordingDataLifecyclePolicyStore.save(candidate)) != nil else {
            return
        }
        recordingDataLifecyclePolicy = candidate
    }

    func setRedactGeneratedDiagnostics(_ enabled: Bool) {
        guard recordingDataLifecyclePolicy.redactGeneratedDiagnostics != enabled else {
            return
        }
        var candidate = recordingDataLifecyclePolicy
        candidate.redactGeneratedDiagnostics = enabled
        guard (try? recordingDataLifecyclePolicyStore.save(candidate)) != nil else {
            return
        }
        recordingDataLifecyclePolicy = candidate
    }

    func requestRetentionEnableConfirmation() {
        guard case .disabled = recordingDataLifecyclePolicy.retention else { return }
        retentionEnableConfirmationRequired = true
    }

    func cancelRetentionEnableConfirmation() {
        retentionEnableConfirmationRequired = false
    }

    func confirmRetentionEnabled() {
        guard retentionEnableConfirmationRequired else { return }
        retentionEnableConfirmationRequired = false
        setRetentionEnabled(true)
    }

    func setRetentionEnabled(_ enabled: Bool) {
        let retention: RetentionPolicy = enabled
            ? .enabled(
                eligibleClasses: Self.supportedRetentionClasses,
                olderThanDays: 30
            )
            : .disabled
        guard recordingDataLifecyclePolicy.retention != retention else { return }
        var candidate = recordingDataLifecyclePolicy
        candidate.retention = retention
        guard (try? recordingDataLifecyclePolicyStore.save(candidate)) != nil else { return }
        recordingDataLifecyclePolicy = candidate
        guard enabled else {
            retentionScanAggregate = .init()
            recordingRetentionAggregateStore.save(retentionScanAggregate)
            return
        }
        let scanner = RecordingRetentionScanner()
        let result = scanner.scan(
            policy: candidate,
            publicationSnapshot: .init(),
            pendingStore: pendingRecordingStore,
            now: Date()
        )
        var aggregate = result.aggregate
        for item in result.candidates {
            switch scanner.delete(item, policy: candidate, now: Date()) {
            case .deleted: aggregate.deleted += 1
            case .rejected: aggregate.errors += 1
            }
        }
        retentionScanAggregate = aggregate
        recordingRetentionAggregateStore.save(aggregate)
    }

    func setRetentionEligibleClass(_ artifactClass: RetainableArtifactClass, enabled: Bool) {
        guard Self.supportedRetentionClasses.contains(artifactClass),
              case let .enabled(existing, olderThanDays) = recordingDataLifecyclePolicy.retention else {
            return
        }
        var classes = existing
        if enabled {
            classes.insert(artifactClass)
        } else {
            classes.remove(artifactClass)
        }
        let retention: RetentionPolicy = classes.isEmpty
            ? .disabled
            : .enabled(eligibleClasses: classes, olderThanDays: olderThanDays)
        guard retention != recordingDataLifecyclePolicy.retention else { return }
        var candidate = recordingDataLifecyclePolicy
        candidate.retention = retention
        guard (try? recordingDataLifecyclePolicyStore.save(candidate)) != nil else { return }
        recordingDataLifecyclePolicy = candidate
    }

    func setLocalRecorderControlEnabled(_ enabled: Bool) {
        guard localRecorderControlEnabled != enabled else { return }
        localRecorderControlEnabled = enabled
        localRecorderControlPolicy.setEnabled(enabled)
    }

    deinit {
        storageMonitorTask?.cancel()
        recordingPreflightTask?.cancel()
        recordingHealthTask?.cancel()
        testRecordingStopTask?.cancel()
        teamsScreenRefreshTask?.cancel()
        inputMuteController.uninstall()
    }

    private static func makeMeetingIntelligenceCoordinator(
        repository: any OpenAICompatibleProviderManaging,
        expectedPublicationSourceID: UUID,
        mutationGate: RecordingSessionMutationGate,
        thirdPartyProcessingAdmission: any ThirdPartyProcessingAdmitting,
        lifecyclePolicyProvider: @escaping @Sendable () -> RecordingDataLifecyclePolicy
    ) -> MeetingIntelligenceJobCoordinator {
        let client = OpenAICompatibleMeetingIntelligenceClient()
        let transcriptReader = SecureTranscriptDocumentReader()
        let artifactStore = MeetingIntelligenceArtifactStore(
            mutationGate: mutationGate
        )
        let publisher = MeetingIntelligencePublisher(
            mutationGate: mutationGate,
            transcriptReader: transcriptReader,
            artifactStore: artifactStore
        )
        let artifactEditor = MeetingIntelligenceArtifactEditor(
            mutationGate: mutationGate,
            transcriptReader: transcriptReader,
            artifactStore: artifactStore
        )
        return MeetingIntelligenceJobCoordinator(
            providerRepository: repository,
            expectedPublicationSourceID: expectedPublicationSourceID,
            mutationGate: mutationGate,
            transcriptReader: transcriptReader,
            availabilityChecker:
                OpenAICompatibleMeetingIntelligenceAvailabilityChecker(
                    client: OpenAICompatibleProviderClient()
                ),
            generator: MeetingIntelligencePipeline(client: client),
            publisher: publisher,
            artifactStore: artifactStore,
            stateStore: MeetingIntelligenceStateStore(
                mutationGate: mutationGate,
                lifecyclePolicyProvider: lifecyclePolicyProvider
            ),
            artifactEditor: artifactEditor,
            titleApplier: MeetingIntelligenceSuggestedTitleApplier(
                mutationGate: mutationGate,
                transcriptReader: transcriptReader
            ),
            thirdPartyProcessingAdmission: thirdPartyProcessingAdmission,
            lifecyclePolicyProvider: lifecyclePolicyProvider
        )
    }

    func meetingIntelligencePresentation(
        for session: RecordingSession
    ) -> MeetingIntelligencePresentation {
        meetingIntelligenceFeature.presentation(for: session)
    }

    func checkMeetingIntelligenceAvailability(for session: RecordingSession) {
        meetingIntelligenceFeature.checkAvailability(
            for: session,
            workspaceFence: workspacePublicationFence
        )
    }

    func generateMeetingIntelligence(for session: RecordingSession) {
        meetingIntelligenceFeature.generate(
            for: session,
            workspaceFence: workspacePublicationFence
        )
    }

    func regenerateMeetingIntelligence(for session: RecordingSession) {
        meetingIntelligenceFeature.regenerate(
            for: session,
            workspaceFence: workspacePublicationFence
        )
    }

    func retryMeetingIntelligenceGeneration(for session: RecordingSession) {
        meetingIntelligenceFeature.retryGeneration(
            for: session,
            workspaceFence: workspacePublicationFence
        )
    }

    @discardableResult
    func saveMeetingIntelligenceEdit(
        for session: RecordingSession,
        capturedArtifact: MeetingIntelligenceArtifact,
        capturedTranscriptRevision: TranscriptDocumentRevision,
        summary: String,
        suggestedTitle: String
    ) async -> MeetingIntelligenceEditSaveOutcome {
        let fence = workspacePublicationFence
        let outcome = await meetingIntelligenceFeature.saveEdit(
            for: session,
            capturedArtifact: capturedArtifact,
            summary: summary,
            suggestedTitle: suggestedTitle,
            capturedTranscriptRevision: capturedTranscriptRevision,
            workspaceFence: fence
        )
        if case .conflict = outcome {
            let currentSessions = libraryFeature.sessions.filter {
                $0.id == session.id
            }
            meetingIntelligenceFeature.reload(sessions: currentSessions)
        }
        return outcome
    }

    func cancelMeetingIntelligence(for session: RecordingSession) {
        meetingIntelligenceFeature.cancel(sessionID: session.id)
    }

    func applyMeetingIntelligenceSuggestedTitle(for session: RecordingSession) {
        meetingIntelligenceFeature.applySuggestedTitle(
            for: session,
            workspaceFence: workspacePublicationFence
        )
    }

    func shutdown() {
        cancelWebinarSchedule()
        clearTeamsOpeningAudio()
        guard !isShutDown else { return }
        isShutDown = true
        dsh.stop()
        postMeetingTask?.cancel()
        receiptMonitor?.cancel()
        if let id = notesRunningID { cancelTeamsNotes(id) }
        if !recorder.isRecording && !recorder.isStopping { captureLifecycleTask?.cancel() }
        testRecordingStopTask?.cancel()
        invalidateStorageMonitoring()
        if inputMuteHandlingInstalled {
            inputMuteController.uninstall()
            inputMuteHandlingInstalled = false
        }
        hotKeyManager.unregister()
        captions.shutdown()
        invalidateRecordingPreflight()
        stopRecordingHealthMonitoring()
        activeRecordingReadinessWarnings = []
        invalidateTeamsScreenRefresh()
        teamsApplicationLifecycleCancellables.removeAll()
        recordingPublicationCoordinator.shutdown()
        prbFeatureBridge?.shutdown()
        playbackFeature.shutdown()
        transcriptionFeature.shutdown()
        meetingIntelligenceFeature.shutdown()
        libraryFeature.shutdown()
    }

    func refreshDevices() {
        let previousSelectedMicrophoneUID = selectedMicDevice?.uid
        devices = inputDevices()
        virtualMicInstallationState = virtualMicStateProvider()
        if let selectedMicrophoneUID {
            selectedMicDevice = devices.first { $0.uid == selectedMicrophoneUID }
        } else if selectedMicDevice == nil {
            let defaultID = defaultInputDeviceID()
            selectedMicDevice = devices.first { $0.id == defaultID }
        }
        if previousSelectedMicrophoneUID != selectedMicDevice?.uid {
            clearTeamsOpeningAudio()
            invalidateRecordingPreflight()
        }
    }

    func refreshAllCaptureState() {
        refreshDevices()
        refreshPermissionPreflight()
        refreshCaptureApplications()
    }

    func refreshCaptureApplications() {
        beginCaptureLifecycle(.refresh) { [self] token in
            guard systemAudioPermission == .granted else { return }
            do {
                let applications = try await recorder.refreshCaptureApplications()
                guard recordingSessionCoordinator.accepts(token) else { return }
                let previousTeamsProcessID = teamsDetectionApplication?.processID
                let previousResolvedSelection = resolvedCaptureSelection
                availableCaptureApplications = applications
                resolvedCaptureSelection = CaptureConnectionProjection.resolveAfterRefresh(
                    selection: captureSelection,
                    applications: applications,
                    connectionState: captureConnectionState
                )
                if previousResolvedSelection != resolvedCaptureSelection {
                    invalidateRecordingPreflight()
                }
                if previousTeamsProcessID != teamsDetectionApplication?.processID {
                    handleTeamsScreenSourceChange()
                }
                if !recorder.isRecording {
                    await startMonitoringIfReady()
                }
            } catch {
                guard recordingSessionCoordinator.accepts(token) else { return }
                statusMessage = error.localizedDescription
            }
        }
    }

    func selectCaptureMode(_ mode: CaptureMode) {
        guard sourceControlsEnabled else { return }
        invalidateRecordingPreflight()
        captureSelection.mode = mode
        captureConnectionState = .connected
        resolvedCaptureSelection = CaptureSelectionResolver.resolve(
            selection: captureSelection,
            availableApplications: availableCaptureApplications
        )
        persistCaptureSelection()
        handleTeamsScreenSourceChange()
        refreshCaptureApplications()
    }

    func selectCaptureApplication(bundleIdentifier: String) {
        guard sourceControlsEnabled else { return }
        invalidateRecordingPreflight()
        captureSelection.selectedBundleIdentifier = bundleIdentifier
        captureConnectionState = .connected
        resolvedCaptureSelection = CaptureSelectionResolver.resolve(
            selection: captureSelection,
            availableApplications: availableCaptureApplications,
            reconnect: true
        )
        persistCaptureSelection()
        handleTeamsScreenSourceChange()
        refreshCaptureApplications()
    }

    func selectMicrophone(_ device: AudioDevice?) {
        if recorder.isRecording {
            guard recorder.supportsLiveMicrophoneSwitch,
                  !isCaptureLifecycleWorking, device != nil else {
                return
            }
            if let device,
               !devices.contains(where: { $0.uid == device.uid }) {
                statusMessage = "Selected microphone is unavailable"
                return
            }
            microphoneSwitchGeneration &+= 1
            let generation = microphoneSwitchGeneration
            isMicrophoneSwitchPending = true
            microphoneSwitchMessage = nil
            Task { @MainActor [weak self] in
                guard let self else { return }
                let outcome = await recorder.switchMicrophone(to: device?.uid)
                guard generation == self.microphoneSwitchGeneration else { return }
                self.isMicrophoneSwitchPending = false
                switch outcome {
                case .switched(_, let currentUID), .unchanged(let currentUID):
                    guard currentUID == device?.uid else {
                        self.microphoneSwitchMessage = "Microphone switch could not be confirmed. Check the input meter."
                        return
                    }
                    self.selectedMicDevice = device
                    self.selectedMicrophoneUID = currentUID
                    self.capturePersistence.saveMicrophoneUID(currentUID)
                    self.microphoneSwitchMessage = "Microphone changed. Check the input meter before continuing."
                case .configurationUncertain:
                    self.selectedMicDevice = nil
                    self.selectedMicrophoneUID = nil
                    self.microphoneSwitchMessage = "Microphone could not be restored. Select an input again and check the meter; the recording is still running."
                case .failed:
                    self.adoptConfirmedMicrophoneAfterFailedSwitch()
                    self.microphoneSwitchMessage = "Microphone switch failed. Check the previous input's meter."
                    self.statusMessage = "Microphone switch failed"
                case .unavailable:
                    self.adoptConfirmedMicrophoneAfterFailedSwitch()
                    self.microphoneSwitchMessage = "Selected microphone is unavailable or sent no audio. Check the previous input's meter."
                    self.statusMessage = "Selected microphone is unavailable"
                case .superseded:
                    break
                }
            }
            return
        }
        guard sourceControlsEnabled else { return }
        microphoneSwitchMessage = nil
        invalidateRecordingPreflight()
        clearTeamsOpeningAudio()
        selectedMicDevice = device
        selectedMicrophoneUID = device?.uid
        capturePersistence.saveMicrophoneUID(selectedMicrophoneUID)
        refreshCaptureApplications()
    }

    private func adoptConfirmedMicrophoneAfterFailedSwitch() {
        let uid = recorder.continuitySnapshot.microphoneUID
        guard let uid, let device = devices.first(where: { $0.uid == uid }) else { return }
        selectedMicDevice = device
        selectedMicrophoneUID = uid
        capturePersistence.saveMicrophoneUID(uid)
    }

    var sourceControlsEnabled: Bool {
        !recorder.isRecording && !isCaptureLifecycleWorking
    }

    var terminationState: RecorderTerminationState {
        RecorderTerminationState.make(
            isRecording: recorder.isRecording,
            isFinalizing: isFinalizingRecording,
            isStarting: recordingLifecycleOperation == .start || recordingLifecycleOperation == .test
        )
    }

    var microphoneSelectionEnabled: Bool {
        guard webinarWindow == nil else { return false }
        if recorder.isRecording {
            return recorder.supportsLiveMicrophoneSwitch && !isMicrophoneSwitchPending && !isCaptureLifecycleWorking && !recorder.isStopping
        }
        return sourceControlsEnabled
    }

    var captureReadiness: CaptureReadiness {
        CaptureReadiness.evaluate(
            permission: systemAudioPermission,
            selection: captureSelection,
            resolvedSelection: resolvedCaptureSelection,
            microphonePermissionGranted: microphonePermission == .granted
        )
    }

    var canReconnect: Bool {
        webinarWindow == nil && CaptureConnectionProjection.canReconnect(
            systemPermission: systemAudioPermission,
            selection: captureSelection,
            connectionState: captureConnectionState,
            connectionSnapshot: recorder.captureConnectionSnapshot,
            isLifecycleWorking: isCaptureLifecycleWorking
        )
    }

    var showsReconnect: Bool {
        webinarWindow == nil && CaptureConnectionProjection.canReconnect(
            systemPermission: systemAudioPermission,
            selection: captureSelection,
            connectionState: captureConnectionState,
            connectionSnapshot: recorder.captureConnectionSnapshot,
            isLifecycleWorking: false
        )
    }

    var systemAudioSubtitle: String {
        if let webinarWindow { return webinarWindow.name }
        return switch resolvedCaptureSelection {
        case .allSystemAudio: "All System Audio"
        case .application(let app): app.name
        case .disconnected(let bundleID): bundleID.isEmpty ? "Selected App" : bundleID
        }
    }

    var showsTeamsScreenCaptureControls: Bool {
        selectedTeamsApplication != nil
    }

    var isFinalizingRecording: Bool {
        recorder.isStopping || recordingSessionCoordinator.activeOperation == .stop
    }

    var isTeamsScreenCaptureToggleDisabled: Bool {
        guard recorder.isRecording,
              !isCaptureLifecycleWorking else { return true }
        if isTeamsScreenCaptureRequested {
            return false
        }
        guard isScreenCaptureAllowedByStorage else { return true }
        switch recorder.meetingScreenCaptureState {
        case .unavailable, .failed: return true
        default: return false
        }
    }

    var teamsScreenThumbnail: CGImage? { recorder.screenThumbnail }

    var teamsScreenStatusText: String {
        if !isScreenCaptureAllowedByStorage { return TeamsScreenStatusText.unavailable }
        if recorder.isRecording, !isTeamsScreenCaptureRequested {
            return TeamsScreenStatusText.off
        }
        switch recorder.meetingScreenCaptureState {
        case .unavailable, .failed: return TeamsScreenStatusText.unavailable
        case .off: return TeamsScreenStatusText.off
        case .ready: return TeamsScreenStatusText.ready
        case .capturing: return TeamsScreenStatusText.capturing
        case .awaitingFrames: return TeamsScreenStatusText.awaitingFrames
        case .frameUnavailable: return TeamsScreenStatusText.framesUnavailable
        case .targetLost: return TeamsScreenStatusText.reconnecting
        case .waiting:
            return recorder.isRecording && !isTeamsScreenCaptureRequested
                ? TeamsScreenStatusText.off : TeamsScreenStatusText.waiting
        }
    }

    func setTeamsScreenCaptureRequested(_ requested: Bool) async {
        teamsScreenCaptureIntentGeneration &+= 1
        let intentGeneration = teamsScreenCaptureIntentGeneration
        guard recorder.isRecording else { return }
        if !requested {
            guard recordingSessionCoordinator.activeOperation != .stop else { return }
            isTeamsScreenCaptureRequested = false
            await recorder.setScreenCaptureRequested(false)
            guard intentGeneration == teamsScreenCaptureIntentGeneration else {
                return
            }
            restartTeamsScreenRefreshIfNeeded()
            return
        }

        guard !isCaptureLifecycleWorking,
              isScreenCaptureAllowedByStorage,
              let selectedTeamsApplication,
              isTeamsScreenCaptureActionAvailable else { return }
        let selectedProcessID = selectedTeamsApplication.processID
        isTeamsScreenCaptureRequested = true
        await refreshTeamsScreenCaptureNow()
        guard acceptsTeamsScreenCaptureOnIntent(
            generation: intentGeneration,
            selectedProcessID: selectedProcessID
        ) else { return }
        await recorder.setScreenCaptureRequested(true)
        guard acceptsTeamsScreenCaptureOnIntent(
            generation: intentGeneration,
            selectedProcessID: selectedProcessID
        ) else { return }
        restartTeamsScreenRefreshIfNeeded()
    }

    private var isTeamsScreenCaptureActionAvailable: Bool {
        switch recorder.meetingScreenCaptureState {
        case .unavailable, .failed:
            return false
        default:
            return true
        }
    }

    private func acceptsTeamsScreenCaptureOnIntent(
        generation: UInt64,
        selectedProcessID: pid_t
    ) -> Bool {
        generation == teamsScreenCaptureIntentGeneration
            && isTeamsScreenCaptureRequested
            && recorder.isRecording
            && !isCaptureLifecycleWorking
            && isScreenCaptureAllowedByStorage
            && selectedTeamsApplication?.processID == selectedProcessID
            && isTeamsScreenCaptureActionAvailable
    }

    private func invalidateTeamsScreenCaptureIntent() {
        teamsScreenCaptureIntentGeneration &+= 1
    }

    func selectTeamsScreenCaptureWindow(_ identity: TeamsWindowIdentity?) async {
        guard let app = selectedTeamsApplication,
              identity == nil || identity?.processID == app.processID else { return }
        teamsManualWindowIdentity = identity
        await refreshTeamsScreenCaptureNow()
    }

    func refreshTeamsScreenCaptureNow() async {
        teamsScanRevision &+= 1
        let scan = teamsScanRevision
        guard let detectionApp = teamsDetectionApplication else {
            clearTeamsOpeningAudio()
            return
        }
        let outcome = await recorder.refreshTeamsWindows(
            selectedTeamsProcessID: detectionApp.processID,
            mode: .localDetection,
            includeAudioActivity: teamsAutoMeetingEnabled,
            manualOverride: teamsManualWindowIdentity
        )
        guard scan == teamsScanRevision else { return }
        if teamsAutoMeetingEnabled {
            let suppressed = teamsAutoMeetingState == .suppressedUntilMeetingEnd && !recorder.isRecording
            let update = teamsLocalMeetingDetector.observeScan(outcome, isRecording: recorder.isRecording,
                                                               isSuppressed: suppressed)
            // A Teams window title belongs to a meeting only after local confirmation.
            if case .detected(.high) = update.state,
               case let .resolved(.ready(match), _, audio) = outcome,
               audio == .duplex || TeamsMeetingWindowResolver.hasExplicitCallTitle(match.window.title) {
                recognizedTeamsMeetingSubject = TeamsMeetingWindowResolver.meetingSubject(match.window.title)
            } else {
                recognizedTeamsMeetingSubject = nil
            }
            if suppressed, update.meetingTransition == false {
                // The previous meeting's window (including a manual selection) may still exist offscreen.
                teamsManualWindowIdentity = nil
                recorder.resetTeamsWindowResolution()
            }
            applyLocalMeetingUpdate(update)
            await updateTeamsOpeningAudio(outcome, detection: update.state, scan: scan)
        }
        guard scan == teamsScanRevision else { return }
        reconcileTeamsManualWindowIdentity()
        refreshTeamsScreenCandidateProjection()
    }

    private func applyLocalMeetingUpdate(_ update: TeamsLocalMeetingUpdate) {
        teamsLocalMeetingDetectionState = update.state
        guard let transition = update.meetingTransition else { return }
        if transition {
            teamsAutoMeetingCoordinator.handleMeetingState(isInMeeting: true)
            suppressAutomationForActiveManualRecording()
        } else {
            teamsAutoMeetingCoordinator.handleConfirmedMeetingEnd()
        }
    }

    private func reconcileTeamsManualWindowIdentity() {
        guard teamsManualWindowIdentity != nil,
              let resolvedIdentity = recorder.resolvedTeamsManualWindowIdentity else { return }
        teamsManualWindowIdentity = resolvedIdentity
    }

    private var selectedTeamsApplication: CaptureApplication? {
        guard webinarWindow == nil else { return nil }
        guard case let .application(application) = resolvedCaptureSelection,
              application.bundleIdentifier == "com.microsoft.teams2" else { return nil }
        return application
    }

    private var allowsTeamsAutomaticCapture: Bool {
        guard webinarWindow == nil else { return false }
        switch resolvedCaptureSelection {
        case .allSystemAudio: return captureSelection.mode == .allSystemAudio
        case .application(let app): return app.bundleIdentifier == "com.microsoft.teams2"
        case .disconnected: return false
        }
    }

    private static let teamsSourceUnavailableMessage = "Select Microsoft Teams or All System Audio to record a Teams meeting."

    private var teamsDetectionApplication: CaptureApplication? {
        guard webinarWindow == nil else { return nil }
        switch resolvedCaptureSelection {
        case .application: return selectedTeamsApplication
        case .allSystemAudio:
            return availableCaptureApplications.first { $0.bundleIdentifier == "com.microsoft.teams2" }
        case .disconnected: return nil
        }
    }

    private func handleTeamsScreenSourceChange() {
        recognizedTeamsMeetingSubject = nil
        clearTeamsOpeningAudio()
        invalidateTeamsScreenRefresh()
        invalidateTeamsScreenCaptureIntent()
        isTeamsScreenCaptureRequested = false
        teamsLocalMeetingDetectionState = teamsLocalMeetingDetector.reset().state
        teamsManualWindowIdentity = nil
        teamsScreenCaptureCandidates = []
        recorder.resetTeamsWindowResolution()
        guard teamsDetectionApplication != nil else {
            teamsAutoMeetingCoordinator.handleMeetingState(isInMeeting: false)
            return
        }
        restartTeamsScreenRefreshIfNeeded()
        Task { @MainActor [weak self] in
            await self?.refreshTeamsScreenCaptureNow()
        }
    }

    private func refreshTeamsScreenCandidateProjection() {
        guard let application = selectedTeamsApplication else {
            teamsScreenCaptureCandidates = []
            return
        }
        teamsScreenCaptureCandidates = recorder.teamsWindowCandidates.filter {
            $0.identity.processID == application.processID
        }
    }

    private func restartTeamsScreenRefreshIfNeeded() {
        invalidateTeamsScreenRefresh()
        guard teamsDetectionApplication != nil,
              teamsAutoMeetingEnabled || recorder.isRecording
                || isTeamsScreenCaptureRequested else { return }
        let generation = teamsScreenRefreshGeneration
        let tick = teamsScreenRefreshTick
        teamsScreenRefreshTask = Task { @MainActor [weak self, tick] in
            while !Task.isCancelled {
                await tick()
                guard !Task.isCancelled, let self,
                      generation == self.teamsScreenRefreshGeneration else { return }
                await self.refreshTeamsScreenCaptureNow()
            }
        }
    }

    private func installTeamsApplicationLifecycleMonitoring() {
        guard teamsApplicationLifecycleCancellables.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        Publishers.Merge(
            center.publisher(
                for: NSWorkspace.didLaunchApplicationNotification
            ),
            center.publisher(
                for: NSWorkspace.didTerminateApplicationNotification
            )
        )
        .compactMap { notification in
            notification.userInfo?[NSWorkspace.applicationUserInfoKey]
                as? NSRunningApplication
        }
        .filter {
            $0.bundleIdentifier == "com.microsoft.teams2"
        }
        .receive(on: RunLoop.main)
        .sink { [weak self] application in
            self?.handleTeamsApplicationLifecycleChange(
                processID: application.processIdentifier,
                isTerminated: application.isTerminated
            )
        }
        .store(in: &teamsApplicationLifecycleCancellables)
    }

    func handleTeamsApplicationLifecycleChange(
        processID: pid_t,
        isTerminated: Bool
    ) {
        if isTerminated,
           teamsDetectionApplication?.processID == processID {
            clearTeamsOpeningAudio()
            invalidateTeamsScreenRefresh()
            teamsLocalMeetingDetectionState = teamsLocalMeetingDetector.reset().state
            teamsAutoMeetingCoordinator.handleConfirmedMeetingEnd()
        }
        refreshCaptureApplications()
    }

    private func invalidateTeamsScreenRefresh() {
        teamsScanRevision &+= 1
        teamsScreenRefreshGeneration &+= 1
        teamsScreenRefreshTask?.cancel()
        teamsScreenRefreshTask = nil
    }

    func reconnectSelectedApplication() {
        guard canReconnect else { return }
        invalidateRecordingPreflight()
        beginCaptureLifecycle(.reconnect, allowedWhileRecording: true) { [self] token in
            do {
                let applications = try await recorder.refreshCaptureApplications()
                guard recordingSessionCoordinator.accepts(token) else { return }
                availableCaptureApplications = applications
                let resolved = CaptureSelectionResolver.resolve(
                    selection: captureSelection,
                    availableApplications: applications,
                    previousResolution: resolvedCaptureSelection,
                    reconnect: true
                )
                guard case .application = resolved else {
                    resolvedCaptureSelection = .disconnected(captureSelection.selectedBundleIdentifier ?? "")
                    statusMessage = "Selected app unavailable"
                    return
                }
                try await recorder.reconnect(selection: resolved)
                guard recordingSessionCoordinator.accepts(token) else { return }
                resolvedCaptureSelection = resolved
                captureConnectionState = .connected
                statusMessage = recorder.isRecording ? "Recording" : "Monitoring"
            } catch {
                guard recordingSessionCoordinator.accepts(token) else { return }
                resolvedCaptureSelection = .disconnected(captureSelection.selectedBundleIdentifier ?? "")
                statusMessage = error.localizedDescription
            }
        }
    }

    func startOrStop() {
        if recorder.isRecording {
            stopCaptureLifecycle(playAfterStop: false)
            return
        }
        if takeOverPendingAutomaticRecordingStart() {
            return
        }
        beginManualRecordingPreflight()
    }

    private func beginAutomaticRecordingPreflight() {
        guard !isShutDown else { return }
        if !allowsTeamsAutomaticCapture {
            teamsAutoMeetingCoordinator.automaticStartBlocked(Self.teamsSourceUnavailableMessage)
            return
        }
        invalidateRecordingPreflight()
        activeRecordingReadinessWarnings = []
        recordingPreflightGeneration &+= 1
        let generation = recordingPreflightGeneration
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            let resolution = await self.recordingPreflightCoordinator.evaluate(
                kind: .teamsAutomatic
            ) { [self] request in
                if !Task.isCancelled, generation == self.recordingPreflightGeneration {
                    self.recordingPreflightState = .checking(request)
                }
                return await self.loadRecordingReadinessSnapshot(kind: request.kind)
            }
            guard !Task.isCancelled,
                  generation == self.recordingPreflightGeneration else {
                return
            }
            switch resolution {
            case .ready:
                self.startAutomaticPreflightApprovedRecording(
                    warnings: []
                )
            case let .warning(_, issues):
                self.startAutomaticPreflightApprovedRecording(
                    warnings: issues
                )
            case let .blocked(request, issues):
                self.recordingPreflightState = .blocked(request, issues)
                let message = self.preflightBlockedStatusMessage(for: issues)
                self.statusMessage = message
                self.teamsAutoMeetingCoordinator.automaticStartBlocked(message)
            case .stale:
                break
            }
            if generation == self.recordingPreflightGeneration {
                self.recordingPreflightTask = nil
            }
        }
        recordingPreflightTask = task
    }

    private func beginManualRecordingPreflight() {
        guard !isShutDown else { return }
        invalidateRecordingPreflight()
        activeRecordingReadinessWarnings = []
        recordingPreflightGeneration &+= 1
        let generation = recordingPreflightGeneration
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.requestPermissionsFromExplicitAction()
            guard !Task.isCancelled,
                  generation == self.recordingPreflightGeneration else {
                return
            }

            let resolution = await self.recordingPreflightCoordinator.evaluate(
                kind: .manual
            ) { [self] request in
                if !Task.isCancelled, generation == self.recordingPreflightGeneration {
                    self.recordingPreflightState = .checking(request)
                }
                return await self.loadRecordingReadinessSnapshot(kind: request.kind)
            }
            guard !Task.isCancelled,
                  generation == self.recordingPreflightGeneration else {
                return
            }
            self.recordingPreflightState = self.recordingPreflightCoordinator.state
            switch resolution {
            case .ready:
                self.startPreflightApprovedRecording(
                    ownership: .manual,
                    warnings: []
                )
            case let .warning(_, issues):
                self.statusMessage = issues.first?.message
                    ?? "Review recording readiness warnings."
            case let .blocked(_, issues):
                self.statusMessage = self.preflightBlockedStatusMessage(
                    for: issues
                )
            case .stale:
                break
            }
            if generation == self.recordingPreflightGeneration {
                self.recordingPreflightTask = nil
            }
        }
        recordingPreflightTask = task
    }

    func confirmRecordingPreflight(requestID: UUID) {
        guard case let .warning(request, issues) = recordingPreflightState,
              request.id == requestID,
              recordingPreflightCoordinator.acceptWarning(requestID: requestID) != nil else {
            return
        }
        activeRecordingReadinessWarnings = issues.filter {
            $0.severity == .warning
        }
        recordingPreflightState = recordingPreflightCoordinator.state
        startPreflightApprovedRecording(
            ownership: .manual,
            warnings: activeRecordingReadinessWarnings
        )
    }

    func cancelRecordingPreflight(requestID: UUID) {
        guard recordingPreflightCoordinator.cancel(requestID: requestID) else {
            return
        }
        recordingPreflightGeneration &+= 1
        recordingPreflightTask?.cancel()
        recordingPreflightTask = nil
        recordingPreflightState = .idle
        activeRecordingReadinessWarnings = []
    }

    private func startAutomaticPreflightApprovedRecording(
        warnings: [RecordingReadinessIssue]
    ) {
        activeRecordingReadinessWarnings = warnings.filter {
            $0.severity == .warning
        }
        invalidateRecordingPreflight()
        beginRecording(ownership: .teamsAutomatic, requestPermissions: false)
    }

    private func startPreflightApprovedRecording(
        ownership: RecordingOwnership,
        warnings: [RecordingReadinessIssue]
    ) {
        activeRecordingReadinessWarnings = warnings.filter {
            $0.severity == .warning
        }
        if ownership == .manual {
            teamsAutoMeetingCoordinator.manualRecordingStarted()
        }
        beginRecording(ownership: ownership, requestPermissions: false)
    }

    private func loadRecordingReadinessSnapshot(
        kind: RecordingPreflightKind
    ) async -> RecordingReadinessSnapshot {
        let storage: RecordingStorageObservation
        do {
            try pendingRecordingStore.validatePreparedRootForPreflight()
            switch await storageCapacityCheck(for: pendingRecordingStore.root) {
            case let .decision(decision):
                storage = .decision(decision)
            case .unavailable:
                storage = .capacityUnavailable
            }
        } catch {
            storage = .localAdmissionUnavailable
        }
        return makeRecordingReadinessSnapshot(
            kind: kind,
            storage: storage
        )
    }

    private func makeRecordingReadinessSnapshot(
        kind: RecordingPreflightKind,
        storage: RecordingStorageObservation
    ) -> RecordingReadinessSnapshot {
        let capture: RecordingCaptureObservation
        switch resolvedCaptureSelection {
        case .allSystemAudio, .application:
            capture = .ready
        case .disconnected:
            capture = .selectedApplicationDisconnected
        }
        let monitoringEstablished = recorder.isMonitoring
        let microphoneSignal: RecordingSignalObservation = monitoringEstablished
            ? (recorder.micLevel.isSilent ? .silent : .detected)
            : .unavailable
        let systemSignal: RecordingSignalObservation = monitoringEstablished
            ? (recorder.systemLevel.isSilent ? .silent : .detected)
            : .unavailable
        return RecordingReadinessSnapshot(
            kind: kind,
            screenPermission: systemAudioPermission,
            microphonePermission: microphonePermission,
            capture: capture,
            lifecycle: isCaptureLifecycleWorking ? .transitionOwned : .idle,
            expectsMicrophone: true,
            expectsSystemAudio: true,
            microphoneSelected: selectedMicDevice != nil,
            microphoneSignal: microphoneSignal,
            systemSignal: systemSignal,
            storage: storage,
            destination: recordingDestinationState
        )
    }

    private func preflightBlockedStatusMessage(
        for issues: [RecordingReadinessIssue]
    ) -> String {
        if issues.contains(where: { $0.code == .localStorageCritical }) {
            return "Recording cannot start: less than 256 MB available."
        }
        return issues.first?.message ?? "Recording readiness could not be confirmed."
    }

    private func startRecordingHealthMonitoring() {
        stopRecordingHealthMonitoring()
        guard recorder.isRecording,
              let epoch = recorder.currentRecordingEpoch else {
            return
        }

        recordingHealthGeneration &+= 1
        let generation = recordingHealthGeneration
        let tick = recordingHealthTick
        resetSilenceMonitoring()
        updateLiveRecordingWarnings(epoch: epoch, now: Date())

        recordingHealthTask = Task { @MainActor [weak self, tick] in
            while !Task.isCancelled {
                await tick()
                guard !Task.isCancelled, let self,
                      generation == self.recordingHealthGeneration else {
                    return
                }
                guard self.recorder.isRecording,
                      self.recorder.currentRecordingEpoch == epoch else {
                    self.stopRecordingHealthMonitoring(generation: generation)
                    return
                }
                self.updateLiveRecordingWarnings(epoch: epoch, now: Date())
                self.updateSilenceReminder()
            }
        }
    }

    private func updateLiveRecordingWarnings(epoch: UInt64, now: Date) {
        guard recorder.isRecording,
              recorder.currentRecordingEpoch == epoch else {
            return
        }
        // Startup warnings are a snapshot. Retire resolved audio issues; the
        // live-health tracker below handles any subsequent sustained silence.
        let microphoneMuted = recorder.micMuted || localMicMuted || nativeInputMicMuted
        activeRecordingReadinessWarnings.removeAll { issue in
            switch issue.code {
            case .microphoneSilent, .microphoneSignalUnavailable:
                return microphoneMuted || (recorder.isMicrophoneCaptureConnected && !recorder.micLevel.isSilent)
            case .systemAudioSilent, .systemAudioSignalUnavailable:
                return recorder.isSystemCaptureConnected && !recorder.systemLevel.isSilent
            case .microphoneNotSelected:
                return microphoneMuted || selectedMicDevice != nil
            default:
                return false
            }
        }
        var warnings = recordingLiveHealthTracker.update(
            .init(
                recordingEpoch: epoch,
                now: now,
                expectsSystemAudio: recorder.isSystemCaptureConnected && !recorder.monitorsTeamsMix,
                expectsMicrophone: recorder.isMicrophoneCaptureConnected,
                systemLevel: recorder.systemLevel,
                microphoneLevel: recorder.micLevel,
                microphoneMuted: recorder.micMuted
                    || localMicMuted
                    || nativeInputMicMuted,
                clippingEvents: recorder.clippingEventCount
            )
        )
        let instant = recorder.silenceClock()
        let teamsWarning = recorder.checkTeamsAudio(at: instant)
        if let issue = recorder.checkProtection(at: instant, teamsWarning: teamsWarning) {
            warnings.insert(issue, at: 0)
        }
        if let teamsWarning { warnings.insert(teamsWarning, at: 0) }
        liveRecordingWarnings = warnings
    }

    private func resetSilenceMonitoring() {
        silenceMonitor = RecordingSilenceMonitor()
        if silenceReminder != nil { silenceReminder = nil }
        recorder.setSilenceObservationEnabled(silenceReminderEnabled && recorder.isRecording && !recorder.isStopping)
    }

    private func currentSilenceEpisode(at now: TimeInterval) -> RecordingSilenceEpisode? {
        guard webinarWindow == nil, silenceReminderEnabled, !localMicMuted, !nativeInputMicMuted, !isRunningTestRecording else { return nil }
        return recorder.silenceEpisode(at: now)
    }

    private func updateSilenceReminder() {
        guard silenceReminderEnabled else { return }
        let now = recorder.silenceClock()
        let episode = currentSilenceEpisode(at: now)
        if let reminder = silenceReminder, reminder.episode == episode {
            silenceMonitor.observePresentation(reminder.episode,
                                               visible: isSilenceReminderVisible?(reminder) == true, at: now)
        }
        let action = silenceMonitor.update(episode, now: now, threshold: Double(silenceReminderMinutes * 60),
                                          autoStop: silenceAutoStopEnabled)
        switch action {
        case .idle:
            if silenceReminder != nil { silenceReminder = nil }
        case let .remind(episode, seconds):
            let reminder = RecordingSilenceReminder(episode: episode, minutes: silenceReminderMinutes, secondsLeft: seconds)
            if silenceReminder != reminder { silenceReminder = reminder }
        case let .stop(episode):
            stopFromSilenceReminder(episode)
        }
    }

    func continueFromSilenceReminder(_ episode: RecordingSilenceEpisode) {
        guard silenceReminder?.episode == episode else { return }
        silenceMonitor.keepRecording(episode)
        silenceReminder = nil
    }

    func stopFromSilenceReminder(_ episode: RecordingSilenceEpisode) {
        guard silenceReminder?.episode == episode,
              currentSilenceEpisode(at: recorder.silenceClock()) == episode else { return }
        stopCaptureLifecycle(playAfterStop: false)
    }

    private func stopRecordingHealthMonitoring(generation: UInt64? = nil) {
        if let generation,
           generation != recordingHealthGeneration {
            return
        }
        recordingHealthGeneration &+= 1
        recordingHealthTask?.cancel()
        recordingHealthTask = nil
        recordingLiveHealthTracker = RecordingLiveHealthTracker()
        liveRecordingWarnings = []
        recorder.setSilenceObservationEnabled(false)
        silenceMonitor = RecordingSilenceMonitor()
        if silenceReminder != nil { silenceReminder = nil }
    }

    private func invalidateRecordingPreflight() {
        recordingPreflightGeneration &+= 1
        recordingPreflightCoordinator.invalidate()
        recordingPreflightTask?.cancel()
        recordingPreflightTask = nil
        recordingPreflightState = .idle
    }

    func startRecordingFromControl() -> RecorderControlActionOutcome {
        if recorder.isRecording { return .noOp }
        guard !isCaptureLifecycleWorking else {
            return .rejected(
                code: "busy",
                message: "Another capture operation is in progress."
            )
        }
        guard captureReadiness == .ready else {
            return .rejected(code: "not_ready", message: readinessMessage)
        }
        teamsAutoMeetingCoordinator.manualRecordingStarted()
        beginRecording(ownership: .manual, requestPermissions: false)
        return .accepted
    }

    func stopRecordingFromControl() -> RecorderControlActionOutcome {
        let hadWork = recorder.isRecording || pendingRecordingAttempt != nil
        guard hadWork else { return .noOp }
        stopCaptureLifecycle(playAfterStop: false)
        return .accepted
    }

    private func takeOverPendingAutomaticRecordingStart() -> Bool {
        guard var attempt = pendingRecordingAttempt,
              attempt.ownership == .teamsAutomatic,
              recordingSessionCoordinator.accepts(attempt.lifecycleToken) else {
            return false
        }
        attempt.ownership = .manual
        pendingRecordingAttempt = attempt
        teamsAutoMeetingCoordinator.manualRecordingStarted()
        return true
    }

    private func beginRecording(
        ownership: RecordingOwnership,
        requestPermissions: Bool
    ) {
        guard !recorder.isRecording,
              let lifecycleToken = recordingSessionCoordinator.begin(.start) else {
            activeRecordingReadinessWarnings = []
            if ownership == .teamsAutomatic {
                let message = "Another capture operation is in progress."
                statusMessage = message
                teamsAutoMeetingCoordinator.automaticStartFailed(message)
            }
            return
        }

        let attempt = RecordingStartAttempt(
            id: UUID(),
            ownership: ownership,
            lifecycleToken: lifecycleToken
        )
        pendingRecordingAttempt = attempt
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performRecordingStart(
                attempt: attempt,
                requestPermissions: requestPermissions
            )
        }
        captureLifecycleTask = task
    }

    private func performRecordingStart(
        attempt: RecordingStartAttempt,
        requestPermissions: Bool
    ) async {
        if requestPermissions {
            await requestPermissionsFromExplicitAction()
            guard acceptsRecordingAttempt(attempt) else {
                await completeRecordingStartAttempt(attempt)
                return
            }
        }

        let browser = attempt.ownership == .webinar ? webinarWindow : nil
        let readiness: CaptureReadiness
        if attempt.ownership == .webinar {
            readiness = browser != nil && systemAudioPermission == .granted
                ? .ready : .blocked("Webinar requires a browser window and Screen & System Audio access.")
        } else {
            readiness = captureReadiness
        }
        switch readiness {
        case .ready:
            break
        case .blocked(let message):
            if let currentAttempt = acceptedRecordingAttempt(
                matching: attempt
            ) {
                statusMessage = message
                if currentAttempt.ownership == .teamsAutomatic {
                    teamsAutoMeetingCoordinator.automaticStartBlocked(message)
                }
            }
            await completeRecordingStartAttempt(attempt)
            return
        case .reconnectRequired:
            if let currentAttempt = acceptedRecordingAttempt(
                matching: attempt
            ) {
                statusMessage = readinessMessage
                if currentAttempt.ownership == .teamsAutomatic {
                    teamsAutoMeetingCoordinator.automaticStartFailed(
                        readinessMessage
                    )
                }
            }
            await completeRecordingStartAttempt(attempt)
            return
        }

        guard acceptsRecordingAttempt(attempt) else {
            await completeRecordingStartAttempt(attempt)
            return
        }
        let recordingFolder = webinarPreview
            ? FileManager.default.temporaryDirectory.appendingPathComponent("Recorder-Webinar-" + UUID().uuidString, isDirectory: true)
            : pendingRecordingStore.root
        if webinarPreview {
            do { try RecordingPendingStore(root: recordingFolder).prepareRoot() }
            catch {
                statusMessage = error.localizedDescription
                await completeRecordingStartAttempt(attempt)
                return
            }
        }
        guard await prepareStorageForNewRecording(in: recordingFolder) else {
            if acceptedRecordingAttempt(matching: attempt)?.ownership
                == .teamsAutomatic {
                teamsAutoMeetingCoordinator.automaticStartFailed(statusMessage)
            }
            await completeRecordingStartAttempt(attempt)
            return
        }
        guard acceptsRecordingAttempt(attempt) else {
            await completeRecordingStartAttempt(attempt)
            return
        }
        if acceptedRecordingAttempt(matching: attempt)?.ownership == .teamsAutomatic,
           !allowsTeamsAutomaticCapture {
            teamsAutoMeetingCoordinator.automaticStartBlocked(Self.teamsSourceUnavailableMessage)
            await completeRecordingStartAttempt(attempt)
            return
        }
        guard let destinationIdentity = recordingDestinationIdentity else {
            statusMessage = "Recording destination needs folder access."
            if acceptedRecordingAttempt(matching: attempt)?.ownership == .teamsAutomatic {
                teamsAutoMeetingCoordinator.automaticStartBlocked(statusMessage)
            }
            await completeRecordingStartAttempt(attempt)
            return
        }
        do {
            let publicationID = UUID()
            let fence = workspacePublicationFence
            if browser != nil && !isScreenCaptureAllowedByStorage {
                statusMessage = "Not enough space for webinar video."
                await completeRecordingStartAttempt(attempt)
                return
            }
            let admit = captureAdmission(id: publicationID, destination: destinationIdentity,
                                         fence: fence, source: attempt.ownership.source)
            try await recorder.start(
                selection: browser.map { .application($0.application) } ?? resolvedCaptureSelection,
                microphoneUID: browser == nil ? selectedMicDevice?.uid : nil,
                baseFolder: recordingFolder,
                includeOpeningAudio: { [weak self] in
                    guard let self else { return false }
                    return self.teamsPreRollEnabled && self.teamsAutoMeetingState == .starting
                        && self.acceptedRecordingAttempt(matching: attempt)?.ownership == .teamsAutomatic
                },
                onAdmission: { [self] session in
                    if browser != nil && !acceptsRecordingAttempt(attempt) { throw CancellationError() }
                    if !webinarPreview { try admit(session) }
                }
            )
            guard acceptsRecordingAttempt(attempt) else {
                await finalizeLateRecordingStart(attempt)
                return
            }
            invalidateTeamsScreenCaptureIntent()
            isTeamsScreenCaptureRequested = false
            if browser == nil { await refreshTeamsScreenCaptureNow() }
            guard acceptsRecordingAttempt(attempt), recorder.isRecording else {
                await finalizeLateRecordingStart(attempt)
                return
            }
            restartTeamsScreenRefreshIfNeeded()
            if !isScreenCaptureAllowedByStorage {
                await recorder.setScreenCaptureRequested(false)
                guard acceptsRecordingAttempt(attempt), recorder.isRecording else {
                    await finalizeLateRecordingStart(attempt)
                    return
                }
            }
            guard let currentAttempt = acceptedRecordingAttempt(
                matching: attempt
            ) else {
                await finalizeLateRecordingStart(attempt)
                return
            }
            recordingOwnership = currentAttempt.ownership
            pendingRecordingAttempt = nil
            statusMessage = "Recording"
            lastHealthReport = nil
            startStorageMonitoring(folder: recordingFolder)
            startRecordingHealthMonitoring()
            if browser != nil { statusMessage = "Webinar recording" }
            if webinarPreview {
                statusMessage = "Webinar test · 20 seconds"
                let epoch = recorder.currentRecordingEpoch
                testRecordingStopTask = Task { @MainActor [weak self] in
                    do { try await Task.sleep(for: .seconds(20)) } catch { return }
                    guard let self, self.webinarPreview, self.recorder.isRecording,
                          self.recorder.currentRecordingEpoch == epoch else { return }
                    self.stopCaptureLifecycle(playAfterStop: false)
                }
            }
            if currentAttempt.ownership == .teamsAutomatic {
                teamsAutoMeetingCoordinator.automaticStartSucceeded()
            }
        } catch {
            clearActiveRecordingPublicationContextIfNotRecording()
            if let currentAttempt = acceptedRecordingAttempt(
                matching: attempt
            ) {
                statusMessage = error.localizedDescription
                if currentAttempt.ownership == .teamsAutomatic {
                    teamsAutoMeetingCoordinator.automaticStartFailed(
                        error.localizedDescription
                    )
                }
            }
        }
        await completeRecordingStartAttempt(attempt)
    }

    private func acceptsRecordingAttempt(
        _ attempt: RecordingStartAttempt
    ) -> Bool {
        acceptedRecordingAttempt(matching: attempt) != nil
    }

    private func acceptedRecordingAttempt(
        matching attempt: RecordingStartAttempt
    ) -> RecordingStartAttempt? {
        guard let currentAttempt = pendingRecordingAttempt,
              currentAttempt.id == attempt.id,
              currentAttempt.lifecycleToken == attempt.lifecycleToken,
              recordingSessionCoordinator.accepts(attempt.lifecycleToken) else {
            return nil
        }
        return currentAttempt
    }

    private func cancelPendingAutomaticRecordingStart() {
        invalidateRecordingPreflight()
        guard let attempt = pendingRecordingAttempt,
              attempt.ownership == .teamsAutomatic else { return }
        pendingRecordingAttempt = nil
        guard let stopToken = recordingSessionCoordinator.cancelAndBeginStop() else {
            return
        }
        cancelledRecordingAttemptStops[attempt.id] = stopToken
    }

    private func finalizeLateRecordingStart(
        _ attempt: RecordingStartAttempt
    ) async {
        let acceptedAttempt = acceptedRecordingAttempt(matching: attempt)
        let stoppedDuringAcceptedStart =
            acceptedAttempt != nil && !recorder.isRecording
        if recorder.isRecording,
           !independentlyFinalizedRecordingAttempts.contains(attempt.id) {
            await finishRecording(
                playAfterStop: false,
                automaticStopToken: nil,
                recordingSource: attempt.ownership.source
            )
        } else {
            clearActiveRecordingPublicationContextIfNotRecording()
        }
        if stoppedDuringAcceptedStart,
           acceptedAttempt?.ownership == .teamsAutomatic {
            let message = "Capture stopped during automatic startup."
            statusMessage = message
            teamsAutoMeetingCoordinator.automaticStartFailed(message)
        }
        await completeRecordingStartAttempt(attempt)
    }

    private func completeRecordingStartAttempt(
        _ attempt: RecordingStartAttempt
    ) async {
        if attempt.ownership == .webinar, !recorder.isRecording, pendingRecordingAttempt?.id == attempt.id {
            finishWebinar(issue: statusMessage)
        }
        independentlyFinalizedRecordingAttempts.remove(attempt.id)
        if pendingRecordingAttempt?.id == attempt.id {
            pendingRecordingAttempt = nil
        }
        if let stopToken = cancelledRecordingAttemptStops.removeValue(
            forKey: attempt.id
        ) {
            if attempt.ownership == .webinar {
                finishWebinar(issue: nil)
                statusMessage = "Webinar cancelled"
            }
            finishCaptureLifecycle(stopToken)
        } else {
            finishCaptureLifecycle(attempt.lifecycleToken)
        }
        clearActiveRecordingPublicationContextIfNotRecording()
        if !recorder.isRecording {
            activeRecordingReadinessWarnings = []
        }
    }

    func runTestRecording() {
        guard !isRunningTestRecording else { return }
        guard !recorder.isRecording else {
            statusMessage = "Stop the current recording before running a test."
            return
        }

        teamsAutoMeetingCoordinator.manualRecordingStarted()
        beginCaptureLifecycle(.test) { [self] token in
            isRunningTestRecording = true
            lastHealthReport = nil
            await requestPermissionsFromExplicitAction()
            guard recordingSessionCoordinator.accepts(token) else { return }
            guard captureReadiness == .ready else {
                isRunningTestRecording = false
                statusMessage = readinessMessage
                return
            }
            let recordingFolder = pendingRecordingStore.root
            guard await prepareStorageForNewRecording(in: recordingFolder) else {
                isRunningTestRecording = false
                return
            }
            guard recordingSessionCoordinator.accepts(token) else { return }
            guard let destinationIdentity = recordingDestinationIdentity else {
                isRunningTestRecording = false
                statusMessage = "Recording destination needs folder access."
                return
            }
            do {
                let publicationID = UUID()
                let fence = workspacePublicationFence
                try await recorder.start(
                    selection: resolvedCaptureSelection,
                    microphoneUID: selectedMicDevice?.uid,
                    baseFolder: recordingFolder,
                    folderPrefix: "test",
                    onAdmission: captureAdmission(id: publicationID, destination: destinationIdentity, fence: fence, source: .manual)
                )
                guard testRecordingContinues(token) else {
                    clearTestRecordingRuntimeState()
                    return
                }
                invalidateTeamsScreenCaptureIntent()
                isTeamsScreenCaptureRequested = false
                await refreshTeamsScreenCaptureNow()
                guard testRecordingContinues(token) else {
                    clearTestRecordingRuntimeState()
                    return
                }
                restartTeamsScreenRefreshIfNeeded()
                if !isScreenCaptureAllowedByStorage {
                    await recorder.setScreenCaptureRequested(false)
                    guard testRecordingContinues(token) else {
                        clearTestRecordingRuntimeState()
                        return
                    }
                }
                guard testRecordingContinues(token) else {
                    clearTestRecordingRuntimeState()
                    return
                }
                recordingOwnership = .manual
                statusMessage = "Test recording: 10 seconds"
                startStorageMonitoring(folder: recordingFolder)
                startRecordingHealthMonitoring()
            } catch {
                clearActiveRecordingPublicationContext()
                clearTestRecordingRuntimeState()
                guard recordingSessionCoordinator.accepts(token) else { return }
                statusMessage = error.localizedDescription
                return
            }
            testRecordingStopTask?.cancel()
            let delay = testRecordingDelay
            testRecordingStopTask = Task { @MainActor [weak self, delay] in
                await delay()
                guard !Task.isCancelled,
                      let self,
                      self.isRunningTestRecording else { return }
                self.stopCaptureLifecycle(playAfterStop: true)
            }
        }
    }

    private func testRecordingContinues(
        _ token: CaptureLifecycleToken
    ) -> Bool {
        recordingSessionCoordinator.accepts(token) && recorder.isRecording
    }

    private func clearTestRecordingRuntimeState() {
        clearActiveRecordingPublicationContext()
        isRunningTestRecording = false
        testRecordingStopTask?.cancel()
        testRecordingStopTask = nil
        if !recorder.isRecording, recordingOwnership == .manual {
            recordingOwnership = nil
        }
    }

    func chooseOutputFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = outputFolder
        panel.prompt = "Use Folder"

        if panel.runModal() == .OK, let url = panel.url {
            setOutputFolder(url)
        }
    }

    func setOutputFolder(_ folder: URL) {
        do {
            try recordingDestinationStore.save(folder)
        } catch {
            statusMessage = "Cannot save recording destination: \(error.localizedDescription)"
            return
        }
        pauseRunningPostMeeting()
        if let id = notesRunningID { cancelTeamsNotes(id) }
        outputFolder = folder
        recordingDestinationIdentity = recordingDestinationStore.currentIdentity
        recordingDestinationState = .ready
        invalidateRecordingPreflight()
        workspacePublicationFence = workspacePublicationFence.advanced()
        prbFeatureBridge?.workspaceDidChange(
            .init(workspace: .init(
                folder: RecordingLibraryURLIdentity.normalized(folder),
                fence: workspacePublicationFence
            ))
        )
        refreshPostMeetingJobs()
        schedulePostMeetingWork()
    }

    func retryPendingRecordings() {
        recordingPublicationCoordinator.retryNow()
    }

    func openPendingRecordingsFolder() {
        do {
            try pendingRecordingStore.prepareRoot()
            NSWorkspace.shared.open(pendingRecordingStore.root)
        } catch {
            statusMessage = "Cannot open local recordings: \(error.localizedDescription)"
        }
    }

    func chooseAudioFileForTranscription() {
        guard reserveAudioImportForTranscription() else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = ManualTranscriptionImporter.supportedExtensions
            .sorted()
            .compactMap { UTType(filenameExtension: $0) }
        panel.prompt = "Transcribe"

        guard panel.runModal() == .OK, let url = panel.url else {
            isImportingAudioForTranscription = false
            schedulePostMeetingWork()
            return
        }

        Task { [weak self] in
            guard let self else { return }
            _ = await self.performReservedAudioImportForTranscription(url)
        }
    }

    @discardableResult
    func importAudioForTranscription(
        _ url: URL
    ) async -> Result<RecordingSession, LibraryFeatureFailure> {
        guard reserveAudioImportForTranscription() else {
            return .failure(.init(
                message: Self.transcriptionRequestBusyStatus
            ))
        }
        return await performReservedAudioImportForTranscription(url)
    }

    private func performReservedAudioImportForTranscription(
        _ url: URL
    ) async -> Result<RecordingSession, LibraryFeatureFailure> {
        defer { isImportingAudioForTranscription = false; schedulePostMeetingWork() }
        let workspace = outputFolder
        let fence = workspacePublicationFence
        let outcome = await libraryFeature.importAudio(
            url, workspace: workspace, fence: fence
        )
        guard canPresentWorkspaceResult(for: fence) else { return outcome }
        if case .failure(let error) = outcome {
            statusMessage = error.message
        }
        return outcome
    }

    private func reserveAudioImportForTranscription() -> Bool {
        guard !isImportingAudioForTranscription,
              transcriptionRequestDraft == nil,
              transcribingSessionID == nil else {
            statusMessage = Self.transcriptionRequestBusyStatus
            return false
        }
        isImportingAudioForTranscription = true
        return true
    }

    func openRecordingFolder() {
        if let folder = recorder.outputFolder {
            NSWorkspace.shared.open(folder)
        } else {
            NSWorkspace.shared.open(outputFolder)
        }
    }

    func refreshSessions() {
        libraryFeature.refresh(
            workspace: outputFolder,
            fence: workspacePublicationFence
        )
    }

    private func canPresentWorkspaceResult(
        for capturedFence: WorkspacePublicationFence
    ) -> Bool {
        !isShutDown && workspacePublicationFence == capturedFence
    }


    var playingSessionID: RecordingSession.ID? { playbackFeature.activeSessionID }
    var playbackPresentation: PlaybackPresentationModel {
        playbackFeature.presentation
    }
    var playbackPlayer: AVPlayer { playbackFeature.presentation.player }
    var playbackProgress: TimeInterval { playbackFeature.presentation.progress }
    var playbackDuration: TimeInterval { playbackFeature.presentation.duration }
    var isPlaybackActive: Bool { playbackFeature.presentation.isPlaying }

    func play(session: RecordingSession) {
        playbackFeature.play(
            session,
            successStatus: "Playing \(session.displayName)"
        )
    }

    func playTranscriptTurn(_ session: RecordingSession, at seconds: TimeInterval) {
        playbackFeature.play(session, successStatus: "Playing \(session.displayName)", startingAt: seconds)
    }

    func playbackToggle() {
        playbackFeature.toggle()
    }

    func stopPlayback(resetStatus: Bool = true) {
        playbackFeature.stop()
        if resetStatus {
            statusMessage = recorder.isRecording ? "Recording" : "Monitoring"
        }
    }

    func seekPlayback(to time: TimeInterval) {
        playbackFeature.seek(to: time)
    }

    func setPlaybackVolume(_ volume: Float) {
        playbackFeature.setVolume(volume)
    }

    func setPlaybackRate(_ rate: Float) {
        playbackFeature.setRate(rate)
    }

    func revealRecording(_ session: RecordingSession) {
        NSWorkspace.shared.activateFileViewerSelecting([session.recordingURL])
    }

    func open(session: RecordingSession) {
        NSWorkspace.shared.open(session.folderURL)
    }

    func transcribe(
        sessionID: RecordingSession.ID,
        options: TranscriptionRequestOptions
    ) {
        guard let session = libraryFeature.snapshot.sessions.first(where: {
            $0.id == sessionID
        }) else {
            statusMessage = "The recording is no longer available."
            return
        }
        // Use a verified private snapshot for an eligible manual Teams run,
        // just as for automatic transcription. Preserve the chosen language.
        if options.engine == .codex, let since = handoffSince, let codex = codexPostCallSince,
           let job = postMeetingJobs.first(where: { $0.folderURL.path == session.folderURL.path }),
           let digest = job.manualAstraDigest(folder: session.folderURL, recording: session.recordingURL,
                                              since: since, codex: codex) {
            transcriptionFeature.startPostMeeting(session: session, job: job, workspace: outputFolder,
                                                   manualOptions: options) { [weak self] revision in
                self?.manualAstraCommitted(session: session, revision: revision, mediaSHA: digest)
            }
            return
        }
        transcriptionFeature.start(
            session: session,
            providerIsConfigured: aiProviderSettingsModel.hasSavedProfile,
            options: options
        )
    }

    func requestTranscriptionOptions(
        sessionID: RecordingSession.ID
    ) {
        admitTranscriptionOptions(
            sessionID: sessionID,
            permitsReservedImport: false
        )
    }

    private func requestImportedTranscriptionOptions(
        sessionID: RecordingSession.ID
    ) {
        admitTranscriptionOptions(
            sessionID: sessionID,
            permitsReservedImport: true
        )
    }

    private func admitTranscriptionOptions(
        sessionID: RecordingSession.ID,
        permitsReservedImport: Bool
    ) {
        guard (permitsReservedImport || !isImportingAudioForTranscription),
              transcriptionRequestDraft == nil,
              transcribingSessionID == nil else {
            statusMessage = Self.transcriptionRequestBusyStatus
            return
        }
        guard let session = libraryFeature.snapshot.sessions.first(where: {
            $0.id == sessionID
        }) else {
            statusMessage = "The recording is no longer available."
            return
        }
        transcriptionRequestDraft = .init(
            sessionID: session.id,
            sessionName: session.displayName,
            engine: codexPostCallEnabled || !aiProviderSettingsModel.hasSavedProfile ? .codex : .provider
        )
    }

    func cancelTranscriptionRequest(
        expectedDraftID: TranscriptionRequestDraft.ID
    ) {
        guard transcriptionRequestDraft?.id == expectedDraftID else { return }
        transcriptionRequestDraft = nil
        schedulePostMeetingWork()
    }

    func submitTranscriptionRequest(
        expectedDraftID: TranscriptionRequestDraft.ID,
        options: TranscriptionRequestOptions
    ) {
        guard let draft = transcriptionRequestDraft,
              draft.id == expectedDraftID else { return }
        transcriptionRequestDraft = nil
        schedulePostMeetingWork()
        transcribe(sessionID: draft.sessionID, options: options)
    }

    /// Compatibility entry point for existing non-UI callers. Recordings
    /// submitted from the workspace use the ID-based canonical admission
    /// above; this path always uses explicit default per-job options.
    func transcribe(session: RecordingSession) {
        transcriptionFeature.start(
            session: session,
            providerIsConfigured: aiProviderSettingsModel.hasSavedProfile,
            options: .init()
        )
    }

    func cancelTranscription() {
        transcriptionFeature.cancel()
    }
    func openTranscript(for session: RecordingSession) {
        if let url = currentTranscriptURL(for: session) {
            NSWorkspace.shared.open(url)
        } else {
            statusMessage = "No transcript found for \(session.displayName)"
        }
    }

    func openTranscriptLog(for session: RecordingSession) {
        if let url = currentTranscriptLogURL(for: session) {
            NSWorkspace.shared.open(url)
        } else {
            statusMessage = "No ASR log found for \(session.displayName)"
        }
    }

    func currentTranscriptURL(for session: RecordingSession) -> URL? {
        let url = TranscriptDocumentStore.resolvedURL(in: session.folderURL)
        transcriptionFeature.setTranscriptURL(url, for: session.id)
        return url
    }

    func currentTranscriptLogURL(for session: RecordingSession) -> URL? {
        let url = TranscriptDocumentStore.logURL(in: session.folderURL)
        transcriptionFeature.setTranscriptLogURL(url, for: session.id)
        return url
    }

    func toggleRecorderMicMute(source: String = "Button") {
        let current = microphoneMuteGate.snapshot
        let requestedMute = !current.localMuted
        setRecorderMicMuted(requestedMute, source: source)
        let snapshot = microphoneMuteGate.snapshot
        if !requestedMute, snapshot.effectiveMuted {
            statusMessage = "\(source): recorder mic remains muted by the input device"
        }
    }

    func setRecorderMicMuted(
        _ muted: Bool,
        source: String = "Control"
    ) {
        let snapshot = microphoneMuteGate.setLocalMuted(muted)
        publishMicrophoneMuteSnapshot(snapshot)
        statusMessage = "\(source): recorder mic \(snapshot.effectiveMuted ? "muted" : "active")"
    }

    var recorderMicMuteSnapshot: MicrophoneMuteSnapshot {
        microphoneMuteGate.snapshot
    }

    func installInputMuteHandling() {
        guard !inputMuteHandlingInstalled else { return }

        do {
            try inputMuteController.install { [weak self] muted in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let snapshot = self.microphoneMuteGate.setNativeInputMuted(muted)
                    self.publishMicrophoneMuteSnapshot(snapshot)
                    self.statusMessage = "AirPods / input: recorder mic \(snapshot.effectiveMuted ? "muted" : "active")"
                }
            }
            inputMuteHandlingInstalled = true
            inputMuteControlAvailable = true
            let snapshot = microphoneMuteGate.setNativeInputMuted(
                inputMuteController.isMuted,
                ensureAudioGateIsApplied: true
            )
            publishMicrophoneMuteSnapshot(snapshot)
        } catch {
            inputMuteControlAvailable = false
            statusMessage = "AirPods mute control unavailable: \(error.localizedDescription)"
        }
    }

    func setTeamsAutoLiveTranscriptEnabled(_ enabled: Bool) {
        teamsAutoLiveTranscriptEnabled = enabled
        defaults.set(enabled, forKey: "teamsAutoLiveTranscriptEnabled")
    }

    func setTeamsPreRollEnabled(_ enabled: Bool) {
        teamsPreRollEnabled = enabled
        defaults.set(enabled, forKey: "teamsPreRollEnabled")
        if !enabled { clearTeamsOpeningAudio() }
    }

    private func clearTeamsOpeningAudio() {
        openingWindow = nil
        recorder.discardTeamsOpeningAudio()
    }

    private var canBufferTeamsOpening: Bool {
        guard teamsPreRollEnabled, teamsAutoMeetingEnabled, !isShutDown, !recorder.isRecording,
              !isRunningTestRecording, recordingDestinationIdentity != nil, allowsTeamsAutomaticCapture, captureReadiness == .ready else { return false }
        switch teamsAutoMeetingState {
        case .waitingForMeeting, .startCountdown, .starting: return true
        default: return false
        }
    }

    private func updateTeamsOpeningAudio(_ outcome: TeamsWindowRefreshOutcome, detection: TeamsLocalMeetingDetectionState,
                                         scan: UInt64) async {
        guard scan == teamsScanRevision else { return }
        guard canBufferTeamsOpening, case let .resolved(.ready(match), _, activity) = outcome,
              activity == .duplex || TeamsMeetingWindowResolver.hasExplicitCallTitle(match.window.title) else {
            clearTeamsOpeningAudio()
            return
        }
        switch detection {
        case .confirming, .detected: break
        default: clearTeamsOpeningAudio(); return
        }
        let identity = match.window.identity
        if openingWindow != identity {
            // The accepted window changed within the same Teams capture source.
            // Its samples must be replaced, but the active monitor can serve the new window.
            recorder.discardTeamsOpeningAudio(keepingMonitor: true)
        }
        openingWindow = identity
        let selection = resolvedCaptureSelection
        let mic = selectedMicDevice?.uid
        if recorder.needsTeamsOpeningMonitorStartup {
            // A previously cancelled preview can still be stopping on the capture queue.
            do { try await recorder.startMonitoring(selection: selection, microphoneUID: mic, forTeamsOpening: true) }
            catch { return }
        }
        guard scan == teamsScanRevision, openingWindow == identity, canBufferTeamsOpening,
              selection == resolvedCaptureSelection, mic == selectedMicDevice?.uid else {
            if openingWindow == nil { recorder.discardTeamsOpeningAudio() }
            return
        }
        recorder.armTeamsOpeningAudio(selection: selection, microphoneUID: mic,
                                      includeCaptions: teamsAutoLiveTranscriptEnabled || captions.requested)
    }

    func setTeamsAutoMeetingEnabled(_ enabled: Bool) {
        guard teamsAutoMeetingEnabled != enabled else { return }

        teamsAutoMeetingEnabled = enabled
        recognizedTeamsMeetingSubject = nil
        defaults.set(enabled, forKey: Self.teamsAutoMeetingEnabledKey)
        teamsAutoMeetingCoordinator.setEnabled(enabled)
        if !enabled {
            teamsLocalMeetingDetectionState = teamsLocalMeetingDetector.reset().state
        }
        restartTeamsScreenRefreshIfNeeded()
        guard teamsDetectionApplication != nil else { return }
        Task { @MainActor [weak self] in
            await self?.refreshTeamsScreenCaptureNow()
        }
    }

    func startTeamsCountdownNow() {
        teamsAutoMeetingCoordinator.startCountdownNow()
    }

    func cancelTeamsAutoMeetingCountdown() {
        teamsAutoMeetingCoordinator.cancelCountdown()
    }

    func rearmTeamsAutoMeeting() -> RecorderControlActionOutcome {
        teamsAutoMeetingCoordinator.rearmCurrentMeeting() ? .accepted : .noOp
    }

    private func suppressAutomationForActiveManualRecording() {
        guard recorder.isRecording,
              recordingOwnership == .manual else { return }
        teamsAutoMeetingCoordinator.manualRecordingStarted()
    }

    private func publishMicrophoneMuteSnapshot(
        _ snapshot: MicrophoneMuteSnapshot
    ) {
        localMicMuted = snapshot.localMuted
        nativeInputMicMuted = snapshot.nativeInputMuted
        recorder.updateMicMuteDisplay(snapshot.effectiveMuted)
    }

    func transcriptText(for session: RecordingSession) -> String {
        do {
            return try libraryFeature.transcriptText(for: session)
        } catch {
            statusMessage = "Cannot read transcript: \(error.localizedDescription)"
            return ""
        }
    }

    func saveTranscript(_ text: String, for session: RecordingSession) async -> LibrarySaveOutcome {
        let fence = workspacePublicationFence
        let outcome = await libraryFeature.saveTranscript(text, for: session, fence: fence)
        guard canPresentWorkspaceResult(for: fence) else { return outcome }
        if outcome.savedArtifacts.contains(.transcript) {
            transcriptionFeature.setTranscriptURL(TranscriptDocumentStore.editableURL(in: session.folderURL), for: session.id)
            statusMessage = "Transcript saved"
        } else {
            statusMessage = outcome.failures.first?.userMessage ?? "Cannot save transcript."
        }
        return outcome
    }

    func saveReviewedTranscript(_ commit: TranscriptReviewCommit, for session: RecordingSession) async -> LibrarySaveOutcome {
        let fence = workspacePublicationFence
        let outcome = await libraryFeature.saveTranscript(commit.revised, for: session, fence: fence, review: commit)
        guard canPresentWorkspaceResult(for: fence) else { return outcome }
        if outcome.savedArtifacts.contains(.transcript) {
            transcriptionFeature.setTranscriptURL(TranscriptDocumentStore.editableURL(in: session.folderURL), for: session.id)
            statusMessage = "Reviewed transcript revision saved"
        } else {
            statusMessage = outcome.failures.first?.userMessage ?? "Cannot save transcript revision."
        }
        return outcome
    }

    func exportTranscript(for session: RecordingSession) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(session.displayName).txt"
        panel.allowedContentTypes = [.plainText]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try transcriptText(for: session).write(to: url, atomically: true, encoding: .utf8)
            statusMessage = "Transcript exported: \(url.lastPathComponent)"
        } catch {
            statusMessage = "Cannot export transcript: \(error.localizedDescription)"
        }
    }

    func copyTranscript(for session: RecordingSession) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(transcriptText(for: session), forType: .string)
        statusMessage = "Transcript copied"
    }

    func saveMetadata(
        titleEdit: RecordingTitleEdit,
        tags: String,
        isFavorite: Bool,
        for session: RecordingSession
    ) async -> LibrarySaveOutcome {
        let fence = workspacePublicationFence
        let outcome = await libraryFeature.saveMetadata(
            titleEdit: titleEdit, tags: tags, isFavorite: isFavorite,
            for: session, fence: fence
        )
        guard canPresentWorkspaceResult(for: fence) else { return outcome }
        if outcome.savedArtifacts.contains(.metadata) {
            statusMessage = "Recording details saved"
        } else {
            statusMessage = outcome.failures.first?.userMessage ?? "Cannot save recording details."
        }
        return outcome
    }

    /// Compatibility entry point for existing views.  Title identity controls
    /// origin; a tags/favourite-only edit keeps its existing origin intact.
    func saveMetadata(title: String, tags: String, isFavorite: Bool, for session: RecordingSession) async -> LibrarySaveOutcome {
        let cleanedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let requestedTitle = cleanedTitle.isEmpty ? nil : cleanedTitle
        let titleEdit: RecordingTitleEdit = requestedTitle == session.metadata.title
            ? .unchanged
            : .manual(requestedTitle)
        return await saveMetadata(
            titleEdit: titleEdit,
            tags: tags,
            isFavorite: isFavorite,
            for: session
        )
    }

    func moveSessionToTrash(_ session: RecordingSession) async {
        let fence = workspacePublicationFence
        let outcome = await libraryFeature.moveToTrash(session, fence: fence)
        guard canPresentWorkspaceResult(for: fence) else { return }
        switch outcome {
        case .success:
            playbackFeature.stopIfActive(sessionID: session.id)
            statusMessage = "Moved \(session.displayName) to Trash"
        case .failure(let error): statusMessage = error.message
        }
    }

    func finishRecording(
        playAfterStop: Bool,
        automaticStopToken: CaptureLifecycleToken? = nil,
        recordingSource: RecordingSource = .manual
    ) async {
        let publicationContext = activeRecordingPublicationContext
        let result = await recorder.stop()
        isRunningTestRecording = false
        // A concurrent stop can return nil while the first stop still owns the writer.
        guard !recorder.isRecording else { return }
        if activeRecordingPublicationContext?.id == publicationContext?.id {
            activeRecordingPublicationContext = nil
        }
        var enqueued = false
        defer {
            if !enqueued, let publicationContext {
                recordingPublicationCoordinator.recoverStoppedCapture(publicationContext.id)
            }
        }
        if let result {
            lastHealthReport = result.health
            lastRecordingSavedAsAudioFallback =
                ["recording.m4a", "recording.caf"].contains(result.recordingURL.lastPathComponent)
            if recordingSource == .webinar {
                if result.mediaKind != .video || result.screenIntervals.isEmpty {
                    webinarIssue = "Webinar saved without video. Check the browser window and recording access."
                } else if !result.health.systemSignalSeen {
                    webinarIssue = "Webinar saved without audible sound. Check browser playback."
                }
            }
            if webinarPreview, recordingSource == .webinar, publicationContext == nil {
                statusMessage = result.health.systemSignalSeen
                    ? "Local webinar test saved. Audio detected."
                    : "Local webinar test saved. No browser audio detected."
                lastWebinarPreview = result.recordingURL
                return
            }
            guard let publicationContext,
                  validatesRetainedPendingSession(publicationContext, result: result) else {
                statusMessage = "Recording saved locally, but publication needs attention"
                if let automaticStopToken, !recorder.isRecording {
                    completeAutomaticStopIntent(automaticStopToken)
                }
                return
            }
            var metadataSaveError: Error?
            do {
                try recordingSourceMetadataUpdater(
                    recordingSource,
                    publicationContext.retainedSession,
                    transcriptMutationGate
                )
            } catch {
                metadataSaveError = error
            }
            guard validatesRetainedPendingSession(publicationContext, result: result) else {
                statusMessage = "Recording saved locally, but publication needs attention"
                if let automaticStopToken, !recorder.isRecording {
                    completeAutomaticStopIntent(automaticStopToken)
                }
                return
            }
            let request = RecordingPublicationRequest(
                id: publicationContext.id,
                sessionDirectoryName: publicationContext.retainedSession.directoryName,
                destinationIdentity: publicationContext.destinationIdentity,
                workspaceFence: publicationContext.workspaceFence,
                source: recordingSource,
                health: result.health,
                metadataWarning: metadataSaveError?.localizedDescription,
                sourceIdentity: publicationContext.retainedSession.identity,
                sourceRootIdentity: publicationContext.retainedSession.rootIdentity
            )
            if playAfterStop {
                testRecordingAutoplayIntents[request.id] = .init(
                    destinationIdentity: request.destinationIdentity,
                    workspaceFence: request.workspaceFence
                )
            }
            statusMessage = "Saved locally"
            recordingPublicationCoordinator.enqueue(request)
            enqueued = true
        } else if publicationContext != nil {
            statusMessage = "Recording stopped before finalization. Check Recovery Center for the local copy."
        } else if automaticStopToken == nil {
            statusMessage = "No active recording."
        }
        if let automaticStopToken, !recorder.isRecording {
            completeAutomaticStopIntent(automaticStopToken)
        }
    }

    private func captureAdmission(id: UUID, destination: RecordingDestinationIdentity,
                                  fence: WorkspacePublicationFence, source: RecordingSource) -> (RecordingPendingSession) throws -> Void {
        { [self] session in
            try recordingPublicationCoordinator.recordCaptureStart(.init(
                id: id, sessionDirectoryName: session.directoryName, destinationIdentity: destination,
                workspaceFence: fence, source: source, health: RecordingHealthReport(), metadataWarning: nil,
                sourceIdentity: session.identity, sourceRootIdentity: session.rootIdentity
            ))
            if source == .teamsAutomatic, pendingRecordingAttempt?.ownership == .teamsAutomatic,
               let subject = recognizedTeamsMeetingSubject {
                // A missing optional title must not abandon an admitted audio capture.
                try? pendingRecordingStore.setTeamsMeetingTitleIfUnset(subject, in: session)
            }
            activeRecordingPublicationContext = .init(id: id, destinationIdentity: destination,
                                                     workspaceFence: fence, retainedSession: session)
        }
    }

    private func validatesRetainedPendingSession(_ context: ActiveRecordingPublicationContext, result: RecordingResult) -> Bool {
        let session = context.retainedSession
        guard result.folderURL.standardizedFileURL == session.displayURL.standardizedFileURL,
              result.recordingURL.standardizedFileURL.deletingLastPathComponent() == session.displayURL.standardizedFileURL else { return false }
        return (try? pendingRecordingStore.validateRetainedSession(session)) != nil
    }

    private func clearActiveRecordingPublicationContext() {
        guard !recorder.isRecording, let context = activeRecordingPublicationContext else { return }
        activeRecordingPublicationContext = nil
        recordingPublicationCoordinator.recoverStoppedCapture(context.id)
    }

    private func clearActiveRecordingPublicationContextIfNotRecording() {
        guard !recorder.isRecording else { return }
        clearActiveRecordingPublicationContext()
    }

    private func projectRecordingPublicationStatus(
        _ presentation: RecordingPublicationPresentation
    ) {
        if presentation.stateText == "Publish failed" {
            statusMessage = "Saved locally — publication queue could not be saved; needs attention"
        } else if presentation.needsAttentionCount > 0 {
            statusMessage = "Saved locally — needs attention"
        } else if presentation.waitingCount > 0 {
            statusMessage = "Saved locally — waiting for destination"
        } else if presentation.pendingCount > 0 {
            statusMessage = "Publishing to \(safeRecordingDestinationLabel)"
        }
    }

    private var safeRecordingDestinationLabel: String {
        let label = outputFolder.lastPathComponent.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        return label.isEmpty ? "selected destination" : label
    }

    private func acceptRecordingPublicationCompletion(
        _ completion: RecordingPublicationCompleted
    ) throws {
        // The publisher validated this destination before calling us. Keep the durable
        // handoff there even if the user switched workspaces during a publication retry.
        if teamsPostMeetingEnabled, completion.source.isPostMeetingSource,
           let enabledSince = defaults.object(forKey: "teamsPostMeetingEnabledSince") as? Date {
            do {
                _ = try postMeetingQueue.enqueue(completion: completion,
                    workspace: completion.folderURL.deletingLastPathComponent(), enabled: true,
                    language: captions.selectedLanguage, enabledSince: enabledSince,
                    codexSince: codexPostCallSince)
            } catch {
                statusMessage = error.localizedDescription
                reportProcessingFailure(completion.itemID)
                throw error
            }
        }
        let autoplayIntent = testRecordingAutoplayIntents.removeValue(forKey: completion.itemID)
        guard completion.destinationIdentity == recordingDestinationIdentity else { return }
        // A recovered job can have an older UI fence. Process only the current
        // workspace's validated queue, still fencing the UI and autoplay below.
        if teamsPostMeetingEnabled, completion.source.isPostMeetingSource,
           completion.folderURL.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path ==
               outputFolder.resolvingSymlinksInPath().standardizedFileURL.path {
            refreshPostMeetingJobs()
            schedulePostMeetingWork()
        }
        guard completion.workspaceFence == workspacePublicationFence else { return }
        prbFeatureBridge?.recordingDidFinalize(.init(
            finalizationID: completion.itemID,
            folder: RecordingLibraryURLIdentity.normalized(completion.folderURL),
            workspaceFence: completion.workspaceFence,
            recordingURL: RecordingLibraryURLIdentity.normalized(completion.recordingURL),
            health: completion.health,
            metadataOutcome: completion.metadataWarning.map { .warning($0) } ?? .saved,
            source: completion.source
        ))
        statusMessage = "Published"
        guard let autoplayIntent,
              autoplayIntent.destinationIdentity == completion.destinationIdentity,
              autoplayIntent.workspaceFence == completion.workspaceFence else { return }
        playbackFeature.play(
            RecordingSessionStore.session(
                for: completion.folderURL,
                recordingURL: completion.recordingURL
            ),
            successStatus: "Test saved and playing: \(completion.health.summary)"
        )
    }

    private func completeAutomaticStopIntent(
        _ token: CaptureLifecycleToken? = nil
    ) {
        guard let pendingToken = automaticStopIntentToken,
              token == nil || token == pendingToken else { return }
        automaticStopIntentToken = nil
        teamsAutoMeetingCoordinator.automaticStopCompleted()
    }

    func requestSystemAudioPermission() {
        invalidateRecordingPreflight()
        beginCaptureLifecycle(.permission) { [self] _ in
            await requestPermissionsFromExplicitAction(requestSystemOnly: true)
        }
    }

    func requestMicrophonePermission() {
        invalidateRecordingPreflight()
        beginCaptureLifecycle(.permission) { [self] _ in
            await requestPermissionsFromExplicitAction(requestMicrophoneOnly: true)
        }
    }

    func openScreenCaptureSettings() {
        CapturePermission.openScreenCaptureSettings()
    }

    func openMicrophoneSettings() {
        CapturePermission.openMicrophoneSettings()
    }

    private func refreshPermissionPreflight(
        invalidatePreflight: Bool = true
    ) {
        if invalidatePreflight {
            invalidateRecordingPreflight()
        }
        let screen = CapturePermission.screenCapturePreflight()
        if screen == .granted || systemAudioPermission == .notDetermined {
            systemAudioPermission = screen
        }
        microphonePermission = CapturePermission.microphonePreflight()
    }

    private func requestPermissionsFromExplicitAction(
        requestSystemOnly: Bool = false,
        requestMicrophoneOnly: Bool = false
    ) async {
        if let permissionRequestHandler {
            await permissionRequestHandler(requestSystemOnly, requestMicrophoneOnly)
            return
        }
        refreshPermissionPreflight(invalidatePreflight: false)
        if !requestMicrophoneOnly {
            switch systemAudioPermission {
            case .notDetermined:
                systemAudioPermission = CapturePermission.requestScreenCaptureAccess()
            case .denied, .restricted:
                CapturePermission.openScreenCaptureSettings()
            case .granted:
                break
            }
        }
        if !requestSystemOnly {
            switch microphonePermission {
            case .notDetermined:
                microphonePermission = await CapturePermission.requestMicrophoneAccess()
            case .denied, .restricted:
                CapturePermission.openMicrophoneSettings()
            case .granted:
                break
            }
        }
        refreshPermissionPreflight(invalidatePreflight: false)
        if systemAudioPermission == .granted {
            availableCaptureApplications = (try? await recorder.refreshCaptureApplications()) ?? availableCaptureApplications
            resolvedCaptureSelection = CaptureSelectionResolver.resolve(
                selection: captureSelection,
                availableApplications: availableCaptureApplications,
                previousResolution: resolvedCaptureSelection
            )
        }
    }

    private func startMonitoringIfReady() async {
        guard !recorder.isRecording,
              captureReadiness == .ready else { return }
        do {
            try await recorder.startMonitoring(
                selection: resolvedCaptureSelection,
                microphoneUID: selectedMicDevice?.uid
            )
            statusMessage = "Monitoring"
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    private var readinessMessage: String {
        switch captureReadiness {
        case .ready: "Ready"
        case .reconnectRequired: "Selected app unavailable"
        case .blocked(let message): message
        }
    }

    private func persistCaptureSelection() {
        capturePersistence.saveSelection(captureSelection)
    }

    private func beginCaptureLifecycle(
        _ operation: CaptureLifecycleOperation,
        allowedWhileRecording: Bool = false,
        _ work: @escaping (CaptureLifecycleToken) async -> Void
    ) {
        guard allowedWhileRecording || !recorder.isRecording,
              let token = recordingSessionCoordinator.begin(operation) else {
            return
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await work(token)
            self.finishCaptureLifecycle(token)
        }
        captureLifecycleTask = task
    }

    private func stopCaptureLifecycle(
        playAfterStop: Bool,
        reason: RecordingStopReason = .requested
    ) {
        invalidateRecordingPreflight()
        if let pendingAttempt = pendingRecordingAttempt, pendingAttempt.ownership == .webinar, !recorder.isRecording {
            // Keep the stop token and preview isolation until the in-flight capture
            // has either rejected admission or finished draining its late start.
            guard let token = recordingSessionCoordinator.cancelAndBeginStop() else { return }
            cancelledRecordingAttemptStops[pendingAttempt.id] = token
            pendingRecordingAttempt = nil
            return
        }
        if let pendingAttempt = pendingRecordingAttempt,
           pendingAttempt.ownership == .teamsAutomatic,
           !recorder.isRecording {
            if reason != .meetingEnded {
                teamsAutoMeetingCoordinator.suppressUntilMeetingEnd()
            }
            cancelPendingAutomaticRecordingStart()
            return
        }
        guard let token = recordingSessionCoordinator.cancelAndBeginStop() else {
            return
        }
        stopRecordingHealthMonitoring()
        microphoneSwitchGeneration &+= 1
        isMicrophoneSwitchPending = false
        let endingOwnership = recordingOwnership
            ?? pendingRecordingAttempt?.ownership
        if let pendingAttempt = pendingRecordingAttempt {
            independentlyFinalizedRecordingAttempts.insert(pendingAttempt.id)
        }
        pendingRecordingAttempt = nil
        let automaticStopToken: CaptureLifecycleToken?
        if reason == .meetingEnded, endingOwnership == .teamsAutomatic {
            automaticStopIntentToken = token
            automaticStopToken = token
        } else {
            automaticStopToken = nil
        }
        if endingOwnership == .teamsAutomatic, reason != .meetingEnded {
            if reason == .captureEnded, recordingOwnership == nil {
                teamsAutoMeetingCoordinator.automaticStartFailed("Capture stopped during automatic startup.")
            } else {
                teamsAutoMeetingCoordinator.suppressUntilMeetingEnd()
            }
        }
        recordingOwnership = nil
        invalidateStorageMonitoring()
        invalidateTeamsScreenRefresh()
        invalidateTeamsScreenCaptureIntent()
        isTeamsScreenCaptureRequested = false
        testRecordingStopTask?.cancel()
        testRecordingStopTask = nil
        captureLifecycleTask?.cancel()
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.finishRecording(
                playAfterStop: playAfterStop,
                automaticStopToken: automaticStopToken,
                recordingSource: endingOwnership?.source ?? .manual
            )
            if endingOwnership == .webinar {
                self.finishWebinar(issue: reason == .captureEnded ? "Webinar capture ended unexpectedly. Check the saved recording." : nil)
            }
            self.finishCaptureLifecycle(token)
        }
        captureLifecycleTask = task
    }

    private func finishCaptureLifecycle(_ token: CaptureLifecycleToken) {
        _ = recordingSessionCoordinator.finish(token)
    }

    private func observeRecorderConnection() {
        recorder.$captureConnectionSnapshot
            .sink { [weak self] snapshot in
                guard let self else { return }
                let state = CaptureConnectionProjection.observeSystemConnection(
                    current: self.captureConnectionState,
                    snapshot: snapshot,
                    selection: self.captureSelection
                )
                if state != self.captureConnectionState {
                    self.invalidateRecordingPreflight()
                }
                self.captureConnectionState = state
                if case let .selectedApplicationDisconnected(
                    _,
                    bundleIdentifier
                ) = state {
                    self.resolvedCaptureSelection = .disconnected(bundleIdentifier)
                    self.resetTeamsScreenCaptureAfterApplicationDisconnect()
                } else if state == .connected {
                    self.resolvedCaptureSelection = CaptureSelectionResolver.resolve(
                        selection: self.captureSelection,
                        availableApplications: self.availableCaptureApplications
                    )
                }
            }
            .store(in: &cancellables)
    }

    private func resetTeamsScreenCaptureAfterApplicationDisconnect() {
        guard isTeamsScreenCaptureRequested else { return }
        invalidateTeamsScreenRefresh()
        invalidateTeamsScreenCaptureIntent()
        let recordingEpoch = recorder.continuitySnapshot.recordingEpoch
        isTeamsScreenCaptureRequested = false
        teamsScreenCaptureCandidates = []
        teamsScreenDisconnectCleanupScheduler { [weak self] in
            guard let self,
                  self.recordingSessionCoordinator.activeOperation != .stop,
                  !self.isTeamsScreenCaptureRequested,
                  self.recorder.isRecording,
                  self.recorder.continuitySnapshot.recordingEpoch
                    == recordingEpoch else { return }
            await self.recorder.setScreenCaptureRequested(false)
        }
    }

    private func observeRecorderRecordingState() {
        recorder.$isRecording
            .dropFirst()
            .sink { [weak self] isRecording in
                guard let self else { return }
                if isRecording {
                    if self.pendingRecordingAttempt?.ownership == .webinar {
                        self.captions.beginWebinar(on: self.recorder)
                        return
                    }
                    self.captions.beginIfRequested(on: self.recorder, automaticTeamsCaptions:
                        self.teamsAutoLiveTranscriptEnabled && self.pendingRecordingAttempt?.ownership == .teamsAutomatic)
                    return
                }
                self.captions.endRecording()
                self.captions.glossary.resetMeeting()
                self.microphoneSwitchMessage = nil
                self.invalidateStorageMonitoring()
                self.stopRecordingHealthMonitoring()
                self.invalidateTeamsScreenRefresh()
                self.invalidateTeamsScreenCaptureIntent()
                self.isTeamsScreenCaptureRequested = false
                self.activeRecordingReadinessWarnings = []
                self.recordingPreflightState = .idle
                self.clearTestRecordingRuntimeState()
                self.completeAutomaticStopIntent()
                self.restartTeamsScreenRefreshIfNeeded()
                guard let ownership = self.recordingOwnership else { return }
                self.recordingOwnership = nil
                if ownership == .teamsAutomatic {
                    self.teamsAutoMeetingCoordinator.suppressUntilMeetingEnd()
                }
            }
            .store(in: &cancellables)
    }

    private func prepareStorageForNewRecording(in folder: URL) async -> Bool {
        invalidateStorageMonitoring(resetAllowance: true)
        let check = await storageCapacityCheck(for: folder)
        switch check {
        case .decision(.normal):
            return true
        case .decision(.warn):
            storageWarningMessage = "Low storage space: less than 5 GB available."
            return true
        case .decision(.audioOnly):
            let reason = "Screen capture disabled: less than 1 GB available. Audio recording can continue."
            isScreenCaptureAllowedByStorage = false
            screenCaptureStorageRestrictionReason = reason
            storageWarningMessage = reason
            return true
        case .decision(.stop):
            statusMessage = "Recording cannot start: less than 256 MB available."
            return false
        case .unavailable(let description):
            storageWarningMessage = "Storage check unavailable: \(description). Recording can continue."
            return true
        }
    }

    private func startStorageMonitoring(folder: URL) {
        guard recorder.isRecording else { return }
        storageMonitorTask?.cancel()
        storageMonitorGeneration &+= 1
        let generation = storageMonitorGeneration
        let tick = storageMonitorTick
        storageMonitorTask = Task(priority: .utility) { [weak self, tick] in
            while !Task.isCancelled {
                await tick()
                guard !Task.isCancelled, let self else { return }
                await self.runStorageMonitorCheck(
                    generation: generation,
                    folder: folder
                )
            }
        }
    }

    private func runStorageMonitorCheck(generation: UInt64, folder: URL) async {
        let check = await storageCapacityCheck(for: folder)
        guard generation == storageMonitorGeneration, recorder.isRecording else { return }

        switch check {
        case .decision(.normal):
            return
        case .decision(.warn):
            storageWarningMessage = "Low storage space: less than 5 GB available."
        case .decision(.audioOnly):
            let reason = "Screen capture disabled: less than 1 GB available. Audio recording can continue."
            isScreenCaptureAllowedByStorage = false
            screenCaptureStorageRestrictionReason = reason
            storageWarningMessage = reason
            if webinarWindow != nil {
                statusMessage = "Low storage. Saving webinar now."
                stopCaptureLifecycle(playAfterStop: false, reason: .captureEnded)
                return
            }
            invalidateTeamsScreenCaptureIntent()
            isTeamsScreenCaptureRequested = false
            await recorder.setScreenCaptureRequested(false)
            guard generation == storageMonitorGeneration, recorder.isRecording else { return }
            statusMessage = "Low storage: screen capture disabled; audio recording continues."
        case .decision(.stop):
            statusMessage = "Low storage: finalizing recording safely."
            stopCaptureLifecycle(playAfterStop: false)
        case .unavailable(let description):
            storageWarningMessage = "Storage check unavailable: \(description). Recording can continue."
            statusMessage = storageWarningMessage ?? statusMessage
        }
    }

    private func storageCapacityCheck(for folder: URL) async -> StorageCapacityCheck {
        let policy = storagePolicy
        let provider = volumeCapacityProvider
        return await Task.detached(priority: .utility) {
            do {
                let availableBytes = try provider.availableBytes(onVolumeContaining: folder)
                return .decision(policy.decision(availableBytes: availableBytes))
            } catch {
                return .unavailable(error.localizedDescription)
            }
        }.value
    }

    private func invalidateStorageMonitoring(resetAllowance: Bool = false) {
        storageMonitorGeneration &+= 1
        storageMonitorTask?.cancel()
        storageMonitorTask = nil
        guard resetAllowance else { return }
        isScreenCaptureAllowedByStorage = true
        screenCaptureStorageRestrictionReason = nil
        storageWarningMessage = nil
    }
}

private enum RecordingStopReason {
    case requested, meetingEnded, captureEnded
}

private enum StorageCapacityCheck: Sendable {
    case decision(RecordingStorageDecision)
    case unavailable(String)
}

extension AppModel {
    func setAutoDotEnabled(_ enabled: Bool) {
        guard enabled != (autoDotSince != nil) else { return }
        if enabled {
            guard codexPostCallEnabled, teamsPostMeetingEnabled, !privacyModeEnabled else { return }
            let since = Date().timeIntervalSince1970
            defaults.set(since, forKey: "teamsAstraDotSince")
            autoDotSince = since
        } else {
            if let since = autoDotSince {
                do { try dotSharingFeature.store.revokeAutomatic(through: since) }
                catch { statusMessage = "未能撤回 Your dot 待送項目，請檢查本機佇列。" }
            }
            defaults.removeObject(forKey: "teamsAstraDotSince")
            autoDotSince = nil
        }
    }

    func setCodexPostCallEnabled(_ enabled: Bool) {
        guard enabled != codexPostCallEnabled else { return }
        if enabled {
            guard teamsPostMeetingEnabled, !privacyModeEnabled else { return }
            let since = Date().timeIntervalSince1970
            defaults.set(since, forKey: "teamsCodexPostCallSince")
            codexPostCallSince = since
        } else {
            dsh.enable(false)
            setAutoDotEnabled(false)
            if postMeetingRunning?.codexAuthorization != nil { pauseRunningPostMeeting() }
            // A delayed publication from the previous mode cannot switch destinations.
            defaults.set(Date(), forKey: "teamsPostMeetingEnabledSince")
            defaults.removeObject(forKey: "teamsCodexPostCallSince")
            codexPostCallSince = nil
        }
        schedulePostMeetingWork()
    }

    func setTeamsPostMeetingEnabled(_ enabled: Bool) {
        guard enabled != teamsPostMeetingEnabled else { return }
        if enabled {
            defaults.set(Date(), forKey: "teamsPostMeetingEnabledSince")
        } else {
            pauseRunningPostMeeting()
            setCodexPostCallEnabled(false)
            setAutoTeamsNotesEnabled(false)
            if let id = notesRunningID { cancelTeamsNotes(id) }
        }
        defaults.set(enabled, forKey: "teamsPostMeetingEnabled")
        teamsPostMeetingEnabled = enabled
        refreshPostMeetingJobs()
        schedulePostMeetingWork()
    }

    private func refreshPostMeetingJobs() {
        let jobs = postMeetingQueue.jobs(in: outputFolder)
        dsh.register(jobs, codex: codexPostCallSince)
        let current = jobs.filter {
            $0.stage != .completed && $0.stage != .skipped
        }
        if postMeetingJobs != current { postMeetingJobs = current }
    }

    private func changePostMeetingStage(_ stage: TeamsPostMeetingStage, _ job: TeamsPostMeetingJob,
                                        message: String? = nil, committed: TranscriptDocumentRevision? = nil) throws {
        let autoDot = stage == .ready && job.codexAuthorization != nil &&
            autoDotSince.map { job.meetingStart.timeIntervalSince1970 >= $0 } == true
        try postMeetingQueue.setStage(stage, for: job.id, in: outputFolder, errorMessage: message,
                                      queuedNotes: stage == .ready ? queuedNotes(for: job, committed: committed) : nil,
                                      pendingDotSHA: autoDot ? committed?.sha256 : nil, astraSHA: committed?.sha256)
        if stage == .needsAttention { reportProcessingFailure(job.id) }
        refreshPostMeetingJobs()
    }

    private func pauseRunningPostMeeting() {
        guard let running = postMeetingRunning else { return }
        postMeetingRunning = nil
        if transcribingSessionID == running.folderURL { transcriptionFeature.cancel() }
        do { try changePostMeetingStage(.pending, running) }
        catch { statusMessage = error.localizedDescription }
    }

    private func monitorDotFailures() {
        guard dotSharingFeature.pluginHandoffAvailable else { return }
        receiptMonitor = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard self != nil else { return }
                await self?.checkDotFailures()
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
            }
        }
    }

    private func checkDotFailures() async {
        guard defaults.bool(forKey: RecordingAlerts.key), !privacyModeEnabled else { return }
        let ids = postMeetingJobs.compactMap { $0.dotRequestID }
        guard !ids.isEmpty else { return }
        let store = dotSharingFeature.store
        let failed = await Task.detached(priority: .utility) { try? store.failedRequests(ids: ids) }.value
        guard !isShutDown, !privacyModeEnabled, let failed, !failed.isEmpty else { return }
        for job in postMeetingJobs {
            if let id = job.dotRequestID, failed.contains(id) { reportProcessingFailure(job.id) }
        }
    }

    private func reportProcessingFailure(_ id: UUID) {
        guard reportedProcessingFailures.insert(id).inserted else { return }
        RecordingAlerts.notifyPostMeetingFailure(id: id, defaults: defaults)
    }

    func manualAstraCommitted(session: RecordingSession, revision: TranscriptDocumentRevision, mediaSHA: String? = nil) {
        guard !isShutDown, teamsPostMeetingEnabled, let since = handoffSince, let codex = codexPostCallSince,
              privacyModePolicy.admitThirdPartyProcessing() == .allowed else { return }
        do {
            try postMeetingQueue.rememberManualAstra(session: session, revision: revision,
                dotSince: since, codexSince: codex, mediaSHA: mediaSHA)
            schedulePostMeetingWork()
        } catch {
            statusMessage = "Could not save the Astra handoff. Check the Dot queue."
            reportProcessingFailure(UUID())
        }
    }

    private func schedulePostMeetingWork() {
        guard !isShutDown, postMeetingTask == nil,
              postMeetingRunning != nil || (teamsPostMeetingEnabled && !postMeetingJobs.isEmpty) else { return }
        postMeetingTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return }
            self.postMeetingTask = nil
            do { try self.advancePostMeetingWork() }
            catch {
                self.statusMessage = error.localizedDescription
                if let id = self.postMeetingJobs.first?.id { self.reportProcessingFailure(id) }
            }
        }
    }

    private func advancePostMeetingWork() throws {
        guard teamsPostMeetingEnabled, recordingDestinationState == .ready else { return }
        defer { startNextTeamsNotes() }
        if let running = postMeetingRunning {
            guard transcribingSessionID != running.folderURL else { return }
            postMeetingRunning = nil
            if postMeetingQueue.jobIsCurrent(running, in: outputFolder),
               TeamsPostMeetingTranscriptSource.resolve(in: running.folderURL) == .canonical,
               running.codexAuthorization == nil || postMeetingCommittedRevision != nil {
                try changePostMeetingStage(.ready, running, committed: postMeetingCommittedRevision)
            } else if privacyModePolicy.isEnabled {
                try changePostMeetingStage(.pending, running)
            } else {
                try changePostMeetingStage(.needsAttention, running, message: lastTranscriptionStatus)
            }
        }
        if let since = handoffSince, let codex = codexPostCallSince,
           privacyModePolicy.admitThirdPartyProcessing() == .allowed {
            do {
                if try postMeetingQueue.reconcileAstra(in: outputFolder, dotSince: since,
                        codexSince: codex, store: dotSharingFeature.store,
                    dotEnabledSince: autoDotSince, dotEnabled: autoDotSince != nil) {
                    let previous = Set(postMeetingJobs.filter { $0.stage == .needsAttention }.map(\.id))
                    refreshPostMeetingJobs()
                    for job in postMeetingJobs where job.stage == .needsAttention && !previous.contains(job.id) {
                        reportProcessingFailure(job.id)
                    }
                }
            } catch {
                statusMessage = "Could not verify the Astra handoff. Check the Dot queue."
                if let id = postMeetingJobs.first?.id { reportProcessingFailure(id) }
            }
            for job in postMeetingJobs where autoDotSince != nil && job.stage == .ready && job.pendingDotSHA != nil {
                do {
                    guard let digest = job.pendingDotSHA, let id = try postMeetingQueue.enqueueAstraForDot(
                        job, workspace: outputFolder, committedSHA: digest, dotSince: autoDotSince,
                        codexSince: codexPostCallSince, instructions: housekeepingInstructions, store: dotSharingFeature.store)
                    else {
                        if job.codexAuthorization == codex && job.meetingStart.timeIntervalSince1970 >= since {
                            reportProcessingFailure(job.id)
                        }
                        continue
                    }
                    try postMeetingQueue.recordDotRequest(id, for: job, in: outputFolder)
                    refreshPostMeetingJobs()
                    statusMessage = "Astra transcript queued for Your dot."
                } catch {
                    refreshPostMeetingJobs()
                    reportProcessingFailure(job.id)
                    statusMessage = "Could not verify Your dot queue status. Check the outbox before resending."
                }
            }
        }
        for job in postMeetingJobs where job.stage == .pending {
            guard postMeetingQueue.jobIsCurrent(job, in: outputFolder) else {
                try changePostMeetingStage(.needsAttention, job, message: "The original recording is no longer available.")
                continue
            }
            let source = TeamsPostMeetingTranscriptSource.resolve(in: job.folderURL)
            if !job.isWebinar && (source == .canonical || (job.codexAuthorization == nil && source == .completedLive)) {
                try changePostMeetingStage(.ready, job)
                continue
            }
            if let authorization = job.codexAuthorization,
               authorization != codexPostCallSince || job.meetingStart.timeIntervalSince1970 < authorization ||
               job.createdAt.timeIntervalSince1970 < authorization {
                try changePostMeetingStage(.needsAttention, job, message: "Codex permission changed. Use Transcribe in Recordings for this meeting.")
                continue
            }
            guard !privacyModePolicy.isEnabled, transcribingSessionID == nil,
                  transcriptionRequestDraft == nil, !isImportingAudioForTranscription else { continue }
            let session = RecordingSessionStore.session(for: job.folderURL, recordingURL: job.recordingURL)
            try changePostMeetingStage(.transcribing, job)
            postMeetingRunning = job
            postMeetingCommittedRevision = nil
            transcriptionFeature.startPostMeeting(session: session, job: job, workspace: outputFolder) { [weak self] revision in
                guard self?.postMeetingRunning?.id == job.id else { return }
                self?.postMeetingCommittedRevision = revision
            }
            if transcribingSessionID == nil { schedulePostMeetingWork() }
            return
        }
    }

    func handoffJobs() -> [TeamsPostMeetingJob] {
        guard !privacyModeEnabled else { return [] }
        return postMeetingQueue.jobs(in: outputFolder).filter { $0.dotRequestID != nil || $0.pendingDotSHA != nil || $0.astraCommitSHA != nil }
    }

    func retryDotHandoff() { schedulePostMeetingWork() }

    func skipPostMeeting(_ id: UUID) {
        guard !confirmingPostMeeting.contains(id), let job = postMeetingJobs.first(where: { $0.id == id }) else { return }
        if postMeetingRunning?.id == id { pauseRunningPostMeeting() }
        if notesRunningID == id { cancelTeamsNotes(id) }
        do { try changePostMeetingStage(.skipped, job); schedulePostMeetingWork() }
        catch { statusMessage = error.localizedDescription }
    }

    func retryPostMeeting(_ id: UUID) {
        guard teamsPostMeetingEnabled, let job = postMeetingJobs.first(where: { $0.id == id && $0.stage == .needsAttention }) else { return }
        do { try changePostMeetingStage(.pending, job); schedulePostMeetingWork() }
        catch { statusMessage = error.localizedDescription }
    }

    func postMeetingTranscript(_ id: UUID) throws -> String {
        guard let job = postMeetingJobs.first(where: { $0.id == id && $0.stage == .ready }),
              postMeetingQueue.jobIsCurrent(job, in: outputFolder) else { throw DotSharingError.unavailable }
        let text = try job.reviewTranscript()
        guard postMeetingQueue.jobIsCurrent(job, in: outputFolder) else { throw DotSharingError.unavailable }
        return text
    }

    func setAutoTeamsNotesEnabled(_ enabled: Bool) {
        guard autoTeamsNotesEnabled != enabled else { return }
        if enabled {
            guard teamsPostMeetingEnabled, !privacyModeEnabled else { return }
            defaults.set(Date(), forKey: "teamsAutoNotesSince")
        } else {
            defaults.removeObject(forKey: "teamsAutoNotesSince")
            if let active = notesRunningID { cancelTeamsNotes(active) }
            for job in postMeetingJobs where job.notes?.phase == .queued {
                cancelTeamsNotes(job.id)
            }
        }
        autoTeamsNotesEnabled = enabled
        defaults.set(enabled, forKey: "teamsAutoNotesEnabled")
    }

    private func allowsAutoNotes(_ job: TeamsPostMeetingJob) -> Bool {
        guard !job.isWebinar, teamsPostMeetingEnabled, autoTeamsNotesEnabled,
              let since = defaults.object(forKey: "teamsAutoNotesSince") as? Date else { return false }
        return job.meetingStart >= since && job.createdAt >= since
    }

    // A raw file and manifest make an edited transcript available for review, but
    // only the current ASR attempt or matching live marker can authorize automation.
    private func queuedNotes(for job: TeamsPostMeetingJob, committed: TranscriptDocumentRevision?) -> TeamsNotesState? {
        guard allowsAutoNotes(job), postMeetingQueue.jobIsCurrent(job, in: outputFolder),
              let snapshot = try? TeamsPostMeetingTranscriptSource.reviewDocument(in: job.folderURL),
              snapshot.revision == committed ||
                TeamsPostMeetingTranscriptSource.matchesCompletedLive(snapshot.revision, in: job.folderURL),
              postMeetingQueue.jobIsCurrent(job, in: outputFolder) else { return nil }
        return .init(phase: .queued, template: teamsNotesTemplate, sourceDigest: TeamsNotesState.digest(snapshot.data),
                     verifiedSourceSHA256: snapshot.revision.sha256)
    }

    private func startNextTeamsNotes() {
        guard !isShutDown, notesRunningID == nil, !privacyModeEnabled, recordingDestinationState == .ready else { return }
        guard let job = postMeetingJobs.first(where: {
            $0.stage == .ready && $0.notes?.phase == .queued && !confirmingPostMeeting.contains($0.id) && allowsAutoNotes($0)
        }), let notes = job.notes else { return }
        // Older queues captured unverified digests. Require manual review for those.
        guard notes.verifiedSourceSHA256 == "sha256:" + notes.sourceDigest else {
            cancelTeamsNotes(job.id)
            return
        }
        runTeamsNotes(job.id, template: notes.template, expectedDigest: notes.sourceDigest)
    }

    private func updateNotes(_ notes: TeamsNotesState, for job: TeamsPostMeetingJob) throws {
        try postMeetingQueue.setNotes(notes, for: job, in: outputFolder)
        refreshPostMeetingJobs()
    }

    func postMeetingNotes(_ id: UUID) throws -> String {
        guard let job = postMeetingJobs.first(where: { $0.id == id && $0.stage == .ready }),
              let notes = job.notes else { throw DotSharingError.unavailable }
        let draft = try notes.read(in: job.folderURL, source: postMeetingTranscript(id))
        guard postMeetingQueue.jobIsCurrent(job, in: outputFolder) else { throw DotSharingError.unavailable }
        return draft
    }

    func cancelTeamsNotes(_ id: UUID) {
        guard let job = postMeetingJobs.first(where: { $0.id == id }), var notes = job.notes,
              notes.phase == .generating || notes.phase == .queued else { return }
        if notesRunningID == id {
            notesTask?.cancel()
            notesTask = nil
            notesRunningID = nil
        }
        notes.phase = .failed
        notes.message = "Cancelled. The original transcript is unchanged."
        do { try updateNotes(notes, for: job) }
        catch { statusMessage = error.localizedDescription }
        schedulePostMeetingWork()
    }

    func runTeamsNotes(_ id: UUID, template: TeamsNotesTemplate, expectedDigest: String? = nil) {
        guard !isShutDown, !privacyModeEnabled, !privacyModePolicy.isEnabled, notesRunningID == nil,
              recordingDestinationState == .ready, !confirmingPostMeeting.contains(id),
              let job = postMeetingJobs.first(where: { $0.id == id && $0.stage == .ready }) else { return }
        var state = TeamsNotesState(phase: .generating, template: template, sourceDigest: expectedDigest ?? "")
        let source: String
        do {
            source = try postMeetingTranscript(id)
            let digest = TeamsNotesState.digest(Data(source.utf8))
            guard expectedDigest == nil || expectedDigest == digest else { throw DotSharingError.unavailable }
            state = .init(phase: .generating, template: template, sourceDigest: digest)
            try updateNotes(state, for: job)
        } catch {
            state.phase = .failed
            state.message = "The transcript changed or is unavailable. Review it before retrying."
            do { try updateNotes(state, for: job); schedulePostMeetingWork() }
            catch { statusMessage = error.localizedDescription }
            return
        }
        notesRunningID = id
        notesTask = Task { @MainActor [weak self, notesGenerator, privacyModePolicy] in
            guard !Task.isCancelled, let self, self.notesRunningID == id else { return }
            defer {
                if !Task.isCancelled {
                    self.notesTask = nil
                    self.notesRunningID = nil
                    self.schedulePostMeetingWork()
                }
            }
            do {
                let body = try await notesGenerator(source, job.language, template, privacyModePolicy)
                try Task.checkCancellation()
                guard !self.isShutDown, !privacyModePolicy.isEnabled, self.notesRunningID == id,
                      try self.postMeetingTranscript(id).utf8.elementsEqual(source.utf8) else {
                    throw DotSharingError.unavailable
                }
                try state.save(body, for: job)
            } catch {
                guard !Task.isCancelled else { return }
                state.phase = .failed
                state.message = (error as? CodexCaptionReviewError)?.errorDescription
                    ?? "Unable to save notes. Verify the recording and transcript before retrying."
            }
            do { try self.updateNotes(state, for: job) }
            catch { self.statusMessage = error.localizedDescription }
        }
    }

    func confirmPostMeeting(_ id: UUID, expectedTranscript: String, usingNotes: Bool = false) async -> Bool {
        guard !privacyModePolicy.isEnabled else {
            statusMessage = PrivacyModePolicy.localOnlyMessage
            return false
        }
        guard let job = postMeetingJobs.first(where: { $0.id == id && $0.stage == .ready }),
              !usingNotes || !job.isWebinar,
              confirmingPostMeeting.insert(id).inserted else { return false }
        defer { confirmingPostMeeting.remove(id); schedulePostMeetingWork() }
        let workspace = outputFolder
        do {
            let text = try usingNotes ? postMeetingNotes(id) : postMeetingTranscript(id)
            guard text.utf8.elementsEqual(expectedTranscript.utf8) else {
                statusMessage = "The transcript changed. Reopen the preview before sharing."
                return false
            }
            let session = RecordingSessionStore.session(for: job.folderURL, recordingURL: job.recordingURL)
            let request = try DotShareRequest.make(title: session.displayName, meetingStart: job.meetingStart,
                timeZoneID: job.timezoneID, instructions: housekeepingInstructions, transcript: text)
            if notesRunningID == id { cancelTeamsNotes(id) }
            if !usingNotes, let existing = job.dotRequestID,
               let saved = try? dotSharingFeature.store.readRequest(id: existing),
               saved.transcript.utf8.elementsEqual(text.utf8), saved.instructions == request.instructions {
                try postMeetingQueue.completeManualHandoff(job, requestID: existing, in: workspace)
                refreshPostMeetingJobs()
                statusMessage = "呢個版本已經交畀 Your dot，唔會重複排隊。"
                return true
            }
            let result = await dotSharingFeature.handoffConfirmed(request, sourceFolder: usingNotes ? nil : job.folderURL,
                                                                  webinar: job.isWebinar)
            statusMessage = result.message
            guard result.accepted else { return false }
            try postMeetingQueue.completeManualHandoff(job,
                requestID: result.route == .pluginOutbox && !usingNotes ? result.requestID : nil, in: workspace)
            refreshPostMeetingJobs()
            return true
        } catch {
            statusMessage = error.localizedDescription
            return false
        }
    }
}

extension AppModel {
    var webinarRoute: WebinarRoute {
        WebinarRoute(codex: teamsPostMeetingEnabled && codexPostCallEnabled,
                     dot: autoDotSince != nil, privacy: privacyModeEnabled)
    }

    @discardableResult
    func scheduleWebinar(_ window: WebinarWindow, start: Date? = nil, preview: Bool = false) -> Bool {
        guard !isShutDown, webinarSchedule == nil, webinarWindow == nil,
              !recorder.isRecording, !isCaptureLifecycleWorking,
              WebinarWindow.supports(window.bundleIdentifier) else { return false }
        let now = Date()
        if let start, start <= now || preview { return false }
        let plan = WebinarSchedule(window: window, deadline: .init(start: start ?? now))
        webinarIssue = nil
        webinarActivity = WebinarActivity()
        webinarSchedule = plan
        if start == nil {
            runWebinar(plan, preview: preview)
        } else {
            webinarTimer = Task { @MainActor [weak self] in
                while !Task.isCancelled, self?.webinarSchedule?.id == plan.id {
                    let remaining = plan.deadline.start.timeIntervalSinceNow
                    if remaining <= 0 {
                        self?.runWebinar(plan, preview: false)
                        return
                    }
                    do { try await Task.sleep(for: .seconds(min(remaining, 5))) }
                    catch { return }
                }
            }
        }
        return true
    }

    func cancelWebinarSchedule() {
        webinarTimer?.cancel()
        webinarTimer = nil
        webinarSchedule = nil
        if webinarWindow == nil { webinarActivity = nil }
        webinarIssue = nil
    }

    private func runWebinar(_ plan: WebinarSchedule, preview: Bool) {
        guard !isShutDown, webinarSchedule?.id == plan.id else { return }
        let decision = plan.deadline.evaluate(at: Date(), busy: recorder.isRecording || isCaptureLifecycleWorking)
        webinarSchedule = nil
        webinarTimer = nil
        guard decision == .start else {
            webinarActivity = nil
            webinarIssue = decision == .busy ? "Webinar did not start. Another recording or operation is active."
                : "Webinar start time was missed. Choose the window again."
            RecordingAlerts.notify()
            return
        }
        invalidateRecordingPreflight()
        activeRecordingReadinessWarnings = []
        teamsAutoMeetingCoordinator.manualRecordingStarted()
        clearTeamsOpeningAudio()
        invalidateTeamsScreenRefresh()
        webinarWindow = plan.window
        webinarPreview = preview
        beginRecording(ownership: .webinar, requestPermissions: false)
    }

    private func finishWebinar(issue: String?) {
        webinarWindow = nil
        webinarActivity = nil
        webinarPreview = false
        webinarIssue = webinarIssue ?? issue
        if webinarIssue != nil { RecordingAlerts.notify(stopped: true) }
        guard !isShutDown else { return }
        restartTeamsScreenRefreshIfNeeded()
    }
}
