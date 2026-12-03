import Foundation

struct CaptionUtterance: Decodable, Identifiable, Equatable {
    let id: String
    let text: String
    let speaker: String

    var line: String { speaker.isEmpty ? text : speaker + "：" + text }

    fileprivate func scoped(to generation: UUID) -> Self {
        Self(id: generation.uuidString + "/" + id, text: text, speaker: speaker)
    }
}

/// The worker's sample offsets restart at zero on retry. Namespace them once,
/// and keep user edits independent of which confirmed prefix is currently visible.
struct EditableCaptionTurns {
    private var generation: UUID?
    private var retired = Set<UUID>()
    private var frozen: [String] = []
    private var visible: [String] = []
    private var durable: [String] = []
    private var pending: [CaptionUtterance] = []
    private var recognized: [String: CaptionUtterance] = [:]
    private var edits: [String: String] = [:]

    var rows: [CaptionUtterance] { effectiveRows(frozen + visible) }
    var confirmedText: String { rows.map(\.line).joined(separator: "\n") }
    var durableText: String { effectiveRows(frozen + durable).map(\.line).joined(separator: "\n") }
    var pendingRows: [CaptionUtterance] { pending.map(effective) }
    var hasEdits: Bool { !edits.isEmpty }

    /// The review engine indexes the rendered transcript by zero-based line number.
    var protectedRows: Set<Int> {
        var indices = Set<Int>()
        var offset = 0
        for row in rows {
            let count = row.line.components(separatedBy: "\n").count
            if edits[row.id] != nil { indices.formUnion(offset..<(offset + count)) }
            offset += count
        }
        return indices
    }

    func rawText(id: String) -> String? { recognized[id]?.text }

    func effectivePartial(_ fallback: String) -> String {
        guard !pending.isEmpty else { return fallback }
        return pending.map { effective($0).line }.joined(separator: "\n")
    }

    mutating func replace(_ committed: [CaptionUtterance], generation: UUID, pending: [CaptionUtterance] = []) {
        guard !retired.contains(generation) else { return }
        if let prior = self.generation, prior != generation { freezeForRetry() }
        self.generation = generation
        self.pending = pending.map { $0.scoped(to: generation) }
        let current = committed.map { $0.scoped(to: generation) }
        visible = current.map(\.id)
        for row in current { recognized[row.id] = row }
        // A previously confirmed suffix may be temporarily hidden by an earlier
        // interim result from the other source. Keep its identity and edited body.
        let shown = Set(visible)
        durable = visible + durable.filter { !shown.contains($0) }
    }

    mutating func freezeForRetry(partial: String = "") {
        guard let generation else { return }
        let tail: [CaptionUtterance]
        if !pending.isEmpty {
            tail = pending
        } else if !partial.isEmpty {
            // Compatibility with workers that only emitted a rendered partial.
            tail = partial.components(separatedBy: "\n").enumerated().map { index, line in
                let prefix = ["我：", "對方："].first(where: { line.hasPrefix($0) }) ?? ""
                return CaptionUtterance(id: "partial-\(index)", text: String(line.dropFirst(prefix.count)),
                                       speaker: String(prefix.dropLast())).scoped(to: generation)
            }
        } else {
            let shown = Set(visible)
            tail = durable.filter { !shown.contains($0) }.compactMap { recognized[$0] }
        }

        frozen += visible
        for row in tail {
            recognized[row.id] = row
            frozen.append(row.id)
        }
        retired.insert(generation)
        self.generation = nil
        visible = []
        durable = []
        pending = []
    }

    @discardableResult
    mutating func edit(id: String, text: String) -> Bool {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let original = recognized[id], !body.isEmpty,
              body.rangeOfCharacter(from: .newlines) == nil else { return false }
        edits[id] = body == original.text ? nil : body
        return true
    }

    private func effectiveRows(_ ids: [String]) -> [CaptionUtterance] {
        ids.compactMap { recognized[$0].map(effective) }
    }

    private func effective(_ row: CaptionUtterance) -> CaptionUtterance {
        guard let text = edits[row.id] else { return row }
        return CaptionUtterance(id: row.id, text: text, speaker: row.speaker)
    }
}
