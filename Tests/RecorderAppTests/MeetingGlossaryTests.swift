import Foundation
import XCTest
@testable import RecorderApp

@MainActor
final class MeetingGlossaryTests: XCTestCase {
    func testImportsProfilesByCustomerAndProjectAndPersistsOnlyConfirmedImport() throws {
        let defaults = makeDefaults()
        let glossary = MeetingGlossary(preferences: defaults)
        let network = try ProjectGlossary.decode(networkProfileJSON)
        XCTAssertTrue(glossary.projects.isEmpty)
        try glossary.save(network)
        try glossary.save(ProjectGlossary.decode(voiceProfileJSON))
        let update = networkProfileJSON
            .replacingOccurrences(of: "ExampleCo", with: "exampleco")
            .replacingOccurrences(of: "WaveMap", with: "SurveyMap")
        try glossary.save(ProjectGlossary.decode(update))

        let reloaded = MeetingGlossary(preferences: defaults)
        XCTAssertEqual(reloaded.projects.count, 2)
        let revised = try XCTUnwrap(reloaded.projects.first { $0.id == network.id })
        XCTAssertEqual(revised.version, 2)
        XCTAssertTrue(revised.terms.contains { $0.term == "SurveyMap" })
        XCTAssertNil(reloaded.selectedProject)
    }

    func testSuggestionRequiresUniqueEvidenceAndNeverActivatesAProject() throws {
        let glossary = MeetingGlossary(preferences: makeDefaults())
        let network = try ProjectGlossary.decode(networkProfileJSON)
        let voice = try ProjectGlossary.decode(voiceProfileJSON)
        try glossary.save(network)
        try glossary.save(voice)

        XCTAssertNil(glossary.suggestion(windowTitle: "Meeting join | Microsoft Teams"))
        XCTAssertEqual(glossary.suggestion(windowTitle: "ExampleCo | Campus Wi-Fi | Microsoft Teams")?.id, network.id)
        glossary.observeOpening("今次傾 DIA")
        XCTAssertNil(glossary.suggestion(windowTitle: nil))
        glossary.observeOpening("今次傾 CallRouter 同 VoiceKit")
        XCTAssertEqual(glossary.suggestion(windowTitle: nil)?.id, voice.id)
        XCTAssertNil(glossary.suggestion(windowTitle: "ExampleCo weekly meeting"))
        XCTAssertNil(glossary.selectedProject)
        XCTAssertTrue(glossary.vocabulary.projectTerms.isEmpty)
    }

    func testRanksTermsPerTopicAndCustomerAndClearsMeetingOverrides() throws {
        let glossary = MeetingGlossary(preferences: makeDefaults())
        let network = try ProjectGlossary.decode(networkProfileJSON)
        let voice = try ProjectGlossary.decode(voiceProfileJSON)
        try glossary.save(network)
        try glossary.save(voice)
        glossary.select(network.id)
        glossary.updateMeetingTerms("Sample Contact、VX-123")

        XCTAssertEqual(glossary.vocabulary.relevantTerms(target: "防火牆同SNAT，加埋 CallRouter DIA", context: ""), [
            .init(term: "Sample Contact"), .init(term: "VX-123"),
            .init(term: "DIA", aliases: ["專線"]), .init(term: "GateGuard", aliases: ["Gate guard"]),
        ])
        XCTAssertEqual(glossary.vocabulary.relevantTerms(target: "用 WaveMap 做無線勘測", context: "").map(\.term),
                       ["Sample Contact", "VX-123", "WaveMap"])
        XCTAssertEqual(glossary.vocabulary.relevantTerms(target: "diagnostic", context: "").map(\.term),
                       ["Sample Contact", "VX-123"])
        glossary.select(voice.id)
        XCTAssertEqual(glossary.vocabulary.relevantTerms(target: "DIA 同 CallRouter", context: "").map(\.term),
                       ["Sample Contact", "VX-123", "CallRouter", "DIA"])
        let meetingID = glossary.meetingID
        glossary.resetMeeting()
        XCTAssertNotEqual(glossary.meetingID, meetingID)
        XCTAssertNil(glossary.selectedProject)
        XCTAssertTrue(glossary.vocabulary.relevantTerms(target: "DIA 同 CallRouter", context: "").isEmpty)
        XCTAssertEqual(glossary.projects.count, 2)
    }

    func testSavesTemporaryTermsOnlyAfterExplicitlyAddingThemToSelectedProject() throws {
        let defaults = makeDefaults()
        let glossary = MeetingGlossary(preferences: defaults)
        let network = try ProjectGlossary.decode(networkProfileJSON)
        let voice = try ProjectGlossary.decode(voiceProfileJSON)
        try glossary.save(network)
        try glossary.save(voice)
        glossary.select(network.id)
        glossary.updateMeetingTerms("Sample Contact, GateGuard")
        XCTAssertFalse(MeetingGlossary(preferences: defaults).projects.contains {
            $0.terms.contains { $0.term == "Sample Contact" }
        })

        try glossary.saveMeetingTermsToSelectedProject()
        glossary.resetMeeting()
        let projects = MeetingGlossary(preferences: defaults).projects
        let updated = try XCTUnwrap(projects.first { $0.id == network.id })
        XCTAssertEqual(updated.version, 2)
        XCTAssertEqual(updated.terms.filter { $0.term == "GateGuard" }.count, 1)
        XCTAssertTrue(updated.terms.contains { $0.term == "Sample Contact" })
        XCTAssertEqual(projects.first { $0.id == voice.id }, voice)
    }

    func testRejectsConflictingAliasesInAnImportedProject() throws {
        let input = #"{"customer":"ExampleCo","project":"Network","terms":[{"term":"Teams","aliases":["台音"]},{"term":"Timing","aliases":["台音"]}]}"#
        XCTAssertThrowsError(try ProjectGlossary.decode(input))
    }

    func testSelectedVocabularyReachesDifferentCaptionBatchesThroughReviewRequest() async throws {
        actor Capture {
            var batches: [CaptionRevisionBatch] = []
            func review(_ batch: CaptionRevisionBatch) -> [CaptionRevisionBatch.Edit] {
                batches.append(batch)
                return batch.targets.map { .init(id: $0.id, text: $0.text) }
            }
        }
        let capture = Capture()
        let revision = LiveTranscriptRevision { await capture.review($0) }
        let network = try ProjectGlossary.decode(networkProfileJSON)
        let voice = try ProjectGlossary.decode(voiceProfileJSON)
        revision.begin(enabled: true)
        revision.setVocabulary(.init(projectTerms: network.terms))
        await revision.finish("我：專線同防火牆")
        revision.resume()
        revision.setVocabulary(.init(projectTerms: voice.terms))
        await revision.finish("我：專線同防火牆\n我：CallRouter 同 VoiceKit")
        let requests = await capture.batches
        XCTAssertEqual(requests.map { $0.referenceTerms.map(\.term) },
                       [["DIA", "GateGuard"], ["CallRouter", "VoiceKit"]])
        XCTAssertEqual(requests.last?.targets.map(\.id), [1])
    }

    func testNewTopicUsesItsOwnMatchesAndFallsBackToContextOnlyWithoutAMatch() throws {
        let glossary = try ProjectGlossary.decode(networkProfileJSON)
        let vocabulary = MeetingVocabulary(projectTerms: glossary.terms)
        XCTAssertEqual(vocabulary.relevantTerms(target: "轉下一個話題，今次要做無線勘測",
                                                 context: "防火牆同專線").map(\.term), ["WaveMap"])
        XCTAssertEqual(vocabulary.relevantTerms(target: "知道，呢個要繼續跟進",
                                                 context: "防火牆同專線").map(\.term), ["DIA", "GateGuard"])
    }

    func testSwitchingConfirmedProjectExcludesPreviousRowsAndTheirSharedAliases() async throws {
        actor Capture {
            var batches: [CaptionRevisionBatch] = []
            func review(_ batch: CaptionRevisionBatch) -> [CaptionRevisionBatch.Edit] {
                batches.append(batch)
                return batch.targets.map { .init(id: $0.id, text: $0.text) }
            }
        }
        let capture = Capture()
        let revision = LiveTranscriptRevision { await capture.review($0) }
        let onlyNew = #"{"customer":"New Client","project":"Hotline","terms":[{"term":"客戶服務專線","aliases":["專線"]}]}"#
        let glossary = MeetingGlossary(preferences: makeDefaults())
        glossary.onVocabularyChange = { revision.setVocabulary($0) }
        let old = try ProjectGlossary.decode(networkProfileJSON)
        let new = try ProjectGlossary.decode(onlyNew)
        try glossary.save(old)
        try glossary.save(new)

        glossary.select(old.id)
        revision.begin(enabled: true)
        revision.offer("我：舊項目專線")
        glossary.select(new.id)
        await revision.finish("我：舊項目專線\n我：新項目嘅第一句")
        let requests = await capture.batches
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.targets.map(\.id), [1])
        XCTAssertEqual(requests.first?.preceding, [])
        XCTAssertEqual(requests.first?.referenceTerms, [])
    }

    func testScopeChangeDiscardsAnInFlightReplyAndOnlyReviewsNewRows() async throws {
        actor Capture {
            var batches: [CaptionRevisionBatch] = []
            var pending: CheckedContinuation<Void, Never>?
            func review(_ batch: CaptionRevisionBatch, started: XCTestExpectation) async -> [CaptionRevisionBatch.Edit] {
                batches.append(batch)
                let first = batches.count == 1
                if first {
                    await withCheckedContinuation {
                        pending = $0
                        started.fulfill()
                    }
                }
                return batch.targets.map { .init(id: $0.id, text: first ? "舊校訂" : $0.text) }
            }
            func release() { pending?.resume(); pending = nil }
        }
        let capture = Capture()
        let started = expectation(description: "first glossary request starts")
        let revision = LiveTranscriptRevision(interval: .milliseconds(10)) { await capture.review($0, started: started) }
        revision.begin(enabled: true)
        revision.setVocabulary(.init(projectTerms: try ProjectGlossary.decode(networkProfileJSON).terms))
        revision.offer("我：專線")
        await fulfillment(of: [started], timeout: 2)

        revision.setVocabulary(.init(projectTerms: try ProjectGlossary.decode(voiceProfileJSON).terms))
        await capture.release()
        await revision.finish("我：專線\n我：CallRouter")
        let requests = await capture.batches
        XCTAssertEqual(requests.map { $0.targets.map(\.id) }, [[0], [1]])
        XCTAssertEqual(requests.last?.referenceTerms.map(\.term), ["CallRouter"])
        XCTAssertEqual(revision.reviewedText, "我：專線\n我：CallRouter")
    }

    private func makeDefaults() -> UserDefaults {
        let name = "MeetingGlossaryTests." + UUID().uuidString
        addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        return UserDefaults(suiteName: name)!
    }

    private let networkProfileJSON = #"""
    {"customer":"ExampleCo","project":"Campus Wi-Fi","terms":[
        {"term":"GateGuard","aliases":["Gate guard"],"keywords":["防火牆","SNAT"]},
        {"term":"DIA","aliases":["專線"]},
        {"term":"WaveMap","keywords":["無線勘測"]}
    ]}
    """#

    private let voiceProfileJSON = #"""
    {"customer":"ExampleLabs","project":"Voice Pilot","terms":[
        {"term":"CallRouter"},{"term":"DIA","aliases":["對話意圖分析"]},{"term":"VoiceKit"}
    ]}
    """#
}
