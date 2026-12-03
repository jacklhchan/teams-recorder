import SwiftUI

enum APIKeyStatus: Equatable {
    case present
    case absent
    case unavailable
}

@MainActor
final class AIProviderSettingsModel: ObservableObject {
    @Published var selectedProviderKind: AIProviderKind = .openAICompatible {
        didSet { selectProvider(from: oldValue) }
    }
    @Published var baseURLText = "" { didSet { invalidateConnectionTest() } }
    @Published var groupIDText = "" { didSet { invalidateConnectionTest() } }
    @Published var apiKeyReplacement = "" { didSet { invalidateConnectionTest() } }
    @Published var asrModel = "" { didSet { invalidateConnectionTest() } }
    @Published var llmModel = "" { didSet { invalidateConnectionTest() } }
    @Published var language = MeetingLanguage.cantonese.rawValue { didSet { invalidateConnectionTest() } }
    @Published var prompt = "" { didSet { invalidateConnectionTest() } }
    @Published var meetingIntelligencePrompt = "" { didSet { invalidateConnectionTest() } }
    @Published private(set) var discoveredModels: [String] = []
    @Published private(set) var apiKeyStatus: APIKeyStatus = .absent
    @Published private(set) var hasSavedProfile = false
    @Published private(set) var isTesting = false
    @Published private(set) var status = "Not configured"
    @Published private(set) var statusIsError = false

    /// Delivers exactly once for each repository save that has committed. A
    /// later API-key status lookup is presentation-only and cannot suppress it.
    var onProviderSettingsSaved: ((ProviderSettingsSaved) -> Void)? {
        get { providerSettingsSavedCallback }
        set { replaceProviderSettingsSavedObserver(with: newValue) }
    }

    var hasStoredAPIKey: Bool { apiKeyStatus == .present }
    var canRemoveAPIKey: Bool { apiKeyStatus != .absent }
    var providerKinds: [AIProviderKind] { [.hktGenAI, .openAICompatible] }
    var languages: [MeetingLanguage] { MeetingLanguage.allCases }

    var selectedLanguage: MeetingLanguage {
        get { MeetingLanguage(rawValue: language) ?? .cantonese }
        set { language = newValue.rawValue }
    }

    var resolvedHKTURLText: String {
        OpenAICompatibleProviderProfile.hktBaseURLPrefix + groupIDText + "/openai"
    }

    var apiKeyFieldLabel: String {
        switch apiKeyStatus {
        case .present: "API Key (saved)"
        case .absent: "API Key (optional)"
        case .unavailable: "API Key (status unavailable)"
        }
    }

    private struct Draft: Equatable {
        var baseURLText = ""
        var groupIDText = ""
        var asrModel = ""
        var llmModel = ""
        var language = ""
        var prompt = ""
        var meetingIntelligencePrompt = ""

        static func blank(for kind: AIProviderKind) -> Self {
            switch kind {
            case .openAICompatible:
                Self(language: MeetingLanguage.cantonese.rawValue)
            case .hktGenAI:
                Self(
                    asrModel: "private-ai/whisper-large-v3-cantonese-v2",
                    llmModel: "gpt-5.5",
                    language: MeetingLanguage.cantonese.rawValue
                )
            }
        }

        init(profile: OpenAICompatibleProviderProfile) {
            baseURLText = profile.baseURL.absoluteString
            groupIDText = profile.groupID ?? ""
            asrModel = profile.asrModel
            llmModel = profile.llmModel
            language = profile.language
            prompt = profile.prompt
            meetingIntelligencePrompt = profile.meetingIntelligencePrompt
        }

        init(
            baseURLText: String = "", groupIDText: String = "", asrModel: String = "",
            llmModel: String = "", language: String = "", prompt: String = "",
            meetingIntelligencePrompt: String = ""
        ) {
            self.baseURLText = baseURLText
            self.groupIDText = groupIDText
            self.asrModel = asrModel
            self.llmModel = llmModel
            self.language = language
            self.prompt = prompt
            self.meetingIntelligencePrompt = meetingIntelligencePrompt
        }
    }

    private struct StartupMigrationRequest {
        let settingsURL: URL
        let generation: UInt64
        let repositoryIdentity: ObjectIdentifier
    }

    private struct APIKeyStatusRequest {
        let generation: UInt64
        let kind: AIProviderKind
        let successfulProfileStatus: String
        let repositoryIdentity: ObjectIdentifier
    }

    private let repository: any OpenAICompatibleProviderManaging
    /// Settings owns only the UI projection. This identity proves its saves
    /// target the same mutable repository observed by future ASR/MI jobs.
    let providerRepositoryIdentity: ObjectIdentifier
    private let client: any ProviderConnectionTesting
    private let thirdPartyProcessingAdmission: any ThirdPartyProcessingAdmitting
    private var drafts: [AIProviderKind: Draft] = [:]
    private var replacements: [AIProviderKind: String] = [:]
    private var savedKinds: Set<AIProviderKind> = []
    private var applyingDraft = false
    private var connectionTestGeneration: UInt64 = 0
    private var connectionTestTask: Task<Void, Never>?
    private var startupMigrationGeneration: UInt64 = 0
    private var startupMigrationWorker: Task<Bool, Never>?
    private var startupMigrationTask: Task<Void, Never>?
    private var startupMigrationRequest: StartupMigrationRequest?
    private var startupMigrationPendingRequest: StartupMigrationRequest?
    private var apiKeyStatusGeneration: UInt64 = 0
    private var apiKeyStatusTask: Task<Void, Never>?
    private var apiKeyStatusWorker: Task<Result<Bool, Error>, Never>?
    private var apiKeyStatusPendingRequest: APIKeyStatusRequest?
    private var providerSettingsSavedToken: UUID?
    private var providerSettingsSavedCallback: ((ProviderSettingsSaved) -> Void)?

    init(
        repository: any OpenAICompatibleProviderManaging,
        client: any ProviderConnectionTesting = OpenAICompatibleProviderClient(),
        thirdPartyProcessingAdmission: any ThirdPartyProcessingAdmitting =
            AlwaysAllowThirdPartyProcessing.shared,
        loadImmediately: Bool = true,
        initialErrorStatus: String? = nil
    ) {
        self.repository = repository
        providerRepositoryIdentity = repository.compositionIdentity
        self.client = client
        self.thirdPartyProcessingAdmission = thirdPartyProcessingAdmission
        if loadImmediately { reload() }
        if let initialErrorStatus {
            status = initialErrorStatus
            statusIsError = true
        }
    }

    /// Composition-only identity used to prove all provider egress boundaries
    /// share AppModel's retained Privacy Mode policy.
    var thirdPartyProcessingAdmissionIdentity: ObjectIdentifier {
        ObjectIdentifier(thirdPartyProcessingAdmission as AnyObject)
    }

    func save() {
        invalidateConnectionTest()
        do {
            let profile = try draftProfile()
            try repository.save(
                profile: profile,
                replacementAPIKey: apiKeyReplacement.isEmpty ? nil : apiKeyReplacement
            )
            onProviderSettingsSaved?(.init(profileRevision: UUID()))
            savedKinds.insert(selectedProviderKind)
            drafts[selectedProviderKind] = Draft(profile: profile)
            apply(draft: drafts[selectedProviderKind]!)
            replacements[selectedProviderKind] = ""
            apiKeyReplacement = ""
            hasSavedProfile = true
            updateAPIKeyStatus(after: "Provider settings saved")
        } catch {
            hasSavedProfile = savedKinds.contains(selectedProviderKind)
            present(error)
        }
    }

    @discardableResult
    func observeProviderSettingsSaved(
        _ observer: @escaping (ProviderSettingsSaved) -> Void
    ) -> UUID {
        let token = UUID()
        providerSettingsSavedToken = token
        providerSettingsSavedCallback = observer
        return token
    }

    func removeProviderSettingsSavedObserver(_ token: UUID) {
        guard providerSettingsSavedToken == token else { return }
        providerSettingsSavedToken = nil
        providerSettingsSavedCallback = nil
    }

    func removeAPIKey() {
        invalidateConnectionTest()
        invalidateAPIKeyStatusRead()
        do {
            try repository.removeAPIKey(for: selectedProviderKind)
            replacements[selectedProviderKind] = ""
            apiKeyReplacement = ""
            apiKeyStatus = .absent
            status = "API key removed"
            statusIsError = false
        } catch {
            if apiKeyStatus != .present { apiKeyStatus = .unavailable }
            present(error, fallback: "Could not remove API key.")
        }
    }

    private func replaceProviderSettingsSavedObserver(
        with observer: ((ProviderSettingsSaved) -> Void)?
    ) {
        guard let observer else {
            providerSettingsSavedToken = nil
            providerSettingsSavedCallback = nil
            return
        }
        _ = observeProviderSettingsSaved(observer)
    }

    func testConnection() async {
        guard admitsThirdPartyProcessing() else {
            isTesting = false
            status = PrivacyModePolicy.localOnlyMessage
            statusIsError = false
            return
        }
        let draft: OpenAICompatibleProviderProfile
        do {
            draft = try draftProfile()
        } catch {
            present(error)
            return
        }
        let generation = beginConnectionTest()
        let repository = repository
        let client = client
        let replacement = apiKeyReplacement
        let task = Task { @MainActor [weak self, repository, client] in
            do {
                guard let self,
                      self.acceptsConnectionTestCompletion(generation) else { return }
                let snapshot = try replacement.isEmpty
                    ? repository.snapshot(overriding: draft)
                    : OpenAICompatibleProviderSnapshot.validated(profile: draft, apiKey: replacement)
                guard self.acceptsConnectionTestCompletion(generation) else { return }
                let report = try await client.testConnection(for: snapshot)
                guard !Task.isCancelled,
                      self.acceptsConnectionTestCompletion(generation) else { return }
                self.discoveredModels = report.models
                self.status = report.supportsModelDiscovery
                    ? "Connected; model list available"
                    : "Connected; enter models manually"
                self.statusIsError = false
                self.isTesting = false
                self.connectionTestTask = nil
            } catch {
                guard let self,
                      !Task.isCancelled,
                      self.acceptsConnectionTestCompletion(generation) else { return }
                self.present(error, fallback: "The connection test failed.")
                self.isTesting = false
                self.connectionTestTask = nil
            }
        }
        connectionTestTask = task
        await task.value
    }

    func cancelForPrivacyMode() {
        connectionTestGeneration &+= 1
        connectionTestTask?.cancel()
        connectionTestTask = nil
        startupMigrationGeneration &+= 1
        startupMigrationPendingRequest = nil
        invalidateAPIKeyStatusRead()
        isTesting = false
        status = PrivacyModePolicy.localOnlyMessage
        statusIsError = false
    }

    func performStartupMigration(settingsURL: URL) {
        invalidateConnectionTest()
        invalidateAPIKeyStatusRead()
        startupMigrationGeneration &+= 1
        let request = StartupMigrationRequest(
            settingsURL: settingsURL,
            generation: startupMigrationGeneration,
            repositoryIdentity: providerRepositoryIdentity
        )

        if startupMigrationWorker != nil {
            if startupMigrationRequest?.settingsURL == settingsURL {
                // Re-entry for the same settings source can share the
                // non-cancellable worker; the latest generation owns its UI
                // projection when that worker eventually returns.
                startupMigrationRequest = request
                if startupMigrationPendingRequest != nil {
                    // A re-entry for the current source supersedes a queued
                    // different source; keep only the latest request.
                    startupMigrationPendingRequest = nil
                }
            } else {
                // Keep only the latest different source. It starts after the
                // current worker has actually returned, so blockers cannot
                // accumulate behind an un-cancellable Security call.
                startupMigrationPendingRequest = request
            }
            return
        }
        startStartupMigration(request)
    }

    private func startStartupMigration(_ request: StartupMigrationRequest) {
        startupMigrationRequest = request
        let repository = UncheckedSendable(value: repository)
        let worker: Task<Bool, Never> = Task.detached(priority: .utility) {
            do {
                _ = try repository.value.migrateLegacyIfNeeded(
                    settingsURL: request.settingsURL
                )
                return true
            } catch {
                return false
            }
        }
        startupMigrationWorker = worker
        startupMigrationTask = Task { @MainActor [weak self, worker] in
            let succeeded = await worker.value
            guard let self else { return }
            self.startupMigrationWorker = nil
            self.startupMigrationTask = nil

            if let pending = self.startupMigrationPendingRequest {
                self.startupMigrationPendingRequest = nil
                self.startStartupMigration(pending)
                return
            }

            guard let current = self.startupMigrationRequest,
                  current.settingsURL == request.settingsURL,
                  current.repositoryIdentity == self.providerRepositoryIdentity,
                  self.startupMigrationGeneration == current.generation else {
                return
            }
            guard succeeded else {
                self.status = "Legacy provider settings could not be migrated. Configure the AI provider manually."
                self.statusIsError = true
                return
            }
            self.reload(loadAPIKeyStatusAsynchronously: true)
        }
    }

    func selectDiscoveredASRModel(_ id: String) { selectDiscoveredModel(id) { self.asrModel = id } }
    func selectDiscoveredLLMModel(_ id: String) { selectDiscoveredModel(id) { self.llmModel = id } }

    func reload() {
        reload(loadAPIKeyStatusAsynchronously: false)
    }

    private func reload(loadAPIKeyStatusAsynchronously: Bool) {
        invalidateConnectionTest()
        do {
            var loadedDrafts: [AIProviderKind: Draft] = [:]
            var loadedKinds: Set<AIProviderKind> = []
            for kind in AIProviderKind.allCases {
                if let profile = try repository.loadProfile(for: kind) {
                    loadedDrafts[kind] = Draft(profile: profile)
                    loadedKinds.insert(kind)
                }
            }
            let active = try repository.activeProviderKind()
            drafts = loadedDrafts
            replacements = [:]
            savedKinds = loadedKinds
            applyingDraft = true
            selectedProviderKind = active
            apply(draft: loadedDrafts[active] ?? .blank(for: active))
            applyingDraft = false
            hasSavedProfile = loadedKinds.contains(active)
            let successfulProfileStatus = hasSavedProfile
                ? "Provider settings loaded"
                : "Not configured"
            if loadAPIKeyStatusAsynchronously {
                updateAPIKeyStatusAsynchronously(after: successfulProfileStatus)
            } else {
                updateAPIKeyStatus(after: successfulProfileStatus)
            }
        } catch {
            invalidateAPIKeyStatusRead()
            hasSavedProfile = false
            present(error)
        }
    }

    private func selectProvider(from previous: AIProviderKind) {
        guard !applyingDraft, previous != selectedProviderKind else { return }
        invalidateConnectionTest()
        drafts[previous] = currentDraft()
        replacements[previous] = apiKeyReplacement
        apply(draft: drafts[selectedProviderKind] ?? .blank(for: selectedProviderKind))
        apiKeyReplacement = replacements[selectedProviderKind] ?? ""
        hasSavedProfile = savedKinds.contains(selectedProviderKind)
        updateAPIKeyStatus(after: hasSavedProfile ? "Provider settings loaded" : "Not configured")
    }

    private func currentDraft() -> Draft {
        .init(
            baseURLText: baseURLText, groupIDText: groupIDText, asrModel: asrModel,
            llmModel: llmModel, language: language, prompt: prompt,
            meetingIntelligencePrompt: meetingIntelligencePrompt
        )
    }

    private func apply(draft: Draft) {
        applyingDraft = true
        baseURLText = draft.baseURLText
        groupIDText = draft.groupIDText
        asrModel = draft.asrModel
        llmModel = draft.llmModel
        language = draft.language
        prompt = draft.prompt
        meetingIntelligencePrompt = draft.meetingIntelligencePrompt
        applyingDraft = false
    }

    private func draftProfile() throws -> OpenAICompatibleProviderProfile {
        switch selectedProviderKind {
        case .openAICompatible:
            try OpenAICompatibleProviderProfile.validated(
                baseURLText: baseURLText, asrModel: asrModel, llmModel: llmModel,
                language: language, prompt: prompt,
                meetingIntelligencePrompt: meetingIntelligencePrompt
            )
        case .hktGenAI:
            try OpenAICompatibleProviderProfile.hktValidated(
                groupID: groupIDText, asrModel: asrModel, llmModel: llmModel,
                language: language, prompt: prompt,
                meetingIntelligencePrompt: meetingIntelligencePrompt
            )
        }
    }

    private func present(_ error: Error, fallback: String = "Could not update provider settings.") {
        // Only show messages from known, credential-free error shapes. System
        // errors can include the request URL, local path or server text.
        switch error {
        case let error as ProviderProfileValidationError:
            status = error.localizedDescription
        case let error as ProviderConnectionError:
            status = error.localizedDescription
        case ProviderRepositoryError.invalidAPIKeyEncoding:
            status = "The API key is invalid. Check for blank text or control characters."
        case let error as ProviderRepositoryError:
            status = error.localizedDescription
        case let error as ProviderHTTPTransportError:
            status = error.localizedDescription
        case SecureValueStoreError.operationFailed(_, let code):
            status = "Keychain could not access the provider credential (status \(code))."
        case SecureValueStoreError.missingResultData:
            status = "Keychain did not return the provider credential."
        case let error as URLError:
            switch error.code {
            case .timedOut:
                status = "The provider connection timed out."
            case .notConnectedToInternet, .networkConnectionLost:
                status = "The network is offline or the connection was interrupted."
            case .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost:
                status = "Could not reach the provider. Check the API base URL and network connection."
            case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
                 .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid:
                status = "The secure connection failed. Check the provider’s HTTPS certificate."
            default:
                status = "The network request failed (code \(error.errorCode))."
            }
        case is DecodingError:
            status = "The provider data could not be read. Check its format."
        case let error as CocoaError:
            status = "Could not access provider settings (code \(error.errorCode))."
        default:
            status = fallback
        }
        statusIsError = true
    }

    private func updateAPIKeyStatus(after successfulProfileStatus: String) {
        invalidateAPIKeyStatusRead()
        do {
            apiKeyStatus = try repository.hasAPIKey(for: selectedProviderKind) ? .present : .absent
            status = successfulProfileStatus
            statusIsError = false
        } catch {
            apiKeyStatus = .unavailable
            status = successfulProfileStatus + "; API key status unavailable"
            statusIsError = true
        }
    }

    private func updateAPIKeyStatusAsynchronously(after successfulProfileStatus: String) {
        invalidateAPIKeyStatusRead()
        apiKeyStatusGeneration &+= 1
        let request = APIKeyStatusRequest(
            generation: apiKeyStatusGeneration,
            kind: selectedProviderKind,
            successfulProfileStatus: successfulProfileStatus,
            repositoryIdentity: providerRepositoryIdentity
        )
        apiKeyStatus = .unavailable
        status = successfulProfileStatus + "; checking API key status"
        statusIsError = false

        if apiKeyStatusWorker != nil {
            apiKeyStatusPendingRequest = request
            return
        }
        startAPIKeyStatusRead(request)
    }

    private func startAPIKeyStatusRead(_ request: APIKeyStatusRequest) {
        let repository = UncheckedSendable(value: repository)
        let worker: Task<Result<Bool, Error>, Never> = Task.detached(priority: .utility) {
            do {
                return .success(try repository.value.hasAPIKey(for: request.kind))
            } catch {
                return .failure(error)
            }
        }
        apiKeyStatusWorker = worker
        apiKeyStatusTask = Task { @MainActor [weak self, worker] in
            let result = await worker.value
            guard let self else { return }
            self.apiKeyStatusWorker = nil
            self.apiKeyStatusTask = nil

            if let pending = self.apiKeyStatusPendingRequest {
                self.apiKeyStatusPendingRequest = nil
                self.startAPIKeyStatusRead(pending)
                return
            }

            guard !Task.isCancelled,
                  self.apiKeyStatusGeneration == request.generation,
                  self.selectedProviderKind == request.kind,
                  self.providerRepositoryIdentity == request.repositoryIdentity else {
                return
            }
            self.applyAPIKeyStatus(result, request: request)
        }
    }

    private func applyAPIKeyStatus(
        _ result: Result<Bool, Error>,
        request: APIKeyStatusRequest
    ) {
        switch result {
        case .success(let hasAPIKey):
            apiKeyStatus = hasAPIKey ? .present : .absent
            status = request.successfulProfileStatus
            statusIsError = false
        case .failure:
            apiKeyStatus = .unavailable
            status = request.successfulProfileStatus + "; API key status unavailable"
            statusIsError = true
        }
    }

    private func invalidateAPIKeyStatusRead() {
        apiKeyStatusGeneration &+= 1
        apiKeyStatusPendingRequest = nil
        // A Task.detached Security call cannot be cancelled safely. Keep its
        // handle and completion coordinator until it returns; only the
        // generation fence above invalidates its UI result.
        if apiKeyStatusWorker == nil {
            apiKeyStatusTask?.cancel()
            apiKeyStatusTask = nil
        }
    }

    private func beginConnectionTest() -> UInt64 {
        invalidateConnectionTest()
        isTesting = true
        return connectionTestGeneration
    }

    private func selectDiscoveredModel(_ id: String, apply: () -> Void) {
        guard discoveredModels.contains(id) else { return }
        let discoveredModels = discoveredModels
        apply()
        self.discoveredModels = discoveredModels
    }

    private func invalidateConnectionTest() {
        guard !applyingDraft else { return }
        connectionTestTask?.cancel()
        connectionTestTask = nil
        connectionTestGeneration &+= 1
        isTesting = false
        discoveredModels = []
        status = "Not configured"
        statusIsError = false
    }

    private func admitsThirdPartyProcessing() -> Bool {
        thirdPartyProcessingAdmission.admitThirdPartyProcessing() != .blockedLocalOnly
    }

    private func acceptsConnectionTestCompletion(_ generation: UInt64) -> Bool {
        generation == connectionTestGeneration && admitsThirdPartyProcessing()
    }
}

/// The concrete provider repository owns synchronization for background reads;
/// this wrapper only carries the existing reference across the utility task.
private struct UncheckedSendable<Value>: @unchecked Sendable {
    let value: Value
}
