import CryptoKit
import Foundation

/// Provider metadata is optional: unsupported or malformed fields never turn a
/// valid transcription into a failed job or an invented confidence score.
struct ProviderTranscriptionSegment: Codable, Equatable, Sendable {
    let text: String
    let start: Double?
    let end: Double?
    let noSpeechProbability: Double?
    let averageLogProbability: Double?
    let compressionRatio: Double?

    init(text: String, start: Double? = nil, end: Double? = nil,
         noSpeechProbability: Double? = nil, averageLogProbability: Double? = nil,
         compressionRatio: Double? = nil) {
        self.text = text
        self.start = start
        self.end = end
        self.noSpeechProbability = noSpeechProbability
        self.averageLogProbability = averageLogProbability
        self.compressionRatio = compressionRatio
    }

    enum CodingKeys: String, CodingKey {
        case text, start, end
        case noSpeechProbability = "no_speech_prob"
        case averageLogProbability = "avg_logprob"
        case compressionRatio = "compression_ratio"
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        text = (try? values.decode(String.self, forKey: .text)) ?? ""
        func number(_ key: CodingKeys) -> Double? {
            guard let value = try? values.decode(Double.self, forKey: key), value.isFinite else { return nil }
            return value
        }
        start = number(.start)
        end = number(.end)
        noSpeechProbability = number(.noSpeechProbability)
        averageLogProbability = number(.averageLogProbability)
        compressionRatio = number(.compressionRatio)
    }
}

enum TranscriptQualityReason: String, Codable, Sendable {
    case possibleSilence, lowConfidence, highCompression, repetition

    var label: String {
        switch self {
        case .possibleSilence: "Possible transcription during silence"
        case .lowConfidence: "Low recognition confidence"
        case .highCompression: "Unusually repetitive output score"
        case .repetition: "Repeated text pattern"
        }
    }
}

struct TranscriptQualityWarning: Codable, Equatable, Sendable {
    let reason: TranscriptQualityReason
    /// nil denotes a whole-chunk text check; otherwise a zero-based provider segment.
    let segmentIndex: Int?
    let start: Double
    let end: Double
    let excerpt: String
}

struct TranscriptQualityChunk: Codable, Equatable, Sendable {
    let chunkIndex: Int
    let start: Double
    let duration: Double
    let text: String
    let segments: [ProviderTranscriptionSegment]
    let segmentsWithConfidence: Int
    let warnings: [TranscriptQualityWarning]
}

struct TranscriptQualityReport: Codable, Equatable, Sendable {
    let version: Int
    let mode: String
    let rules: TranscriptQualityRules
    let transcriptSHA256: String
    let chunks: [TranscriptQualityChunk]

    init(chunks: [TranscriptQualityChunk], finalText: String) {
        version = 1
        mode = "advisory"
        rules = .init()
        transcriptSHA256 = Self.digest(finalText)
        self.chunks = chunks
    }

    var warningCount: Int { chunks.reduce(0) { $0 + $1.warnings.count } }
    var confidenceSegmentCount: Int { chunks.reduce(0) { $0 + $1.segmentsWithConfidence } }
    func matches(_ text: String) -> Bool { transcriptSHA256 == Self.digest(text) }

    private static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Old/imported transcripts have no report. Read once when the editor opens,
    /// away from its render path; never fail opening a transcript for this metadata.
    static func load(from folder: URL) -> Self? {
        guard let data = try? TranscriptionArtifactPublisher.readQualityManifest(in: folder) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(TranscriptionPublicationManifest.self, from: data))?.quality
    }
}

/// Conservative advisory defaults, not a calibrated probability of correctness.
/// Only fields actually supplied with meaningful values participate in checks.
struct TranscriptQualityRules: Codable, Equatable, Sendable {
    var noSpeechProbability = 0.8
    var averageLogProbability = -1.5
    var compressionRatio = 3.0
    var minimumRepeats = 6
    var minimumRepeatedCharacters = 24
    var maximumPatternCharacters = 16
}

enum TranscriptQualityChecker {
    static func check(text: String, segments: [ProviderTranscriptionSegment],
                      chunkIndex: Int, start: Double, duration: Double) -> TranscriptQualityChunk {
        let rules = TranscriptQualityRules()
        var warnings: [TranscriptQualityWarning] = []
        var confidenceCount = 0
        for (index, segment) in segments.enumerated() {
            let silence = segment.noSpeechProbability.flatMap { $0.isFinite && (0...1).contains($0) ? $0 : nil }
            let confidence = segment.averageLogProbability.flatMap { $0.isFinite && $0 <= 0 ? $0 : nil }
            let compression = segment.compressionRatio.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
            if silence != nil || confidence != nil || compression != nil { confidenceCount += 1 }
            var reasons: [TranscriptQualityReason] = []
            if let silence, silence >= rules.noSpeechProbability { reasons.append(.possibleSilence) }
            if let confidence, confidence < rules.averageLogProbability { reasons.append(.lowConfidence) }
            if let compression, compression > rules.compressionRatio { reasons.append(.highCompression) }
            let loopExcerpt = strongLoopExcerpt(segment.text)
            if loopExcerpt != nil { reasons.append(.repetition) }
            let validTimes = segment.start != nil && segment.end != nil
                && segment.start!.isFinite && segment.end!.isFinite
                && segment.start! >= 0 && segment.end! >= segment.start! && segment.end! <= duration
            let warningStart = start + (validTimes ? segment.start! : 0)
            let warningEnd = start + (validTimes ? segment.end! : duration)
            for reason in reasons {
                warnings.append(.init(reason: reason, segmentIndex: index, start: warningStart,
                                      end: warningEnd, excerpt: reason == .repetition ? loopExcerpt! : String(segment.text.prefix(180))))
            }
        }
        if !warnings.contains(where: { $0.reason == .repetition }), let excerpt = strongLoopExcerpt(text) {
            warnings.append(.init(reason: .repetition, segmentIndex: nil, start: start,
                                  end: start + duration, excerpt: excerpt))
        }
        return .init(chunkIndex: chunkIndex, start: start, duration: duration, text: text,
                     segments: segments, segmentsWithConfidence: confidenceCount, warnings: warnings)
    }

    /// Linear scan per bounded pattern width; no backtracking regex and no edits.
    /// Six adjacent repeats and at least 24 characters avoid flagging short,
    /// ordinary Cantonese emphasis such as "唔係唔係唔係".
    private static func strongLoopExcerpt(_ text: String) -> String? {
        let rules = TranscriptQualityRules()
        let characters = Array(text)
        guard characters.count >= rules.minimumRepeatedCharacters else { return nil }
        for width in 1...min(rules.maximumPatternCharacters, characters.count / rules.minimumRepeats) {
            var matching = 0
            for index in width..<characters.count {
                matching = characters[index] == characters[index - width] ? matching + 1 : 0
                if matching == max(width * (rules.minimumRepeats - 1), rules.minimumRepeatedCharacters - width) {
                    let pattern = characters[(index - width + 1)...index]
                    if pattern.contains(where: { $0.isLetter || $0.isNumber }) {
                        return String(characters[(index - matching - width + 1)...index])
                    }
                }
            }
        }
        return nil
    }
}
