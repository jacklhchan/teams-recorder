import XCTest
@testable import RecorderApp

@MainActor
final class AIProviderSettingsModelTests: XCTestCase {
    func testSavingOtherSettingsPreservesExistingLanguageAndBothPrompts() throws {
        let olderProfile = try OpenAICompatibleProviderProfile.validated(
            baseURLText: "https://api.example.com/v1",
            asrModel: "asr",
            llmModel: "llm",
            language: "en",
            prompt: "stored universal",
            meetingIntelligencePrompt: "keep this guidance"
        )
        let repository = RecordingProviderRepository(profile: olderProfile)
        let model = AIProviderSettingsModel(
            repository: repository,
            client: StubProviderClient()
        )

        model.save()

        XCTAssertEqual(repository.profiles[.openAICompatible]?.language, "en")
        XCTAssertEqual(repository.profiles[.openAICompatible]?.prompt, "stored universal")
        XCTAssertEqual(
            repository.profiles[.openAICompatible]?.meetingIntelligencePrompt,
            "keep this guidance"
        )
    }

    @MainActor
    func testProviderSaveObserverTokenCannotRemoveReplacement() {
        let model = AIProviderSettingsModel(
            repository: RecordingProviderRepository(),
            client: StubProviderClient(),
            loadImmediately: false
        )
        var oldCalls = 0
        var replacementCalls = 0
        let oldToken = model.observeProviderSettingsSaved { _ in oldCalls += 1 }
        let replacementToken = model.observeProviderSettingsSaved { _ in replacementCalls += 1 }

        model.removeProviderSettingsSavedObserver(oldToken)
        XCTAssertNotNil(model.onProviderSettingsSaved)
        model.baseURLText = "https://api.example.com/v1"
        model.asrModel = "asr"
        model.llmModel = "llm"
        model.selectedLanguage = .cantonese
        model.save()
        XCTAssertEqual(oldCalls, 0)
        XCTAssertEqual(replacementCalls, 1)

        model.removeProviderSettingsSavedObserver(replacementToken)
        XCTAssertNil(model.onProviderSettingsSaved)
    }

    func testStartupSelectsActivePresetAndRetainsIndependentDraftsWithoutSaving() throws {
        let generic = try makeProfile()
        let hkt = try OpenAICompatibleProviderProfile.hktValidated(
            groupID: "12345",
            asrModel: "hkt-asr",
            llmModel: "hkt-llm",
            language: "yue",
            prompt: "hkt prompt"
        )
        let repository = RecordingProviderRepository(
            profiles: [.openAICompatible: generic, .hktGenAI: hkt],
            activeKind: .hktGenAI,
            keys: [.openAICompatible: true, .hktGenAI: false]
        )
        let model = AIProviderSettingsModel(repository: repository, client: StubProviderClient())

        XCTAssertEqual(model.selectedProviderKind, .hktGenAI)
        XCTAssertEqual(model.groupIDText, "12345")
        XCTAssertEqual(model.asrModel, "hkt-asr")
        XCTAssertFalse(model.hasStoredAPIKey)

        model.asrModel = "unsaved-hkt-asr"
        model.selectedProviderKind = .openAICompatible
        XCTAssertEqual(model.asrModel, "asr")
        XCTAssertTrue(model.hasStoredAPIKey)
        model.selectedProviderKind = .hktGenAI

        XCTAssertEqual(model.asrModel, "unsaved-hkt-asr")
        XCTAssertEqual(repository.saveCount, 0)
        XCTAssertEqual(repository.activeKind, .hktGenAI)
    }

    func testUnsavedGenericAndHKTDraftsRetainASRAndMeetingIntelligencePromptsIndependently() throws {
        let generic = try OpenAICompatibleProviderProfile.validated(
            baseURLText: "https://api.example.com/v1",
            asrModel: "generic-asr",
            llmModel: "generic-llm",
            language: "yue",
            prompt: "saved generic ASR",
            meetingIntelligencePrompt: "saved generic MI"
        )
        let hkt = try OpenAICompatibleProviderProfile.hktValidated(
            groupID: "42",
            asrModel: "hkt-asr",
            llmModel: "hkt-llm",
            language: "en",
            prompt: "saved hkt ASR",
            meetingIntelligencePrompt: "saved hkt MI"
        )
        let repository = RecordingProviderRepository(
            profiles: [.openAICompatible: generic, .hktGenAI: hkt],
            activeKind: .openAICompatible,
            keys: [:]
        )
        let model = AIProviderSettingsModel(repository: repository, client: StubProviderClient())

        model.prompt = "unsaved generic ASR"
        model.meetingIntelligencePrompt = "unsaved generic MI"
        model.selectedProviderKind = .hktGenAI
        model.prompt = "unsaved hkt ASR"
        model.meetingIntelligencePrompt = "unsaved hkt MI"
        model.selectedProviderKind = .openAICompatible

        assertSensitiveEqual(model.prompt, "unsaved generic ASR")
        assertSensitiveEqual(model.meetingIntelligencePrompt, "unsaved generic MI")
        model.selectedProviderKind = .hktGenAI
        assertSensitiveEqual(model.prompt, "unsaved hkt ASR")
        assertSensitiveEqual(model.meetingIntelligencePrompt, "unsaved hkt MI")
        XCTAssertEqual(repository.saveCount, 0)
    }

    func testSaveAndReloadPreservesSelectedLanguageAndBothPrompts() {
        let repository = RecordingProviderRepository()
        let model = AIProviderSettingsModel(
            repository: repository,
            client: StubProviderClient(),
            loadImmediately: false
        )
        model.baseURLText = "https://api.example.com/v1"
        model.asrModel = "asr"
        model.llmModel = "llm"
        model.selectedLanguage = .english
        model.prompt = "ASR guidance"
        model.meetingIntelligencePrompt = "Summarize decisions"

        model.save()
        model.selectedLanguage = .mandarin
        model.prompt = "discarded ASR"
        model.meetingIntelligencePrompt = "discarded MI"
        model.reload()

        XCTAssertEqual(
            repository.profiles[.openAICompatible]?.language,
            MeetingLanguage.english.rawValue
        )
        assertSensitiveEqual(
            repository.profiles[.openAICompatible]?.prompt,
            "ASR guidance"
        )
        assertSensitiveEqual(
            repository.profiles[.openAICompatible]?.meetingIntelligencePrompt,
            "Summarize decisions"
        )
        XCTAssertEqual(model.selectedLanguage, .english)
        assertSensitiveEqual(model.prompt, "ASR guidance")
        assertSensitiveEqual(model.meetingIntelligencePrompt, "Summarize decisions")
    }

    func testFailedSavePreservesPriorRepositoryPrompts() throws {
        let prior = try OpenAICompatibleProviderProfile.validated(
            baseURLText: "https://api.example.com/v1",
            asrModel: "prior-asr",
            llmModel: "prior-llm",
            language: "yue",
            prompt: "prior ASR",
            meetingIntelligencePrompt: "prior MI"
        )
        let repository = RecordingProviderRepository(profile: prior, saveError: TestError.failed)
        let model = AIProviderSettingsModel(repository: repository, client: StubProviderClient())
        model.prompt = "new ASR"
        model.meetingIntelligencePrompt = "new MI"

        model.save()

        assertSensitiveEqual(repository.profiles[.openAICompatible], prior)
        XCTAssertEqual(repository.saveCount, 0)
        XCTAssertEqual(model.status, "Could not update provider settings.")
    }

    func testPickerKeepsReplacementKeyWithItsUnsavedPresetDraft() throws {
        let generic = try makeProfile()
        let hkt = try OpenAICompatibleProviderProfile.hktValidated(
            groupID: "12345", asrModel: "hkt-asr", llmModel: "hkt-llm",
            language: "yue", prompt: ""
        )
        let repository = RecordingProviderRepository(
            profiles: [.openAICompatible: generic, .hktGenAI: hkt],
            activeKind: .openAICompatible,
            keys: [:]
        )
        let model = AIProviderSettingsModel(repository: repository, client: StubProviderClient())
        model.apiKeyReplacement = "generic-replacement"

        model.selectedProviderKind = .hktGenAI
        XCTAssertEqual(model.apiKeyReplacement, "")
        model.apiKeyReplacement = "hkt-replacement"
        model.selectedProviderKind = .openAICompatible

        XCTAssertEqual(model.apiKeyReplacement, "generic-replacement")
        model.selectedProviderKind = .hktGenAI
        XCTAssertEqual(model.apiKeyReplacement, "hkt-replacement")
        XCTAssertEqual(repository.saveCount, 0)
    }

    func testSaveHKTValidatesGroupIDAndDoesNotTouchGenericProfileOrKey() throws {
        let generic = try makeProfile()
        let repository = RecordingProviderRepository(
            profiles: [.openAICompatible: generic],
            activeKind: .openAICompatible,
            keys: [.openAICompatible: true, .hktGenAI: false]
        )
        let model = AIProviderSettingsModel(repository: repository, client: StubProviderClient())
        model.selectedProviderKind = .hktGenAI
        model.groupIDText = "not-a-number"

        model.save()

        XCTAssertEqual(repository.saveCount, 0)
        XCTAssertEqual(repository.profiles[.openAICompatible], generic)
        XCTAssertTrue(repository.keys[.openAICompatible] ?? false)
        XCTAssertTrue(model.statusIsError)

        model.groupIDText = "123456"
        model.apiKeyReplacement = "hkt-key"
        model.selectedLanguage = .mandarin
        model.prompt = "HKT draft guidance"
        model.save()

        XCTAssertEqual(repository.profiles[.hktGenAI]?.language, MeetingLanguage.mandarin.rawValue)
        assertSensitiveEqual(repository.profiles[.hktGenAI]?.prompt, "HKT draft guidance")
        XCTAssertEqual(repository.saveCount, 1)
        XCTAssertEqual(repository.activeKind, .hktGenAI)
        XCTAssertEqual(repository.profiles[.openAICompatible], generic)
        XCTAssertTrue(repository.keys[.openAICompatible] ?? false)
        XCTAssertTrue(repository.keys[.hktGenAI] ?? false)
    }

    func testRemoveKeyOnlyRemovesSelectedPresetKey() throws {
        let generic = try makeProfile()
        let hkt = try OpenAICompatibleProviderProfile.hktValidated(
            groupID: "12345", asrModel: "hkt-asr", llmModel: "hkt-llm",
            language: "yue", prompt: ""
        )
        let repository = RecordingProviderRepository(
            profiles: [.openAICompatible: generic, .hktGenAI: hkt],
            activeKind: .openAICompatible,
            keys: [.openAICompatible: true, .hktGenAI: true]
        )
        let model = AIProviderSettingsModel(repository: repository, client: StubProviderClient())
        model.selectedProviderKind = .hktGenAI

        model.removeAPIKey()

        XCTAssertFalse(repository.keys[.hktGenAI] ?? true)
        XCTAssertTrue(repository.keys[.openAICompatible] ?? false)
        XCTAssertFalse(model.hasStoredAPIKey)
    }

    func testOldPresetConnectionResultCannotOverwriteAfterPickerSwitch() async throws {
        let generic = try makeProfile()
        let hkt = try OpenAICompatibleProviderProfile.hktValidated(
            groupID: "12345",
            asrModel: "hkt-asr",
            llmModel: "hkt-llm",
            language: "yue",
            prompt: ""
        )
        let repository = RecordingProviderRepository(
            profiles: [.openAICompatible: generic, .hktGenAI: hkt],
            activeKind: .openAICompatible,
            keys: [.openAICompatible: true, .hktGenAI: true]
        )
        let client = DeferredProviderClient()
        let model = AIProviderSettingsModel(repository: repository, client: client)
        let testTask = Task { await model.testConnection() }
        await client.waitForRequestCount(1)

        model.selectedProviderKind = .hktGenAI
        await client.completeNext(
            with: .success(.init(supportsModelDiscovery: true, models: ["old-generic"]))
        )
        await testTask.value

        XCTAssertEqual(model.selectedProviderKind, .hktGenAI)
        XCTAssertEqual(model.status, "Provider settings loaded")
        XCTAssertTrue(model.discoveredModels.isEmpty)
    }

    func testConnectionUsesReplacementOrStoredKeyWithoutSavingEitherDraft() async throws {
        let repository = RecordingProviderRepository(profile: try makeProfile(), hasAPIKey: true)
        let client = DeferredProviderClient()
        let model = AIProviderSettingsModel(repository: repository, client: client)
        for (index, replacement) in ["new-test-key", ""].enumerated() {
            model.apiKeyReplacement = replacement
            let task = Task { await model.testConnection() }
            await client.waitForRequestCount(index + 1)
            let snapshot = await client.snapshot(at: index)
            assertSensitiveEqual(snapshot?.apiKey, replacement.isEmpty ? "saved" : replacement)
            XCTAssertEqual(repository.draftSnapshotCount, replacement.isEmpty ? 1 : 0)
            await client.completeNext(with: .success(.init(supportsModelDiscovery: false, models: [])))
            await task.value
        }
        XCTAssertEqual(repository.saveCount, 0)
        XCTAssertTrue(repository.keys[.openAICompatible] == true)
    }

    func testSettingsShowValidationAuthenticationAndNetworkErrorsWithoutSensitiveDetails() async {
        let model = makeModel(client: StubProviderClient(error: ProviderConnectionError.authenticationRejected))
        model.baseURLText = "http://remote.example"
        model.save()
        XCTAssertEqual(model.status, ProviderProfileValidationError.insecureRemoteURL.errorDescription)
        model.baseURLText = "https://api.example.com"
        await model.testConnection()
        XCTAssertEqual(model.status, ProviderConnectionError.authenticationRejected.errorDescription)

        let failure = URLError(.timedOut, userInfo: [NSLocalizedDescriptionKey: "secret endpoint or header"])
        let timedOut = makeModel(client: StubProviderClient(error: failure))
        await timedOut.testConnection()
        XCTAssertTrue(timedOut.status.contains("timed out"))
        XCTAssertFalse(timedOut.status.contains("secret"))
    }

    func testConnectionUsesSelectedHKTDraftSnapshot() async throws {
        let repository = RecordingProviderRepository()
        let client = DeferredProviderClient()
        let model = AIProviderSettingsModel(repository: repository, client: client, loadImmediately: false)
        model.selectedProviderKind = .hktGenAI
        model.groupIDText = "9876"
        model.apiKeyReplacement = "unsaved-hkt-key"

        let testTask = Task { await model.testConnection() }
        await client.waitForRequestCount(1)
        let snapshot = await client.snapshot(at: 0)
        await client.completeNext(with: .success(.init(supportsModelDiscovery: false, models: [])))
        await testTask.value

        XCTAssertEqual(snapshot?.providerKind, .hktGenAI)
        XCTAssertEqual(snapshot?.authentication, .hktAPIKey)
        assertSensitiveEqual(snapshot?.apiKey, "unsaved-hkt-key")
        XCTAssertEqual(repository.saveCount, 0)
        XCTAssertEqual(snapshot?.profile.baseURL.absoluteString, "https://api.uat.bot-builder.pccw.com/v1/groups/9876/openai")
    }

    func testHKTBlankDraftUsesDefaultsAndTypedLanguages() {
        let model = AIProviderSettingsModel(
            repository: RecordingProviderRepository(),
            client: StubProviderClient(),
            loadImmediately: false
        )

        model.selectedProviderKind = .hktGenAI

        XCTAssertEqual(model.groupIDText, "")
        XCTAssertEqual(model.asrModel, "private-ai/whisper-large-v3-cantonese-v2")
        XCTAssertEqual(model.llmModel, "gpt-5.5")
        XCTAssertEqual(model.selectedLanguage, .cantonese)
        XCTAssertEqual(MeetingLanguage.allCases.map(\.rawValue), ["yue", "en", "zh"])
        model.selectedLanguage = .mandarin
        XCTAssertEqual(model.language, "zh")
    }

    func testFreshGenericDraftSavesCantoneseWithoutPickerInteraction() {
        let repository = RecordingProviderRepository()
        let model = AIProviderSettingsModel(
            repository: repository,
            client: StubProviderClient()
        )
        model.baseURLText = "https://api.example.com/v1"
        model.asrModel = "asr"
        model.llmModel = "llm"

        model.save()

        XCTAssertEqual(repository.saveCount, 1)
        XCTAssertEqual(repository.profiles[.openAICompatible]?.language, "yue")
        XCTAssertFalse(model.statusIsError)
    }

    func testBlankKeyOnSavePreservesStoredKey() throws {
        let repository = RecordingProviderRepository(hasAPIKey: true)
        let model = AIProviderSettingsModel(
            repository: repository,
            client: StubProviderClient()
        )
        model.baseURLText = "https://api.example.com/v1"
        model.asrModel = "asr"
        model.llmModel = "llm"
        model.apiKeyReplacement = ""

        model.save()

        XCTAssertNil(repository.lastReplacementAPIKey)
        XCTAssertTrue(model.hasStoredAPIKey)
    }

    func testRemoveKeyIsExplicit() {
        let repository = RecordingProviderRepository(hasAPIKey: true)
        let model = AIProviderSettingsModel(
            repository: repository,
            client: StubProviderClient()
        )

        model.removeAPIKey()

        XCTAssertEqual(repository.removeKeyCount, 1)
        XCTAssertFalse(model.hasStoredAPIKey)
    }

    func testReloadKeepsSavedProfileWhenAPIKeyStatusFails() throws {
        let repository = RecordingProviderRepository(
            profile: try makeProfile(),
            apiKeyStatusError: TestError.failed
        )

        let model = AIProviderSettingsModel(
            repository: repository,
            client: StubProviderClient()
        )

        XCTAssertTrue(model.hasSavedProfile)
        XCTAssertFalse(model.hasStoredAPIKey)
        XCTAssertEqual(model.apiKeyStatus, .unavailable)
        XCTAssertEqual(model.status, "Provider settings loaded; API key status unavailable")
        XCTAssertTrue(model.statusIsError)
    }

    func testUnavailableAPIKeyStatusKeepsRemovalAvailable() throws {
        let repository = RecordingProviderRepository(
            profile: try makeProfile(),
            apiKeyStatusError: TestError.failed
        )
        let model = AIProviderSettingsModel(
            repository: repository,
            client: StubProviderClient()
        )

        XCTAssertTrue(model.hasSavedProfile)
        XCTAssertEqual(model.apiKeyStatus, .unavailable)
        XCTAssertTrue(model.canRemoveAPIKey)
    }

    func testRemovalFromUnavailableStatusReturnsKnownAbsent() throws {
        let repository = RecordingProviderRepository(
            profile: try makeProfile(),
            apiKeyStatusError: TestError.failed
        )
        let model = AIProviderSettingsModel(
            repository: repository,
            client: StubProviderClient()
        )

        model.removeAPIKey()

        XCTAssertEqual(repository.removeKeyCount, 1)
        XCTAssertTrue(model.hasSavedProfile)
        XCTAssertEqual(model.apiKeyStatus, .absent)
        XCTAssertFalse(model.canRemoveAPIKey)
        XCTAssertEqual(model.status, "API key removed")
        XCTAssertFalse(model.statusIsError)
    }

    func testFailedRemovalPreservesRecoveryAndRedactsError() throws {
        let repository = RecordingProviderRepository(
            profile: try makeProfile(),
            apiKeyStatusError: TestError.failed,
            removeKeyError: NSError(domain: "secret-keychain-error", code: 1)
        )
        let model = AIProviderSettingsModel(
            repository: repository,
            client: StubProviderClient()
        )

        model.removeAPIKey()

        XCTAssertEqual(repository.removeKeyCount, 1)
        XCTAssertTrue(model.hasSavedProfile)
        XCTAssertEqual(model.apiKeyStatus, .unavailable)
        XCTAssertTrue(model.canRemoveAPIKey)
        XCTAssertEqual(model.status, "Could not remove API key.")
        XCTAssertTrue(model.statusIsError)
        XCTAssertFalse(model.status.contains("secret-keychain-error"))
    }

    func testSaveKeepsSavedProfileWhenAPIKeyStatusFails() {
        let repository = RecordingProviderRepository(
            apiKeyStatusError: TestError.failed
        )
        let model = AIProviderSettingsModel(
            repository: repository,
            client: StubProviderClient(),
            loadImmediately: false
        )
        model.baseURLText = "https://api.example.com/v1"
        model.asrModel = "asr"
        model.llmModel = "llm"
        model.selectedLanguage = .cantonese

        model.save()

        XCTAssertTrue(model.hasSavedProfile)
        XCTAssertFalse(model.hasStoredAPIKey)
        XCTAssertEqual(model.status, "Provider settings saved; API key status unavailable")
        XCTAssertTrue(model.statusIsError)
    }

    func testSuccessfulSavesPublishDistinctRevisionsImmediatelyAfterRepositoryCommit() throws {
        let repository = RecordingProviderRepository()
        let model = AIProviderSettingsModel(
            repository: repository,
            client: StubProviderClient(),
            loadImmediately: false
        )
        model.baseURLText = "https://api.example.com/v1"
        model.asrModel = "asr"
        model.llmModel = "llm"
        model.selectedLanguage = .cantonese
        var publications: [ProviderSettingsSaved] = []
        var saveCountAtPublication: [Int] = []
        model.onProviderSettingsSaved = { event in
            publications.append(event)
            saveCountAtPublication.append(repository.saveCount)
        }

        model.save()
        model.prompt = "second save"
        model.save()

        XCTAssertEqual(publications.count, 2)
        XCTAssertEqual(saveCountAtPublication, [1, 2])
        let first = try XCTUnwrap(publications.first)
        let second = try XCTUnwrap(publications.last)
        XCTAssertNotEqual(first.profileRevision, second.profileRevision)
    }

    func testInvalidDraftAndRepositorySaveFailurePublishNoRevision() {
        let invalidRepository = RecordingProviderRepository()
        let invalidModel = AIProviderSettingsModel(
            repository: invalidRepository,
            client: StubProviderClient(),
            loadImmediately: false
        )
        var invalidPublications: [ProviderSettingsSaved] = []
        invalidModel.onProviderSettingsSaved = { invalidPublications.append($0) }
        invalidModel.save()
        XCTAssertTrue(invalidPublications.isEmpty)

        let failingRepository = RecordingProviderRepository(saveError: TestError.failed)
        let failingModel = AIProviderSettingsModel(
            repository: failingRepository,
            client: StubProviderClient(),
            loadImmediately: false
        )
        failingModel.baseURLText = "https://api.example.com/v1"
        failingModel.asrModel = "asr"
        failingModel.llmModel = "llm"
        failingModel.selectedLanguage = .cantonese
        var failedPublications: [ProviderSettingsSaved] = []
        failingModel.onProviderSettingsSaved = { failedPublications.append($0) }

        failingModel.save()

        XCTAssertTrue(failedPublications.isEmpty)
        XCTAssertEqual(failingRepository.saveCount, 0)
    }

    func testCommittedSavePublishesDespitePostCommitAPIKeyStatusFailure() {
        let repository = RecordingProviderRepository(apiKeyStatusError: TestError.failed)
        let model = AIProviderSettingsModel(
            repository: repository,
            client: StubProviderClient(),
            loadImmediately: false
        )
        model.baseURLText = "https://api.example.com/v1"
        model.asrModel = "asr"
        model.llmModel = "llm"
        model.selectedLanguage = .cantonese
        var publications: [ProviderSettingsSaved] = []
        model.onProviderSettingsSaved = { publications.append($0) }

        model.save()

        XCTAssertEqual(repository.saveCount, 1)
        XCTAssertEqual(publications.count, 1)
        XCTAssertEqual(model.status, "Provider settings saved; API key status unavailable")
    }

    func testPRBFeatureEventContractsAreEquatableAndSendable() {
        func requireEquatableAndSendable<T: Equatable & Sendable>(_: T.Type) {}

        requireEquatableAndSendable(WorkspaceFolderChanged.self)
        requireEquatableAndSendable(ProviderSettingsSaved.self)
        requireEquatableAndSendable(RecordingSourceMetadataPublicationOutcome.self)
        requireEquatableAndSendable(RecordingFinalizationOutcome.self)
    }

    func testConnectionFailureDoesNotDeleteManualModelValues() async {
        let model = makeModel(client: StubProviderClient(error: TestError.failed))
        model.asrModel = "manual-asr"
        model.llmModel = "manual-llm"

        await model.testConnection()

        XCTAssertEqual(model.asrModel, "manual-asr")
        XCTAssertEqual(model.llmModel, "manual-llm")
    }

    func testPrivacyModeBlocksAndCancelsConnectionWithoutLateProviderUIMutation() async {
        let policy = PrivacyModePolicy(defaults: UserDefaults(suiteName: "provider-privacy-\(UUID().uuidString)")!)
        let client = DeferredProviderClient()
        let model = AIProviderSettingsModel(
            repository: RecordingProviderRepository(hasAPIKey: true),
            client: client,
            thirdPartyProcessingAdmission: policy,
            loadImmediately: false
        )
        model.baseURLText = "https://api.example.com/v1"
        model.asrModel = "asr"
        model.llmModel = "llm"
        model.selectedLanguage = .cantonese

        policy.setEnabled(true)
        await model.testConnection()
        let blockedRequestCount = await client.requestCount()
        XCTAssertEqual(blockedRequestCount, 0)
        XCTAssertEqual(model.status, PrivacyModePolicy.localOnlyMessage)

        policy.setEnabled(false)
        let first = Task { await model.testConnection() }
        await client.waitForRequestCount(1)
        policy.setEnabled(true)
        model.cancelForPrivacyMode()
        await client.completeNext(with: .success(.init(supportsModelDiscovery: true, models: ["late"])))
        await first.value

        XCTAssertEqual(model.status, PrivacyModePolicy.localOnlyMessage)
        XCTAssertTrue(model.discoveredModels.isEmpty)
        XCTAssertFalse(model.isTesting)

        policy.setEnabled(false)
        let second = Task { await model.testConnection() }
        await client.waitForRequestCount(2)
        await client.completeNext(with: .success(.init(supportsModelDiscovery: true, models: ["fresh"])))
        await second.value
        XCTAssertEqual(model.discoveredModels, ["fresh"])
    }

    func testPrivacyCancellationMakesLateRawConnectionErrorInertUntilAnExplicitNewTest() async {
        let policy = PrivacyModePolicy(defaults: UserDefaults(suiteName: "provider-privacy-late-error-\(UUID().uuidString)")!)
        let client = DeferredProviderClient()
        let model = AIProviderSettingsModel(
            repository: RecordingProviderRepository(hasAPIKey: true),
            client: client,
            thirdPartyProcessingAdmission: policy,
            loadImmediately: false
        )
        model.baseURLText = "https://api.example.com/v1"
        model.asrModel = "asr"
        model.llmModel = "llm"
        model.selectedLanguage = .cantonese

        let test = Task { await model.testConnection() }
        await client.waitForRequestCount(1)
        policy.setEnabled(true)
        model.cancelForPrivacyMode()
        await client.completeNext(with: .failure(NSError(
            domain: "provider-secret-sentinel",
            code: 42
        )))
        await test.value
        policy.setEnabled(false)
        await Task.yield()
        let requestCount = await client.requestCount()

        XCTAssertEqual(model.status, PrivacyModePolicy.localOnlyMessage)
        XCTAssertFalse(model.statusIsError)
        XCTAssertFalse(model.status.localizedCaseInsensitiveContains("provider-secret-sentinel"))
        XCTAssertEqual(requestCount, 1)
    }

    func testStartupMigrationFailureIsRedactedAndLeavesManualSetupUsable() async {
        let repository = RecordingProviderRepository(
            migrationError: NSError(domain: "legacy-secret", code: 1)
        )
        let model = AIProviderSettingsModel(
            repository: repository,
            client: StubProviderClient(),
            loadImmediately: false
        )

        model.performStartupMigration(
            settingsURL: URL(fileURLWithPath: "/tmp/settings.json")
        )

        await waitForStatus(
            "Legacy provider settings could not be migrated. Configure the AI provider manually.",
            in: model
        )

        XCTAssertTrue(model.statusIsError)
        XCTAssertEqual(
            model.status,
            "Legacy provider settings could not be migrated. "
                + "Configure the AI provider manually."
        )
        XCTAssertFalse(model.status.contains("legacy-secret"))
    }

    func testStartupMigrationReturnsBeforeBlockingAPIKeyStatusReadCompletes() async throws {
        let suiteName = "AIProviderStartupTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let profile = try makeProfile()
        let profiles = OpenAICompatibleProviderProfileStore(defaults: defaults)
        try profiles.save(profile)
        let secureStore = BlockingStartupSecureValueStore(value: Data("saved-key".utf8))
        let repository = OpenAICompatibleProviderRepository(
            profiles: profiles,
            secureStore: secureStore
        )
        let model = AIProviderSettingsModel(
            repository: repository,
            client: StubProviderClient(),
            loadImmediately: false
        )
        let finished = ThreadSafeFlag()
        let startup = Task { @MainActor in
            model.performStartupMigration(
                settingsURL: URL(fileURLWithPath: "/tmp/no-legacy-settings.json")
            )
            finished.setTrue()
        }

        let completedBeforeReadReturned = ThreadSafeFlag()

        await startup.value
        await Task.detached {
            secureStore.waitForReadStart()
        }.value
        XCTAssertEqual(model.apiKeyStatus, .unavailable)
        try await Task.sleep(nanoseconds: 250_000_000)
        completedBeforeReadReturned.set(finished.value)
        secureStore.releaseRead()
        XCTAssertTrue(completedBeforeReadReturned.value)
        XCTAssertEqual(model.baseURLText, profile.baseURL.absoluteString)
    }

    func testStartupMigrationReturnsBeforeBlockingLegacyCredentialReadCompletes() async throws {
        let suiteName = "AIProviderStartupLegacyTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settingsURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("recorder-legacy-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: settingsURL) }
        try Data(
            """
            {
              "server": {"host": "127.0.0.1", "port": 8765},
              "auth": {}
            }
            """.utf8
        ).write(to: settingsURL)

        let secureStore = BlockingStartupSecureValueStore(value: nil)
        let repository = OpenAICompatibleProviderRepository(
            profiles: OpenAICompatibleProviderProfileStore(defaults: defaults),
            secureStore: secureStore
        )
        let model = AIProviderSettingsModel(
            repository: repository,
            client: StubProviderClient(),
            loadImmediately: false
        )
        let finished = ThreadSafeFlag()
        let completedBeforeReadReturned = ThreadSafeFlag()
        let observerFinished = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            secureStore.waitForReadStart()
            Thread.sleep(forTimeInterval: 0.25)
            completedBeforeReadReturned.set(finished.value)
            secureStore.releaseRead()
            observerFinished.signal()
        }

        let startup = Task { @MainActor in
            model.performStartupMigration(settingsURL: settingsURL)
            finished.setTrue()
        }

        await startup.value
        XCTAssertEqual(
            observerFinished.wait(timeout: .now() + 1),
            .success
        )
        XCTAssertTrue(completedBeforeReadReturned.value)

        await waitForProfileProjection(
            baseURL: "http://127.0.0.1:8765/v1",
            in: model
        )
        XCTAssertEqual(model.asrModel, "mlx-community--Qwen3-ASR-1.7B-4bit")
        XCTAssertEqual(model.llmModel, "legacy-unconfigured-llm")
        XCTAssertEqual(model.language, "yue")
        XCTAssertTrue(model.hasSavedProfile)
    }

    func testStartupMigrationReentryDoesNotStartSecondBlockingStatusWorker() async throws {
        let suiteName = "AIProviderStartupReentryTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let profile = try makeProfile()
        let profiles = OpenAICompatibleProviderProfileStore(defaults: defaults)
        try profiles.save(profile)
        let secureStore = BlockingStartupSecureValueStore(value: Data("saved-key".utf8))
        let repository = OpenAICompatibleProviderRepository(
            profiles: profiles,
            secureStore: secureStore
        )
        let model = AIProviderSettingsModel(
            repository: repository,
            client: StubProviderClient(),
            loadImmediately: false
        )
        let settingsURL = URL(fileURLWithPath: "/tmp/no-legacy-settings.json")
        let firstStartup = Task { @MainActor in
            model.performStartupMigration(settingsURL: settingsURL)
        }
        await Task.detached {
            secureStore.waitForReadStart()
        }.value

        let secondStartup = Task { @MainActor in
            model.performStartupMigration(settingsURL: settingsURL)
        }
        await secondStartup.value

        XCTAssertEqual(secureStore.readCount, 1)
        secureStore.releaseRead()
        await Task.detached {
            secureStore.waitForReadFinished()
        }.value
        await firstStartup.value
        await waitForReadCount(2, in: secureStore)
        await Task.yield()
    }

    func testStaleStartupAPIKeyStatusReadCannotOverwriteNewerResult() async throws {
        let suiteName = "AIProviderStartupTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let profile = try makeProfile()
        let profiles = OpenAICompatibleProviderProfileStore(defaults: defaults)
        try profiles.save(profile)
        let secureStore = SequencedStartupSecureValueStore(
            firstValue: Data("old-key".utf8),
            secondValue: nil
        )
        let repository = OpenAICompatibleProviderRepository(
            profiles: profiles,
            secureStore: secureStore
        )
        let model = AIProviderSettingsModel(
            repository: repository,
            client: StubProviderClient(),
            loadImmediately: false
        )

        let firstStartup = Task { @MainActor in
            model.performStartupMigration(
                settingsURL: URL(fileURLWithPath: "/tmp/no-legacy-settings.json")
            )
        }
        await Task.detached {
            secureStore.waitForFirstReadStart()
        }.value

        let secondStartup = Task { @MainActor in
            model.performStartupMigration(
                settingsURL: URL(fileURLWithPath: "/tmp/no-legacy-settings.json")
            )
        }
        await secondStartup.value
        XCTAssertEqual(secureStore.reads, 1)
        secureStore.releaseFirstRead()
        await firstStartup.value
        await Task.detached {
            secureStore.waitForSecondReadStart()
        }.value
        XCTAssertEqual(secureStore.reads, 2)
        await waitForStatus("Provider settings loaded", in: model)
        await Task.yield()

        XCTAssertEqual(model.apiKeyStatus, .absent)
        XCTAssertFalse(model.hasStoredAPIKey)
    }

    func testRemovedAPIKeyCannotBeReplacedByLateBlockingStatusResult() async throws {
        let suiteName = "AIProviderRemoveKeyLateStatusTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let profiles = OpenAICompatibleProviderProfileStore(defaults: defaults)
        try profiles.save(makeProfile())
        let secureStore = BlockingStartupSecureValueStore(value: Data("old-key".utf8))
        let repository = OpenAICompatibleProviderRepository(
            profiles: profiles,
            secureStore: secureStore
        )
        let model = AIProviderSettingsModel(
            repository: repository,
            client: StubProviderClient(),
            loadImmediately: false
        )
        let startup = Task { @MainActor in
            model.performStartupMigration(
                settingsURL: URL(fileURLWithPath: "/tmp/no-legacy-settings.json")
            )
        }
        await Task.detached { secureStore.waitForReadStart() }.value

        model.removeAPIKey()
        XCTAssertEqual(model.apiKeyStatus, .absent)
        XCTAssertEqual(model.status, "API key removed")
        XCTAssertFalse(model.statusIsError)

        secureStore.releaseRead()
        await Task.detached { secureStore.waitForReadFinished() }.value
        await startup.value
        await Task.yield()

        XCTAssertEqual(model.apiKeyStatus, .absent)
        XCTAssertEqual(model.status, "API key removed")
        XCTAssertFalse(model.statusIsError)
    }

    func testPrivacyModeCannotBeReplacedByLateBlockingStatusError() async throws {
        let suiteName = "AIProviderPrivacyLateStatusTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let profiles = OpenAICompatibleProviderProfileStore(defaults: defaults)
        try profiles.save(makeProfile())
        let secureStore = BlockingStartupSecureValueStore(
            result: .failure(TestError.failed)
        )
        let repository = OpenAICompatibleProviderRepository(
            profiles: profiles,
            secureStore: secureStore
        )
        let model = AIProviderSettingsModel(
            repository: repository,
            client: StubProviderClient(),
            loadImmediately: false
        )
        let startup = Task { @MainActor in
            model.performStartupMigration(
                settingsURL: URL(fileURLWithPath: "/tmp/no-legacy-settings.json")
            )
        }
        await Task.detached { secureStore.waitForReadStart() }.value

        model.cancelForPrivacyMode()
        XCTAssertEqual(model.status, PrivacyModePolicy.localOnlyMessage)
        XCTAssertFalse(model.statusIsError)

        secureStore.releaseRead()
        await Task.detached { secureStore.waitForReadFinished() }.value
        await startup.value
        await Task.yield()

        XCTAssertEqual(model.status, PrivacyModePolicy.localOnlyMessage)
        XCTAssertFalse(model.statusIsError)
    }

    func testBlockedOldConnectionCannotOverwriteStatusAfterSavingDifferentSettings() async {
        let client = DeferredProviderClient()
        let model = makeModel(client: client)
        let testTask = Task { await model.testConnection() }
        await client.waitForRequestCount(1)

        model.baseURLText = "https://new.example.com/v1"
        model.save()
        await client.completeNext(
            with: .success(.init(
                supportsModelDiscovery: true,
                models: ["old-model"]
            ))
        )
        await testTask.value

        XCTAssertEqual(model.status, "Provider settings saved")
        XCTAssertFalse(model.statusIsError)
        XCTAssertTrue(model.discoveredModels.isEmpty)
        XCTAssertFalse(model.isTesting)
    }

    func testDirectFormEditInvalidatesBlockedConnectionResult() async {
        let client = DeferredProviderClient()
        let model = makeModel(client: client)
        let testTask = Task { await model.testConnection() }
        await client.waitForRequestCount(1)

        model.asrModel = "edited-asr"
        await client.completeNext(
            with: .success(.init(
                supportsModelDiscovery: true,
                models: ["old-model"]
            ))
        )
        await testTask.value

        XCTAssertEqual(model.asrModel, "edited-asr")
        XCTAssertEqual(model.status, "Not configured")
        XCTAssertTrue(model.discoveredModels.isEmpty)
        XCTAssertFalse(model.isTesting)
    }

    func testReloadAndRemoveKeyInvalidateBlockedConnectionResult() async {
        let client = DeferredProviderClient()
        let repository = RecordingProviderRepository(
            profile: try! makeProfile(),
            hasAPIKey: true
        )
        let model = AIProviderSettingsModel(repository: repository, client: client)
        let firstTest = Task { await model.testConnection() }
        await client.waitForRequestCount(1)

        model.reload()
        await client.completeNext(
            with: .success(.init(supportsModelDiscovery: true, models: ["old"]))
        )
        await firstTest.value
        XCTAssertEqual(model.status, "Provider settings loaded")
        XCTAssertTrue(model.discoveredModels.isEmpty)

        let secondTest = Task { await model.testConnection() }
        await client.waitForRequestCount(2)
        model.removeAPIKey()
        await client.completeNext(
            with: .success(.init(supportsModelDiscovery: true, models: ["old"]))
        )
        await secondTest.value
        XCTAssertEqual(model.status, "API key removed")
        XCTAssertTrue(model.discoveredModels.isEmpty)
    }

    func testOldConnectionCannotClearTestingStateForNewerConnection() async {
        let client = DeferredProviderClient()
        let model = makeModel(client: client)
        let oldTest = Task { await model.testConnection() }
        await client.waitForRequestCount(1)
        let newTest = Task { await model.testConnection() }
        await client.waitForRequestCount(2)

        await client.completeNext(
            with: .success(.init(supportsModelDiscovery: true, models: ["old"]))
        )
        await oldTest.value

        XCTAssertTrue(model.isTesting)
        XCTAssertTrue(model.discoveredModels.isEmpty)

        await client.completeNext(
            with: .success(.init(supportsModelDiscovery: true, models: ["new"]))
        )
        await newTest.value

        XCTAssertFalse(model.isTesting)
        XCTAssertEqual(model.discoveredModels, ["new"])
    }

    func testEditingDraftClearsCompletedDiscoveryAndConnectionStatus() async {
        let client = DeferredProviderClient()
        let model = makeModel(client: client)
        let testTask = Task { await model.testConnection() }
        await client.waitForRequestCount(1)
        await client.completeNext(
            with: .success(.init(supportsModelDiscovery: true, models: ["found"]))
        )
        await testTask.value

        model.prompt = "updated prompt"

        XCTAssertTrue(model.discoveredModels.isEmpty)
        XCTAssertEqual(model.status, "Not configured")
        XCTAssertFalse(model.statusIsError)
    }

    func testSaveAndRemoveKeyClearCompletedDiscoveryAndConnectionStatus() async {
        let client = DeferredProviderClient()
        let model = makeModel(client: client)

        let firstTest = Task { await model.testConnection() }
        await client.waitForRequestCount(1)
        await client.completeNext(
            with: .success(.init(supportsModelDiscovery: true, models: ["found"]))
        )
        await firstTest.value
        model.save()
        XCTAssertTrue(model.discoveredModels.isEmpty)
        XCTAssertEqual(model.status, "Provider settings saved")

        let secondTest = Task { await model.testConnection() }
        await client.waitForRequestCount(2)
        await client.completeNext(
            with: .success(.init(supportsModelDiscovery: true, models: ["found"]))
        )
        await secondTest.value
        model.removeAPIKey()
        XCTAssertTrue(model.discoveredModels.isEmpty)
        XCTAssertEqual(model.status, "API key removed")
    }

    func testNewFailedConnectionClearsPreviousDiscoveryBeforeAndAfterFailure() async {
        let client = DeferredProviderClient()
        let model = makeModel(client: client)
        let successfulTest = Task { await model.testConnection() }
        await client.waitForRequestCount(1)
        await client.completeNext(
            with: .success(.init(supportsModelDiscovery: true, models: ["old"]))
        )
        await successfulTest.value

        let failedTest = Task { await model.testConnection() }
        await client.waitForRequestCount(2)
        XCTAssertTrue(model.discoveredModels.isEmpty)
        await client.completeNext(with: .failure(TestError.failed))
        await failedTest.value

        XCTAssertTrue(model.discoveredModels.isEmpty)
        XCTAssertTrue(model.statusIsError)
    }

    func testSelectingDiscoveredASRThenLLMPreservesDiscoveryAndInvalidatesConnectionOwnership() async {
        let client = DeferredProviderClient()
        let model = makeModel(client: client)
        let testTask = Task { await model.testConnection() }
        await client.waitForRequestCount(1)
        await client.completeNext(
            with: .success(.init(
                supportsModelDiscovery: true,
                models: ["asr-discovered", "llm-discovered"]
            ))
        )
        await testTask.value

        model.selectDiscoveredASRModel("asr-discovered")
        model.selectDiscoveredLLMModel("llm-discovered")

        XCTAssertEqual(model.asrModel, "asr-discovered")
        XCTAssertEqual(model.llmModel, "llm-discovered")
        XCTAssertEqual(model.discoveredModels, ["asr-discovered", "llm-discovered"])
        XCTAssertEqual(model.status, "Not configured")
        XCTAssertFalse(model.isTesting)
    }

    func testSelectingUnknownDiscoveredModelDoesNotChangeDraft() {
        let model = makeModel()
        model.selectDiscoveredASRModel("not-discovered")
        model.selectDiscoveredLLMModel("also-not-discovered")

        XCTAssertEqual(model.asrModel, "asr")
        XCTAssertEqual(model.llmModel, "llm")
    }

    private func makeModel(
        client: any ProviderConnectionTesting = StubProviderClient()
    ) -> AIProviderSettingsModel {
        let repository = RecordingProviderRepository(hasAPIKey: true)
        let model = AIProviderSettingsModel(repository: repository, client: client)
        model.baseURLText = "https://api.example.com/v1"
        model.asrModel = "asr"
        model.llmModel = "llm"
        return model
    }

    private func assertSensitiveEqual<T: Equatable>(
        _ actual: @autoclosure () throws -> T,
        _ expected: @autoclosure () throws -> T,
        file: StaticString = #filePath,
        line: UInt = #line
    ) rethrows {
        let actualValue = try actual()
        let expectedValue = try expected()
        guard actualValue == expectedValue else {
            XCTFail("Sensitive values did not match.", file: file, line: line)
            return
        }
    }

    private func makeProfile() throws -> OpenAICompatibleProviderProfile {
        try OpenAICompatibleProviderProfile.validated(
            baseURLText: "https://api.example.com/v1",
            asrModel: "asr",
            llmModel: "llm",
            language: "yue",
            prompt: ""
        )
    }

    private func waitForStatus(
        _ expected: String,
        in model: AIProviderSettingsModel
    ) async {
        for _ in 0..<100 {
            if model.status == expected { return }
            await Task.yield()
        }
        XCTFail("Timed out waiting for status \(expected)")
    }

    private func waitForProfileProjection(
        baseURL: String,
        in model: AIProviderSettingsModel
    ) async {
        for _ in 0..<200 {
            if model.baseURLText == baseURL { return }
            await Task.yield()
        }
        XCTFail("Timed out waiting for profile projection")
    }

    private func waitForReadCount(
        _ expected: Int,
        in secureStore: BlockingStartupSecureValueStore
    ) async {
        for _ in 0..<200 {
            if secureStore.readCount >= expected { return }
            await Task.yield()
        }
        XCTFail("Timed out waiting for \(expected) secure-store reads")
    }

}

private final class ThreadSafeFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var state = false

    var value: Bool {
        lock.withLock { state }
    }

    func setTrue() {
        set(true)
    }

    func set(_ value: Bool) {
        lock.withLock { state = value }
    }
}

private final class BlockingStartupSecureValueStore: SecureValueStoring, @unchecked Sendable {
    private let resultToReturn: Result<Data?, Error>
    private let lock = NSLock()
    private var loads = 0
    private let readStarted = DispatchSemaphore(value: 0)
    private let readFinished = DispatchSemaphore(value: 0)
    private let release = DispatchSemaphore(value: 0)

    init(value: Data?) {
        resultToReturn = .success(value)
    }

    init(result: Result<Data?, Error>) {
        resultToReturn = result
    }

    func load(service: String, account: String) throws -> Data? {
        let ordinal = lock.withLock {
            loads += 1
            return loads
        }
        if ordinal == 1 {
            readStarted.signal()
            release.wait()
        }
        readFinished.signal()
        return try resultToReturn.get()
    }

    func save(_ data: Data, service: String, account: String) throws {}

    func delete(service: String, account: String) throws {}

    func waitForReadStart() {
        readStarted.wait()
    }

    func releaseRead() {
        release.signal()
    }

    func waitForReadFinished() {
        readFinished.wait()
    }

    var readCount: Int {
        lock.withLock { loads }
    }
}

private final class SequencedStartupSecureValueStore: SecureValueStoring, @unchecked Sendable {
    private let firstValue: Data?
    private let secondValue: Data?
    private let lock = NSLock()
    private var readCount = 0
    private let firstReadStarted = DispatchSemaphore(value: 0)
    private let secondReadStarted = DispatchSemaphore(value: 0)
    private let firstReadFinished = DispatchSemaphore(value: 0)
    private let releaseFirst = DispatchSemaphore(value: 0)

    init(firstValue: Data?, secondValue: Data?) {
        self.firstValue = firstValue
        self.secondValue = secondValue
    }

    func load(service: String, account: String) throws -> Data? {
        let ordinal = lock.withLock {
            readCount += 1
            return readCount
        }
        if ordinal == 1 {
            firstReadStarted.signal()
            releaseFirst.wait()
            firstReadFinished.signal()
            return firstValue
        }
        secondReadStarted.signal()
        return secondValue
    }

    func save(_ data: Data, service: String, account: String) throws {}

    func delete(service: String, account: String) throws {}

    func waitForFirstReadStart() {
        firstReadStarted.wait()
    }

    func waitForSecondReadStart() {
        secondReadStarted.wait()
    }

    func releaseFirstRead() {
        releaseFirst.signal()
    }

    func waitForFirstReadFinished() {
        firstReadFinished.wait()
    }

    var reads: Int {
        lock.withLock { readCount }
    }
}

final class RecordingProviderRepository: OpenAICompatibleProviderManaging {
    var profiles: [AIProviderKind: OpenAICompatibleProviderProfile]
    var keys: [AIProviderKind: Bool]
    private(set) var activeKind: AIProviderKind
    private let migrationError: Error?
    private let apiKeyStatusError: Error?
    private let removeKeyError: Error?
    private let saveError: Error?
    private(set) var lastReplacementAPIKey: String?
    private(set) var removeKeyCount = 0
    private(set) var saveCount = 0
    private(set) var draftSnapshotCount = 0

    init(
        profile: OpenAICompatibleProviderProfile? = nil,
        hasAPIKey: Bool = false,
        migrationError: Error? = nil,
        apiKeyStatusError: Error? = nil,
        removeKeyError: Error? = nil,
        saveError: Error? = nil
    ) {
        profiles = profile.map { [.openAICompatible: $0] } ?? [:]
        keys = [.openAICompatible: hasAPIKey, .hktGenAI: false]
        activeKind = .openAICompatible
        self.migrationError = migrationError
        self.apiKeyStatusError = apiKeyStatusError
        self.removeKeyError = removeKeyError
        self.saveError = saveError
    }

    init(
        profiles: [AIProviderKind: OpenAICompatibleProviderProfile],
        activeKind: AIProviderKind,
        keys: [AIProviderKind: Bool]
    ) {
        self.profiles = profiles
        self.activeKind = activeKind
        self.keys = keys
        migrationError = nil
        apiKeyStatusError = nil
        removeKeyError = nil
        saveError = nil
    }

    func loadProfile() throws -> OpenAICompatibleProviderProfile? { profiles[activeKind] }

    func loadProfile(for kind: AIProviderKind) throws -> OpenAICompatibleProviderProfile? {
        profiles[kind]
    }

    func activeProviderKind() throws -> AIProviderKind { activeKind }

    func setActiveProviderKind(_ kind: AIProviderKind) throws { activeKind = kind }

    func save(profile: OpenAICompatibleProviderProfile, replacementAPIKey: String?) throws {
        if let saveError { throw saveError }
        profiles[profile.providerKind] = profile
        activeKind = profile.providerKind
        saveCount += 1
        lastReplacementAPIKey = replacementAPIKey
        if replacementAPIKey != nil { keys[profile.providerKind] = true }
    }

    func snapshot() throws -> OpenAICompatibleProviderSnapshot {
        guard let profile = profiles[activeKind] else { throw TestError.failed }
        return try .validated(
            profile: profile,
            apiKey: keys[profile.providerKind] == true ? "saved" : nil
        )
    }

    func snapshot(
        overriding profile: OpenAICompatibleProviderProfile
    ) throws -> OpenAICompatibleProviderSnapshot {
        draftSnapshotCount += 1
        return try .validated(
            profile: profile,
            apiKey: keys[profile.providerKind] == true ? "saved" : nil
        )
    }

    func hasAPIKey() throws -> Bool {
        if let apiKeyStatusError { throw apiKeyStatusError }
        return keys[activeKind] == true
    }

    func hasAPIKey(for kind: AIProviderKind) throws -> Bool {
        if let apiKeyStatusError { throw apiKeyStatusError }
        return keys[kind] == true
    }

    func removeAPIKey() throws {
        removeKeyCount += 1
        if let removeKeyError { throw removeKeyError }
        keys[activeKind] = false
    }

    func removeAPIKey(for kind: AIProviderKind) throws {
        removeKeyCount += 1
        if let removeKeyError { throw removeKeyError }
        keys[kind] = false
    }

    func migrateLegacyIfNeeded(settingsURL: URL) throws -> LegacyProviderMigrationOutcome {
        if let migrationError { throw migrationError }
        return .notFound
    }
}

private struct StubProviderClient: ProviderConnectionTesting {
    let error: Error?

    init(error: Error? = nil) {
        self.error = error
    }

    func testConnection(
        for snapshot: OpenAICompatibleProviderSnapshot
    ) async throws -> ProviderConnectionReport {
        if let error { throw error }
        return .init(supportsModelDiscovery: true, models: [])
    }
}

private actor DeferredProviderClient: ProviderConnectionTesting {
    private var continuations: [CheckedContinuation<ProviderConnectionReport, Error>] = []
    private var snapshots: [OpenAICompatibleProviderSnapshot] = []
    private var requestsStarted = 0

    func testConnection(
        for snapshot: OpenAICompatibleProviderSnapshot
    ) async throws -> ProviderConnectionReport {
        try await withCheckedThrowingContinuation { continuation in
            requestsStarted += 1
            snapshots.append(snapshot)
            continuations.append(continuation)
        }
    }

    func waitForRequestCount(_ count: Int) async {
        while requestsStarted < count {
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
    }

    func requestCount() -> Int { requestsStarted }

    func completeNext(
        with result: Result<ProviderConnectionReport, Error>
    ) {
        continuations.removeFirst().resume(with: result)
    }

    func snapshot(at index: Int) -> OpenAICompatibleProviderSnapshot? {
        snapshots.indices.contains(index) ? snapshots[index] : nil
    }
}

private enum TestError: Error { case failed }
