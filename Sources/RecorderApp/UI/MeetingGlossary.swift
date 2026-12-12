import Combine
import Foundation

struct ProjectGlossary: Codable, Identifiable, Equatable, Sendable {
    struct ID: Hashable, Sendable {
        let customer: String
        let project: String
    }

    struct Term: Codable, Equatable, Sendable {
        let term: String
        var aliases: [String]? = nil
        var keywords: [String]? = nil

        func score(in text: String) -> Int {
            if ([term] + (aliases ?? [])).contains(where: { GlossaryMatch.contains($0, in: text) }) {
                return 4
            }
            return (keywords ?? []).contains(where: { GlossaryMatch.contains($0, in: text) }) ? 2 : 0
        }
    }

    let customer: String
    let project: String
    let terms: [Term]
    let version: Int

    var id: ID { .init(customer: GlossaryMatch.normalized(customer), project: GlossaryMatch.normalized(project)) }
    var name: String { "\(customer) / \(project)" }

    private struct Import: Decodable {
        let customer: String
        let project: String
        let terms: [Term]
    }

    static func decode(_ json: String) throws -> Self {
        guard json.utf8.count <= 128 * 1024,
              let payload = try? JSONDecoder().decode(Import.self, from: Data(json.utf8)) else {
            throw MeetingGlossaryError.invalidFormat
        }
        return try validated(customer: payload.customer, project: payload.project, terms: payload.terms)
    }

    fileprivate static func validated(customer: String, project: String, terms importedTerms: [Term]) throws -> Self {
        guard (1...200).contains(importedTerms.count) else { throw MeetingGlossaryError.invalidFormat }
        var lookup = Set<String>()
        let terms = try importedTerms.map { input -> Term in
            let term = try cleaned(input.term)
            let aliases = try phrases(input.aliases)
            let keywords = try phrases(input.keywords)
            for spelling in [term] + (aliases ?? []) {
                guard lookup.insert(GlossaryMatch.normalized(spelling)).inserted else {
                    throw MeetingGlossaryError.conflictingTerm(spelling)
                }
            }
            return Term(term: term, aliases: aliases, keywords: keywords)
        }
        return try Self(customer: cleaned(customer), project: cleaned(project), terms: terms, version: 1)
    }

    private static func phrases(_ strings: [String]?) throws -> [String]? {
        guard let strings, !strings.isEmpty else { return nil }
        guard strings.count <= 8 else { throw MeetingGlossaryError.invalidFormat }
        var seen = Set<String>()
        return try strings.map(cleaned).filter { seen.insert(GlossaryMatch.normalized($0)).inserted }
    }

    private static func cleaned(_ text: String) throws -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 120,
              !trimmed.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw MeetingGlossaryError.invalidFormat
        }
        return trimmed
    }
}

private enum MeetingGlossaryError: LocalizedError {
    case invalidFormat, conflictingTerm(String), tooManyProjects

    var errorDescription: String? {
        switch self {
        case .invalidFormat: "請檢查 JSON 格式。需要 customer、project 同 1 至 200 個有效詞條。"
        case .conflictingTerm(let term): "詞條或讀法重複：\(term)"
        case .tooManyProjects: "已達 40 個專案詞彙表的上限。"
        }
    }
}

private enum GlossaryMatch {
    static func normalized(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .widthInsensitive, .diacriticInsensitive],
                     locale: Locale(identifier: "en_US_POSIX"))
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// ASCII technical names can border Chinese text, but an acronym inside
    /// a longer Latin word is not evidence for the term.
    static func contains(_ phrase: String, in normalizedText: String) -> Bool {
        let needle = normalized(phrase)
        guard needle.count > 1, let first = needle.first, let last = needle.last else { return false }
        var index = normalizedText.startIndex
        while let range = normalizedText.range(of: needle, range: index..<normalizedText.endIndex) {
            let leftOK = !isLatinWord(first) || range.lowerBound == normalizedText.startIndex ||
                !isLatinWord(normalizedText[normalizedText.index(before: range.lowerBound)])
            let rightOK = !isLatinWord(last) || range.upperBound == normalizedText.endIndex ||
                !isLatinWord(normalizedText[range.upperBound])
            if leftOK && rightOK { return true }
            index = range.upperBound
        }
        return false
    }

    private static func isLatinWord(_ character: Character) -> Bool {
        guard let ascii = character.asciiValue else { return false }
        return (48...57).contains(ascii) || (65...90).contains(ascii) || (97...122).contains(ascii)
    }
}

struct MeetingVocabulary: Equatable, Sendable {
    struct ReferenceTerm: Codable, Equatable, Sendable {
        let term: String
        var aliases: [String]? = nil
    }

    var projectID: ProjectGlossary.ID? = nil
    var projectTerms: [ProjectGlossary.Term] = []
    var temporaryTerms: [String] = []

    func relevantTerms(target: String, context: String) -> [ReferenceTerm] {
        let targetText = GlossaryMatch.normalized(target)
        let contextText = GlossaryMatch.normalized(context)
        let scored = projectTerms.compactMap { term -> (entry: ProjectGlossary.Term, target: Int, context: Int)? in
            let targetScore = term.score(in: targetText)
            let contextScore = term.score(in: contextText)
            return targetScore > 0 || contextScore > 0 ? (term, targetScore, contextScore) : nil
        }
        // Adjacent rows help with short replies, but should not carry the old
        // topic's terms into a batch that has evidence of a topic of its own.
        let hasTargetMatch = scored.contains { $0.target > 0 }
        let ranked = scored.filter { !hasTargetMatch || $0.target > 0 }.sorted {
            if $0.target != $1.target { return $0.target > $1.target }
            if $0.context != $1.context { return $0.context > $1.context }
            return $0.entry.term.localizedStandardCompare($1.entry.term) == .orderedAscending
        }

        let candidates = temporaryTerms.map { ReferenceTerm(term: $0) } +
            ranked.map { ReferenceTerm(term: $0.entry.term, aliases: $0.entry.aliases) }
        var seen = Set<String>()
        var bytes = 0
        var selected = [ReferenceTerm]()
        for term in candidates {
            guard selected.count < 12 else { break }
            let size = term.term.utf8.count + (term.aliases ?? []).reduce(0) { $0 + $1.utf8.count }
            guard bytes + size <= 1_600, seen.insert(GlossaryMatch.normalized(term.term)).inserted else { continue }
            selected.append(term)
            bytes += size
        }
        return selected
    }

    static func parseTemporaryTerms(_ text: String) -> [String] {
        var seen = Set<String>()
        return text.split(whereSeparator: { $0.isNewline || ",，、;；".contains($0) })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert(GlossaryMatch.normalized($0)).inserted }
    }
}

@MainActor
final class MeetingGlossary: ObservableObject {
    private static let key = "liveProjectGlossaries.v1"

    @Published private(set) var projects: [ProjectGlossary]
    @Published private(set) var selectedProject: ProjectGlossary.ID?
    @Published private(set) var meetingTermsText = ""
    @Published private var opening = ""
    @Published private(set) var agenda = ""
    @Published private(set) var meetingID = UUID()
    private let preferences: UserDefaults
    var onVocabularyChange: ((MeetingVocabulary) -> Void)?

    init(preferences: UserDefaults) {
        self.preferences = preferences
        projects = preferences.data(forKey: Self.key).flatMap {
            try? JSONDecoder().decode([ProjectGlossary].self, from: $0)
        } ?? []
    }

    var vocabulary: MeetingVocabulary {
        .init(projectID: selectedProject,
              projectTerms: projects.first { $0.id == selectedProject }?.terms ?? [],
              temporaryTerms: MeetingVocabulary.parseTemporaryTerms(meetingTermsText))
    }

    func save(_ candidate: ProjectGlossary) throws {
        let previous = projects.first { $0.id == candidate.id }
        guard previous != nil || projects.count < 40 else { throw MeetingGlossaryError.tooManyProjects }
        let updated = ProjectGlossary(customer: candidate.customer, project: candidate.project,
                                      terms: candidate.terms, version: (previous?.version ?? 0) + 1)
        let newProjects = (projects.filter { $0.id != updated.id } + [updated])
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        preferences.set(try JSONEncoder().encode(newProjects), forKey: Self.key)
        projects = newProjects
        if selectedProject == updated.id { onVocabularyChange?(vocabulary) }
    }

    func select(_ id: ProjectGlossary.ID?) {
        guard id != selectedProject, id == nil || projects.contains(where: { $0.id == id }) else { return }
        selectedProject = id
        onVocabularyChange?(vocabulary)
    }

    @discardableResult
    func updateMeetingTerms(_ text: String) -> Bool {
        let terms = MeetingVocabulary.parseTemporaryTerms(text)
        guard terms.count <= 6, text.utf8.count <= 720,
              terms.allSatisfy({ term in
                  term.utf8.count <= 120 &&
                      !term.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
              }) else { return false }
        if text != meetingTermsText {
            meetingTermsText = text
            onVocabularyChange?(vocabulary)
        }
        return true
    }

    @discardableResult
    func saveMeetingTermsToSelectedProject() throws -> Int {
        guard let selected = projects.first(where: { $0.id == selectedProject }) else { return 0 }
        let existing = Set(selected.terms.map { GlossaryMatch.normalized($0.term) })
        let added = MeetingVocabulary.parseTemporaryTerms(meetingTermsText).filter {
            !existing.contains(GlossaryMatch.normalized($0))
        }.map { ProjectGlossary.Term(term: $0) }
        guard !added.isEmpty else { return 0 }
        let updated = try ProjectGlossary.validated(
            customer: selected.customer,
            project: selected.project,
            terms: selected.terms + added
        )
        try save(updated)
        return added.count
    }

    func updateAgenda(_ text: String) {
        agenda = String(text.prefix(1000))
    }

    func observeOpening(_ text: String) {
        let excerpt = String(text.prefix(1600))
        if excerpt != opening { opening = excerpt }
    }

    func suggestion(windowTitle: String?) -> ProjectGlossary? {
        guard selectedProject == nil else { return nil }
        let title = windowTitle.flatMap { TeamsMeetingWindowResolver.isMeetingJoinTitle($0) ? nil : $0 } ?? ""
        let heading = GlossaryMatch.normalized(title + " " + agenda)
        let spoken = GlossaryMatch.normalized(opening)
        let mentionedCustomers = Set(projects.filter { GlossaryMatch.contains($0.customer, in: heading) }
            .map { $0.id.customer })
        let candidates = projects.compactMap { glossary -> (ProjectGlossary, Int)? in
            guard mentionedCustomers.count != 1 || mentionedCustomers.contains(glossary.id.customer) else {
                return nil
            }
            let matchesProject = GlossaryMatch.contains(glossary.project, in: heading)
            let matchesCustomer = GlossaryMatch.contains(glossary.customer, in: heading)
            let spokenMatches = glossary.terms.filter { $0.score(in: spoken) == 4 }.count
            guard matchesProject || spokenMatches >= 2 else { return nil }
            let score = (matchesProject ? 10 : 0) + (matchesCustomer ? 6 : 0) + min(spokenMatches, 5)
            return (glossary, score)
        }.sorted { $0.1 > $1.1 }
        guard let best = candidates.first, candidates.dropFirst().first?.1 != best.1 else { return nil }
        return best.0
    }

    func resetMeeting() {
        selectedProject = nil
        meetingTermsText = ""
        opening = ""
        agenda = ""
        meetingID = UUID()
        onVocabularyChange?(.init())
    }
}
