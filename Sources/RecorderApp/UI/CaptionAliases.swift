import Foundation
import SwiftUI

/// A bounded, literal, single-pass replacement list. It is local, has no model
/// training step and never adds a rule just because the AI offered an edit.
struct CaptionAliases {
    private var corrections: [String: String] = [:]
    private var matcher: NSRegularExpression?
    var valid = true
    var isEmpty: Bool { corrections.isEmpty }

    init(_ source: String) {
        var alternatives = [String]()
        for line in source.split(whereSeparator: \.isNewline) {
            let fields = line.components(separatedBy: "=").map { $0.trimmingCharacters(in: .whitespaces) }
            guard fields.count == 2, corrections.count < 200,
                  fields.allSatisfy({ !$0.isEmpty && $0.count <= 64 && !$0.contains(where: { $0.isNewline }) }),
                  corrections[fields[0].lowercased()] == nil else { valid = false; continue }
            let from = fields[0]
            corrections[from.lowercased()] = fields[1]
            alternatives.append(from)
        }
        guard !alternatives.isEmpty else { return }
        let pattern = alternatives.sorted { $0.count > $1.count }.map { term -> String in
            let left = term.first?.isASCII == true ? "(?<![a-zA-Z0-9])" : ""
            let right = term.last?.isASCII == true ? "(?![a-zA-Z0-9])" : ""
            return left + NSRegularExpression.escapedPattern(for: term) + right
        }.joined(separator: "|")
        matcher = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive)
        if matcher == nil { valid = false }
    }

    func applying(to text: String) -> String {
        guard let matcher else { return text }
        let range = NSRange(text.startIndex..., in: text)
        let output = NSMutableString(string: text)
        for match in matcher.matches(in: text, range: range).reversed() {
            let key = (text as NSString).substring(with: match.range).lowercased()
            if let replacement = corrections[key] { output.replaceCharacters(in: match.range, with: replacement) }
        }
        return output as String
    }

    func applying(to row: CaptionUtterance) -> CaptionUtterance {
        CaptionUtterance(id: row.id, text: applying(to: row.text), speaker: row.speaker, speakerId: row.speakerId)
    }

    static func learnedRule(original: String, replacement: String) -> String? {
        let changes = CaptionReviewPart.diff(original: original, corrected: replacement).filter(\.isChange)
        guard let first = changes.first else { return nil }
        let from = first.original.trimmingCharacters(in: .whitespaces)
        let to = first.text.trimmingCharacters(in: .whitespaces)
        let old = changes.count == 1 ? from : original.trimmingCharacters(in: .whitespaces)
        let new = changes.count == 1 ? to : replacement.trimmingCharacters(in: .whitespaces)
        guard old != new, old.count >= 2, [old, new].allSatisfy({
            !$0.isEmpty && $0.count <= 32 && $0.split(whereSeparator: \.isWhitespace).count <= 3 &&
                $0.allSatisfy { $0.isLetter || $0.isNumber || " -_.".contains($0) }
        }) else { return nil }
        return old + " = " + new
    }
}

struct CaptionAliasSettings: View {
    @ObservedObject var captions: MeetingCaptions
    @State private var draft = ""
    @State private var editing = false
    @State private var learning = false

    var body: some View {
        Button("Local vocabulary…") {
            draft = captions.aliasText
            learning = captions.learnCorrections
            editing = true
        }
        .sheet(isPresented: $editing) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Local vocabulary").font(.title2.bold())
                Text("One correction per line, for example “forty gate = FortiGate”. Matches apply to new captions. The original transcript stays unchanged.")
                    .foregroundStyle(.secondary)
                TextEditor(text: $draft)
                    .font(.system(.body, design: .monospaced))
                    .autocorrectionDisabled()
                    .border(.quaternary)
                    .frame(minHeight: 190)
                let valid = CaptionAliases(draft).valid
                if !valid {
                    Text("Use up to 200 unique pairs, with 1–64 characters on each side of =.").foregroundStyle(.orange)
                }
                Toggle("Learn short corrections I edit myself on this Mac", isOn: $learning)
                Text("Saved locally for future meetings. Remove any entries above and save to forget them.")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Spacer()
                    Button("Cancel") { editing = false }.keyboardShortcut(.cancelAction)
                    Button("Save") { captions.aliasText = draft; captions.learnCorrections = learning; editing = false }
                        .disabled(!valid)
                        .keyboardShortcut(.defaultAction)
                }
            }.padding(22).frame(width: 490)
        }
    }
}
