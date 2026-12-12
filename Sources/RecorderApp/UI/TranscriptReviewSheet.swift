import AVKit
import SwiftUI

struct TranscriptReviewActions {
    let service: TranscriptReviewService
    let canProcess: @MainActor () -> Bool
    let save: @MainActor (RecordingSession, TranscriptReviewCommit) async -> LibrarySaveOutcome
}
private struct TranscriptReviewActionsKey: EnvironmentKey {
    static let defaultValue: TranscriptReviewActions? = nil
}
extension EnvironmentValues {
    var transcriptReviewActions: TranscriptReviewActions? {
        get { self[TranscriptReviewActionsKey.self] }
        set { self[TranscriptReviewActionsKey.self] = newValue }
    }
}

struct TranscriptReviewSheet: View {
    @StateObject private var model: TranscriptReviewModel
    @StateObject private var playback = TranscriptReviewPlayback()
    @Binding private var editorText: String
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.recorderReduceMotionOverride) private var reduceMotionOverride
    private var reduceMotion: Bool { reduceMotionOverride ?? systemReduceMotion }
    @State private var isSaving = false
    private let actions: TranscriptReviewActions

    init(session: RecordingSession, editorText: Binding<String>, actions: TranscriptReviewActions) {
        self.init(model: TranscriptReviewModel(service: actions.service, session: session, draft: editorText.wrappedValue),
                  editorText: editorText, actions: actions)
    }

    init(model: TranscriptReviewModel, editorText: Binding<String>, actions: TranscriptReviewActions) {
        self.actions = actions; _editorText = editorText
        _model = StateObject(wrappedValue: model)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Label("AI 逐字稿校對", systemImage: "text.magnifyingglass")
                    .font(.title2.weight(.semibold))
                Spacer()
                Button("關閉") { dismiss() }.disabled(isSaving)
            }.padding()
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("先確認會議背景及詞語，再只重辨識需要回聽的片段。AI 猜測不會直接修改逐字稿。")
                        .foregroundStyle(.secondary)
                    backgroundSection
                    HStack {
                        Button(model.analysis == nil ? "開始 AI 校對" : "重新分析初稿") { model.startAnalysis() }
                            .disabled(!model.isReady || model.isWorking || isSaving || !actions.canProcess())
                            .accessibilityIdentifier("recorder.transcript.review.analyze")
                        if model.analysis != nil {
                            Button("對齊疑點時間（Qwen）") { model.startAlignment() }
                                .disabled(model.isWorking || isSaving || !actions.canProcess())
                                .accessibilityIdentifier("recorder.transcript.review.align")
                        }
                        Button("儲存校對進度") {
                            do { try model.saveProgress() } catch { model.showError(error) }
                        }.disabled(!model.isReady || model.isWorking || isSaving)
                        if model.isWorking {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Button("取消處理") { model.cancel() }
                            }
                            .transition(.opacity)
                        }
                    }
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: model.isWorking)
                    Text(model.status).font(.callout).accessibilityIdentifier("recorder.transcript.review.status")
                    if !actions.canProcess() {
                        Text("目前無法呼叫模型：請確認 Privacy Mode 已關閉、錄音仍在目前工作區，且沒有錄音／轉錄正在進行。")
                            .foregroundStyle(.orange)
                    }
                    if let error = model.errorMessage { Text(error).foregroundStyle(.red).textSelection(.enabled) }
                    if editorText != model.baseline {
                        Text("編輯內容已變更，這次校對已過期。請關閉後重新開始。")
                            .foregroundStyle(.orange)
                    }
                    if let analysis = model.analysis { understanding(analysis) }
                    if let player = playback.player {
                        VideoPlayer(player: player).id(ObjectIdentifier(player)).frame(height: 150)
                    }
                    ForEach(model.decisions) { decision in issueCard(decision) }
                }.padding()
            }
            Divider()
            HStack {
                HStack(spacing: 4) {
                    Text("已選")
                    Text(verbatim: String(model.acceptedCount))
                        .monospacedDigit()
                        .contentTransition(reduceMotion ? .identity : .numericText(value: Double(model.acceptedCount)))
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: model.acceptedCount)
                    Text("項修改 · 候選需人工回聽確認")
                }
                .font(.caption).foregroundStyle(.secondary)
                .accessibilityElement(children: .combine)
                Spacer()
                Button("儲存所選文字修訂（不重做 ASR）") { saveRevision() }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.acceptedCount == 0 || model.isWorking || isSaving || editorText != model.baseline)
                    .accessibilityIdentifier("recorder.transcript.review.commit")
            }.padding()
        }
        .frame(minWidth: 820, idealWidth: 960, minHeight: 660, idealHeight: 800)
        .background(Color(nsColor: .windowBackgroundColor))
        .task {
            model.admission = actions.canProcess
            await model.prepare()
        }
        .onChange(of: actions.canProcess()) { _, allowed in
            if !allowed { model.cancel(); playback.stop() }
        }
        .onDisappear {
            model.cancel(); playback.stop()
            if model.isReady { try? model.saveProgress() }
        }
        .interactiveDismissDisabled(isSaving)
    }

    private var backgroundSection: some View {
        GroupBox("1. 會議背景與詞表") {
            VStack(alignment: .leading, spacing: 10) {
                Text("會議名稱：\(model.session.displayName)").font(.caption)
                TextField("議程、參加者、項目背景，及對 AI 問題的回答", text: $model.context, axis: .vertical)
                    .lineLimit(3...6).textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("recorder.transcript.review.context")
                HStack(alignment: .top) {
                    VStack(alignment: .leading) {
                        Text("項目參考詞表（每行一詞；只供搜尋候選）").font(.caption)
                        TextEditor(text: $model.referenceTerms).frame(height: 85).border(.secondary.opacity(0.3))
                    }
                    VStack(alignment: .leading) {
                        Text("你確認的相關詞語（每行一詞；會傳給 ASR）").font(.caption)
                        TextEditor(text: $model.additionalTerms).frame(height: 85).border(.secondary.opacity(0.3))
                            .accessibilityIdentifier("recorder.transcript.review.confirmed-terms")
                    }
                }
            }.padding(6).disabled(!model.isReady || model.isWorking || isSaving)
        }
    }

    private func understanding(_ analysis: TranscriptReviewAnalysis) -> some View {
        GroupBox("2. AI 對會議的暫定理解（尚未確認）") {
            VStack(alignment: .leading, spacing: 8) {
                Text(analysis.topic).textSelection(.enabled)
                if let discarded = analysis.discardedIssueCount, discarded > 0 {
                    Text("有 \(discarded) 項 AI 引用無法唯一對應原文，已排除；這份結果仍需回聽。")
                        .font(.callout).foregroundStyle(.orange)
                }
                Text("可能詞語：" + analysis.keywords.joined(separator: "、"))
                    .font(.callout).foregroundStyle(.secondary)
                ForEach(Array(analysis.questions.enumerated()), id: \.offset) { _, question in
                    Label(question, systemImage: "questionmark.circle")
                }
                Text("請把補充或更正填入上方會議背景。第二次 STT 只使用你填寫的背景及已確認詞語。")
                    .font(.caption).foregroundStyle(.secondary)
            }.frame(maxWidth: .infinity, alignment: .leading).padding(6)
        }
    }

    private func issueCard(_ decision: TranscriptReviewDecision) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(decision.origin).font(.caption.bold()).foregroundStyle(.secondary)
                    Text("片段 \(decision.issue.sourceID + 1)").font(.caption)
                    Spacer()
                    Toggle("儲存此處文字修改", isOn: decisionBinding(decision.id, \.accepted, default: false))
                        .toggleStyle(.checkbox)
                }
                Text("原文：\(decision.issue.quote)").textSelection(.enabled)
                Text(decision.issue.reason).font(.callout).foregroundStyle(.secondary)
                let suggestions = suggestions(for: decision)
                if !suggestions.isEmpty {
                    Text("候選詞（未經音訊核實；採用會保留句子其餘文字）").font(.caption).foregroundStyle(.secondary)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 180), alignment: .leading)], alignment: .leading) {
                        ForEach(suggestions, id: \.self) { term in
                            Button(term == decision.issue.recommendedCandidate ? "採用 AI 首選：\(term)" : "採用：\(term)") {
                                model.adoptCandidate(decision.id, candidate: term)
                            }.accessibilityIdentifier("recorder.transcript.review.adopt.\(decision.id).\(term)")
                        }
                    }
                }
                TextField("你確認的詞語（留空代表未確認，不會自動採用候選）",
                          text: decisionBinding(decision.id, \.confirmedTerm, default: ""))
                    .textFieldStyle(.roundedBorder)
                HStack {
                    Text(decision.hasUsableAudioRange ? "回聽範圍（秒）：" : "實際起訖（待設定）：")
                    TextField("開始", value: timeBinding(decision, start: true), format: .number)
                        .frame(width: 90).textFieldStyle(.roundedBorder)
                    Text("至")
                    TextField("結束", value: timeBinding(decision, start: false), format: .number)
                        .frame(width: 90).textFieldStyle(.roundedBorder)
                    Button("播放範圍") { play(decision) }
                    Button("第二次 ASR：只重辨識此範圍") { model.startRetranscription(decision.id) }
                        .disabled(!actions.canProcess() || !decision.hasUsableAudioRange)
                        .accessibilityIdentifier("recorder.transcript.review.retranscribe")
                }
                if decision.rangeSource == .forcedAlignment {
                    Text("Qwen Forced Aligner 對齊估算，並非人工確認；可回聽或修改起訖。")
                        .font(.caption).foregroundStyle(.secondary)
                } else if decision.rangeSource == .manual {
                    Text("你設定的音訊範圍；最多 120 秒。").font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("沒有此詞的可靠時間。原 ASR 整段秒數不會用作此詞的起訖；請先對齊或回聽設定。")
                        .font(.caption).foregroundStyle(.orange)
                }
                if let source = model.document?.sources.first(where: { $0.id == decision.issue.sourceID }),
                   let start = source.start, let end = source.end {
                    HStack {
                        Text(String(format: "原 ASR 分段：%.2f–%.2f 秒（粗略，並非此詞時間）", start, end)).font(.caption)
                        Button("播放原分段") { playOriginalChunk(start: start, end: end) }
                    }
                }
                HStack {
                    Button("開啟原錄音尋找範圍") { playback.open(model.session.recordingURL) }
                    if playback.player != nil {
                        Button("播放器目前時間 → 開始") { setPlayerTime(decision.id, start: true) }
                        Button("播放器目前時間 → 結束") { setPlayerTime(decision.id, start: false) }
                    }
                }
                Text("採用候選／儲存文字不會重做 ASR；確認詞語及範圍後，按上方第二次 ASR，再比較辨識結果。")
                    .font(.caption).foregroundStyle(.secondary)
                ForEach(model.candidates.filter { $0.issueID == decision.id }) { candidate in
                    VStack(alignment: .leading, spacing: 5) {
                        Text("第二次 STT · \(candidate.asrModel) · \(Int(candidate.range.start))–\(Int(candidate.range.end)) 秒")
                            .font(.caption.bold())
                        Text(candidate.text).textSelection(.enabled)
                        DisclosureGroup("查看當次提示及變更提示") {
                            Text(candidate.prompt).font(.caption).textSelection(.enabled)
                            Text("若之後改過背景、詞語或範圍，上面仍是當次設定的結果；可手動再辨識。")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        if candidate.text.count < max(1, decision.issue.quote.count / 2) {
                            Text("候選明顯較短，可能漏句；原文已保留，請回聽。")
                                .font(.caption).foregroundStyle(.orange)
                        }
                    }.padding(10).background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                }
                TextField("回聽後，只輸入要替換上方原文的文字；不要貼入整段前後文",
                          text: decisionBinding(decision.id, \.replacement, default: decision.issue.quote), axis: .vertical)
                    .textFieldStyle(.roundedBorder).lineLimit(2...6)
                if decision.replacement != decision.issue.quote {
                    TranscriptReviewDiffView(original: decision.issue.quote, revised: decision.replacement)
                }
            }.padding(6).disabled(model.isWorking || isSaving)
        }
    }

    private func decisionBinding<Value>(_ id: UUID, _ keyPath: WritableKeyPath<TranscriptReviewDecision, Value>, default fallback: Value) -> Binding<Value> {
        Binding(get: { model.decisions.first(where: { $0.id == id })?[keyPath: keyPath] ?? fallback },
                set: { value in model.updateDecision(id) { $0[keyPath: keyPath] = value } })
    }
    private func suggestions(for decision: TranscriptReviewDecision) -> [String] {
        var seen = Set<String>()
        let terms = decision.issue.candidates + TranscriptReviewVocabulary.suggestions(quote: decision.issue.quote, reference: model.referenceTerms)
        return terms.filter { !$0.isEmpty && seen.insert($0).inserted }
    }
    private func timeBinding(_ decision: TranscriptReviewDecision, start: Bool) -> Binding<Double?> {
        Binding(get: {
            guard let value = model.decisions.first(where: { $0.id == decision.id }), value.rangeSource != nil else { return nil }
            return start ? value.start : value.end
        }, set: { value in
            if let value { model.setAudioTime(decision.id, seconds: value, start: start) }
            else { model.updateDecision(decision.id) { if start { $0.start = nil } else { $0.end = nil } } }
        })
    }
    private func setPlayerTime(_ id: UUID, start: Bool) {
        guard let player = playback.player else { return }
        model.setAudioTime(id, seconds: CMTimeGetSeconds(player.currentTime()), start: start)
    }
    private func playOriginalChunk(start: Double, end: Double) {
        do {
            let range = try TranscriptReviewAudioRange.validated(start: start, end: end, duration: model.session.duration)
            if let document = model.document { try TranscriptReviewService.validateAudio(document) }
            playback.play(model.session.recordingURL, range: range)
        } catch { model.showError(error) }
    }
    private func play(_ decision: TranscriptReviewDecision) {
        do {
            guard decision.hasUsableAudioRange else { throw TranscriptReviewError.invalidRange }
            let range = try TranscriptReviewAudioRange.validated(start: decision.start ?? -1, end: decision.end ?? -1, duration: model.session.duration)
            if let document = model.document { try TranscriptReviewService.validateAudio(document) }
            playback.play(model.session.recordingURL, range: range)
        } catch { model.showError(error) }
    }
    private func saveRevision() {
        do {
            let commit = try model.makeCommit(current: editorText)
            isSaving = true
            Task { @MainActor in
                let outcome = await actions.save(model.session, commit)
                isSaving = false
                guard outcome.sessionID == model.session.id, outcome.savedArtifacts.contains(.transcript) else {
                    model.showSaveFailure(outcome.failures.first?.userMessage ?? "無法確認修訂是否完成保存。"); return
                }
                editorText = commit.revised
                dismiss()
            }
        } catch { model.showError(error) }
    }
}

struct TranscriptReviewDiffView: View {
    let original: String
    let revised: String
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("修改比較").font(.caption.bold())
            Text("− " + original).strikethrough().foregroundStyle(.red)
            Text("+ " + revised).foregroundStyle(.green)
        }.font(.callout).textSelection(.enabled)
    }
}

@MainActor
private final class TranscriptReviewPlayback: ObservableObject {
    @Published var player: AVPlayer?
    private var boundary: Any?
    func open(_ url: URL) {
        stop(); player = AVPlayer(url: url)
    }
    func play(_ url: URL, range: TranscriptReviewAudioRange) {
        open(url)
        guard let player else { return }
        boundary = player.addBoundaryTimeObserver(forTimes: [NSValue(time: CMTime(seconds: range.end, preferredTimescale: 600))], queue: .main) { [weak player] in
            player?.pause()
        }
        player.seek(to: CMTime(seconds: range.start, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        player.play()
    }
    func stop() {
        player?.pause()
        if let boundary { player?.removeTimeObserver(boundary) }
        boundary = nil; player = nil
    }
}
