import Foundation

enum MeetingLanguage: String, CaseIterable, Sendable {
    case cantonese = "yue"
    case english = "en"
    case mandarin = "zh"

    var displayName: String {
        switch self {
        case .cantonese: "Cantonese"
        case .english: "English"
        case .mandarin: "Mandarin"
        }
    }
}

enum PostCallEngine: String, Sendable, CaseIterable {
    case provider = "Saved AI provider"
    case codex = "Codex · GPT-6.3 Astra High"
}

struct TranscriptionRequestOptions: Equatable, Sendable {
    let language: MeetingLanguage
    let prompt: String
    let engine: PostCallEngine

    init(language: MeetingLanguage = .cantonese, prompt: String = "", engine: PostCallEngine = .provider) {
        self.engine = engine
        self.language = language
        self.prompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
