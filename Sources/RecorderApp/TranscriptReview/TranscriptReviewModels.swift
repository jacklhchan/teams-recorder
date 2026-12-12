import CryptoKit
import Foundation

enum TranscriptReviewError: LocalizedError, Equatable {
    case alignmentUnavailable, alignmentInvalid, invalidOutput, invalidJSON, truncatedOutput, tooLarge, stale, overlapping, invalidReplacement, invalidRange, unsafeArtifact, unavailable, provider(Int)
    var errorDescription: String? {
        switch self {
        case .alignmentUnavailable: "Qwen 對齊目前無法使用。請確認本機 oMLX 執行環境及 Forced Aligner 模型已安裝；可先手動設定回聽範圍。"
        case .alignmentInvalid: "對齊結果與原文或音訊範圍不符，未採用估算秒數。請回聽後手動設定範圍。"
        case .invalidOutput: "AI 校對回應不符合資料格式；原逐字稿未修改。請重試或檢查模型設定。"
        case .invalidJSON: "AI 未回傳完整的校對 JSON；原逐字稿未修改。請重試或改用較小模型。"
        case .truncatedOutput: "AI 回應達到輸出上限而被截斷，未形成完整結果；原逐字稿未修改。請改用較小模型或關閉模型的 thinking 後重試。"
        case .tooLarge: "校對內容超出大小限制。請縮短背景或詞表。"
        case .stale: "逐字稿或錄音已改變；已保留現有內容，請重新開始校對。"
        case .overlapping: "所選修改範圍重疊，請只保留其中一項或合併修改。"
        case .invalidReplacement: "替換文字不能留空。請取消接受此項，或填入回聽後的文字。"
        case .invalidRange: "請指定錄音內有效的開始及結束秒數，每段最多 120 秒。"
        case .unsafeArtifact: "無法安全讀寫校對紀錄。"
        case .unavailable: "AI 校對目前無法使用；請檢查模型設定及錄音狀態。"
        case .provider(let status): "AI 校對供應商回傳 HTTP \(status)。"
        }
    }
}

struct TranscriptReviewSource: Codable, Equatable, Identifiable, Sendable {
    let id: Int
    let text: String
    /// UTF-16 offset into the immutable editor snapshot, never an LLM offset.
    let location: Int
    var start: Double? = nil
    var end: Double? = nil

    static func make(text: String, maximumCharacters: Int = 1_000,
                     quality: TranscriptQualityReport? = nil) -> [Self] {
        let limit = max(1, maximumCharacters)
        var result: [Self] = []
        var cursor = text.startIndex
        var offset = 0
        while cursor < text.endIndex {
            let next = text.index(cursor, offsetBy: limit, limitedBy: text.endIndex) ?? text.endIndex
            let value = String(text[cursor..<next])
            result.append(.init(id: result.count, text: value, location: offset))
            offset += value.utf16.count
            cursor = next
        }
        // Only exact, unique matches in a hash-matching ASR report may supply a
        // coarse audio range. No ratio-of-text-length timing approximation.
        if let quality, quality.matches(text) {
            let converter = FoundationTraditionalChineseConverter()
            let full = text as NSString
            let timed = quality.chunks.compactMap { chunk -> (NSRange, Double, Double)? in
                let value = converter.convert(chunk.text).trimmingCharacters(in: .whitespacesAndNewlines)
                guard let range = uniqueRange(of: value, in: text), chunk.start.isFinite,
                      chunk.duration.isFinite, chunk.start >= 0, chunk.duration > 0 else { return nil }
                return (range, chunk.start, chunk.start + chunk.duration)
            }.sorted { $0.0.location < $1.0.location }
            // Repartition at known chunk boundaries. Unknown gaps stay untimed.
            if !timed.isEmpty {
                result = []
                var position = 0
                func append(_ range: NSRange, start: Double? = nil, end: Double? = nil) {
                    guard range.length > 0 else { return }
                    result.append(.init(id: result.count, text: full.substring(with: range),
                                        location: range.location, start: start, end: end))
                }
                for (range, start, end) in timed where range.location >= position {
                    append(NSRange(location: position, length: range.location - position))
                    append(range, start: start, end: end)
                    position = NSMaxRange(range)
                }
                append(NSRange(location: position, length: full.length - position))
                // Large untimed gaps still need bounded review requests.
                result = result.flatMap { source -> [Self] in
                    guard source.text.count > limit else { return [source] }
                    return make(text: source.text, maximumCharacters: limit).map {
                        .init(id: 0, text: $0.text, location: source.location + $0.location,
                              start: source.start, end: source.end)
                    }
                }
                for index in result.indices {
                    let item = result[index]
                    result[index] = .init(id: index, text: item.text, location: item.location, start: item.start, end: item.end)
                }
            }
        }
        return result
    }

    static func uniqueRange(of quote: String, in text: String) -> NSRange? {
        guard !quote.isEmpty, let first = text.range(of: quote, options: .literal),
              text.range(of: quote, options: .literal, range: first.upperBound..<text.endIndex) == nil else { return nil }
        return NSRange(first, in: text)
    }
}

struct TranscriptReviewIssue: Codable, Equatable, Sendable {
    let sourceID: Int
    let quote: String
    let candidates: [String]
    let reason: String
    var originalTerm: String? = nil

    var recommendedCandidate: String? {
        candidates.first(where: { !$0.isEmpty && !quote.contains($0) }) ?? candidates.first
    }
    func replacement(adopting candidate: String, in current: String? = nil) -> String? {
        let quote = current ?? self.quote
        guard !candidate.isEmpty else { return nil }
        if let originalTerm, safeTerm(originalTerm, candidate: candidate, in: quote), let range = TranscriptReviewSource.uniqueRange(of: originalTerm, in: quote) {
            return (quote as NSString).replacingCharacters(in: range, with: candidate)
        }
        let originals = candidates.filter { $0 != candidate && safeTerm($0, candidate: candidate, in: quote) && TranscriptReviewSource.uniqueRange(of: $0, in: quote) != nil }
        if Set(originals).count == 1, let original = originals.first,
           let range = TranscriptReviewSource.uniqueRange(of: original, in: quote) {
            return (quote as NSString).replacingCharacters(in: range, with: candidate)
        }
        if let range = quote.range(of: candidate, options: .caseInsensitive),
           quote.range(of: candidate, options: .caseInsensitive, range: range.upperBound..<quote.endIndex) == nil {
            var text = quote; text.replaceSubrange(range, with: candidate); return text
        }
        if quote.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression) != nil { return candidate }
        return nil
    }
    private func safeTerm(_ term: String, candidate: String, in quote: String) -> Bool {
        guard !term.isEmpty, term.count <= 100,
              !term.contains(where: { "，。！？；,!?;\n".contains($0) }) else { return false }
        // Formatting-only initialisms are safe even when ASR inserted spaces.
        // Keep the clause-length guard for every actual word substitution.
        let tokens = term.split(whereSeparator: \.isWhitespace)
        if tokens.count > 1,
           tokens.allSatisfy({ $0.range(of: "^[A-Za-z0-9]$", options: .regularExpression) != nil }),
           tokens.joined().caseInsensitiveCompare(candidate) == .orderedSame {
            return true
        }
        if term == quote { return term.range(of: "^[A-Za-z0-9_.-]+$", options: .regularExpression) != nil }
        // A shorter proposed word must not eat an entire multiword clause.
        return term.split(whereSeparator: \.isWhitespace).count <= max(1, candidate.split(whereSeparator: \.isWhitespace).count)
    }
}

struct TranscriptReviewAnalysis: Codable, Equatable, Sendable {
    let topic: String
    let keywords: [String]
    let questions: [String]
    let issues: [TranscriptReviewIssue]
    /// App-generated warning only; never accepted from the model response.
    var discardedIssueCount: Int? = nil

    func validated(sources: [TranscriptReviewSource]) throws -> Self {
        guard !topic.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              topic.utf8.count <= 8_000, keywords.count <= 40, questions.count <= 12,
              issues.count <= 40,
              keywords.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 200 }),
              questions.allSatisfy({ $0.utf8.count <= 1_000 }) else { throw TranscriptReviewError.invalidOutput }
        var seen = Set<String>()
        for issue in issues {
            guard let source = sources.first(where: { $0.id == issue.sourceID }),
                  issue.quote.utf8.count <= 2_000,
                  TranscriptReviewSource.uniqueRange(of: issue.quote, in: source.text) != nil,
                  issue.candidates.count <= 6,
                  issue.candidates.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 300 }),
                  !issue.reason.isEmpty, issue.reason.utf8.count <= 1_000,
                  seen.insert("\(issue.sourceID):\(issue.quote)").inserted else { throw TranscriptReviewError.invalidOutput }
        }
        return self
    }
}

struct TranscriptReviewPatch: Codable, Equatable, Sendable {
    let location: Int
    let length: Int
    let original: String
    let replacement: String

    static func applying(_ patches: [Self], to current: String, baseline: String) throws -> String {
        guard current == baseline else { throw TranscriptReviewError.stale }
        let source = current as NSString
        let ordered = patches.sorted { $0.location < $1.location }
        var previousEnd = 0
        for patch in ordered {
            guard patch.location >= previousEnd else { throw TranscriptReviewError.overlapping }
            guard !patch.replacement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw TranscriptReviewError.invalidReplacement }
            guard patch.length > 0, patch.location >= 0,
                  patch.location <= source.length, patch.length <= source.length - patch.location,
                  source.substring(with: NSRange(location: patch.location, length: patch.length)) == patch.original else {
                throw TranscriptReviewError.stale
            }
            previousEnd = patch.location + patch.length
        }
        let result = NSMutableString(string: current)
        for patch in ordered.reversed() {
            result.replaceCharacters(in: NSRange(location: patch.location, length: patch.length), with: patch.replacement)
        }
        return result as String
    }
}

struct TranscriptReviewAudioRange: Codable, Equatable, Sendable {
    let start: Double
    let end: Double
    static func validated(start: Double, end: Double, duration: Double) throws -> Self {
        guard start.isFinite, end.isFinite, duration.isFinite, start >= 0, end > start,
              end <= duration, end - start <= 120 else { throw TranscriptReviewError.invalidRange }
        return .init(start: start, end: end)
    }
}

enum TranscriptReviewPrompt {
    static func make(context: String, confirmedTerms: [String]) throws -> String {
        guard context.utf8.count <= 4_000, confirmedTerms.count <= 50,
              confirmedTerms.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 200 }) else { throw TranscriptReviewError.tooLarge }
        let value = "Transcribe only speech audible in this clip. Preserve Cantonese and English. Background and vocabulary are hints, not words to insert.\nUser-provided meeting background: \(context)\nUser-confirmed vocabulary: \(confirmedTerms.joined(separator: ", "))"
        guard value.utf8.count <= 6_000 else { throw TranscriptReviewError.tooLarge }
        return value
    }
}

struct TranscriptReviewDecision: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let issue: TranscriptReviewIssue
    var confirmedTerm = ""
    var replacement: String
    var accepted = false
    var origin = "LLM 建議"
    var start: Double?
    var end: Double?
    var rangeSource: TranscriptReviewRangeSource? = nil
    var alignmentModel: String? = nil
    var hasUsableAudioRange: Bool { (rangeSource == .manual || rangeSource == .forcedAlignment) && start != nil && end != nil }
    init(issue: TranscriptReviewIssue, source: TranscriptReviewSource) {
        id = UUID(); self.issue = issue; replacement = issue.quote
        // ASR chunk bounds are context, never the exact time of this quote.
        start = nil; end = nil
    }
}

struct TranscriptReviewCandidate: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let issueID: UUID
    let range: TranscriptReviewAudioRange
    let prompt: String
    let text: String
    let asrModel: String
    let createdAt: Date
    var providerEndpoint: String? = nil
}

struct TranscriptReviewCommit: Codable, Equatable, Sendable {
    let id: UUID
    let createdAt: Date
    let baseSHA256: String
    let baseByteCount: Int
    let original: String
    let revised: String
    let context: String
    let confirmedTerms: [String]
    let llmModel: String
    let asrModel: String
    let candidates: [TranscriptReviewCandidate]
    var decisions: [TranscriptReviewDecision] = []
    var analysis: TranscriptReviewAnalysis? = nil
    var baseRevision: TranscriptDocumentRevision { .init(sha256: baseSHA256, byteCount: baseByteCount) }
    init(baseRevision: TranscriptDocumentRevision, original: String, revised: String, context: String,
         confirmedTerms: [String], llmModel: String, asrModel: String, candidates: [TranscriptReviewCandidate]) {
        id = UUID(); createdAt = Date(); baseSHA256 = baseRevision.sha256; baseByteCount = baseRevision.byteCount
        self.original = original; self.revised = revised; self.context = context
        self.confirmedTerms = confirmedTerms; self.llmModel = llmModel; self.asrModel = asrModel; self.candidates = candidates
    }
}

struct TranscriptReviewDocument: Codable, Equatable, Sendable {
    let version: Int
    let recordingPath: String
    let recordingBytes: Int
    let recordingModifiedAt: Date
    let baseSHA256: String
    let baseByteCount: Int
    let baseline: String
    let originalCanonical: String
    let sources: [TranscriptReviewSource]
    var context: String = ""
    var additionalTerms: String = ""
    var referenceTerms: String = ""
    var analysis: TranscriptReviewAnalysis? = nil
    var decisions: [TranscriptReviewDecision] = []
    var candidates: [TranscriptReviewCandidate] = []
    var llmModel = ""
    var asrModel = ""
    var baseRevision: TranscriptDocumentRevision { .init(sha256: baseSHA256, byteCount: baseByteCount) }
    var confirmedTerms: [String] {
        let all = decisions.map(\.confirmedTerm) + additionalTerms.components(separatedBy: .newlines)
        var seen = Set<String>()
        return all.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }
    func revised(current: String) throws -> String {
        let patches = try decisions.filter { $0.accepted && $0.replacement != $0.issue.quote }.map { decision -> TranscriptReviewPatch in
            guard let source = sources.first(where: { $0.id == decision.issue.sourceID }),
                  let range = TranscriptReviewSource.uniqueRange(of: decision.issue.quote, in: source.text) else {
                throw TranscriptReviewError.stale
            }
            return .init(location: source.location + range.location, length: range.length,
                         original: decision.issue.quote, replacement: decision.replacement)
        }
        return try TranscriptReviewPatch.applying(patches, to: current, baseline: baseline)
    }
}


enum TranscriptReviewRangeSource: String, Codable, Sendable { case manual, forcedAlignment }
