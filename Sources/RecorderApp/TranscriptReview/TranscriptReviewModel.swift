import Combine
import Foundation

@MainActor
final class TranscriptReviewModel: ObservableObject {
    @Published var context = ""
    @Published var additionalTerms = ""
    @Published var referenceTerms = ""
    @Published private(set) var analysisModel = ""
    @Published private(set) var analysis: TranscriptReviewAnalysis?
    @Published private(set) var decisions: [TranscriptReviewDecision] = []
    @Published private(set) var candidates: [TranscriptReviewCandidate] = []
    @Published private(set) var status = "讀取校對資料…"
    @Published private(set) var isWorking = false
    @Published private(set) var isReady = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var document: TranscriptReviewDocument?
    private let service: TranscriptReviewService
    let session: RecordingSession
    let baseline: String
    private var snapshot: OpenAICompatibleProviderSnapshot?
    private var privacyObserver: AnyCancellable?
    private var task: Task<Void, Never>?
    private var generation = UUID()
    var admission: () -> Bool = { true }

    init(service: TranscriptReviewService, session: RecordingSession, draft: String) {
        self.service = service; self.session = session; baseline = draft
        privacyObserver = service.privacy.$isEnabled.dropFirst().sink { [weak self] enabled in
            if enabled { self?.cancel() }
        }
    }
    var confirmedTerms: [String] { currentDocument?.confirmedTerms ?? [] }
    var acceptedCount: Int { decisions.filter { $0.accepted && $0.replacement != $0.issue.quote }.count }
    var llmModel: String { analysisModel }
    var asrModel: String { snapshot?.profile.asrModel ?? document?.asrModel ?? "" }
    var currentDocument: TranscriptReviewDocument? {
        guard var value = document else { return nil }
        value.context = context; value.additionalTerms = additionalTerms; value.referenceTerms = referenceTerms
        value.analysis = analysis; value.decisions = decisions; value.candidates = candidates
        value.llmModel = llmModel; value.asrModel = asrModel
        return value
    }

    func prepare() async {
        do {
            let session = session; let baseline = baseline
            let value = try await Task.detached(priority: .utility) {
                try TranscriptReviewService.prepare(session: session, draft: baseline)
            }.value
            try Task.checkCancellation()
            document = value; context = value.context; additionalTerms = value.additionalTerms
            referenceTerms = value.referenceTerms; analysis = value.analysis; analysisModel = value.llmModel
            decisions = value.decisions; candidates = value.candidates; isReady = true
            status = analysis == nil ? "輸入背景後，開始 AI 校對。" : "已載入上次校對進度。"
        } catch { fail(error) }
    }

    func startAnalysis() { launch { await self.analyze() } }
    func startAlignment() { launch { await self.alignTimes() } }
    func startRetranscription(_ id: UUID) { launch { await self.retranscribe(id) } }
    private func launch(_ action: @escaping @MainActor () async -> Void) {
        guard !isWorking else { return }
        task = Task { await action() }
    }
    func cancel() {
        generation = UUID(); task?.cancel(); task = nil; isWorking = false
        status = "已取消；原逐字稿保持不變。"
    }
    func updateDecision(_ id: UUID, _ update: (inout TranscriptReviewDecision) -> Void) {
        guard !isWorking, let index = decisions.firstIndex(where: { $0.id == id }) else { return }
        let previous = decisions[index]
        update(&decisions[index])
        if previous.start != decisions[index].start || previous.end != decisions[index].end {
            decisions[index].rangeSource = .manual; decisions[index].alignmentModel = nil
        }
    }
    func setAudioTime(_ id: UUID, seconds: Double, start: Bool) {
        guard seconds.isFinite, seconds >= 0, seconds <= session.duration else { return }
        updateDecision(id) {
            if $0.rangeSource == nil { $0.start = nil; $0.end = nil }
            if start { $0.start = seconds } else { $0.end = seconds }
            $0.rangeSource = .manual; $0.alignmentModel = nil
        }
    }
    func adoptCandidate(_ id: UUID, candidate: String) {
        guard let decision = decisions.first(where: { $0.id == id }), !candidate.isEmpty else { return }
        let replacement = decision.issue.replacement(adopting: candidate, in: decision.replacement)
        updateDecision(id) {
            $0.confirmedTerm = candidate
            if let replacement { $0.replacement = replacement; $0.accepted = replacement != $0.issue.quote }
        }
        status = replacement == nil
            ? "已確認詞語；無法唯一找出要換的字詞，請在下方手動編輯句子。尚未啟動第二次 ASR。"
            : "已採用候選並加入文字修訂。尚未啟動第二次 ASR；可按第二次 ASR 重辨識。"
    }
    func alignTimes() async {
        guard !isWorking, let value = currentDocument else { return }
        let attempt = UUID(); generation = attempt; isWorking = true; errorMessage = nil
        defer { if generation == attempt { isWorking = false } }
        do { try await alignPending(value: value, attempt: attempt) }
        catch { if generation == attempt { fail(error) } }
    }
    private func alignPending(value: TranscriptReviewDocument, attempt: UUID) async throws {
        try checkAdmission()
        let pending = decisions.filter { decision in
            !decision.hasUsableAudioRange && value.sources.contains {
                $0.id == decision.issue.sourceID && $0.start != nil && $0.end != nil
            }
        }
        guard !pending.isEmpty else {
            status = "現有可對齊範圍已保留；沒有原 ASR 分段的項目需手動定位。"; return
        }
        try TranscriptReviewService.validateAudio(value)
        status = "Qwen 正在本機 Apple GPU 對齊 \(pending.count) 項疑點；不會重做 ASR…"
        let result = try await service.aligner.align(audio: session.recordingURL, sources: value.sources, issues: pending.map(\.issue))
        try checkAdmission(); guard generation == attempt else { return }
        try TranscriptReviewService.validateAudio(value)
        for aligned in result {
            guard let index = decisions.firstIndex(where: { $0.issue.sourceID == aligned.sourceID && $0.issue.quote == aligned.quote }),
                  !decisions[index].hasUsableAudioRange,
                  (try? TranscriptReviewAudioRange.validated(start: aligned.start, end: aligned.end, duration: session.duration)) != nil else { continue }
            decisions[index].start = aligned.start; decisions[index].end = aligned.end
            decisions[index].rangeSource = .forcedAlignment
            decisions[index].alignmentModel = QwenTranscriptReviewAligner.modelName
        }
        try saveProgress()
        let remaining = decisions.filter { !$0.hasUsableAudioRange }.count
        status = remaining == 0 ? "對齊完成。時間為 Qwen 估算，請回聽確認；尚未重做 ASR 或修改原稿。"
            : "已保留有效對齊結果；另有 \(remaining) 項沒有可靠時間，請回聽手動定位。尚未重做 ASR。"
    }

    func analyze() async {
        guard !isWorking, let value = currentDocument else { return }
        let attempt = UUID(); generation = attempt; isWorking = true; errorMessage = nil
        defer { if generation == attempt { isWorking = false } }
        do {
            try checkAdmission()
            let captured = try providerSnapshot()
            try saveProgress()
            let background = "Meeting title: \(session.displayName)\nUser-provided background: \(value.context)\nReference vocabulary (not verified as spoken): \(value.referenceTerms)\nUser-confirmed vocabulary: \(value.confirmedTerms.joined(separator: ", "))"
            let result = try await service.analyzer.analyze(sources: value.sources, context: background, snapshot: captured) { [weak self] message in
                await self?.updateProgress(message, attempt: attempt)
            }
            try checkAdmission(); guard generation == attempt else { return }
            let checked = try result.validated(sources: value.sources)
            analysis = checked; analysisModel = captured.profile.llmModel
            let previous = decisions
            decisions = checked.issues.compactMap { issue in
                if let retained = previous.first(where: { $0.issue.sourceID == issue.sourceID && $0.issue.quote == issue.quote }) {
                    return retained
                }
                return value.sources.first(where: { $0.id == issue.sourceID }).map { .init(issue: issue, source: $0) }
            }
            // Additional advisory signals are merged after LLM review, retaining provenance.
            let extra = TranscriptReviewSignals.find(sources: value.sources,
                quality: TranscriptQualityReport.load(from: session.folderURL))
            for signal in extra where !decisions.contains(where: { $0.issue.sourceID == signal.issue.sourceID && $0.issue.quote == signal.issue.quote }) {
                guard decisions.count < 60, let source = value.sources.first(where: { $0.id == signal.issue.sourceID }) else { continue }
                if let retained = previous.first(where: { $0.issue.sourceID == signal.issue.sourceID && $0.issue.quote == signal.issue.quote }) {
                    decisions.append(retained)
                } else {
                    var decision = TranscriptReviewDecision(issue: signal.issue, source: source)
                    decision.origin = signal.origin; decisions.append(decision)
                }
            }
            candidates = candidates.filter { candidate in decisions.contains(where: { $0.id == candidate.issueID }) }
            try saveProgress(); status = "找到 \(decisions.count) 項需覆核內容。候選詞尚未確認。"
            do { try await alignPending(value: value, attempt: attempt) }
            catch {
                try Task.checkCancellation()
                guard generation == attempt else { return }
                errorMessage = (error as? TranscriptReviewError)?.localizedDescription ?? TranscriptReviewError.alignmentUnavailable.localizedDescription
                status = "校對結果已保留；音訊時間未能對齊，可重試或手動定位。"
            }
            if let discarded = checked.discardedIssueCount, discarded > 0 {
                status += " 另有 \(discarded) 項 AI 引用無法精確定位，未納入修改；不代表原文沒有錯誤。"
            }
        } catch { if generation == attempt { fail(error) } }
    }

    func retranscribe(_ id: UUID) async {
        guard !isWorking, let value = currentDocument,
              let decision = decisions.first(where: { $0.id == id }) else { return }
        let attempt = UUID(); generation = attempt; isWorking = true; errorMessage = nil
        defer { if generation == attempt { isWorking = false } }
        do {
            try checkAdmission()
            guard decision.hasUsableAudioRange, let start = decision.start, let end = decision.end else { throw TranscriptReviewError.invalidRange }
            let range = try TranscriptReviewAudioRange.validated(start: start, end: end, duration: session.duration)
            // Global terms are explicitly entered by the user; per-issue confirmations
            // from other clips never become an unrelated long vocabulary prompt.
            let localTerms = ([decision.confirmedTerm] + additionalTerms.components(separatedBy: .newlines))
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            let prompt = try TranscriptReviewPrompt.make(context: context, confirmedTerms: localTerms)
            let captured = try providerSnapshot()
            if candidates.contains(where: { $0.issueID == id && $0.prompt == prompt && $0.range == range && $0.asrModel == captured.profile.asrModel && $0.providerEndpoint == captured.profile.baseURL.absoluteString }) {
                status = "已保留相同設定的辨識結果；修改詞語或範圍後可再試。"; return
            }
            try TranscriptReviewService.validateAudio(value)
            try saveProgress(); status = "重新辨識 \(Int(start))–\(Int(end)) 秒；只傳送這段音訊…"
            let text = try await service.clips.transcribe(source: session.recordingURL, range: range, prompt: prompt, snapshot: captured)
            try checkAdmission(); guard generation == attempt else { return }
            try TranscriptReviewService.validateAudio(value)
            candidates.append(.init(id: UUID(), issueID: id, range: range, prompt: prompt,
                                    text: text, asrModel: captured.profile.asrModel, createdAt: Date(),
                                    providerEndpoint: captured.profile.baseURL.absoluteString))
            try saveProgress(); status = "候選已保存。請回聽並編輯要替換的原文，再勾選接受。"
        } catch { if generation == attempt { fail(error) } }
    }

    func revised(current: String) throws -> String {
        guard let value = currentDocument else { throw TranscriptReviewError.unavailable }
        return try value.revised(current: current)
    }
    func makeCommit(current: String) throws -> TranscriptReviewCommit {
        guard let value = currentDocument, acceptedCount > 0 else { throw TranscriptReviewError.unavailable }
        let revised = try value.revised(current: current)
        guard revised != baseline else { throw TranscriptReviewError.unavailable }
        try TranscriptReviewService.validateAudio(value)
        var commit = TranscriptReviewCommit(baseRevision: value.baseRevision, original: value.originalCanonical,
            revised: revised, context: context, confirmedTerms: value.confirmedTerms,
            llmModel: llmModel, asrModel: asrModel, candidates: candidates)
        commit.analysis = analysis; commit.decisions = decisions
        return commit
    }
    func saveProgress() throws {
        guard let value = currentDocument else { return }
        try TranscriptReviewStore.save(value, in: session.folderURL)
    }
    func showError(_ error: Error) { fail(error) }
    func showSaveFailure(_ message: String) {
        errorMessage = message
        status = "保存未完成；請重新開啟逐字稿檢查最新版本。"
    }
    private func providerSnapshot() throws -> OpenAICompatibleProviderSnapshot {
        if let snapshot { return snapshot }
        let value = try service.snapshot(); snapshot = value; return value
    }
    private func checkAdmission() throws {
        try service.admit()
        guard admission() else { throw TranscriptReviewError.unavailable }
    }
    private func updateProgress(_ message: String, attempt: UUID) {
        if generation == attempt { status = message }
    }
    private func fail(_ error: Error) {
        if error is CancellationError { status = "已取消；原逐字稿保持不變。"; return }
        errorMessage = (error as? TranscriptReviewError)?.localizedDescription
            ?? "校對未完成。請檢查模型連線、檔案及權限後重試。"
        status = "未修改原逐字稿。"
    }
}
