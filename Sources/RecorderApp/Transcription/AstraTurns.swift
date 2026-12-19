import Foundation

/// The cloud returns only the words and offsets within this audio block.
/// Speaker identity is assigned locally, independently of anything said aloud.
struct AstraTurn: Codable, Sendable, Equatable {
    let startMs: Int
    let endMs: Int
    let text: String

    static func normalized(_ turns: [Self], duration: Double) throws -> [Self] {
        guard turns.count <= 512 else { throw CodexAudioSession.Failure.invalidResponse }
        let limit = Int((duration * 1000).rounded(.down))
        return try turns.compactMap { item in
            let words = item.text.split(whereSeparator: \.isNewline).joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !words.isEmpty else { return nil }
            guard item.startMs >= 0, item.startMs < limit, item.endMs > item.startMs,
                  item.endMs <= limit + 1000 else { throw CodexAudioSession.Failure.invalidResponse }
            return Self(startMs: item.startMs, endMs: min(item.endMs, limit), text: words)
        }.sorted { $0.startMs < $1.startMs }
    }

    static func rows(_ turns: [Self], speakers: [Int?], offset: Double, microphone: Set<Int> = []) -> [ProviderTranscriptionSegment] {
        turns.enumerated().map { index, turn in
            let start = Double(turn.startMs) / 1000
            let time = Int((offset + start).rounded(.down))
            let timestamp = String(format: "[%02d:%02d:%02d]", time / 3600, time / 60 % 60, time % 60)
            let speaker = speakers.indices.contains(index) ? speakers[index] : nil
            let letters = speaker.flatMap { n -> String? in
                guard (1...32).contains(n) else { return nil }
                return (n > 26 ? "A" : "") + String(UnicodeScalar(65 + (n - 1) % 26)!)
            } ?? "?"
            let words = turn.text.split(whereSeparator: \.isNewline).joined(separator: " ")
            let label = microphone.contains(index) ? "Mic" : "Speaker \(letters)"
            return .init(text: "\(timestamp) \(label)：\(words)", start: start, end: Double(turn.endMs) / 1000)
        }
    }
}

struct SpeakerLine {
    let prefix: String
    let name: String
    let words: String

    init?(_ line: String) {
        guard line.first == "[", let closing = line.prefix(15).firstIndex(of: "]"),
              line[line.index(after: closing)...].first == " " else { return nil }
        let clock = line[line.index(after: line.startIndex)..<closing].split(separator: ":")
        guard clock.count == 3, clock.allSatisfy({ $0.count == 2 && $0.allSatisfy(\.isNumber) }),
              let m = Int(clock[1]), m < 60, let s = Int(clock[2]), s < 60 else { return nil }
        let tail = line[line.index(closing, offsetBy: 2)...]
        guard let delimiter = tail.prefix(49).firstIndex(of: "："), delimiter != tail.startIndex else { return nil }
        prefix = String(line[..<tail.startIndex])
        name = String(tail[..<delimiter])
        words = String(tail[tail.index(after: delimiter)...])
    }

    static func names(_ text: String) -> [String] {
        var seen = Set<String>()
        return text.split(separator: "\n").compactMap {
            guard let line = Self(String($0)), line.name != "Speaker ?", seen.insert(line.name).inserted else { return nil }
            return line.name
        }
    }

    static func renaming(_ text: String, from old: String, to input: String) -> String? {
        let name = input.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, name.count <= 48, name != old, old != "Speaker ?", name != "Speaker ?",
              name.rangeOfCharacter(from: .controlCharacters.union(.newlines).union(CharacterSet(charactersIn: "：:[]"))) == nil
        else { return nil }
        var changed = false
        var lines = text.components(separatedBy: "\n")
        for i in lines.indices {
            guard let row = Self(lines[i]) else { continue }
            if row.name == name { return nil }
            if row.name == old {
                lines[i] = row.prefix + name + "：" + row.words
                changed = true
            }
        }
        return changed ? lines.joined(separator: "\n") : nil
    }
}
