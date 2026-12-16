import Foundation
import NaturalLanguage

struct RecordingLibrarySearchDocument: Equatable, Hashable, Sendable {
    static let maximumTranscriptBytes = 4 * 1_024 * 1_024
    static let empty = RecordingLibrarySearchDocument(
        metadataText: "",
        transcriptText: ""
    )

    let metadataText: String
    let transcriptText: String
    let normalizedText: String

    init(metadataText: String, transcriptText: String) {
        self.metadataText = metadataText
        self.transcriptText = transcriptText
        normalizedText = Self.normalized(
            metadataText + "\n" + transcriptText
        )
    }

    static func load(
        folderURL: URL,
        displayName: String,
        createdAt: Date,
        metadata: RecordingSessionMetadata
    ) -> RecordingLibrarySearchDocument {
        let metadataText = [
            displayName,
            metadata.tags.joined(separator: " "),
            dateFormatter.string(from: createdAt),
            metadata.source.searchLabel,
            metadata.meetingType ?? "",
            metadata.participants.joined(separator: " ")
        ].joined(separator: "\n")

        if let url = TranscriptDocumentStore.resolvedURL(in: folderURL) {
            return .init(metadataText: metadataText, transcriptText: boundedText(at: url))
        }
        let live = TranscriptDocumentStore.liveFinalURL(in: folderURL).flatMap {
            try? OwnerOnlyArtifactWriter.readRegularFile(at: $0, maximumBytes: maximumTranscriptBytes)
        }
        return .init(metadataText: metadataText, transcriptText: live.map { String(decoding: $0, as: UTF8.self) } ?? "")
    }

    private static func boundedText(at url: URL) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return ""
        }
        defer { try? handle.close() }
        guard let data = try? handle.read(
            upToCount: maximumTranscriptBytes + 1
        ) else {
            return ""
        }
        return String(
            decoding: data.prefix(maximumTranscriptBytes),
            as: UTF8.self
        )
    }

    private static let dateFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [
            .withFullDate,
            .withDashSeparatorInDate
        ]
        return formatter
    }()

    fileprivate static func normalized(_ value: String) -> String {
        value.folding(
            options: [
                .caseInsensitive,
                .diacriticInsensitive,
                .widthInsensitive
            ],
            locale: .current
        )
    }
}

struct RecordingLibraryQuery: Equatable, Sendable {
    let text: String
    let favoritesOnly: Bool
    private var concepts: [[String]] = []

    init(text: String, favoritesOnly: Bool = false) {
        self.text = text.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        self.favoritesOnly = favoritesOnly
    }

    /// Resolve concepts once per submitted query on a background executor.
    /// No meeting text, embeddings or index leaves this Mac.
    func relatedQuery() async -> Self {
        let embedding = NLEmbedding.wordEmbedding(for: .english)
        return includingRelatedTerms { token in
            guard token.count >= 4, let embedding, embedding.contains(token) else { return [] }
            return embedding.neighbors(for: token, maximumCount: 4, distanceType: .cosine)
                .filter { $0.1 <= 0.94 && $0.0.count >= 4 }.map { $0.0 }
        }
    }

    func includingRelatedTerms(_ neighbors: (String) -> [String]) -> Self {
        let words = RecordingLibrarySearchDocument.normalized(text).split(whereSeparator: \.isWhitespace)
        guard (1...8).contains(words.count) else { return self }
        var result = self
        var tokens = words[...]
        while let word = tokens.popFirst() {
            var term = String(word)
            if let next = tokens.first {
                let phrase = term + " " + next
                if Self.meetingTerms.contains(where: { $0.contains(phrase) }) {
                    term = phrase
                    tokens.removeFirst()
                }
            }
            let alternatives = Self.meetingTerms.first { $0.contains(term) } ?? neighbors(term)
            result.concepts.append([term] + alternatives.filter { $0 != term })
        }
        return result
    }

    // The English system model has no Chinese neighbours. These meeting
    // concepts bridge common bilingual searches even without a local model.
    private static let meetingTerms = [
        ["migration", "migrate", "cutover", "遷移", "搬遷", "切換"],
        ["budget", "cost", "pricing", "price", "預算", "成本", "費用", "報價"],
        ["deadline", "due date", "timeframe", "milestone", "截止", "限期", "死線"],
        ["timeline", "schedule", "timetable", "時間表", "進度", "日程"],
        ["delay", "delayed", "postpone", "延期", "延遲"],
        ["downtime", "outage", "disruption", "中斷", "停機"],
        ["action", "actions", "follow-up", "follow up", "next steps", "跟進", "待辦"],
        ["risk", "risks", "concern", "風險", "隱患"],
        ["approval", "approve", "sign-off", "批准", "審批"],
        ["contract", "agreement", "合約", "合同"],
        ["vendor", "supplier", "供應商", "廠商"],
        ["decision", "decided", "agreed", "決定", "共識"]
    ]

    func filter(_ sessions: [RecordingSession]) -> [RecordingSession] {
        let needle = RecordingLibrarySearchDocument.normalized(text)
        return sessions.filter { session in
            guard !favoritesOnly || session.isFavorite else {
                return false
            }
            let document = session.searchDocument.normalizedText
            return needle.isEmpty || document.contains(needle)
                || (!concepts.isEmpty && concepts.allSatisfy { terms in
                    terms.contains { document.contains($0) }
                })
        }
    }

    func transcriptSnippet(
        for session: RecordingSession,
        maximumCharacters: Int = 220
    ) -> String? {
        guard !text.isEmpty else { return nil }
        let transcript = session.searchDocument.transcriptText
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]
        let alternatives = concepts.reversed().flatMap { $0 }
        guard let match = transcript.range(of: text, options: options)
                ?? alternatives.lazy.compactMap({ transcript.range(of: $0, options: options) }).first else {
            return nil
        }

        let context = max(
            0,
            (maximumCharacters - text.count - 2) / 2
        )
        let lower = transcript.index(
            match.lowerBound,
            offsetBy: -context,
            limitedBy: transcript.startIndex
        ) ?? transcript.startIndex
        let upper = transcript.index(
            match.upperBound,
            offsetBy: context,
            limitedBy: transcript.endIndex
        ) ?? transcript.endIndex
        var snippet = String(transcript[lower..<upper])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if lower != transcript.startIndex {
            snippet = "…" + snippet
        }
        if upper != transcript.endIndex {
            snippet += "…"
        }
        return String(snippet.prefix(maximumCharacters))
    }

}

private extension RecordingSource {
    var searchLabel: String {
        switch self {
        case .manual:
            "Manual"
        case .teamsAutomatic:
            "Teams Automatic"
        case .webinar:
            "Webinar"
        case .imported:
            "Imported"
        }
    }
}
