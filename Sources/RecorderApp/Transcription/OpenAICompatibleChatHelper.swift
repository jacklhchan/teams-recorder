import Foundation

enum OpenAICompatibleChatHelper {
    static func makeChatCompletionsRequest(
        snapshot: OpenAICompatibleProviderSnapshot,
        timeout: TimeInterval,
        body: Data? = nil
    ) -> URLRequest {
        var request = URLRequest(url: snapshot.profile.baseURL.appendingPathComponent("chat/completions"))
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        ProviderRequestAuthentication.apply(snapshot: snapshot, to: &request)
        return request
    }

    /// Extracts raw JSON payload bytes, tolerating a single outer markdown code fence.
    static func unwrappedJSONData(from content: String) -> Data {
        let text = content.trimmingCharacters(in: .whitespacesAndNewlines)
        let lines = text.components(separatedBy: .newlines)
        if lines.count >= 3,
           let opening = lines.first?.lowercased(),
           ["```json", "```"].contains(opening),
           lines.last == "```" {
            return Data(lines.dropFirst().dropLast().joined(separator: "\n").utf8)
        }
        return Data(text.utf8)
    }
}
