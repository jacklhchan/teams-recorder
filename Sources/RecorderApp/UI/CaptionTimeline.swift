import Foundation

/// Absolute positions are in 48 kHz recording frames. ASR offsets are in
/// 16 kHz frames relative to each worker launch, including when it restarts.
struct CaptionSessionClock {
    struct Gap {
        let mic: Int
        let remote: Int
        let end: Int
        var start: Int { min(mic, remote) }
    }
    private var origins = [String: Int]()
    private var origin = 0
    private var acknowledged = [0, 0]
    private var failed = false
    private(set) var gaps = [Gap]()
    private(set) var position = 0
    private(set) var userStopped = false

    mutating func seek(to seconds: TimeInterval) {
        position = max(position, Int(max(0, seconds) * 48_000))
    }

    mutating func advance(_ frames: Int) {
        position += frames
    }

    mutating func start(_ id: UUID) {
        finishGap()
        origins[id.uuidString] = position
        origin = position
        acknowledged = [position, position]
    }

    mutating func acknowledge(_ frames: Int, channel: Int?) {
        guard (0...((position - origin) / 3)).contains(frames) else { return }
        if let channel, acknowledged.indices.contains(channel) {
            acknowledged[channel] = max(acknowledged[channel], origin + frames * 3)
        } else if channel == nil {
            // No pending segment lasts longer than the recognizer's 8 s limit.
            // Skip older silence even if that channel had no committed speech.
            acknowledged = acknowledged.map { max($0, origin + frames * 3 - 8 * 48_000) }
        }
    }

    mutating func interrupted() { failed = true }
    mutating func excludeManualPause() { userStopped = true }

    mutating func finishGap() {
        guard failed else { return }
        failed = false
        let gap = Gap(mic: acknowledged[0], remote: acknowledged[1], end: position)
        if gap.start < gap.end { gaps.append(gap) }
    }

    func time(of id: String) -> TimeInterval? {
        let parts = id.split(separator: "/")
        guard parts.count == 2, let origin = origins[String(parts[0])],
              let sample = parts[1].split(separator: ":").first.flatMap({ Int($0) }),
              sample >= 0 else { return nil }
        return Double(origin) / 48_000 + Double(sample) / 16_000
    }
}

struct CaptionTimeline: Encodable {
    struct Cue: Encodable, Equatable {
        let seconds: TimeInterval
        let speaker: String
        let text: String
        var line: String { speaker.isEmpty ? text : speaker + "：" + text }
    }
    struct Bookmark: Encodable {
        let seconds: TimeInterval
        let title: String
    }
    let version = 1
    var cues = [Cue]()
    var bookmarks = [Bookmark]()

    mutating func populate(rows: [CaptionUtterance], clock: CaptionSessionClock, review: String?) {
        let reviewed = review?.components(separatedBy: "\n") ?? []
        cues = rows.enumerated().compactMap { index, row in
            guard let seconds = clock.time(of: row.id) else { return nil }
            let prefix = row.speaker.isEmpty ? "" : row.speaker + "："
            let replacement = reviewed.count == rows.count && reviewed[index].hasPrefix(prefix)
                ? String(reviewed[index].dropFirst(prefix.count)) : row.text
            return Cue(seconds: seconds, speaker: row.speaker, text: replacement)
        }
    }

    /// IMA4 can shift the apparent voice onset a few samples. Replace only
    /// provisional rows from this channel, preserving human decisions and names.
    mutating func merge(_ recovered: [Cue], rows: [CaptionUtterance],
                        partials: Set<String>, protected: Set<Int>, gaps: [CaptionSessionClock.Gap]) -> Bool {
        guard rows.count == cues.count else { return false }
        let candidates = rows.indices.filter { partials.contains(rows[$0].id) }
        var replacements = Set<Int>()
        var coveredGaps = Set<Int>()
        var unresolved = partials
        for cue in recovered {
            let local = cue.speaker == "我"
            let suffix = local ? ":0" : ":1"
            guard !cue.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let gapIndex = gaps.firstIndex(where: { gap in
                      let start = local ? gap.mic : gap.remote
                      return cue.seconds >= Double(start) / 48_000 && cue.seconds < Double(gap.end) / 48_000
                  }) else { continue }
            if let index = candidates.first(where: {
                !replacements.contains($0) && rows[$0].id.hasSuffix(suffix) &&
                    abs(cues[$0].seconds - cue.seconds) < 0.15
            }) {
                replacements.insert(index)
                // A match is not a repair if the user or reviewer changed the row.
                guard !protected.contains(index), cues[index].text == rows[index].text else { continue }
                cues[index] = Cue(seconds: cue.seconds, speaker: rows[index].speaker, text: cue.text)
                unresolved.remove(rows[index].id)
            } else {
                cues.append(cue)
            }
            coveredGaps.insert(gapIndex)
        }
        cues.sort { $0.seconds < $1.seconds }
        return !gaps.isEmpty && coveredGaps.count == gaps.count && unresolved.isEmpty
    }

    func save(in session: RecordingPendingSession) throws {
        let store = RecordingPendingStore(root: session.displayURL.deletingLastPathComponent())
        try store.validateRetainedSession(session)
        try OwnerOnlyArtifactWriter.writeAtomically(JSONEncoder().encode(self), named: "caption-timeline.json",
                                                    in: session.fileDescriptor)
    }
}
