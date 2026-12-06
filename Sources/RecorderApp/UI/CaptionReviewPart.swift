import Foundation

enum CaptionWordDecision {
    case edit(String)
    case discard
}

enum CaptionWordError: LocalizedError {
    case stale, invalid
    var errorDescription: String? {
        switch self {
        case .stale: "字幕已更新，請重新選擇要修改的字詞。"
        case .invalid: "請輸入單行字詞。"
        }
    }
}

struct CaptionReviewPart: Identifiable, Equatable {
    let id: Int
    let original: String
    var text: String
    var isChange: Bool { original != text }

    /// Tokenise both drafts without losing whitespace, punctuation or composed characters.
    static func tokens(_ text: String) -> [String] {
        var words: [String] = []
        var cursor = text.startIndex
        text.enumerateSubstrings(in: text.startIndex..<text.endIndex, options: [.byWords, .substringNotRequired]) { _, range, _, _ in
            words.append(contentsOf: text[cursor..<range.lowerBound].map(String.init))
            words.append(String(text[range]))
            cursor = range.upperBound
        }
        words.append(contentsOf: text[cursor...].map(String.init))
        return words
    }

    /// Keep a separator with its inserted/deleted word so a single decision
    /// also restores the correct spacing, including between Latin words.
    private static func wordGroups(_ words: ArraySlice<String>) -> [String] {
        var groups: [String] = []
        var spaces = ""
        for word in words {
            if word.allSatisfy(\.isWhitespace) { spaces += word }
            else { groups.append(spaces + word); spaces = "" }
        }
        if !spaces.isEmpty {
            if groups.isEmpty { groups.append(spaces) }
            else { groups[groups.count - 1] += spaces }
        }
        return groups
    }

    static func diff(original: String, corrected: String) -> [Self] {
        guard original != corrected else { return [.init(id: 0, original: original, text: original)] }
        let old = tokens(original)
        let new = tokens(corrected)
        var start = 0
        while start < min(old.count, new.count), old[start] == new[start] { start += 1 }
        var oldEnd = old.count, newEnd = new.count
        while oldEnd > start, newEnd > start, old[oldEnd - 1] == new[newEnd - 1] { oldEnd -= 1; newEnd -= 1 }
        let before = Array(old[start..<oldEnd]), after = Array(new[start..<newEnd])
        var parts: [Self] = []
        func append(_ original: String, _ replacement: String) {
            guard !original.isEmpty || !replacement.isEmpty else { return }
            parts.append(.init(id: parts.count, original: original, text: replacement))
        }
        let prefix = old[..<start].joined()
        append(prefix, prefix)
        // Bound work on unusually long, wholesale rewrites from the reviewer.
        if before.count * after.count > 250_000 {
            append(before.joined(), after.joined())
        } else {
            let difference = after.difference(from: before)
            var removed = Set<Int>(), inserted = Set<Int>()
            for change in difference {
                switch change {
                case .remove(let offset, _, _): removed.insert(offset)
                case .insert(let offset, _, _): inserted.insert(offset)
                }
            }
            var i = 0, j = 0
            while i < before.count || j < after.count {
                let originalStart = i, revisedStart = j
                while removed.contains(i) { i += 1 }
                while inserted.contains(j) { j += 1 }
                let removedWords = before[originalStart..<i], addedWords = after[revisedStart..<j]
                if removedWords.isEmpty {
                    for word in Self.wordGroups(addedWords) { append("", word) }
                } else if addedWords.isEmpty {
                    for word in Self.wordGroups(removedWords) { append(word, "") }
                } else if removedWords.count == addedWords.count, removedWords.count > 1 {
                    for (oldWord, newWord) in zip(removedWords, addedWords) { append(oldWord, newWord) }
                } else {
                    append(removedWords.joined(), addedWords.joined())
                }
                let equalStart = i
                while i < before.count, j < after.count, !removed.contains(i), !inserted.contains(j) {
                    i += 1; j += 1
                }
                let equal = before[equalStart..<i].joined()
                append(equal, equal)
            }
        }
        let suffix = old[oldEnd...].joined()
        append(suffix, suffix)
        return parts
    }
}

struct CaptionReviewLine: Identifiable, Equatable {
    let id: UUID
    let prefix: String
    var parts: [CaptionReviewPart]

    init(id: UUID = UUID(), prefix: String, parts: [CaptionReviewPart]) {
        self.id = id
        self.prefix = prefix
        self.parts = parts
    }

    var text: String { prefix + parts.map(\.text).joined() }
}

extension CaptionReviewLine {
    func retainingWording(for raw: String) -> Self {
        let original = parts.map(\.original).joined()
        guard !original.isEmpty, original != raw else { return self }
        // Confirmed speech can acquire an ASR suffix after the other speaker's interim
        // resolves. Keep the user's decisions and include the newly recognized suffix.
        var updated = self
        if raw.hasPrefix(original) {
            let tail = String(raw.dropFirst(original.count))
            updated.parts.append(.init(id: parts.count, original: tail, text: tail))
        }
        // For conflicting ASR rewrites, the last human-resolved wording wins.
        return updated
    }
}
