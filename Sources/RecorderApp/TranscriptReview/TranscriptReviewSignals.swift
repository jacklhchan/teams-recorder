import Foundation

struct TranscriptReviewSignal: Sendable {
    let issue: TranscriptReviewIssue
    let origin: String
}

enum TranscriptReviewSignals {
    /// These flags prioritize listening; they do not assert that a number,
    /// negation, or ASR warning is an actual error.
    static func find(sources: [TranscriptReviewSource], quality: TranscriptQualityReport?) -> [TranscriptReviewSignal] {
        var signals: [TranscriptReviewSignal] = []
        let text = sources.map(\.text).joined()
        if let quality, quality.matches(text) {
            let converter = FoundationTraditionalChineseConverter()
            for warning in quality.chunks.flatMap(\.warnings).prefix(40) {
                let quote = converter.convert(warning.excerpt).trimmingCharacters(in: .whitespacesAndNewlines)
                if let source = sources.first(where: { TranscriptReviewSource.uniqueRange(of: quote, in: $0.text) != nil }) {
                    signals.append(.init(issue: .init(sourceID: source.id, quote: quote, candidates: [],
                        reason: "ASR 訊號：\(warning.reason.label)。這不是已確認錯誤，請回聽。"), origin: "ASR 品質警告"))
                }
            }
        }
        let pattern = #"(?i)\b(?:\d{1,3}\.){3}\d{1,3}\b|\b\d+(?:\.\d+)?\s*(?:[KMGT](?:bps|b/s)?|GHz|MHz|ms|%)\b|(?:唔可以|不能|唔|不|未|冇|無)|\b(?:not|never|cannot|mustn't)\b"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return signals }
        for source in sources {
            let string = source.text as NSString
            for match in regex.matches(in: source.text, range: NSRange(location: 0, length: string.length)) {
                guard signals.count < 60 else { return signals }
                // Include context so repeated short words have a unique anchor.
                let lower = max(0, match.range.location - 18)
                let upper = min(string.length, NSMaxRange(match.range) + 18)
                let range = NSRange(location: lower, length: upper - lower)
                guard Range(range, in: source.text) != nil else { continue }
                let quote = string.substring(with: range)
                guard TranscriptReviewSource.uniqueRange(of: quote, in: source.text) != nil,
                      !signals.contains(where: { $0.issue.sourceID == source.id && $0.issue.quote == quote }) else { continue }
                signals.append(.init(issue: .init(sourceID: source.id, quote: quote, candidates: [],
                    reason: "包含速率、IP 或否定詞，誤辨可能改變意思；僅標記供回聽，未判定有錯。"), origin: "重要內容覆核"))
            }
        }
        return signals
    }
}

enum TranscriptReviewVocabulary {
    /// Conservative spelling similarity only. No Cantonese pronunciation or
    /// acoustic verification is inferred from this text-only lookup.
    static func suggestions(quote: String, reference: String) -> [String] {
        let tokens = quote.components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }.map(normalize) + [normalize(quote)]
        return reference.components(separatedBy: .newlines).prefix(200)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && $0.count <= 100 }
            .compactMap { term -> (String, Int)? in
                let value = normalize(term)
                guard !value.isEmpty else { return nil }
                let best = tokens.filter { abs($0.count - value.count) <= 3 }
                    .map { distance(Array($0), Array(value)) }.min() ?? 1_000
                return best <= min(3, max(2, value.count / 3)) ? (term, best) : nil
            }
            .sorted { $0.1 < $1.1 }.prefix(3).map(\.0)
    }
    private static func normalize(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .filter { $0.isLetter || $0.isNumber }
    }
    private static func distance(_ lhs: [Character], _ rhs: [Character]) -> Int {
        var row = Array(0...rhs.count)
        for (index, character) in lhs.enumerated() {
            var next = [index + 1]
            for (other, target) in rhs.enumerated() {
                next.append(min(next[other] + 1, row[other + 1] + 1, row[other] + (character == target ? 0 : 1)))
            }
            row = next
        }
        return row.last ?? 0
    }
}
