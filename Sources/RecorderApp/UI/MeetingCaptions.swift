import AppKit
import Combine
import OSLog
import SwiftUI

private struct CaptionEvent: Decodable {
    let processedFrames: Int?
    let committedChannel: Int?
    let committedThrough: Int?
    let speakerTracking: Bool?
    let error: String?
    let delta: Bool?
    let keepCommitted: Int?
    let appendedCommitted: [CaptionUtterance]?
    let committedRows: [CaptionUtterance]?
    let pendingRows: [CaptionUtterance]?
    let ready: Bool?
    let finished: Bool?
    let confirmed: String?
    let partial: String?
}

/// An explicit word decision and a background checkpoint may reach disk out of
/// order. Retain the newest successful revision for this recording.
private final class CaptionReviewCheckpoint: @unchecked Sendable {
    private let lock = NSLock()
    private var savedSequence: UInt64 = 0

    func write(_ text: String, sequence: UInt64, session: RecordingPendingSession) throws {
        lock.lock()
        defer { lock.unlock() }
        guard sequence > savedSequence else { return }
        let store = RecordingPendingStore(root: session.displayURL.deletingLastPathComponent())
        try store.saveReviewedCaptionDraft(text, in: session)
        savedSequence = sequence
    }
}

/// Keeps the exact 3:1 decimation phase across arbitrary 48 kHz mixer blocks.
struct CaptionPCMEncoder {
    private var micSum: Float = 0
    private var systemSum: Float = 0
    private var count = 0

    mutating func encode(_ block: CaptionAudioBlock) -> Data {
        var samples = [Int16]()
        samples.reserveCapacity(2 * ((block.microphone.count + 2) / 3))
        for (mic, system) in zip(block.microphone, block.system) {
            micSum += mic
            systemSum += system
            count += 1
            if count == 3 {
                samples.append(Int16(max(-1, min(1, micSum / 3)) * 32767).littleEndian)
                samples.append(Int16(max(-1, min(1, systemSum / 3)) * 32767).littleEndian)
                count = 0
                micSum = 0
                systemSum = 0
            }
        }
        return samples.withUnsafeBytes { Data($0) }
    }
}

enum LiveTranscriptEngine: String, CaseIterable {
    case qwenHK, qwenHK17

    var title: String {
        switch self {
        case .qwenHK: "香港粵語 Qwen 0.6B · Local"
        case .qwenHK17: "香港粵語 Qwen 1.7B v2.1 · Local"
        }
    }
}

enum CaptionReviewSource: String, CaseIterable {
    case provider, codex

    var title: String {
        switch self {
        case .provider: "已選 AI 供應商"
        case .codex: "使用 Codex 校訂"
        }
    }

    var destination: String {
        self == .codex ? "Codex · GPT-6.2 Sol（Low）" : title
    }
}

enum CaptionTransport: Equatable {
    case inactive, running, recovering, failed, paused, stopped

    var notice: String? {
        switch self {
        case .inactive, .running: nil
        case .recovering: "字幕中斷，正自動重試"
        case .failed: "字幕中斷，錄音繼續"
        case .paused: "字幕已暫停，錄音繼續"
        case .stopped: "字幕已停止，錄音繼續"
        }
    }
}

enum CaptionInputWarning: Equatable {
    case noPackets, bothSilent

    var message: String {
        switch self {
        case .noPackets: "字幕收唔到音訊，請檢查錄音來源"
        case .bothSilent: "咪同系統音訊持續靜音，請檢查錄音來源"
        }
    }
}

/// Silence still produces PCM. A blocked recognizer stops acknowledging it.
struct CaptionWorkerProgress {
    private var lastInput: TimeInterval?
    private var lastProgress: TimeInterval?

    private var startedAt: TimeInterval?
    private var quietSince: TimeInterval?

    mutating func started(at now: TimeInterval) {
        startedAt = now
        lastProgress = now
    }

    mutating func input(at now: TimeInterval, hasSignal: Bool) {
        if lastInput.map({ now - $0 > 2 }) ?? true {
            lastProgress = now
            quietSince = nil
        }
        lastInput = now
        if hasSignal { quietSince = nil }
        else if quietSince == nil { quietSince = now }
    }

    func inputWarning(at now: TimeInterval) -> CaptionInputWarning? {
        guard let latest = lastInput ?? startedAt else { return nil }
        if now - latest >= 10 { return .noPackets }
        if let quietSince, now - latest <= 2, now - quietSince >= 15 { return .bothSilent }
        return nil
    }

    mutating func advanced(at now: TimeInterval) {
        lastProgress = now
    }

    func isStalled(at now: TimeInterval) -> Bool {
        guard let lastInput, let lastProgress else { return false }
        return now - lastInput <= 2 && now - lastProgress >= 30
    }
}

@MainActor
final class MeetingCaptions: ObservableObject {
    @Published var requested = false {
        didSet {
            if !requested && oldValue { reviewRequested = false }
        }
    }
    @Published private(set) var status = ""
    @Published private(set) var displayedConfirmed = ""
    @Published private(set) var displayedPartial = ""
    private var confirmedSource: String?
    private var confirmedText = ""
    private var partialText = ""
    var text: String { [confirmedText, partialText].filter { !$0.isEmpty }.joined(separator: "\n") }
    @Published private(set) var finishingCaptions = false
    @Published private(set) var transport: CaptionTransport = .inactive
    var canRetry: Bool { transport == .failed || transport == .recovering }
    private var recoveryTask: Task<Void, Never>?
    private var lastAutomaticRetry: TimeInterval?
    private var progress = CaptionWorkerProgress()
    @Published private(set) var inputWarning: CaptionInputWarning?

    @Published var selectedEngine: LiveTranscriptEngine {
        didSet {
            preferences.set(selectedEngine.rawValue, forKey: "liveTranscriptEngine")
        }
    }
    @Published private(set) var activeEngine: LiveTranscriptEngine
    @Published var selectedLanguage: MeetingLanguage {
        didSet { preferences.set(selectedLanguage.rawValue, forKey: "liveTranscriptLanguage") }
    }
    @Published private(set) var activeLanguage: MeetingLanguage
    @Published private(set) var mixedLanguage: Bool
    @Published private(set) var speakerTracking = false
    @Published var groupSpeakers: Bool {
        didSet { preferences.set(groupSpeakers, forKey: "groupLiveSpeakers") }
    }
    @Published var learnCorrections: Bool {
        didSet { preferences.set(learnCorrections, forKey: "learnLiveCaptionCorrections") }
    }
    @Published var aliasText: String {
        didSet {
            aliases = CaptionAliases(aliasText)
            preferences.set(aliasText, forKey: "liveCaptionAliases")
        }
    }
    private var aliases: CaptionAliases
    private var hasAliasChanges = false
    @Published private(set) var webinarLanguage = false
    private var usesMixedLanguage: Bool { mixedLanguage && !webinarLanguage }
    var languageTitle: String { usesMixedLanguage ? "Auto · 粵 / 普 / EN" : activeLanguage.displayName }
    var liveLanguageCode: String {
        get { webinarLanguage ? activeLanguage.rawValue : (mixedLanguage ? "auto" : selectedLanguage.rawValue) }
        set {
            if let language = MeetingLanguage(rawValue: newValue) { changeLanguage(language) }
            else if newValue == "auto" { enableMixedLanguage() }
        }
    }

    private func learn(_ original: String?, replacingWith replacement: String) {
        guard learnCorrections, let original,
              let rule = CaptionAliases.learnedRule(original: original, replacement: replacement) else { return }
        let updated = [aliasText, rule].filter { !$0.isEmpty }.joined(separator: "\n")
        if CaptionAliases(updated).valid { aliasText = updated }
    }
    private let preferences: UserDefaults
    let revision: LiveTranscriptRevision
    let glossary: MeetingGlossary
    @Published var reviewRequested = false
    @Published private(set) var reviewSessionEnabled = false

    @Published private(set) var reviewPaused = false

    @Published private(set) var turns = EditableCaptionTurns()
    private(set) var documentID = UUID()
    private var lastEditedCheckpoint: String?
    private var reviewCheckpoint = CaptionReviewCheckpoint()
    private var reviewSequence: UInt64 = 0
    private var hasStructuredRows = false
    var canEdit: Bool { recorder != nil && !finishingCaptions }
    private var confirmedForReview: String {
        hasStructuredRows ? turns.reviewText : confirmedText
    }
    private var reviewRowIDs: [String] {
        guard hasStructuredRows else { return [] }
        return turns.rows.flatMap { row in
            row.line.components(separatedBy: "\n").indices.map { row.id + "/" + String($0) }
        }
    }

    func resolveReviewWord(line: UUID, part: Int, decision: CaptionWordDecision) throws {
        guard canEdit, let session = draftSession else { throw LiveWordingError.recordingEnded }
        let original = revision.reviewLines.first { $0.id == line }?.parts.first { $0.id == part }?.original
        try revision.resolve(line: line, part: part, decision: decision) { text in
            reviewSequence += 1
            try reviewCheckpoint.write(reviewBody(confirmed: text), sequence: reviewSequence, session: session)
        }
        if case let .edit(word) = decision { learn(original, replacingWith: word) }
    }

    var reviewedProvisional: String? { revision.pendingReview(turns.reviewPendingRows).map(turns.displayReview) }

    var displayedReviewLines: [CaptionReviewLine] {
        guard !turns.speakerNames.isEmpty else { return revision.reviewLines }
        return revision.reviewLines.map {
            CaptionReviewLine(id: $0.id, prefix: turns.displayReview($0.prefix), parts: $0.parts)
        }
    }

    private func reviewBody(confirmed: String) -> String {
        let pending = reviewedProvisional
        guard !confirmed.isEmpty || pending != nil else { return "" }
        return [turns.displayReview(confirmed.isEmpty ? confirmedForReview : confirmed), pending ?? visiblePartial]
            .filter { !$0.isEmpty }.joined(separator: "\n")
    }

    var visiblePartial: String {
        turns.effectivePartial(partialText)
    }
    private var workingText: String {
        [hasStructuredRows ? turns.confirmedText : confirmedText, visiblePartial].filter { !$0.isEmpty }.joined(separator: "\n")
    }

    func saveLiveWording(id: String, text: String) throws {
        guard canEdit, let session = draftSession else { throw LiveWordingError.recordingEnded }
        var updated = turns
        guard updated.edit(id: id, text: text) else { throw LiveWordingError.invalidEdit }
        // Commit the user's change before acknowledging Save. Checkpoint writes to this same
        // file are serialized on the main actor so an older snapshot cannot overwrite it.
        let snapshot = [updated.confirmedText, updated.effectivePartial(partialText)]
            .filter { !$0.isEmpty }.joined(separator: "\n") + "\n"
        try storeEdited(snapshot, session: session)
        learn(turns.rawText(id: id), replacingWith: text)
        turns = updated
        if reviewSessionEnabled && cloudAllowed && !reviewPaused {
            revision.offer(confirmedForReview, protectedRows: turns.protectedRows, rowIDs: reviewRowIDs)
        } else if reviewSessionEnabled {
            revision.reconcileLocally(confirmedForReview, protectedRows: turns.protectedRows, rowIDs: reviewRowIDs)
        }
    }

    func renameSpeaker(_ id: String, to name: String) throws {
        guard canEdit, let session = draftSession else { throw LiveWordingError.recordingEnded }
        var updated = turns
        guard updated.renameSpeaker(id, to: name) else { throw LiveWordingError.invalidSpeaker }
        let store = RecordingPendingStore(root: session.displayURL.deletingLastPathComponent())
        try store.saveCaptionSpeakerNames(updated.speakerNames, in: session)
        turns = updated
        // The mapping is durable. Keep retrying the derived draft in the normal checkpoint on disk errors.
        do {
            try storeEdited(workingText + "\n", session: session)
            if !revision.reviewedText.isEmpty {
                reviewSequence += 1
                try reviewCheckpoint.write(reviewBody(confirmed: revision.reviewedText), sequence: reviewSequence, session: session)
            }
        } catch {
            status = "講者名稱已儲存，字幕稿將於下次儲存時更新。"
        }
    }

    private func storeEdited(_ snapshot: String, session: RecordingPendingSession) throws {
        guard snapshot != lastEditedCheckpoint else { return }
        let store = RecordingPendingStore(root: session.displayURL.deletingLastPathComponent())
        try store.saveEditedCaptionDraft(snapshot, in: session)
        lastEditedCheckpoint = snapshot
    }


    private(set) var activeReviewSource: CaptionReviewSource = .provider
    @Published private(set) var selectedReviewSource: CaptionReviewSource
    var reviewSelectionLocked: Bool { finishingCaptions || (recorder != nil && reviewSessionEnabled) }

    func selectReviewSource(_ source: CaptionReviewSource) {
        guard source != selectedReviewSource, !reviewSelectionLocked else { return }
        selectedReviewSource = source
        preferences.set(source.rawValue, forKey: "liveCaptionReviewSource")
        reviewRequested = false
        reviewSetupIssue = nil
    }

    private let prepareReview: ((CaptionReviewSource, MeetingLanguage) throws -> LiveTranscriptRevision.Reviewer)?
    @Published private(set) var reviewSetupIssue: String?

    private func configureReview() -> Bool {
        reviewSetupIssue = nil
        activeReviewSource = selectedReviewSource
        guard let prepareReview else { return true }  // Injected reviewer.
        do {
            revision.setReviewer(try prepareReview(selectedReviewSource, activeLanguage))
            return true
        } catch {
            reviewSetupIssue = (error as? CodexCaptionReviewError)?.errorDescription
                ?? (selectedReviewSource == .codex ? "未能啟用 Codex 校訂，請檢查 Codex 登入。" : "請先喺設定選擇可用嘅 AI 供應商，再開啟校訂。")
            return false
        }
    }

    func enableReview() {
        guard !webinarLanguage, recorder != nil, cloudAllowed, !reviewSessionEnabled || reviewPaused, configureReview() else { return }
        if reviewPaused {
            revision.resume()
        } else {
            revision.begin(enabled: true)
        }
        reviewPaused = false
        reviewSessionEnabled = true
        revision.offer(confirmedForReview, protectedRows: turns.protectedRows, rowIDs: reviewRowIDs)
    }

    @Published private(set) var cloudAllowed = false
    func setPrivacyMode(_ enabled: Bool) {
        cloudAllowed = !enabled
        if enabled {
            reviewRequested = false
            if reviewSessionEnabled { revision.cancel(); reviewPaused = true }
        }
    }

    private let runtimeRoot: URL
    private let helperScript: URL?
    private let runtime: RecorderSpeechRuntime

    init(runtimeRoot: URL = AppPaths.live.appSupportDirectory.appendingPathComponent("Live Speech 1"),
         helperScript: URL? = Bundle.main.url(forResource: "dialogue_captions", withExtension: "py"),
         preferences: UserDefaults = .standard, revision: LiveTranscriptRevision? = nil,
         runtime: RecorderSpeechRuntime = .init(), prepareReview: ((CaptionReviewSource, MeetingLanguage) throws -> LiveTranscriptRevision.Reviewer)? = nil) {
        self.runtime = runtime
        self.prepareReview = prepareReview
        self.revision = revision ?? LiveTranscriptRevision()
        self.preferences = preferences
        mixedLanguage = preferences.bool(forKey: "liveTranscriptMixedLanguage")
        groupSpeakers = preferences.object(forKey: "groupLiveSpeakers") as? Bool ?? true
        learnCorrections = preferences.bool(forKey: "learnLiveCaptionCorrections")
        let savedAliases = preferences.string(forKey: "liveCaptionAliases") ?? ""
        aliasText = savedAliases
        aliases = CaptionAliases(savedAliases)
        selectedReviewSource = preferences.string(forKey: "liveCaptionReviewSource")
            .flatMap(CaptionReviewSource.init(rawValue:)) ?? .provider
        self.glossary = MeetingGlossary(preferences: preferences)
        let saved = preferences.string(forKey: "liveTranscriptEngine")
        let engine = saved.flatMap(LiveTranscriptEngine.init(rawValue:)) ?? .qwenHK17
        self.selectedEngine = engine
        self.activeEngine = engine
        let language = preferences.string(forKey: "liveTranscriptLanguage").flatMap(MeetingLanguage.init(rawValue:)) ?? .cantonese
        self.selectedLanguage = language
        self.activeLanguage = language
        if saved != engine.rawValue { preferences.set(engine.rawValue, forKey: "liveTranscriptEngine") }
        self.runtimeRoot = runtimeRoot
        self.helperScript = helperScript
        glossary.onVocabularyChange = { [weak revision = self.revision] vocabulary in
            revision?.setVocabulary(vocabulary)
        }
    }

    private weak var recorder: RecordingEngine?
    private var window: CaptionWidgetWindow?
    @Published private(set) var windowExpanded = false
    private var process: OwnedCaptionWorker?
    private var terminatingWorkers: [OwnedCaptionWorker] = []
    private var writerTask: Task<Void, Never>?
    private var readerTask: Task<Void, Never>?
    private var timeoutTask: Task<Void, Never>?
    private var feed: AsyncStream<CaptionAudioBlock>.Continuation?
    private var sessionID = UUID()
    private var ready = false
    private var previousText = ""
    private var previousDisplayedText = ""
    private var convertedCommittedLines: [String] = []
    private var displayedCommittedLines: [String] = []

    private var draftSession: RecordingPendingSession?
    private var checkpoint: Task<Void, Never>?
    private var drainWaiter: CheckedContinuation<Void, Never>?
    private var recognitionComplete = false
    private var missedOpeningDuration: TimeInterval = 0
    private var coveredRecordingStart = false
    private var missedSpeech = false
    private var clock = CaptionSessionClock()
    private var timeline = CaptionTimeline()
    private var backfill: Task<[CaptionTimeline.Cue], Error>?
    private var skipRepair = false
    private var interruptedPartials = Set<String>()
    @Published private(set) var bookmarkCount = 0

    func addBookmark() {
        guard canControl, let session = draftSession else { return }
        var next = timeline
        let elapsed = max(0, -(recorder?.startedAt?.timeIntervalSinceNow ?? 0))
        let seconds = transport == .paused || transport == .stopped ? elapsed : Double(clock.position) / 48_000
        next.bookmarks.append(.init(seconds: seconds, title: "Bookmark \(bookmarkCount + 1)"))
        do {
            try next.save(in: session)
            timeline = next
            bookmarkCount = next.bookmarks.count
        } catch { status = "書籤未能儲存，請重試。" }
    }

    func configureSessionLanguage(webinar: Bool) {
        webinarLanguage = webinar
        activeLanguage = webinar ? .mandarin : selectedLanguage
    }

    func beginWebinar(on recorder: RecordingEngine) {
        reviewRequested = false
        begin(on: recorder, fromRecordingStart: true, webinar: true)
    }

    func beginIfRequested(on recorder: RecordingEngine, automaticTeamsCaptions: Bool = false) {
        guard requested || automaticTeamsCaptions else { return }
        if !requested { reviewRequested = false }
        begin(on: recorder, fromRecordingStart: true)
        requested = false
    }

    func isEnabled(on recorder: RecordingEngine) -> Bool {
        self.recorder === recorder
    }

    func enableDuringRecording(on recorder: RecordingEngine) {
        guard recorder.isRecording, !recorder.isStopping else { return }
        begin(on: recorder, fromRecordingStart: false)
    }

    private func begin(on recorder: RecordingEngine, fromRecordingStart: Bool, webinar: Bool = false) {
        guard self.recorder == nil, recorder.finalizeSubtitles == nil else { return }
        // Capture callbacks are delivered on the main actor. Attach before worker startup
        // so blocks arriving during launch queue behind the synchronous opening replay.
        attachAudio(to: recorder)
        clock = CaptionSessionClock()
        timeline = CaptionTimeline()
        bookmarkCount = 0
        skipRepair = false
        interruptedPartials = []
        if !fromRecordingStart { clock.seek(to: -(recorder.startedAt?.timeIntervalSinceNow ?? 0)) }
        lastAutomaticRetry = nil
        missedOpeningDuration = fromRecordingStart ? recorder.openingAudioDuration : 0
        coveredRecordingStart = fromRecordingStart && recorder.captionFeedCoveredLiveStart
        documentID = UUID()
        reviewCheckpoint = CaptionReviewCheckpoint()
        reviewSequence = 0
        turns = EditableCaptionTurns()
        hasStructuredRows = false
        hasAliasChanges = false
        lastEditedCheckpoint = nil
        activeEngine = selectedEngine
        configureSessionLanguage(webinar: webinar)
        reviewPaused = false
        reviewSetupIssue = nil
        reviewSessionEnabled = reviewRequested && cloudAllowed && configureReview()
        reviewRequested = false
        revision.begin(enabled: reviewSessionEnabled)
        self.recorder = recorder
        draftSession = recorder.copyAdmittedPendingSession()
        recorder.finalizeSubtitles = { [weak self] in await self?.finishAndSave() }
        recognitionComplete = false
        missedSpeech = fromRecordingStart && !recorder.captionFeedCoveredLiveStart
        previousText = ""
        previousDisplayedText = ""
        convertedCommittedLines = []
        displayedCommittedLines = []
        confirmedSource = nil
        confirmedText = ""
        partialText = ""
        displayedConfirmed = ""
        displayedPartial = ""
        checkpoint = Task { [weak self] in
            var saved: String?
            var savedReview = ""
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(5)) } catch { break }
                guard let self else { break }
                let snapshot = self.text
                if self.lastEditedCheckpoint != nil || self.turns.hasSpeakerGroups || self.hasAliasChanges, let session = self.draftSession {
                    do { try self.storeEdited(self.workingText + "\n", session: session) }
                    catch { self.status = "未能儲存修改，下次會重試。" }
                }
                if self.reviewSessionEnabled && self.cloudAllowed { self.revision.offer(self.confirmedForReview, protectedRows: self.turns.protectedRows, rowIDs: self.reviewRowIDs) }
                let review = self.reviewBody(confirmed: self.revision.reviewedText)
                guard (!snapshot.isEmpty || !review.isEmpty) &&
                        (snapshot != saved || review != savedReview) else { continue }
                if await self.persist(snapshot, reviewDraft: review) {
                    saved = snapshot
                    savedReview = review
                }
            }
        }
        launch()
        // Use the same ordered worker stream for the retained opening and subsequent live blocks.
        if fromRecordingStart, missedOpeningDuration > 0, let opening = recorder.takeOpeningCaptionAudio(),
           let feed, case .enqueued = feed.yield(opening) {
            clock.advance(opening.system.count)
            missedOpeningDuration = 0
        } else if missedOpeningDuration > 0 {
            clock.seek(to: missedOpeningDuration)
            clock.start(sessionID)
        }
        setWindowExpanded(false, animated: false)
        showWindow()
    }

    private func attachAudio(to recorder: RecordingEngine) {
        recorder.subtitleAudio = { [weak self] block in
            guard let self else { return }
            self.clock.advance(min(block.microphone.count, block.system.count))
            guard self.transport == .running else { return }
            let hasSignal = block.microphone.contains { $0 != 0 } || block.system.contains { $0 != 0 }
            self.progress.input(at: ProcessInfo.processInfo.systemUptime, hasSignal: hasSignal)
            if hasSignal && self.inputWarning != nil { self.inputWarning = nil }
            if case .dropped = self.feed?.yield(block) {
                self.fail("Local captions fell behind the recording.", reason: "audio-backlog")
            }
        }
    }

    func endRecording() {
        guard let recorder else { return }
        recorder.subtitleAudio = nil
        self.recorder = nil
        recoveryTask?.cancel()
        recoveryTask = nil
        transport = .inactive
        inputWarning = nil
        if process != nil {
            status = "Finishing captions…"
            feed?.finish()
            scheduleTimeout(id: sessionID, seconds: 45, finishing: true)
        }
    }

    private func finishAndSave() async {
        finishingCaptions = true
        defer { finishingCaptions = false; webinarLanguage = false }
        endRecording()
        checkpoint?.cancel()
        await checkpoint?.value
        checkpoint = nil
        if process != nil {
            await withCheckedContinuation { drainWaiter = $0 }
        }
        clock.finishGap()
        let interrupted = !recognitionComplete || missedSpeech
        let openingNote = missedOpeningDuration > 0
            ? String(format: "[錄音開首約 %.1f 秒未有即時字幕。]", max(0.1, missedOpeningDuration))
            : ""
        func withOpeningNote(_ body: String) -> String { openingNote.isEmpty ? body : openingNote + "\n" + body }
        var draft = text
        if interrupted { draft += (draft.isEmpty ? "" : "\n\n") + "[辨識曾中斷，請對照原錄音。]" }
        if draft.isEmpty { draft = "[未有辨識到語音。]" }
        draft = withOpeningNote(draft)
        if reviewSessionEnabled && cloudAllowed { await revision.finish(confirmedForReview, protectedRows: turns.protectedRows, rowIDs: reviewRowIDs) }
        if reviewSessionEnabled { revision.reconcileLocally(confirmedForReview, protectedRows: turns.protectedRows, rowIDs: reviewRowIDs) }
        let acceptedBody = reviewBody(confirmed: revision.reviewedText)
        var finalReview = acceptedBody
        if reviewSessionEnabled && revision.hasUnreviewedText {
            if finalReview.isEmpty { finalReview = turns.displayReview(confirmedForReview) }
            finalReview += "\n\n[校訂未全部完成，未校訂段落保留原文。]\n"
        }
        var editableText: String?
        var editedCopySaved = true
        if lastEditedCheckpoint != nil || turns.hasSpeakerGroups || hasAliasChanges, let session = draftSession {
            var final = withOpeningNote(workingText)
            if interrupted { final += "\n\n[辨識曾中斷，請對照原錄音。]" }
            editableText = final + "\n"
            do { try storeEdited(final + "\n", session: session) } catch { editedCopySaved = false }
        }
        if reviewSessionEnabled, !acceptedBody.isEmpty {
            editableText = withOpeningNote(acceptedBody) + (interrupted ? "\n\n[辨識曾中斷，請對照原錄音。]" : "") + "\n"
        }
        interruptedPartials.formUnion(turns.pendingRows.map(\.id))
        let rows = turns.rows + turns.pendingRows
        let accepted = reviewSessionEnabled && !acceptedBody.isEmpty ? acceptedBody : nil
        timeline.populate(rows: rows, clock: clock, review: accepted)
        var repaired = false
        if interrupted, !skipRepair, !clock.userStopped, !clock.gaps.isEmpty,
           timeline.cues.count == rows.count, hasStructuredRows || text.isEmpty,
           accepted == nil || accepted == timeline.cues.map(\.line).joined(separator: "\n"),
           let recovered = await recoverMissingAudio(), !recovered.isEmpty {
            repaired = timeline.merge(recovered, rows: rows, partials: interruptedPartials,
                                      protected: turns.protectedRows, gaps: clock.gaps)
            let merged = timeline.cues.map(\.line).joined(separator: "\n")
            editableText = withOpeningNote(merged) + (repaired ? "" : "\n\n[辨識曾中斷，請對照原錄音。]") + "\n"
        }
        if let session = draftSession, !timeline.cues.isEmpty || !timeline.bookmarks.isEmpty {
            do { try timeline.save(in: session) }
            catch { Self.log.error("Unable to save caption timeline") }
        }
        let saved = await persist(draft + "\n", finalizeLiveTranscript: !timeline.cues.isEmpty || !text.isEmpty, reviewDraft: finalReview.isEmpty ? "" : withOpeningNote(finalReview), editableText: editableText) && editedCopySaved
        if saved, coveredRecordingStart, missedOpeningDuration == 0, repaired || (!interrupted && !text.isEmpty), let session = draftSession {
            try? TeamsPostMeetingTranscriptSource.markCompletedLive(editableText: editableText ?? (draft + "\n"), in: session)
        }
        draftSession = nil
        if prepareReview != nil { revision.setReviewer { _ in throw TranscriptReviewError.unavailable } }
        if saved && repaired { status = "已用本機錄音補回中斷字幕，原稿已保留。"; return }
        status = saved
            ? (interrupted ? "Partial live draft saved with recording" : "Live draft saved with recording")
            : "Could not save the live draft. Use Copy to keep it."
    }

    private func recoverMissingAudio() async -> [CaptionTimeline.Cue]? {
        guard let session = draftSession, let script = helperScript,
              let python = runtime.captionPython(root: runtimeRoot) else { return nil }
        let model = runtime.captionModel(root: runtimeRoot, engine: activeEngine)
        // Do not reuse remote speaker numbers from an independent clustering session.
        let arguments = ["-I", "-B", script.path, activeEngine.rawValue, model.path, "--language", webinarLanguage ? "zh" : "auto"]
        let gaps = clock.gaps
        status = "正在用本機錄音補回中斷字幕…"
        let task = Task.detached(priority: .utility) {
            let batch = try LocalCaptionRepair.read(gaps, in: session)
            return try await LocalCaptionRepair.recognize(batch, python: python, arguments: arguments)
        }
        backfill = task
        defer { backfill = nil }
        do {
            let rows = try await task.value
            guard !skipRepair else { return nil }
            return rows.map {
                .init(seconds: $0.seconds, speaker: $0.speaker, text: aliases.applying(to: Self.toTraditional($0.text)))
            }
        } catch {
            Self.log.notice("Unable to repair local captions. Keeping the partial draft.")
            return nil
        }
    }

    private func persist(_ snapshot: String, finalizeLiveTranscript: Bool = false, reviewDraft: String = "", editableText: String? = nil) async -> Bool {
        guard let session = draftSession else { return false }
        let rawSaved = await Task.detached(priority: .utility) {
            do {
                let store = RecordingPendingStore(root: session.displayURL.deletingLastPathComponent())
                try store.saveLiveCaptionDraft(snapshot, in: session, finalizeLiveTranscript: finalizeLiveTranscript, editableText: editableText)
                return true
            } catch { return false }
        }.value
        guard rawSaved else { return false }
        // A word may have been edited while the raw draft was being written.
        // Serialize review writes with resolveReviewWord and use the latest live value.
        let currentReview = finalizeLiveTranscript ? reviewDraft : reviewBody(confirmed: revision.reviewedText)
        guard !currentReview.isEmpty else { return true }
        reviewSequence += 1
        let sequence = reviewSequence
        let writer = reviewCheckpoint
        return await Task.detached(priority: .utility) {
            do {
                try writer.write(currentReview, sequence: sequence, session: session)
                return true
            } catch { return false }
        }.value
    }

    func saveCurrentDraftNow() {
        guard finishingCaptions else { return }
        skipRepair = true
        backfill?.cancel()
        revision.cancel()
        if process != nil { fail("Saved current captions before recognition finished.", reason: "early-save") }
    }

    private func resumeDrain() {
        drainWaiter?.resume()
        drainWaiter = nil
    }

    private var canControl: Bool {
        guard let recorder else { return false }
        return recorder.isRecording && !recorder.isStopping && !finishingCaptions
    }

    func retry() {
        guard canControl, canRetry else { return }
        restartWorkerPreservingTranscript()
    }

    func pauseCaptions() {
        guard canControl, transport == .running || transport == .recovering else { return }
        suspendCaptions(.paused)
    }

    func stopCaptions() {
        guard canControl, transport != .stopped else { return }
        suspendCaptions(.stopped)
    }

    private func suspendCaptions(_ state: CaptionTransport) {
        clock.excludeManualPause()
        recorder?.subtitleAudio = nil
        stopWorker()
        missedSpeech = true
        transport = state
        status = state.notice ?? ""
    }

    func resumeCaptions() {
        guard canControl, transport == .paused || transport == .stopped else { return }
        clock.seek(to: -(recorder?.startedAt?.timeIntervalSinceNow ?? 0))
        restartWorkerPreservingTranscript()
    }

    func restartCaptions() {
        guard canControl, transport == .running else { return }
        missedSpeech = true
        restartWorkerPreservingTranscript()
    }

    func enableMixedLanguage() {
        guard !mixedLanguage else { return }
        mixedLanguage = true
        preferences.set(true, forKey: "liveTranscriptMixedLanguage")
        if canControl && (transport == .running || canRetry) { restartWorkerPreservingTranscript() }
    }

    func changeLanguage(_ language: MeetingLanguage) {
        guard !webinarLanguage else { return }
        let wasMixed = mixedLanguage
        mixedLanguage = false
        preferences.set(false, forKey: "liveTranscriptMixedLanguage")
        selectedLanguage = language
        guard let recorder, recorder.isRecording, !recorder.isStopping, !finishingCaptions,
              wasMixed || activeLanguage != language else { return }
        activeLanguage = language
        if reviewSessionEnabled && cloudAllowed && !reviewPaused {
            _ = configureReview()
        }
        if transport == .running || canRetry { restartWorkerPreservingTranscript() }
    }

    private func restartWorkerPreservingTranscript() {
        guard let recorder, canControl else { return }
        if !webinarLanguage { activeLanguage = selectedLanguage }
        if transport == .running {
            clock.interrupted()
            missedSpeech = true
        }
        if recorder.subtitleAudio == nil { attachAudio(to: recorder) }
        interruptedPartials.formUnion(turns.pendingRows.map(\.id))
        turns.freezeForRetry(partial: partialText)
        previousText = text
        previousDisplayedText = LiveCaptionPresentation.display(previousText)
        confirmedText = previousText
        convertedCommittedLines = []
        displayedCommittedLines = []
        partialText = ""
        displayedConfirmed = previousDisplayedText
        displayedPartial = ""
        confirmedSource = nil
        launch()
    }

    func workerArguments(script: URL, model: URL) -> [String] {
        var arguments = ["-I", "-B", script.path, activeEngine.rawValue, model.path, "--language", usesMixedLanguage ? "auto" : activeLanguage.rawValue]
        let speakerModel = runtimeRoot.appendingPathComponent("model/remote-speaker-campplus.onnx")
        var isDirectory: ObjCBool = false
        if groupSpeakers, FileManager.default.fileExists(atPath: speakerModel.path, isDirectory: &isDirectory), !isDirectory.boolValue {
            arguments += ["--speaker-model", speakerModel.path]
        }
        return arguments
    }

    private func launch() {
        let id = UUID()
        sessionID = id
        clock.start(id)
        stopWorker()
        ready = false
        speakerTracking = false
        progress = CaptionWorkerProgress()
        progress.started(at: ProcessInfo.processInfo.systemUptime)
        recognitionComplete = false
        transport = .running
        status = "Starting \(languageTitle) recognition…"

        let size = activeEngine == .qwenHK17 ? "1.7B" : "0.6B"
        let model = runtime.captionModel(root: runtimeRoot, engine: activeEngine)
        let requiredFiles = ["bin/llama-server", "Qwen3-ASR-\(size)-Cantonese-HK-Q8_0.gguf",
                             "Qwen3-ASR-\(size)-Cantonese-HK.mmproj-Q8_0.gguf"]
        let files = FileManager.default
        guard let script = helperScript, files.isReadableFile(atPath: script.path), let python = runtime.captionPython(root: runtimeRoot),
              requiredFiles.allSatisfy({ files.isReadableFile(atPath: model.appendingPathComponent($0).path) }) else {
            fail("Missing local runtime or model for " + activeEngine.title + ".", reason: "missing-runtime")
            return
        }

        let input = Pipe()
        let output = Pipe()
        let writer = input.fileHandleForWriting
        // A recognizer exiting early must never send SIGPIPE to the recorder.
        guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
            fail("Could not open the audio stream.", reason: "audio-pipe")
            return
        }
        do {
            process = try OwnedCaptionWorker(executable: python,
                arguments: workerArguments(script: script, model: model), input: input, output: output)
        } catch {
            fail("Could not start the local speech engine.", reason: "launch")
            return
        }
        let (stream, continuation) = AsyncStream.makeStream(of: CaptionAudioBlock.self, bufferingPolicy: .bufferingOldest(1500))
        feed = continuation
        writerTask = Task.detached { [weak self] in
            defer { try? writer.close() }
            var pcm = CaptionPCMEncoder()
            do {
                for await block in stream {
                    try writer.write(contentsOf: pcm.encode(block))
                }
            } catch {
                await self?.workerStopped(id: id)
            }
        }
        readerTask = Task.detached { [weak self] in
            do {
                for try await line in output.fileHandleForReading.bytes.lines {
                    guard !Task.isCancelled else { break }
                    let event = try JSONDecoder().decode(CaptionEvent.self, from: Data(line.utf8))
                    await self?.receive(event, id: id)
                }
            } catch { /* EOF and invalid output take the same recovery path. */ }
            await self?.workerStopped(id: id)
        }
        scheduleTimeout(id: id, seconds: 60, finishing: false)
    }

    private static func toTraditional(_ value: String) -> String {
        value.applyingTransform(StringTransform("Simplified-Traditional"), reverse: false) ?? value
    }

    private static func convertRow(_ row: CaptionUtterance) -> CaptionUtterance {
        let converted = toTraditional(row.text)
        return converted == row.text ? row : CaptionUtterance(id: row.id, text: converted, speaker: row.speaker, speakerId: row.speakerId)
    }

    private func receive(_ event: CaptionEvent, id: UUID) {
        guard sessionID == id, process != nil else { return }
        apply(event, id: id)
    }

    /// Internal entry point for deterministic unit testing of JSON caption events.
    func applyEventJSONForTesting(_ data: Data, id: UUID) throws {
        let event = try JSONDecoder().decode(CaptionEvent.self, from: data)
        apply(event, id: id)
    }

    private func apply(_ event: CaptionEvent, id: UUID) {
        if let error = event.error { fail(error, reason: "recognizer-error"); return }
        if event.finished == true {
            if recorder != nil {
                fail("字幕引擎提早結束。", reason: "unexpected-finish")
                return
            }
            status = text.isEmpty ? "Finished · No speech recognized" : "Finished · Live draft"
            stopWorker()
            recognitionComplete = true
            resumeDrain()
            return
        }
        if event.ready == true && !ready {
            ready = true
            speakerTracking = event.speakerTracking == true
            if recorder != nil { monitorProgress(id: id) }
        }
        progress.advanced(at: ProcessInfo.processInfo.systemUptime)
        if let frames = event.processedFrames {
            clock.acknowledge(frames, channel: nil)
            return
        }
        if let through = event.committedThrough, let channel = event.committedChannel {
            clock.acknowledge(through, channel: channel)
            return
        }
        if event.delta == true, let keep = event.keepCommitted, let appended = event.appendedCommitted {
            hasStructuredRows = true
            let convertedAppended = appended.map(Self.convertRow)
            let convertedPending = (event.pendingRows ?? []).map(Self.convertRow)
            let corrected = convertedAppended.map(aliases.applying)
            if corrected != convertedAppended { hasAliasChanges = true }
            turns.applyDelta(keepCommitted: keep, appended: corrected, generation: id,
                             pending: convertedPending.map(aliases.applying))
            let clampedKeep = max(0, min(keep, convertedCommittedLines.count))
            let committedChanged = clampedKeep < convertedCommittedLines.count || !convertedAppended.isEmpty
            if committedChanged {
                if clampedKeep < convertedCommittedLines.count {
                    convertedCommittedLines.removeSubrange(clampedKeep...)
                    displayedCommittedLines.removeSubrange(clampedKeep...)
                }
                for row in convertedAppended {
                    let line = row.line
                    convertedCommittedLines.append(line)
                    displayedCommittedLines.append(LiveCaptionPresentation.display(line))
                }
                let currentConfirmed = convertedCommittedLines.joined(separator: "\n")
                confirmedText = [previousText, currentConfirmed].filter { !$0.isEmpty }.joined(separator: "\n")
                let currentDisplayed = displayedCommittedLines.joined(separator: "\n")
                displayedConfirmed = [previousDisplayedText, currentDisplayed].filter { !$0.isEmpty }.joined(separator: "\n")
                glossary.observeOpening(confirmedText)
                if reviewSessionEnabled {
                    revision.reconcileLocally(confirmedForReview, protectedRows: turns.protectedRows, rowIDs: reviewRowIDs)
                }
            }
            partialText = convertedPending.map(\.line).joined(separator: "\n")
            displayedPartial = LiveCaptionPresentation.display(partialText)
        } else if let confirmed = event.confirmed {
            if confirmed != confirmedSource {
                confirmedSource = confirmed
                let converted = Self.toTraditional(confirmed)
                confirmedText = [previousText, converted].filter { !$0.isEmpty }.joined(separator: "\n")
                displayedConfirmed = LiveCaptionPresentation.display(confirmedText)
                glossary.observeOpening(confirmedText)
            }
            let partial = event.partial ?? ""
            partialText = Self.toTraditional(partial)
            displayedPartial = LiveCaptionPresentation.display(partialText)
            if let rows = event.committedRows {
                hasStructuredRows = true
                let corrected = rows.map(aliases.applying)
                if corrected != rows { hasAliasChanges = true }
                turns.replace(corrected, generation: id, pending: (event.pendingRows ?? []).map(aliases.applying))
            }
            if reviewSessionEnabled {
                revision.reconcileLocally(confirmedForReview, protectedRows: turns.protectedRows, rowIDs: reviewRowIDs)
            }
        }
        if recorder != nil {
            status = confirmedText.isEmpty && partialText.isEmpty ? "Listening · Waiting for speech" : "Transcribing · \(languageTitle)"
        }
    }

    private func monitorProgress(id: UUID) {
        timeoutTask?.cancel()
        timeoutTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                guard let self, self.sessionID == id, self.canControl else { return }
                let now = ProcessInfo.processInfo.systemUptime
                let warning = self.progress.inputWarning(at: now)
                if warning != self.inputWarning {
                    self.inputWarning = warning
                    if let warning {
                        Self.log.notice("Caption input warning: \(warning.message, privacy: .public)")
                    }
                }
                if self.progress.isStalled(at: now) {
                    self.fail("字幕引擎超過 30 秒冇處理音訊。", reason: "progress-timeout")
                    return
                }
            }
        }
    }

    private func scheduleTimeout(id: UUID, seconds: UInt64, finishing: Bool) {
        timeoutTask?.cancel()
        timeoutTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            guard let self, self.sessionID == id, self.process != nil,
                  finishing ? self.recorder == nil : !self.ready else { return }
            self.fail("The speech engine timed out.", reason: "timeout")
        }
    }

    private func workerStopped(id: UUID) {
        if sessionID == id, process != nil { fail("The speech engine stopped.", reason: "worker-exit") }
    }

    private func stopWorker() {
        inputWarning = nil
        recoveryTask?.cancel()
        recoveryTask = nil
        timeoutTask?.cancel()
        timeoutTask = nil
        feed?.finish()
        feed = nil
        writerTask?.cancel()
        readerTask?.cancel()
        terminatingWorkers.removeAll { $0.didFinishCleanup }
        if let process {
            process.stop()
            terminatingWorkers.append(process)
        }
        process = nil
        writerTask = nil
        readerTask = nil
    }

    func shutdown() {
        skipRepair = true
        backfill?.cancel()
        transport = .inactive
        sessionID = UUID()
        checkpoint?.cancel()
        checkpoint = nil
        revision.cancel()
        if prepareReview != nil { revision.setReviewer { _ in throw TranscriptReviewError.unavailable } }
        recorder?.subtitleAudio = nil
        recorder?.finalizeSubtitles = nil
        recorder = nil
        stopWorker()
        terminatingWorkers.forEach { $0.stop(immediately: true) }
        terminatingWorkers.removeAll()
        resumeDrain()
        closeWindow()
    }

    private static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "LocalMeetingRecorder", category: "LiveCaptions")

    private func fail(_ message: String, reason: String) {
        Self.log.error("Caption interruption: \(reason, privacy: .public)")
        clock.interrupted()
        let hadWorker = process != nil
        stopWorker()
        missedSpeech = true
        status = message
        resumeDrain()
        guard let recorder, !recorder.isStopping, !finishingCaptions else { return }
        // Keep counting the recorded frames for post-meeting repair. No PCM
        // is sent to a failed worker or retained in an unbounded queue.
        transport = .failed
        // Do not loop on a broken runtime or repeatedly crash the model.
        let now = ProcessInfo.processInfo.systemUptime
        guard hadWorker, lastAutomaticRetry.map({ now - $0 >= 60 }) ?? true else { return }
        let failedID = sessionID
        transport = .recovering
        recoveryTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            guard let self, self.sessionID == failedID, self.transport == .recovering,
                  self.canControl else { return }
            self.lastAutomaticRetry = ProcessInfo.processInfo.systemUptime
            self.restartWorkerPreservingTranscript()
        }
    }

    func showWindow() {
        if window == nil {
            let view = MeetingCaptionWindow(observer: CaptionWindowObserver(self), revision: revision)
            window = CaptionWidgetWindow(content: view)
        }
        window?.makeKeyAndOrderFront(nil)
    }

    func setWindowExpanded(_ expanded: Bool, animated: Bool = true) {
        guard let window, windowExpanded != expanded else { return }
        windowExpanded = expanded
        window.resizeCard(expanded: expanded, animated: animated)
    }

    func closeWindow() {
        window?.close()
        window?.contentView = nil
        window = nil
        windowExpanded = false
    }
}

private enum LiveWordingError: LocalizedError {
    case recordingEnded, invalidEdit, invalidSpeaker
    var errorDescription: String? {
        switch self {
        case .recordingEnded: "錄音已經結束。請複製修改內容，到 Open Transcript 儲存。"
        case .invalidEdit: "請輸入一段非空白字幕。"
        case .invalidSpeaker: "請輸入最多 64 字的單行講者名稱，名稱不可包含冒號。"
        }
    }
}

struct CaptionReviewSourcePicker: View {
    @ObservedObject var captions: MeetingCaptions

    var body: some View {
        Picker("文字校訂方式", selection: Binding(get: { captions.selectedReviewSource }, set: captions.selectReviewSource)) {
            ForEach(CaptionReviewSource.allCases, id: \.self) { source in
                Text(source.title).tag(source)
            }
        }
        .pickerStyle(.menu)
        .disabled(captions.reviewSelectionLocked)
        .accessibilityIdentifier("recorder.caption.review-source")
    }
}

private struct CaptionReviewProgress: View {
    @ObservedObject var revision: LiveTranscriptRevision
    let source: CaptionReviewSource

    var body: some View {
        HStack {
            Text("\(source.destination) · \(revision.status)")
                .font(.caption).foregroundStyle(.secondary)
            if revision.canRetryFailedReview {
                Button("重試校訂") { revision.retryFailedReview() }
            }
        }
    }
}

/// Each caption surface uses the same actions. Closing the window only hides it.
struct CaptionTransportControls: View {
    let state: CaptionTransport
    let inputWarning: CaptionInputWarning?
    let bookmark: () -> Void
    let bookmarkCount: Int
    let autoLanguage: () -> Void
    let mixedLanguage: Bool
    let pause: () -> Void
    let resume: () -> Void
    let retry: () -> Void
    let restart: () -> Void
    let stop: () -> Void

    @MainActor init(_ captions: MeetingCaptions) {
        state = captions.transport
        bookmark = { [weak captions] in captions?.addBookmark() }
        bookmarkCount = captions.bookmarkCount
        mixedLanguage = captions.mixedLanguage
        autoLanguage = { [weak captions] in captions?.enableMixedLanguage() }
        inputWarning = captions.inputWarning
        pause = { [weak captions] in captions?.pauseCaptions() }
        resume = { [weak captions] in captions?.resumeCaptions() }
        retry = { [weak captions] in captions?.retry() }
        restart = { [weak captions] in captions?.restartCaptions() }
        stop = { [weak captions] in captions?.stopCaptions() }
    }

    var body: some View {
        HStack(spacing: 12) {
            if let notice = state.notice {
                Text(notice)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(state == .failed ? Color.orange : Color.secondary)
                    .lineLimit(1)
                    .captionActionIdentifier("caption.notice")
            }
            Spacer(minLength: 0)
            if state != .inactive {
                Button(action: bookmark) {
                    Label("書籤 \(bookmarkCount)", systemImage: "bookmark.fill")
                }
                .help("標記目前錄音位置")
                .captionActionIdentifier("caption.bookmark")
            }
            // Debug window tests invoke the same button action without synthesizing
            // a mouse click while SwiftUI may still be transitioning between cards.
            switch state {
            case .running:
                Button("暫停字幕", systemImage: "pause.fill", action: pause)
                    .captionActionIdentifier("caption.pause", onPress: pause)
                Button("重新啟動", systemImage: "arrow.clockwise", action: restart)
                    .help("字幕卡住時重新啟動辨識，保留已有文字")
                    .captionActionIdentifier("caption.restart", onPress: restart)
            case .paused, .stopped:
                Button(state == .paused ? "繼續字幕" : "開啟字幕", systemImage: "play.fill", action: resume)
                    .captionActionIdentifier("caption.resume", onPress: resume)
            case .failed, .recovering:
                Button("重試", systemImage: "arrow.clockwise", action: retry)
                    .captionActionIdentifier("caption.retry", onPress: retry)
            case .inactive:
                EmptyView()
            }
            if state != .stopped && state != .inactive {
                Button("停止字幕", systemImage: "stop.fill", action: stop)
                    .help("保留逐字稿並繼續錄音")
                    .captionActionIdentifier("caption.stop", onPress: stop)
            }
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
        .font(.callout)
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct MeetingCaptionControls: View {
    @ObservedObject var captions: MeetingCaptions
    @ObservedObject var recorder: RecordingEngine
    let busy: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let issue = captions.reviewSetupIssue {
                Text(issue).font(.caption).foregroundStyle(.secondary)
            }
            if !recorder.isRecording {
                Toggle("Live Transcript for this recording", isOn: $captions.requested)
                    .disabled(busy)
                Text("Live captions use system audio and microphone input. A draft is saved with this recording.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !captions.isEnabled(on: recorder) && !recorder.isStopping {
                Picker("Transcript engine", selection: $captions.selectedEngine) {
                    ForEach(LiveTranscriptEngine.allCases, id: \.self) { engine in
                        Text(engine.title).tag(engine)
                    }
                }
                .frame(maxWidth: 400, alignment: .leading)
                .accessibilityIdentifier("recorder.record.caption-engine")
                .disabled(busy)
            }
            if !recorder.isStopping && !captions.finishingCaptions {
                Picker("Spoken language", selection: $captions.liveLanguageCode) {
                    Text("Auto · 粵 / 普 / EN").tag("auto")
                    ForEach(MeetingLanguage.allCases, id: \.self) { language in
                        Text(language.displayName).tag(language.rawValue)
                    }
                }
                .frame(maxWidth: 400, alignment: .leading)
                .accessibilityIdentifier("recorder.record.caption-language")
                .disabled(busy || captions.webinarLanguage)
            }
            if (captions.requested || recorder.isRecording) && !recorder.isStopping && !captions.reviewSelectionLocked && !captions.webinarLanguage {
                CaptionReviewSourcePicker(captions: captions)
                    .frame(maxWidth: 400, alignment: .leading)
            }
            if (captions.requested || recorder.isRecording) && !captions.isEnabled(on: recorder) && !recorder.isStopping {
                Toggle("為今次錄音開啟定時校訂", isOn: $captions.reviewRequested)
                    .disabled(!captions.cloudAllowed || busy)
                if captions.reviewRequested {
                    Text("每 30 秒將已確認嘅字幕文字送去\(captions.selectedReviewSource.destination)，校訂稿會另外儲存。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if !captions.cloudAllowed {
                    Text("Local Only mode is on.").font(.caption).foregroundStyle(.secondary)
                }
            }
            if recorder.isRecording && !captions.isEnabled(on: recorder) && !recorder.isStopping {
                Button("Enable Live Transcript") {
                    captions.enableDuringRecording(on: recorder)
                }
                .accessibilityIdentifier("recorder.record.enable-live-transcript")
                .background(RecorderDestinationAccessibilityMarker(
                    identifier: "recorder.record.enable-live-transcript.marker", label: "Enable Live Transcript"
                ).allowsHitTesting(false))
                .disabled(busy)
                Text("Captions start here and save with this recording.")
                    .font(.caption).foregroundStyle(.secondary)
            } else if !captions.status.isEmpty {
                if let warning = captions.inputWarning {
                    Label(warning.message, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout).foregroundStyle(.orange)
                }
                if recorder.isRecording && !recorder.isStopping && captions.transport != .inactive {
                    CaptionTransportControls(captions).frame(maxWidth: 410)
                }
                HStack {
                    if recorder.isRecording && captions.isEnabled(on: recorder) && (!captions.reviewSessionEnabled || captions.reviewPaused) && captions.cloudAllowed && !captions.webinarLanguage {
                        Button(captions.selectedReviewSource == .codex ? "使用 Codex 校訂" : "開啟 AI 文字校訂") { captions.enableReview() }
                            .help("每 30 秒將已確認嘅字幕文字送去\(captions.selectedReviewSource.destination) 校訂")
                    }
                    if captions.finishingCaptions {
                        Button("Save Current Draft Now") { captions.saveCurrentDraftNow() }
                    }
                    Button("Open Live Transcript") { captions.showWindow() }
                    Text(captions.status).font(.caption).foregroundStyle(.secondary)
                }
                if recorder.isRecording && captions.reviewSessionEnabled {
                    if captions.reviewPaused {
                        Text("雲端校訂已暫停").font(.caption).foregroundStyle(.secondary)
                    } else {
                        CaptionReviewProgress(revision: captions.revision, source: captions.activeReviewSource)
                    }
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

@MainActor
private final class CaptionWindowObserver: ObservableObject {
    weak var captions: MeetingCaptions?
    private var observation: AnyCancellable?

    init(_ captions: MeetingCaptions) {
        self.captions = captions
        observation = captions.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }
    }
}

private struct MeetingCaptionWindow: View {
    @ObservedObject var observer: CaptionWindowObserver
    @ObservedObject var revision: LiveTranscriptRevision
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.recorderReduceMotionOverride) private var reduceMotionOverride
    private var reduceMotion: Bool { reduceMotionOverride ?? systemReduceMotion }

    private var wordAction: ((UUID, Int, CaptionWordDecision) throws -> Void)? {
        guard let captions = observer.captions, captions.canEdit else { return nil }
        return { [weak captions] line, part, decision in
            guard let captions else { throw LiveWordingError.recordingEnded }
            try captions.resolveReviewWord(line: line, part: part, decision: decision)
        }
    }

    private var editAction: ((String, String) throws -> Void)? {
        guard let captions = observer.captions, captions.canEdit else { return nil }
        return { [weak captions] id, text in
            guard let captions else { throw LiveWordingError.recordingEnded }
            try captions.saveLiveWording(id: id, text: text)
        }
    }

    private var speakerAction: ((String, String) throws -> Void)? {
        guard let captions = observer.captions, captions.canEdit else { return nil }
        return { [weak captions] id, name in
            guard let captions else { throw LiveWordingError.recordingEnded }
            try captions.renameSpeaker(id, to: name)
        }
    }

    var body: some View {
        if let captions = observer.captions { presentation(captions) }
    }

    private func presentation(_ captions: MeetingCaptions) -> some View {
        let turns = captions.turns
        let confirmed = turns.rows.isEmpty ? captions.displayedConfirmed : turns.confirmedText
        let partial = captions.visiblePartial
        let copy = turns.rows.isEmpty ? captions.text : [confirmed, partial].filter { !$0.isEmpty }.joined(separator: "\n")
        let controls = captions.transport == .inactive ? nil : CaptionTransportControls(captions)
        func expanded() -> CaptionWindowPresentation {
            CaptionWindowPresentation(modelTitle: "\(captions.activeEngine.title) · \(captions.languageTitle)\(captions.speakerTracking ? " · 講者分組" : "")", status: captions.status,
                                  rows: turns.rows, confirmed: confirmed, provisional: partial,
                                  effectiveText: copy,
                                  reviewed: captions.reviewSessionEnabled ? turns.displayReview(revision.reviewedText) : nil,
                                  reviewStatus: revision.status, controls: controls,
                                  reviewLines: captions.displayedReviewLines,
                                  resolveWord: wordAction, reviewedProvisional: captions.reviewedProvisional,
                                  saveWording: editAction,
                                  collapse: { [weak captions] in captions?.setWindowExpanded(false) },
                                  dismiss: { [weak captions] in captions?.closeWindow() },
                                  reviewProviderTitle: captions.activeReviewSource.destination,
                                  speakers: turns.speakers, renameSpeaker: speakerAction,
                                  activeLanguage: captions.activeLanguage,
                                  changeLanguage: captions.canEdit ? { [weak captions] language in captions?.changeLanguage(language) } : nil)
        }
        return ZStack {
            if captions.windowExpanded {
                expanded()
                    .transition(reduceMotion ? .identity : .opacity.combined(with: .offset(y: 4)))
            } else {
                CompactCaptionCard(confirmed: confirmed, partial: partial, status: captions.status, controls: controls, speakerLabels: turns.speakers.map(\.name)) { [weak captions] in
                    captions?.setWindowExpanded(true)
                }
                .transition(reduceMotion ? .identity : .opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(.primary.opacity(0.13), lineWidth: 1)
                .allowsHitTesting(false)
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: captions.windowExpanded)
        .id(captions.documentID)
    }
}
