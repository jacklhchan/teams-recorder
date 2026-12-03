import Foundation

/// Only the on-screen rendering folds repeated text. Draft files retain the recognizer's output.
enum LiveCaptionPresentation {
    private static let repeatedCantonese = try! NSRegularExpression(
        pattern: #"((?:\p{Han}[\p{Zs}，。！？、,!?]*){1,20}?)\1{5,}"#
    )

    static func display(_ text: String) -> String {
        repeatedCantonese.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text),
                                                   withTemplate: "$1〔重複已摺疊〕")
    }
}

/// Render the latest hypothesis immediately, catching up in at most four display frames.
struct CaptionPreview {
    private(set) var visible = ""
    private var remaining: Substring = ""
    private var step = 1
    var isComplete: Bool { remaining.isEmpty }

    mutating func update(_ target: String) {
        visible = String(target.prefix(visible.commonPrefix(with: target).count))
        remaining = target.dropFirst(visible.count)
        step = max(1, (remaining.count + 3) / 4)
        advance()
    }

    mutating func advance() {
        visible.append(contentsOf: remaining.prefix(step))
        remaining = remaining.dropFirst(step)
    }
}
