import Combine
import Foundation

/// Input is a snapshot of committed ASR rows. The source provides attribution and order.
struct CaptionRevisionBatch: Encodable, Sendable {
    struct Target: Encodable, Sendable {
        let id: Int
        let prefix: String
        let text: String
    }
    struct Edit: Decodable, Sendable {
        let id: Int
        let text: String
    }
    let preceding: [String]
    let targets: [Target]
    let following: [String]
    var referenceTerms: [MeetingVocabulary.ReferenceTerm] = []
    // Zero-based indices within each adjacent context array.
    var userEditedPreceding: [Int] = []
    var userEditedFollowing: [Int] = []
}

@MainActor
final class LiveTranscriptRevision: ObservableObject {
    @Published private(set) var reviewedText = ""
    @Published private(set) var status = ""
    @Published private(set) var reviewLines: [CaptionReviewLine] = []

    private struct Key: Hashable {
        let raw: String
        let occurrence: Int
        let turnID: String?
    }

    private struct HumanAnchor: Equatable {
        let key: Key
        let precedesTarget: Bool
    }

    private static let precedingLimit = 6
    private static let followingLimit = 3

    nonisolated static let prefixPattern = try! NSRegularExpression(
        pattern: #"^\s*(?:(?:\[[^\]\n]*\d:\d[^\]\n]*\]|\d{1,2}:\d{2}(?::\d{2})?(?:[.,]\d+)?)\s*)?(?:(?:我|對方(?:\s+[0-9]+)?|本機|遠端|Speaker\s*\d+)\s*[：:]\s*)?"#,
        options: .caseInsensitive
    )
    private typealias Row = (key: Key, prefix: String, text: String, isProtected: Bool)
    typealias Reviewer = @Sendable (CaptionRevisionBatch) async throws -> [CaptionRevisionBatch.Edit]
    private var review: Reviewer
    private let interval: Duration
    private let finishBudget: Duration
    private var session = UUID()
    private var enabled = false
    private var clock: Task<Void, Never>?
    private var worker: Task<Void, Never>?
    private var workerID = UUID()
    private var inFlight = Set<Key>()
    private var protected = [Int: Key]()
    private var snapshot = ""
    private var rows: [Row] = []
    private enum PendingRowID: Hashable {
        case turn(String)
        case legacy(Key)
        init(_ key: Key) { self = key.turnID.map(Self.turn) ?? .legacy(key) }
    }
    private var pendingIDs: [PendingRowID: UUID] = [:]
    private var edits: [Key: CaptionReviewLine] = [:]
    private var humanDecisions: [Key: CaptionReviewLine] = [:]
    private var manualTurns: [String: CaptionReviewLine] = [:]
    private var hiddenTurns: [Key: CaptionReviewLine] = [:]
    private var sourceIDs: [String] = []
    private var attempted: Set<Key> = []
    private var previousProjectRows = Set<Key>()
    private var failureReason: String?
    private var vocabulary = MeetingVocabulary()

    init(interval: Duration = .seconds(30), finishBudget: Duration = .seconds(8),
         review: @escaping Reviewer = { _ in throw TranscriptReviewError.unavailable }) {
        self.interval = interval
        self.finishBudget = finishBudget
        self.review = review
    }

    func setReviewer(_ reviewer: @escaping Reviewer) { review = reviewer }

    func begin(enabled: Bool) {
        cancel()
        rows = []
        sourceIDs = []
        reviewLines = []
        pendingIDs.removeAll()
        humanDecisions = [:]
        manualTurns = [:]
        hiddenTurns = [:]
        snapshot = ""
        edits = [:]
        attempted = []
        previousProjectRows.removeAll()
        protected = [:]
        reviewedText = ""
        failureReason = nil
        status = ""
        if enabled { resume() }
    }

    /// Called only after explicit consent for the same recording.
    func resume() {
        guard !enabled else { return }
        enabled = true
        attempted = Set(edits.keys)
        failureReason = nil
        status = "等待已確認字幕"
        let id = session
        let cadence = interval
        clock = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: cadence) } catch { return }
                guard let self, self.session == id else { return }
                self.startBatch()
            }
        }
    }

    var canRetryFailedReview: Bool {
        enabled && worker == nil && failureReason != nil && hasUnreviewedText
    }

    func retryFailedReview() {
        guard canRetryFailedReview else { return }
        attempted.formIntersection(edits.keys)
        failureReason = nil
        startBatch()
    }

    func setVocabulary(_ vocabulary: MeetingVocabulary) {
        guard self.vocabulary != vocabulary else { return }
        if self.vocabulary.projectID != nil, self.vocabulary.projectID != vocabulary.projectID {
            // Already confirmed rows keep their original project. If any were
            // still waiting for review, retain their raw text.
            previousProjectRows.formUnion(rows.map(\.key))
        }
        self.vocabulary = vocabulary
        // A reply from the previous scope must not change the current draft.
        if worker != nil {
            invalidateWorker()
            status = completionStatus
        }
    }

    func offer(_ confirmed: String, protectedRows: Set<Int> = [], rowIDs: [String] = []) {
        guard enabled else { return }
        reconcileLocally(confirmed, protectedRows: protectedRows, rowIDs: rowIDs)
    }

    /// Merge the current ASR snapshot into the derived draft, even after cloud consent ends.
    func reconcileLocally(_ confirmed: String, protectedRows: Set<Int> = [], rowIDs: [String] = []) {
        guard confirmed != snapshot || rowIDs != sourceIDs || protectedRows != Set(protected.keys) else { return }
        // An append leaves existing targets in place. Replacing/reordering existing rows can
        // change their attribution or which neighbouring speaker supplied their context.
        let changedExisting = (confirmed != snapshot && !confirmed.hasPrefix(snapshot + "\n")) || !rowIDs.starts(with: sourceIDs)
        sourceIDs = rowIDs
        let oldRows = rows
        snapshot = confirmed
        var newProtected = [Int: Key]()
        var counts = [String: Int]()
        rows = confirmed.components(separatedBy: "\n").enumerated().map { index, raw in
            let turnID = rowIDs.indices.contains(index) ? rowIDs[index] : nil
            let key = Key(raw: raw, occurrence: turnID == nil ? counts[raw, default: 0] : 0, turnID: turnID)
            counts[raw, default: 0] += 1
            let span = NSRange(raw.startIndex..., in: raw)
            let match = Self.prefixPattern.rangeOfFirstMatch(in: raw, range: span)
            let boundary = Range(match, in: raw)?.upperBound ?? raw.startIndex
            let isProtected = protectedRows.contains(index)
            if isProtected { newProtected[index] = key }
            return (key, String(raw[..<boundary]), String(raw[boundary...]), isProtected)
        }
        if worker != nil && (changedExisting || protected != newProtected) {
            attempted.subtract(inFlight)
            invalidateWorker()
            status = "字幕已更新，等候下一輪校訂"
        }
        var reusable = Set(rows.lazy.filter { !$0.isProtected }.map(\.key))
        if changedExisting {
            let ambiguous = Self.changedDuplicateText(from: oldRows, to: rows)
            reusable = reusable.filter { $0.turnID != nil || !ambiguous.contains($0.raw) }
        }
        if (changedExisting || protected != newProtected) && (!protected.isEmpty || !newProtected.isEmpty) {
            let previous = Self.humanContext(in: oldRows)
            let current = Self.humanContext(in: rows)
            reusable = reusable.filter { previous[$0] == current[$0] }
        }
        protected = newProtected
        let visible = Set(rows.map(\.key))
        for (key, line) in edits where key.turnID != nil && !visible.contains(key) {
            hiddenTurns[key] = line
        }
        edits = edits.filter { reusable.contains($0.key) }
        humanDecisions = humanDecisions.filter { $0.key.turnID == nil && reusable.contains($0.key) }
        attempted.formIntersection(reusable)
        for row in rows {
            let hidden = hiddenTurns.removeValue(forKey: row.key)
            if row.isProtected {
                if let id = row.key.turnID { manualTurns.removeValue(forKey: id) }
                continue
            }
            var retained = humanDecisions[row.key] ?? hidden
            if let id = row.key.turnID, let manual = manualTurns[id] {
                retained = manual.retainingWording(for: row.text)
            }
            if let retained {
                edits[row.key] = retained
                attempted.insert(row.key)
            }
        }
        publish()
        if !enabled || worker == nil && !hasUnreviewedText {
            status = completionStatus
        } else if worker == nil && failureReason == nil {
            status = "等候下一輪校訂"
        }
    }

    /// If either snapshot has duplicate raw lines, editing one may shift every later
    /// occurrence within that group. Unchanged prefix and suffix alone don't prove identity.
    private static func changedDuplicateText(from old: [Row], to new: [Row]) -> Set<String> {
        var first = 0
        while first < min(old.count, new.count), old[first].key.raw == new[first].key.raw { first += 1 }
        var oldEnd = old.count
        var newEnd = new.count
        while oldEnd > first, newEnd > first, old[oldEnd - 1].key.raw == new[newEnd - 1].key.raw {
            oldEnd -= 1
            newEnd -= 1
        }
        let oldChanged = old[first..<oldEnd].map { $0.key.raw }
        let newChanged = new[first..<newEnd].map { $0.key.raw }
        let touched = Set(oldChanged + newChanged)
        let oldDuplicates = old.lazy.filter { $0.key.occurrence > 0 }.map { $0.key.raw }
        let newDuplicates = new.lazy.filter { $0.key.occurrence > 0 }.map { $0.key.raw }
        return touched.intersection(Set(oldDuplicates).union(newDuplicates))
    }

    /// Actual words and ordering within each target's adjacent context window.
    /// A row shifting position along with its human context remains reusable.
    private static func humanContext(in rows: [Row]) -> [Key: [HumanAnchor]] {
        var context = [Key: [HumanAnchor]]()
        for (index, anchor) in rows.enumerated() where anchor.isProtected {
            let start = max(0, index - followingLimit)
            let end = min(rows.count, index + precedingLimit + 1)
            for target in start..<end where !rows[target].isProtected {
                context[rows[target].key, default: []].append(.init(key: anchor.key, precedesTarget: index < target))
            }
        }
        return context
    }

    func finish(_ confirmed: String, protectedRows: Set<Int> = [], rowIDs: [String] = []) async {
        guard enabled else { return }
        offer(confirmed, protectedRows: protectedRows, rowIDs: rowIDs)
        clock?.cancel()
        clock = nil
        let id = session
        let deadline = ContinuousClock.now.advanced(by: finishBudget)
        while session == id, !Task.isCancelled, ContinuousClock.now < deadline {
            startBatch()
            guard worker != nil else { break }
            do { try await ContinuousClock().sleep(until: min(deadline, .now.advanced(by: .milliseconds(25)))) }
            catch { break }
        }
        guard session == id else { return }
        if worker != nil { failureReason = "校訂等候時間已到" }
        cancel()
    }

    func cancel() {
        session = UUID()
        clock?.cancel()
        clock = nil
        invalidateWorker()
        if enabled { status = completionStatus }
        enabled = false
    }

    private func invalidateWorker() {
        workerID = UUID()
        worker?.cancel()
        worker = nil
        inFlight.removeAll()
    }

    var hasUnreviewedText: Bool {
        rows.contains { !$0.isProtected && !$0.text.isEmpty && edits[$0.key] == nil }
    }

    private var completionStatus: String {
        guard hasUnreviewedText else {
            if !edits.isEmpty { return "已完成校訂" }
            return protected.isEmpty ? "未有已確認字幕" : "已保留人手修訂"
        }
        let fallback = edits.isEmpty && protected.isEmpty ? "未有已校訂段落，保留原稿" : "未完成校訂的段落保留原稿"
        return failureReason.map { $0 + " · " + fallback } ?? fallback
    }

    private func publish() {
        var nextIDs: [PendingRowID: UUID] = [:]
        reviewLines = rows.map { row in
            if let edited = edits[row.key] { return edited }
            let key = PendingRowID(row.key)
            let id = pendingIDs[key] ?? UUID()
            nextIDs[key] = id
            return CaptionReviewLine(id: id, prefix: row.prefix, parts: [.init(id: 0, original: row.text, text: row.text)])
        }
        pendingIDs = nextIDs
        reviewedText = edits.isEmpty && protected.isEmpty ? "" : reviewLines.map(\.text).joined(separator: "\n")
    }

    /// Persist the proposed decision before exposing it to the next render or checkpoint.
    func resolve(line id: UUID, part partID: Int, decision: CaptionWordDecision,
                 persist: (String) throws -> Void) throws {
        guard let index = reviewLines.firstIndex(where: { $0.id == id }),
              rows.indices.contains(index), var line = edits[rows[index].key],
              line.id == id, line.parts.indices.contains(partID), line.parts[partID].isChange else {
            throw CaptionWordError.stale
        }
        switch decision {
        case .discard: line.parts[partID].text = line.parts[partID].original
        case .edit(let word):
            guard !word.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !word.contains(where: \.isNewline) else { throw CaptionWordError.invalid }
            line.parts[partID].text = word
        }
        var next = reviewLines
        next[index] = line
        let text = next.map(\.text).joined(separator: "\n")
        try persist(text)
        let key = rows[index].key
        if let turnID = key.turnID {
            manualTurns[turnID] = line
        } else {
            humanDecisions[key] = line
        }
        edits[key] = line
        reviewLines = next
        reviewedText = text
    }

    /// A late interim from the other speaker can temporarily move a confirmed turn
    /// back into the provisional suffix. Carry its accepted wording by recognizer ID.
    func pendingReview(_ pending: [CaptionUtterance]) -> String? {
        var foundReview = false
        let lines = pending.flatMap { row in
            row.line.components(separatedBy: "\n").enumerated().map { offset, raw -> String in
                let id = row.id + "/" + String(offset)
                let key = Key(raw: raw, occurrence: 0, turnID: id)
                if let manual = manualTurns[id] {
                    foundReview = true
                    let body = raw.hasPrefix(manual.prefix) ? String(raw.dropFirst(manual.prefix.count)) : raw
                    return manual.retainingWording(for: body).text
                }
                if let line = hiddenTurns[key] {
                    foundReview = true
                    return line.text
                }
                return raw
            }
        }
        return foundReview ? lines.joined(separator: "\n") : nil
    }

    private func startBatch() {
        guard enabled, worker == nil else { return }
        guard let first = rows.firstIndex(where: {
            !$0.isProtected && !$0.text.isEmpty && $0.text.utf8.count <= 16000 &&
                !attempted.contains($0.key) && !previousProjectRows.contains($0.key)
        }) else { return }
        var targets = [CaptionRevisionBatch.Target]()
        var keys = [Key]()
        var bytes = 0
        for index in first..<rows.count {
            let row = rows[index]
            guard !row.isProtected, !attempted.contains(row.key), !previousProjectRows.contains(row.key),
                  !row.text.isEmpty else { break }
            let size = row.text.utf8.count
            guard targets.count < 32, bytes + size <= 16000 else { break }
            targets.append(.init(id: index, prefix: row.prefix, text: row.text))
            keys.append(row.key)
            bytes += size
        }
        let last = first + targets.count
        let before = rows[max(0, first - Self.precedingLimit)..<first]
            .filter { !previousProjectRows.contains($0.key) }
        let after = rows[last..<min(rows.count, last + Self.followingLimit)]
            .filter { !previousProjectRows.contains($0.key) }
        let batch = CaptionRevisionBatch(
            preceding: before.map { $0.isProtected ? $0.key.raw : String($0.key.raw.suffix(280)) },
            targets: targets,
            following: after.map { $0.isProtected ? $0.key.raw : String($0.key.raw.prefix(280)) },
            referenceTerms: vocabulary.relevantTerms(
                target: targets.map(\.text).joined(separator: " "),
                context: (before.map { String($0.text.suffix(280)) } + after.map { String($0.text.prefix(280)) })
                    .joined(separator: " ")
            ),
            userEditedPreceding: before.enumerated().compactMap { $0.element.isProtected ? $0.offset : nil },
            userEditedFollowing: after.enumerated().compactMap { $0.element.isProtected ? $0.offset : nil }
        )
        attempted.formUnion(keys)
        inFlight = Set(keys)
        let id = UUID()
        workerID = id
        status = "正在校訂已確認字幕…"
        worker = Task { [weak self, review] in
            guard self?.workerID == id, !Task.isCancelled else { return }
            let result: [CaptionRevisionBatch.Edit]
            do {
                result = try await review(batch)
            } catch {
                guard let self, self.workerID == id, !Task.isCancelled else { return }
                self.failureReason = (error as? CodexCaptionReviewError)?.errorDescription ?? "AI 供應商未能完成校訂"
                self.worker = nil
                self.inFlight.removeAll()
                self.status = self.completionStatus
                return
            }
            guard let self, self.workerID == id, !Task.isCancelled else { return }
            if self.valid(result, for: targets) {
                let present = Set(self.rows.lazy.filter { !$0.isProtected }.map(\.key))
                for ((key, row), edit) in zip(zip(keys, targets), result) where present.contains(key) {
                    self.edits[key] = CaptionReviewLine(id: self.pendingIDs[PendingRowID(key)] ?? UUID(), prefix: row.prefix, parts: CaptionReviewPart.diff(
                        original: row.text, corrected: edit.text.trimmingCharacters(in: .whitespaces)
                    ))
                }
            } else {
                self.failureReason = "校訂回覆未通過段落核對"
            }
            self.worker = nil
            self.inFlight.removeAll()
            self.publish()
            self.status = self.completionStatus
        }
    }

    private func valid(_ edits: [CaptionRevisionBatch.Edit], for targets: [CaptionRevisionBatch.Target]) -> Bool {
        guard edits.map(\.id) == targets.map(\.id) else { return false }
        return zip(edits, targets).allSatisfy { edit, target in
            let text = edit.text.trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty, !text.contains(where: \.isNewline),
                  text.utf8.count <= target.text.utf8.count * 2 + 32 else { return false }
            let prefix = Self.prefixPattern.rangeOfFirstMatch(in: text, range: NSRange(text.startIndex..., in: text))
            return prefix.length == 0
        }
    }
}
