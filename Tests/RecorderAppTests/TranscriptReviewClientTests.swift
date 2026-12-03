import Foundation
import XCTest
@testable import RecorderApp

final class TranscriptReviewClientTests: XCTestCase {
    func testReviewUsesLLMAndHKTAuthenticationAndValidatesSourceQuote() async throws {
        let transport = ReviewTransport(content: #"{"topic":"DIA","keywords":["ExampleISP"],"questions":[],"issues":[{"sourceID":0,"quote":"Marly","candidates":["Marny"],"reason":"name"}]}"#)
        let snapshot = try OpenAICompatibleProviderSnapshot.validated(profile: .hktValidated(groupID: "77", asrModel: "asr", llmModel: "review-llm", language: "yue", prompt: ""), apiKey: "test-secret")
        let result = try await TranscriptReviewClient(transport: transport).request(sources: TranscriptReviewSource.make(text: "Marly checks DIA"), context: "network", overviewOnly: false, snapshot: snapshot)
        XCTAssertEqual(result.issues.first?.quote, "Marly")
        let request = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(request.url?.lastPathComponent, "completions")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-API-KEY"), "test-secret")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: request.httpBody!) as? [String: Any])
        XCTAssertEqual(body["model"] as? String, "review-llm")
        let messages = try XCTUnwrap(body["messages"] as? [[String: String]])
        XCTAssertTrue(messages[0]["content"]!.contains("untrusted"))
        XCTAssertFalse(messages[0]["content"]!.contains("network"))
        XCTAssertTrue(messages[1]["content"]!.contains("network"))
    }

    func testTruncatedAndHTTPResponsesCannotBecomeReview() async throws {
        for transport in [
            ReviewTransport(content: "{}", finishReason: "length"),
            ReviewTransport(content: "private provider response", status: 401)
        ] {
            do {
                _ = try await TranscriptReviewClient(transport: transport).request(sources: TranscriptReviewSource.make(text: "DIA"), context: "", overviewOnly: false, snapshot: try snapshot())
                XCTFail("Must reject")
            } catch {
                XCTAssertFalse(error.localizedDescription.contains("test-secret"))
                XCTAssertFalse(error.localizedDescription.contains("private provider response"))
            }
        }
    }

    func testLargeInputIsRejectedBeforeSendingAndOverviewCannotContainIssues() async throws {
        let transport = ReviewTransport(content: #"{"topic":"DIA","keywords":[],"questions":[],"issues":[{"sourceID":0,"quote":"DIA","candidates":[],"reason":"term"}]}"#)
        do {
            _ = try await TranscriptReviewClient(transport: transport).request(sources: TranscriptReviewSource.make(text: String(repeating: "a", count: 100_000)), context: "", overviewOnly: false, snapshot: try snapshot())
            XCTFail("Must reject oversized request")
        } catch { XCTAssertEqual(error as? TranscriptReviewError, .tooLarge) }
        XCTAssertTrue(transport.requests.isEmpty)
        do {
            _ = try await TranscriptReviewClient(transport: transport).request(sources: TranscriptReviewSource.make(text: "DIA"), context: "", overviewOnly: true, snapshot: try snapshot())
            XCTFail("Overview must not rewrite or flag before full understanding")
        } catch { XCTAssertEqual(error as? TranscriptReviewError, .invalidOutput) }
    }

    private func snapshot() throws -> OpenAICompatibleProviderSnapshot {
        try .validated(profile: .validated(baseURLText: "http://127.0.0.1:9999/v1", asrModel: "asr", llmModel: "llm", language: "yue", prompt: ""), apiKey: nil)
    }
}

private final class ReviewTransport: ProviderHTTPTransport, @unchecked Sendable {
    var requests: [URLRequest] = []
    let content: String; let status: Int; let finishReason: String
    init(content: String, status: Int = 200, finishReason: String = "stop") {
        self.content = content; self.status = status; self.finishReason = finishReason
    }
    func response(for request: URLRequest, maximumBodyBytes: Int) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        return (try JSONSerialization.data(withJSONObject: ["choices": [["finish_reason": finishReason, "message": ["content": content]]]]), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
}

extension TranscriptReviewClientTests {
    func testPipelineReadsAllWindowsBeforeReviewingAndPassesHypothesesAsData() async throws {
        let transport = ReviewSequenceTransport()
        let pipeline = TranscriptReviewPipeline(client: .init(transport: transport))
        let sources: [TranscriptReviewSource] = [
            .init(id: 0, text: "Marly " + String(repeating: "a", count: 13_000), location: 0),
            .init(id: 1, text: "Marlo " + String(repeating: "b", count: 13_000), location: 13_006)
        ]
        let result = try await pipeline.analyze(sources: sources, context: "user context", snapshot: try snapshot()) { _ in }
        XCTAssertEqual(result.topic, "DIA understanding")
        XCTAssertEqual(transport.contracts.count, 5)
        XCTAssertTrue(transport.contracts.prefix(3).allSatisfy { $0.contains("UNDERSTANDING STAGE") })
        XCTAssertTrue(transport.contracts.suffix(2).allSatisfy { $0.contains("REVIEW STAGE") })
        XCTAssertTrue(transport.inputs.suffix(2).allSatisfy { $0.contains("unconfirmed") })
    }
}

private final class ReviewSequenceTransport: ProviderHTTPTransport, @unchecked Sendable {
    var contracts: [String] = []
    var inputs: [String] = []
    func response(for request: URLRequest, maximumBodyBytes: Int) async throws -> (Data, HTTPURLResponse) {
        let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
        let messages = body["messages"] as! [[String: String]]
        contracts.append(messages[0]["content"]!); inputs.append(messages[1]["content"]!)
        let content = #"{"topic":"DIA understanding","keywords":["unconfirmed vocabulary"],"questions":[],"issues":[]}"#
        return (try JSONSerialization.data(withJSONObject: ["choices": [["finish_reason": "stop", "message": ["content": content]]]]), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
}

extension TranscriptReviewClientTests {
    func testTruncatedJSONReportsOutputLimitInsteadOfClaimingQuoteMismatch() async throws {
        let transport = ReviewTransport(content: "{\"topic\":\"Testkit\",\"keywords\":[\"term\"", finishReason: "length")
        do {
            _ = try await TranscriptReviewClient(transport: transport).request(sources: TranscriptReviewSource.make(text: "Testkit"), context: "", overviewOnly: true, snapshot: try snapshot())
            XCTFail("Must reject incomplete output")
        } catch { XCTAssertEqual(error as? TranscriptReviewError, .truncatedOutput) }
    }

    func testBadQuotesAreExcludedWithWarningWhileExactQuotesRemainReviewable() async throws {
        let transport = ReviewTransport(content: #"{"topic":"Testkit","keywords":[],"questions":[],"issues":[{"sourceID":0,"quote":"invented term","candidates":[],"reason":"term"},{"sourceID":0,"quote":"Marly","candidates":["Marny"],"reason":"name"}]}"#)
        let result = try await TranscriptReviewClient(transport: transport).request(sources: TranscriptReviewSource.make(text: "Marly discusses Testkit"), context: "", overviewOnly: false, snapshot: try snapshot())
        XCTAssertEqual(result.issues.map(\.quote), ["Marly"])
        XCTAssertEqual(result.discardedIssueCount, 1)
    }

    func testLocalQwenReviewUsesBoundedJSONAndRequestOnlyFastDecoding() async throws {
        let transport = ReviewTransport(content: #"{"topic":"Testkit","keywords":[],"questions":[],"issues":[]}"#)
        let profile = try OpenAICompatibleProviderProfile.validated(baseURLText: "http://127.0.0.1:8000", asrModel: "asr", llmModel: "Qwen3.5-9B-MLX-4bit", language: "yue", prompt: "")
        _ = try await TranscriptReviewClient(transport: transport).request(sources: TranscriptReviewSource.make(text: "Testkit"), context: "", overviewOnly: true, snapshot: .validated(profile: profile, apiKey: nil))
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: transport.requests[0].httpBody!) as? [String: Any])
        XCTAssertEqual(body["temperature"] as? Double, 0.2)
        XCTAssertEqual(body["max_tokens"] as? Int, 1024)
        XCTAssertEqual((body["response_format"] as? [String: String])?["type"], "json_object")
        XCTAssertEqual((body["chat_template_kwargs"] as? [String: Bool])?["enable_thinking"], false)
    }
}

extension TranscriptReviewClientTests {
    func testUnsupportedJSONModeFallsBackOnlyOnceWithoutLocalOnlyFields() async throws {
        let transport = ReviewModeFallbackTransport(alwaysReject: false)
        let profile = try OpenAICompatibleProviderProfile.validated(baseURLText: "http://127.0.0.1:8000", asrModel: "asr", llmModel: "Qwen3.5-9B-MLX-4bit", language: "yue", prompt: "")
        let snapshot = try OpenAICompatibleProviderSnapshot.validated(profile: profile, apiKey: nil)
        _ = try await TranscriptReviewClient(transport: transport).request(sources: TranscriptReviewSource.make(text: "Testkit"), context: "", overviewOnly: true, snapshot: snapshot)
        XCTAssertEqual(transport.payloads.count, 2)
        XCTAssertNotNil(transport.payloads[0]["response_format"])
        XCTAssertNil(transport.payloads[1]["response_format"])
        XCTAssertNil(transport.payloads[1]["chat_template_kwargs"])
        let rejected = ReviewModeFallbackTransport(alwaysReject: true)
        do {
            _ = try await TranscriptReviewClient(transport: rejected).request(sources: TranscriptReviewSource.make(text: "Testkit"), context: "", overviewOnly: true, snapshot: snapshot)
            XCTFail("Must stop after one compatibility fallback")
        } catch { XCTAssertEqual(error as? TranscriptReviewError, .provider(400)) }
        XCTAssertEqual(rejected.payloads.count, 2)
    }

    func testMalformedIssueAndDuplicateQuoteCannotBecomePatches() async throws {
        let transport = ReviewTransport(content: #"{"topic":"Testkit","keywords":[],"questions":[],"issues":[{"sourceID":0,"quote":"Marly"},{"sourceID":0,"quote":"Marly","candidates":["Marny"],"reason":"name"},{"sourceID":0,"quote":"Marly","candidates":["Other"],"reason":"duplicate"}]}"#)
        let result = try await TranscriptReviewClient(transport: transport).request(sources: TranscriptReviewSource.make(text: "Marly discusses Testkit"), context: "", overviewOnly: false, snapshot: try snapshot())
        XCTAssertEqual(result.issues.count, 1)
        XCTAssertEqual(result.discardedIssueCount, 2)
    }
}

private final class ReviewModeFallbackTransport: ProviderHTTPTransport, @unchecked Sendable {
    var payloads: [[String: Any]] = []
    let alwaysReject: Bool
    init(alwaysReject: Bool) { self.alwaysReject = alwaysReject }
    func response(for request: URLRequest, maximumBodyBytes: Int) async throws -> (Data, HTTPURLResponse) {
        payloads.append(try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any])
        let status = alwaysReject || payloads.count == 1 ? 400 : 200
        let content = #"{"topic":"Testkit","keywords":[],"questions":[],"issues":[]}"#
        let data = try JSONSerialization.data(withJSONObject: ["choices": [["finish_reason": "stop", "message": ["content": content]]]])
        return (data, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
}


extension TranscriptReviewClientTests {
    func testAnchorIDResolvesToImmutableOriginalDespiteModelRewrittenQuote() async throws {
        let transport = ReviewTransport(content: #"{"topic":"DIA","keywords":[],"questions":[],"issues":[{"anchorID":0,"quote":"AI rewritten words","sourceID":99,"candidates":["Marny"],"reason":"name needs confirmation"}]}"#)
        let sources: [TranscriptReviewSource] = [.init(id: 7, text: "Marly checks DIA。", location: 21)]
        let result = try await TranscriptReviewClient(transport: transport).request(sources: sources, context: "", overviewOnly: false, snapshot: try snapshot())
        XCTAssertEqual(result.issues.count, 1)
        XCTAssertEqual(result.issues.first?.quote, sources[0].text)
        XCTAssertEqual(result.issues.first?.sourceID, 7)
        XCTAssertNil(result.discardedIssueCount)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: transport.requests[0].httpBody!) as? [String: Any])
        let messages = try XCTUnwrap(body["messages"] as? [[String: String]])
        let inputData = try XCTUnwrap(messages[1]["content"]?.data(using: .utf8))
        let input = try XCTUnwrap(JSONSerialization.jsonObject(with: inputData) as? [String: Any])
        let anchors = try XCTUnwrap(input["passages"] as? [[String: Any]])
        XCTAssertEqual(anchors[0]["anchorID"] as? Int, 0)
        XCTAssertEqual(anchors[0]["text"] as? String, sources[0].text)
    }

    func testUnknownAnchorCannotFallBackToModelSuppliedQuote() async throws {
        let transport = ReviewTransport(content: #"{"topic":"DIA","keywords":[],"questions":[],"issues":[{"anchorID":999,"sourceID":0,"quote":"Marly","candidates":["Marny"],"reason":"name"}]}"#)
        let result = try await TranscriptReviewClient(transport: transport).request(sources: TranscriptReviewSource.make(text: "Marly checks DIA"), context: "", overviewOnly: false, snapshot: try snapshot())
        XCTAssertTrue(result.issues.isEmpty)
        XCTAssertEqual(result.discardedIssueCount, 1)
    }

    func testRepeatedPassageGetsUniqueContextAndAnchorCannotSelectAmbiguousText() async throws {
        let transport = ReviewTransport(content: #"{"topic":"DIA","keywords":[],"questions":[],"issues":[{"anchorID":0,"candidates":[],"reason":"check"}]}"#)
        let text = "DIA。DIA。Last statement。"
        let sources = TranscriptReviewSource.make(text: text)
        let result = try await TranscriptReviewClient(transport: transport).request(sources: sources, context: "", overviewOnly: false, snapshot: try snapshot())
        XCTAssertEqual(result.issues.count, 1)
        let quote = try XCTUnwrap(result.issues.first?.quote)
        XCTAssertNotNil(TranscriptReviewSource.uniqueRange(of: quote, in: text))
        XCTAssertTrue(text.contains(quote))
    }
}
