import Combine
import Foundation

struct TranscriptionFeaturePresentation: Equatable {
    let transcribingSessionID: RecordingSession.ID?
    let transcriptionStatus: String
    let lastTranscriptionSessionID: RecordingSession.ID?
    let lastTranscriptionStatus: String
    let lastTranscriptionDidFail: Bool
    let transcriptURLsBySessionID: [RecordingSession.ID: URL]
    let transcriptLogURLsBySessionID: [RecordingSession.ID: URL]
    let transcriptionStatesBySessionID: [RecordingSession.ID: TranscriptionState]
}

@MainActor
final class TranscriptionFeatureModel: ObservableObject {
    private let coordinator: TranscriptionJobCoordinator
    private let thirdPartyProcessingAdmission: any ThirdPartyProcessingAdmitting
    let publicationSourceID: UUID

    var onManualAstraCommit: ((RecordingSession, TranscriptDocumentRevision, String?) -> Void)?
    var onStatusMessage: ((String) -> Void)? {
        didSet { coordinator.onStatusMessage = isShutdown ? nil : onStatusMessage }
    }
    var onSuccessfulPublication: ((TranscriptPublished) -> Void)? {
        get { successfulPublicationCallback }
        set { replaceSuccessfulPublicationObserver(with: newValue) }
    }

    private var cancellables: Set<AnyCancellable> = []
    private var isShutdown = false
    private var successfulPublicationToken: UUID?
    private var successfulPublicationCallback: ((TranscriptPublished) -> Void)?

    init(
        coordinator: TranscriptionJobCoordinator,
        thirdPartyProcessingAdmission: any ThirdPartyProcessingAdmitting
    ) {
        self.coordinator = coordinator
        self.thirdPartyProcessingAdmission = thirdPartyProcessingAdmission
        publicationSourceID = coordinator.publicationSourceID
        coordinator.objectWillChange
            .sink { [weak self] in self?.objectWillChange.send() }
            .store(in: &cancellables)
    }

    /// Composition-only identity. The coordinator remains the owner of the
    /// gate; PR B uses this to reject an aggregate that would split one
    /// recording session's durable mutations across multiple locks.
    var mutationGate: RecordingSessionMutationGate { coordinator.mutationGate }

    /// Read-only composition identity; the coordinator remains the only ASR
    /// owner of the repository and of immutable per-attempt snapshots.
    var providerRepositoryIdentity: ObjectIdentifier {
        coordinator.providerRepositoryIdentity
    }

    /// Composition-only identity used to verify that AppModel shares one
    /// policy owner across all third-party processing boundaries.
    var thirdPartyProcessingAdmissionIdentity: ObjectIdentifier {
        ObjectIdentifier(thirdPartyProcessingAdmission as AnyObject)
    }

    var presentation: TranscriptionFeaturePresentation {
        .init(
            transcribingSessionID: coordinator.transcribingSessionID,
            transcriptionStatus: coordinator.transcriptionStatus,
            lastTranscriptionSessionID: coordinator.lastTranscriptionSessionID,
            lastTranscriptionStatus: coordinator.lastTranscriptionStatus,
            lastTranscriptionDidFail: coordinator.lastTranscriptionDidFail,
            transcriptURLsBySessionID: coordinator.transcriptURLsBySessionID,
            transcriptLogURLsBySessionID: coordinator.transcriptLogURLsBySessionID,
            transcriptionStatesBySessionID: coordinator.transcriptionStatesBySessionID
        )
    }

    func start(
        session: RecordingSession,
        providerIsConfigured: Bool,
        options: TranscriptionRequestOptions = .init()
    ) {
        guard !isShutdown else { return }
        if thirdPartyProcessingAdmission.admitThirdPartyProcessing() == .blockedLocalOnly {
            onStatusMessage?(PrivacyModePolicy.localOnlyMessage)
            return
        }
        guard options.engine == .codex || providerIsConfigured else {
            onStatusMessage?("Configure and save an AI provider before starting transcription.")
            return
        }
        let input = options.engine == .codex ? ManualAstraInput(session: session) : nil
        coordinator.start(session: session, options: options, admission: thirdPartyProcessingAdmission,
                          onCommittedRevision: { [weak self] revision in
            guard options.engine == .codex, session.metadata.source.isPostMeetingSource else { return }
            guard let input, input == ManualAstraInput(session: session) else {
                self?.onManualAstraCommit?(session, revision, nil)
                return
            }
            Task { @MainActor [weak self] in
                let url = session.recordingURL
                let sha = await Task.detached(priority: .utility) { try? input.digest(at: url) }.value
                self?.onManualAstraCommit?(session, revision, input == ManualAstraInput(session: session) ? sha : nil)
            }
        })
    }

    func startPostMeeting(session: RecordingSession, job: TeamsPostMeetingJob, workspace: URL,
                          manualOptions: TranscriptionRequestOptions? = nil,
                          onCommittedRevision: @escaping (TranscriptDocumentRevision) -> Void) {
        guard !isShutdown else { return }
        guard thirdPartyProcessingAdmission.admitThirdPartyProcessing() == .allowed else {
            onStatusMessage?(PrivacyModePolicy.localOnlyMessage)
            return
        }
        let options = manualOptions ?? TranscriptionRequestOptions(language: job.language,
                                                  engine: job.codexAuthorization == nil ? .provider : .codex)
        guard !job.isWebinar || (job.codexAuthorization != nil && options.engine == .codex) else { return }
        coordinator.start(session: session, options: options, admission: thirdPartyProcessingAdmission,
                          onCommittedRevision: onCommittedRevision) {
            let copy = Task.detached(priority: .utility) {
                try TeamsPostMeetingQueue.stageAudio(for: job, in: workspace)
            }
            return try await withTaskCancellationHandler {
                try await copy.value
            } onCancel: {
                copy.cancel()
            }
        }
    }

    func cancel() { coordinator.cancel() }

    func cancelForPrivacyMode() {
        coordinator.cancelForPrivacyMode()
    }

    func advanceWorkspacePublicationFence(to fence: WorkspacePublicationFence) {
        coordinator.advanceWorkspacePublicationFence(to: fence)
    }

    func replaceLoadedStates(_ states: [RecordingSession.ID: TranscriptionState]) {
        coordinator.replaceLoadedStates(states)
    }

    func clearProjections() { coordinator.clearProjections() }

    func setTranscriptURL(_ url: URL?, for sessionID: RecordingSession.ID) {
        coordinator.setTranscriptURL(url, for: sessionID)
    }

    func setTranscriptLogURL(_ url: URL?, for sessionID: RecordingSession.ID) {
        coordinator.setTranscriptLogURL(url, for: sessionID)
    }

    func removeProjection(for sessionID: RecordingSession.ID) {
        coordinator.removeProjection(for: sessionID)
    }

    @discardableResult
    func observeSuccessfulPublication(
        _ observer: @escaping (TranscriptPublished) -> Void
    ) -> UUID {
        guard !isShutdown else { return UUID() }
        let token = UUID()
        successfulPublicationToken = token
        successfulPublicationCallback = observer
        coordinator.onSuccessfulPublication = observer
        return token
    }

    func removeSuccessfulPublicationObserver(_ token: UUID) {
        guard successfulPublicationToken == token else { return }
        successfulPublicationToken = nil
        successfulPublicationCallback = nil
        coordinator.onSuccessfulPublication = nil
    }

    func shutdown() {
        guard !isShutdown else { return }
        isShutdown = true
        onManualAstraCommit = nil
        coordinator.onStatusMessage = nil
        successfulPublicationToken = nil
        successfulPublicationCallback = nil
        coordinator.onSuccessfulPublication = nil
        cancellables.removeAll()
        coordinator.shutdown()
    }

    private func replaceSuccessfulPublicationObserver(
        with observer: ((TranscriptPublished) -> Void)?
    ) {
        guard let observer, !isShutdown else {
            successfulPublicationToken = nil
            successfulPublicationCallback = nil
            coordinator.onSuccessfulPublication = nil
            return
        }
        _ = observeSuccessfulPublication(observer)
    }
}
