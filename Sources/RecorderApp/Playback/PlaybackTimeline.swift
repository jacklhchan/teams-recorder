import Foundation

/// Times are offsets into the published media, including any opening audio.
/// Never estimate offsets by evenly splitting a transcript's lines.
struct PlaybackTimeline: Sendable {
    struct Row: Sendable {
        let seconds: TimeInterval
        var end: TimeInterval?
        var speaker: String = ""
        let text: String
        var bookmark = false

        var timestamp: String {
            let time = Int(seconds)
            return time >= 3600
                ? String(format: "%02d:%02d:%02d", time / 3600, time / 60 % 60, time % 60)
                : String(format: "%02d:%02d", time / 60, time % 60)
        }
    }
    private struct Sidecar: Decodable {
        struct Cue: Decodable { let seconds: Double, speaker: String, text: String }
        struct Bookmark: Decodable { let seconds: Double, title: String }
        let version: Int
        let cues: [Cue]
        let bookmarks: [Bookmark]
    }
    let rows: [Row]
    let plainText: String
    let hasSpeech: Bool

    static func load(session: RecordingSession, duration: TimeInterval) async -> Self {
        let folder = session.folderURL
        let sidecar = try? OwnerOnlyArtifactWriter.readRegularFile(
            at: folder.appendingPathComponent("caption-timeline.json"),
            maximumBytes: 8 * 1024 * 1024
        )
        let url = TranscriptDocumentStore.resolvedURL(in: folder)
            ?? TranscriptDocumentStore.liveFinalURL(in: folder)
            ?? TranscriptDocumentStore.liveDraftURL(in: folder)
        let text = url.flatMap {
            try? OwnerOnlyArtifactWriter.readRegularFile(at: $0, maximumBytes: RecordingLibrarySearchDocument.maximumTranscriptBytes)
        }.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        return make(sidecar: sidecar, quality: TranscriptQualityReport.load(from: folder),
                    text: url == nil ? nil : text, duration: duration)
    }

    static func make(sidecar: Data?, quality: TranscriptQualityReport?, text: String?, duration: TimeInterval) -> Self {
        let limit = duration.isFinite && duration > 0 ? duration : .infinity
        func valid(_ row: Row) -> Bool {
            row.seconds.isFinite && row.seconds >= 0 && row.seconds <= limit && row.seconds < 1e9
                && !row.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        var speech: [Row] = []
        var bookmarks: [Row] = []
        if let sidecar, let decoded = try? JSONDecoder().decode(Sidecar.self, from: sidecar), decoded.version == 1 {
            bookmarks = decoded.bookmarks.map { Row(seconds: $0.seconds, text: $0.title, bookmark: true) }.filter(valid)
            let live = decoded.cues.map { Row(seconds: $0.seconds, speaker: $0.speaker, text: $0.text) }.filter(valid)
            let reconstructed = live.map { $0.speaker.isEmpty ? $0.text : $0.speaker + "：" + $0.text }
                .joined(separator: "\n")
            // nil means there is no document. An intentionally emptied document supersedes live captions.
            if text == nil || text?.trimmingCharacters(in: .whitespacesAndNewlines) == reconstructed {
                speech = live
            }
        }
        let canonical = text ?? ""
        if let quality, quality.matches(canonical) {
            // A digest identifies the final file, but provider chunks precede overlap removal
            // and script conversion. Use timings only when the displayed rows reproduce it.
            let timed = quality.chunks.flatMap { chunk -> [Row] in
                let segments = chunk.segments.compactMap { segment -> Row? in
                    guard let start = segment.start, start >= 0, start <= chunk.duration else { return nil }
                    let end = segment.end.flatMap { $0 > start && $0 <= chunk.duration ? chunk.start + $0 : nil }
                    return Row(seconds: chunk.start + start, end: end, text: segment.text)
                }.filter(valid)
                if !segments.isEmpty, Self.represents(segments, text: chunk.text) { return segments }
                let row = Row(seconds: chunk.start, end: chunk.start + chunk.duration, text: chunk.text)
                return valid(row) ? [row] : []
            }
            if Self.represents(timed, text: canonical) { speech = timed }
        }
        var plainText = ""
        if speech.isEmpty {
            var untimed: [Substring] = []
            for line in canonical.split(whereSeparator: \.isNewline) {
                if let row = legacyRow(line), valid(row) { speech.append(row) }
                else { untimed.append(line) }
            }
            plainText = speech.isEmpty ? canonical : untimed.joined(separator: "\n")
        }
        // Use validated sub-second offsets when available, otherwise the saved clock survives edits.
        speech = speech.map { row in
            guard row.speaker.isEmpty, let line = SpeakerLine(row.text) else { return row }
            return Row(seconds: row.seconds, end: row.end, speaker: line.name, text: line.words)
        }
        // A label-only edit changes the digest. Retain exact offsets only if every
        // displayed clock and utterance still agrees with the original timed rows.
        if let quality, !speech.isEmpty, plainText.isEmpty, !speech[0].speaker.isEmpty {
            let original = quality.chunks.flatMap { chunk in
                chunk.segments.compactMap { segment -> (SpeakerLine, Double, Double?)? in
                    guard let line = SpeakerLine(segment.text),
                          let start = segment.start, start >= 0, start < chunk.duration else { return nil }
                    let end = segment.end.flatMap { $0 > start && $0 <= chunk.duration ? chunk.start + $0 : nil }
                    return (line, chunk.start + start, end)
                }
            }
            if original.count == speech.count,
               speech.indices.allSatisfy({ i in
                   let (line, seconds, _) = original[i]
                   return seconds.isFinite && (0...limit).contains(seconds) &&
                       floor(seconds) == floor(speech[i].seconds) && line.words == speech[i].text
               }) {
                speech = speech.indices.map { i in
                    Row(seconds: original[i].1, end: original[i].2, speaker: speech[i].speaker, text: speech[i].text)
                }
            }
        }
        return .init(rows: (speech + bookmarks).sorted { $0.seconds < $1.seconds },
                     plainText: plainText, hasSpeech: !speech.isEmpty)
    }

    private static func represents(_ rows: [Row], text: String) -> Bool {
        let lines = rows.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
        let normalized = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return lines.joined(separator: " ").split(whereSeparator: \.isWhitespace).joined(separator: " ") == normalized
            || lines.joined() == text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func legacyRow(_ line: Substring) -> Row? {
        guard line.first == "[", let closing = line.prefix(20).firstIndex(of: "]") else { return nil }
        let fields = line[..<closing].dropFirst().split(separator: ":", omittingEmptySubsequences: false)
        guard fields.count == 2 || fields.count == 3,
              let last = fields.last, let seconds = Double(last), (0..<60).contains(seconds),
              let minutes = Int(fields[fields.count - 2]), (0...9999).contains(minutes) else { return nil }
        var offset = Double(minutes * 60) + seconds
        if fields.count == 3 {
            guard minutes < 60, let hour = Int(fields[0]), (0...999).contains(hour) else { return nil }
            offset += Double(hour * 3600)
        }
        if let labeled = SpeakerLine(String(line)) {
            return .init(seconds: offset, speaker: labeled.name, text: labeled.words)
        }
        return .init(seconds: offset, text: line[line.index(after: closing)...].trimmingCharacters(in: .whitespaces))
    }

    func active(at progress: TimeInterval) -> Int? {
        guard hasSpeech, progress.isFinite else { return nil }
        var low = 0, high = rows.count
        while low < high {
            let mid = (low + high) / 2
            if rows[mid].seconds <= progress { low = mid + 1 } else { high = mid }
        }
        while low > 0 {
            low -= 1
            if rows[low].bookmark { continue }
            if let end = rows[low].end, progress >= end { return nil }
            return low
        }
        return nil
    }
}
