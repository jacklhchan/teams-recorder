enum RecorderActionID {
    static let startStop = "recorder.action.start-stop"
    static let recordingReadiness = "recorder.recording-readiness"
    static let recordingPreflightStartAnyway = "recorder.action.preflight-start-anyway"
    static let recordingPreflightCancel = "recorder.action.preflight-cancel"
    static let recordingLiveWarning = "recorder.recording-live-warning"
    static let primaryActionCluster = "recorder.visual.primary-action-cluster"
    static let indeterminateProgress = "recorder.visual.indeterminate-progress"
    static let refreshCapture = "recorder.action.refresh-capture"
    static let muteMic = "recorder.action.mute-mic"
    static let testAudio = "recorder.action.test-audio"
    static let moreRecordActions = "recorder.action.more-record-actions"
    static let chooseOutputFolder = "recorder.action.choose-output-folder"
    static let openOutputFolder = "recorder.action.open-output-folder"
    static let storagePendingBanner = "recorder.storage.pending-banner"
    static let storageRetry = "recorder.storage.retry"
    static let storageOpenLocal = "recorder.storage.open-local"
    static let storageDestinationStatus = "recorder.storage.destination-status"
    static let storagePendingStatus = "recorder.storage.pending-status"
    static let recoveryCenterRoot = "recorder.recovery.root"
    static let recoveryCenterRetainedCount = "recorder.recovery.retained-count"
    static let recoveryCenterRetry = "recorder.recovery.retry"
    static let recoveryCenterOpenLocal = "recorder.recovery.open-local"
    static let recoveryCenterRestoreAccess = "recorder.recovery.restore-access"
    static let recoveryCenterNeedsAttention = "recorder.recovery.needs-attention"
    static let privacyModeToggle = "recorder.settings.privacy-mode-toggle"
    static let privacyModeStatus = "recorder.settings.privacy-mode-status"
    static let localRecorderControlToggle = "recorder.settings.local-recorder-control-toggle"
    static let localRecorderControlStatus = "recorder.settings.local-recorder-control-status"
    static let lifecycleOwnerOnlyToggle = "recorder.settings.lifecycle-owner-only-toggle"
    static let lifecycleOwnerOnlyStatus = "recorder.settings.lifecycle-owner-only-status"
    static let lifecycleRedactionToggle = "recorder.settings.lifecycle-redaction-toggle"
    static let lifecycleRedactionStatus = "recorder.settings.lifecycle-redaction-status"
    static let retentionToggle = "recorder.settings.retention-toggle"
    static let retentionStatus = "recorder.settings.retention-status"
    static let retentionPeriod = "recorder.settings.retention-period"
    static let microphonePicker = "recorder.settings.microphone-picker"
    static let microphoneSwitchStatus = "recorder.settings.microphone-switch-status"
    static let uploadAudio = "recorder.action.upload-audio"
    static let refreshRecordings = "recorder.action.refresh-recordings"
    static let filterFavorites = "recorder.action.filter-favorites"
    static let openTranscript = "recorder.action.open-transcript"
    static let saveTranscript = "recorder.action.save-transcript"
    static let saveMetadata = "recorder.action.save-metadata"
    static let transcriptSaveInFlight = "recorder.transcript.save-in-flight"
    static let metadataSaveInFlight = "recorder.metadata.save-in-flight"
    static let transcriptSaveError = "recorder.transcript.save-error"
    static let metadataSaveError = "recorder.metadata.save-error"
    static let transcriptBack = "recorder.action.transcript-back"
    static let transcriptCancel = "recorder.action.transcript-cancel"
    static let metadataCancel = "recorder.action.metadata-cancel"
    static let metadataTitle = "recorder.metadata.title"
    static let metadataTags = "recorder.metadata.tags"
    static let metadataFavorite = "recorder.metadata.favorite"
    static let transcriptDetailTitle = "recorder.transcript.detail.title"
    static let transcriptDetailFavorite = "recorder.transcript.detail.favorite"
    static let transcriptionSheet = "recorder.transcription.sheet"
    static let transcriptionLanguage = "recorder.transcription.language"
    static let transcriptionPrompt = "recorder.transcription.prompt"
    static let transcriptionCancel = "recorder.transcription.cancel"
    static let transcriptionSubmit = "recorder.transcription.submit"
    static let captureRecovery = "recorder.action.capture-recovery"
    static let providerKind = "recorder.provider.kind"
    static let providerHKTGroupID = "recorder.provider.hkt-group-id"
    static let providerHKTResolvedURL = "recorder.provider.hkt-resolved-url"
    static let providerBaseURL = "recorder.provider.base-url"
    static let providerAPIKey = "recorder.provider.api-key"
    static let providerASRModel = "recorder.provider.asr-model"
    static let providerLLMModel = "recorder.provider.llm-model"
    static let providerLanguage = "recorder.provider.language"
    static let providerPrompt = "recorder.provider.prompt"
    static let providerMeetingIntelligencePrompt =
        "recorder.provider.meeting-intelligence-prompt"
    static let providerSave = "recorder.provider.save"
    static let providerTest = "recorder.provider.test"
    static let providerRemoveKey = "recorder.provider.remove-key"
    static let providerStatus = "recorder.provider.status"
    static let meetingIntelligenceCard = "recorder.meeting-intelligence.card"
    static let meetingIntelligenceStatus = "recorder.meeting-intelligence.status"
    static let meetingIntelligenceSummary = "recorder.meeting-intelligence.summary"
    static let meetingIntelligenceGenerate = "recorder.meeting-intelligence.generate"
    static let meetingIntelligenceRegenerate = "recorder.meeting-intelligence.regenerate"
    static let meetingIntelligenceCancel = "recorder.meeting-intelligence.cancel"
    static let meetingIntelligenceCheckAgain = "recorder.meeting-intelligence.check-again"
    static let meetingIntelligenceRetryGeneration = "recorder.meeting-intelligence.retry-generation"
    static let meetingIntelligenceSuggestedTitle = "recorder.meeting-intelligence.suggested-title"
    static let meetingIntelligenceApplyTitle = "recorder.meeting-intelligence.apply-title"
    static let meetingIntelligenceManualTitleProtection = "recorder.meeting-intelligence.manual-title-protection"
    static let meetingIntelligenceEdit = "recorder.meeting-intelligence.edit"
    static let meetingIntelligenceEditSummary = "recorder.meeting-intelligence.edit.summary"
    static let meetingIntelligenceEditSuggestedTitle = "recorder.meeting-intelligence.edit.suggested-title"
    static let meetingIntelligenceEditSave = "recorder.meeting-intelligence.edit.save"
    static let meetingIntelligenceEditCancel = "recorder.meeting-intelligence.edit.cancel"
    static let meetingIntelligenceEditStatus = "recorder.meeting-intelligence.edit.status"

    static let all = [
        startStop,
        recordingReadiness,
        recordingPreflightStartAnyway,
        recordingPreflightCancel,
        recordingLiveWarning,
        primaryActionCluster,
        indeterminateProgress,
        refreshCapture,
        muteMic,
        testAudio,
        moreRecordActions,
        chooseOutputFolder,
        openOutputFolder,
        storagePendingBanner,
        storageRetry,
        storageOpenLocal,
        storageDestinationStatus,
        storagePendingStatus,
        recoveryCenterRoot,
        recoveryCenterRetainedCount,
        recoveryCenterRetry,
        recoveryCenterOpenLocal,
        recoveryCenterRestoreAccess,
        recoveryCenterNeedsAttention,
        privacyModeToggle,
        privacyModeStatus,
        localRecorderControlToggle,
        localRecorderControlStatus,
        lifecycleOwnerOnlyToggle,
        lifecycleOwnerOnlyStatus,
        lifecycleRedactionToggle,
        lifecycleRedactionStatus,
        retentionToggle,
        retentionStatus,
        retentionPeriod,
        microphonePicker,
        microphoneSwitchStatus,
        uploadAudio,
        refreshRecordings,
        filterFavorites,
        openTranscript,
        saveTranscript,
        saveMetadata,
        transcriptSaveInFlight,
        metadataSaveInFlight,
        transcriptSaveError,
        metadataSaveError,
        transcriptBack,
        transcriptCancel,
        metadataCancel,
        metadataTitle,
        metadataTags,
        metadataFavorite,
        transcriptDetailTitle,
        transcriptDetailFavorite,
        transcriptionSheet,
        transcriptionLanguage,
        transcriptionPrompt,
        transcriptionCancel,
        transcriptionSubmit,
        captureRecovery,
        providerKind,
        providerHKTGroupID,
        providerHKTResolvedURL,
        providerBaseURL,
        providerAPIKey,
        providerASRModel,
        providerLLMModel,
        providerLanguage,
        providerPrompt,
        providerMeetingIntelligencePrompt,
        providerSave,
        providerTest,
        providerRemoveKey,
        providerStatus,
        meetingIntelligenceCard,
        meetingIntelligenceStatus,
        meetingIntelligenceSummary,
        meetingIntelligenceGenerate,
        meetingIntelligenceRegenerate,
        meetingIntelligenceCancel,
        meetingIntelligenceCheckAgain,
        meetingIntelligenceRetryGeneration,
        meetingIntelligenceSuggestedTitle,
        meetingIntelligenceApplyTitle,
        meetingIntelligenceManualTitleProtection,
        meetingIntelligenceEdit,
        meetingIntelligenceEditSummary,
        meetingIntelligenceEditSuggestedTitle,
        meetingIntelligenceEditSave,
        meetingIntelligenceEditCancel,
        meetingIntelligenceEditStatus
    ]
}
