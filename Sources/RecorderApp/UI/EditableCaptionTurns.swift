import Foundation

struct CaptionUtterance: Decodable, Identifiable, Equatable {
    let id: String
    let text: String
    let speaker: String
    var speakerId: String? = nil

    var line: String { speaker.isEmpty ? text : speaker + "：" + text }

    fileprivate func scoped(to generation: UUID) -> Self {
        Self(id: generation.uuidString + "/" + id, text: text, speaker: speaker, speakerId: speakerId)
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

    // A restarted worker starts clustering from one again. Allocate display numbers once per recording.
    private var groups: [String: String] = [:]
    private(set) var speakerNames: [String: String] = [:]
    var hasSpeakerGroups: Bool { !groups.isEmpty }
    var speakers: [CaptionSpeaker] {
        (1..<(groups.count + 1)).map { index in
            let id = "remote-\(index)"
            return CaptionSpeaker(id: id, name: speakerNames[id] ?? "對方 \(index)")
        }
    }

    var reviewText: String {
        (frozen + visible).compactMap { recognized[$0].map { effective($0, named: false).line } }.joined(separator: "\n")
    }
    var reviewPendingRows: [CaptionUtterance] { pending.map { effective($0, named: false) } }

    var rows: [CaptionUtterance] { effectiveRows(frozen + visible) }
    var confirmedText: String { rows.map(\.line).joined(separator: "\n") }
    var durableText: String { effectiveRows(frozen + durable).map(\.line).joined(separator: "\n") }
    var pendingRows: [CaptionUtterance] { pending.map { effective($0) } }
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
        let current = committed.map { scoped($0, generation: generation) }
        self.pending = pending.map { scoped($0, generation: generation) }
        visible = current.map(\.id)
        for row in current { recognized[row.id] = row }
        // A previously confirmed suffix may be temporarily hidden by an earlier
        // interim result from the other source. Keep its identity and edited body.
        let shown = Set(visible)
        durable = visible + durable.filter { !shown.contains($0) }
    }

    mutating func applyDelta(keepCommitted: Int, appended: [CaptionUtterance], generation: UUID, pending: [CaptionUtterance] = []) {
        guard !retired.contains(generation) else { return }
        if let prior = self.generation, prior != generation { freezeForRetry() }
        self.generation = generation
        self.pending = pending.map { scoped($0, generation: generation) }
        let keep = max(0, min(keepCommitted, visible.count))
        if keep == visible.count && appended.isEmpty { return }
        let added = appended.map { scoped($0, generation: generation) }
        if keep == visible.count {
            if durable.count == visible.count {
                for row in added {
                    recognized[row.id] = row
                    visible.append(row.id)
                    durable.append(row.id)
                }
            } else {
                for row in added {
                    recognized[row.id] = row
                    visible.append(row.id)
                }
                let shown = Set(visible)
                durable = visible + durable.filter { !shown.contains($0) }
            }
            return
        }
        visible.removeSubrange(keep...)
        for row in added {
            recognized[row.id] = row
            visible.append(row.id)
        }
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
        ids.compactMap { recognized[$0].map { effective($0) } }
    }

    private mutating func scoped(_ row: CaptionUtterance, generation: UUID) -> CaptionUtterance {
        let turn = row.scoped(to: generation)
        guard let id = row.speakerId, id.hasPrefix("remote-"), let number = Int(id.dropFirst(7)), number > 0 else {
            return turn
        }
        let key = generation.uuidString + "/" + id
        let group = groups[key] ?? "remote-\(groups.count + 1)"
        groups[key] = group
        return CaptionUtterance(id: turn.id, text: turn.text, speaker: "對方 " + group.dropFirst(7), speakerId: group)
    }

    mutating func renameSpeaker(_ id: String, to value: String) -> Bool {
        let name = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard groups.values.contains(id), !name.isEmpty, name.count <= 64,
              name.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil,
              !name.contains("："), !name.contains(":") else { return false }
        speakerNames[id] = name == "對方 " + id.dropFirst(7) ? nil : name
        return true
    }

    /// Only relabel the known speaker prefix. Quoted names and transcript wording stay untouched.
    func displayReview(_ text: String) -> String {
        guard !speakerNames.isEmpty else { return text }
        return text.components(separatedBy: "\n").map { line in
            guard line.hasPrefix("對方 "), let divider = line.firstIndex(of: "："),
                  let name = speakerNames["remote-" + line[line.index(line.startIndex, offsetBy: 3)..<divider]] else { return line }
            return name + line[divider...]
        }.joined(separator: "\n")
    }

    private func effective(_ row: CaptionUtterance, named: Bool = true) -> CaptionUtterance {
        let speaker = named ? row.speakerId.flatMap { speakerNames[$0] } ?? row.speaker : row.speaker
        return CaptionUtterance(id: row.id, text: edits[row.id] ?? row.text, speaker: speaker, speakerId: row.speakerId)
    }
}

struct CaptionSpeaker: Identifiable, Equatable {
    let id: String
    let name: String
}
