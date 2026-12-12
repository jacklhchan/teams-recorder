import AVFoundation
import XCTest
@testable import RecorderApp

@MainActor
final class CaptionContinuityTests: XCTestCase {
    func testMixedUsesLocalAutoWithoutChangingProviderLanguage() throws {
        let suite = "test-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("en", forKey: "liveTranscriptLanguage")
        defaults.set(true, forKey: "liveTranscriptMixedLanguage")
        let captions = MeetingCaptions(preferences: defaults)
        let path = URL(fileURLWithPath: "/fixture")
        XCTAssertTrue(captions.workerArguments(script: path, model: path).contains("auto"))
        XCTAssertEqual(captions.selectedLanguage, .english)
        captions.changeLanguage(.mandarin)
        XCTAssertFalse(defaults.bool(forKey: "liveTranscriptMixedLanguage"))
    }

    func testDictionaryAppliesWholeTermsWithoutChangingRawSpeechOrSpeaker() throws {
        let suite = "test-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("forty gate = FortiGate\nAP = access point", forKey: "liveCaptionAliases")
        let captions = MeetingCaptions(preferences: defaults)
        let json = #"{"delta":true,"keepCommitted":0,"appendedCommitted":[{"id":"16000:1","speaker":"AP","text":"forty gate 同 AP，APPS"}]}"#
        try captions.applyEventJSONForTesting(Data(json.utf8), id: UUID())
        XCTAssertEqual(captions.turns.confirmedText, "AP：FortiGate 同 access point，APPS")
        XCTAssertEqual(captions.text, "AP：forty gate 同 AP，APPS")
    }

    func testRetryRetainsAbsoluteOffsetsAndIntentionalPauseIsExcluded() {
        let first = UUID(), next = UUID()
        var clock = CaptionSessionClock()
        clock.start(first)
        clock.advance(12 * 48_000)
        clock.acknowledge(160_000, channel: nil)
        clock.acknowledge(152_000, channel: 1)
        clock.interrupted()
        clock.advance(48_000)
        clock.start(next)
        XCTAssertEqual(clock.time(of: first.uuidString + "/32000:1"), 2)
        XCTAssertEqual(clock.time(of: next.uuidString + "/24000:0"), 14.5)
        XCTAssertEqual(clock.gaps.first?.mic, 2 * 48_000)
        XCTAssertEqual(clock.gaps.first?.remote, 456_000)
        XCTAssertEqual(clock.gaps.first?.end, 13 * 48_000)
        clock.excludeManualPause()
        XCTAssertTrue(clock.userStopped)
    }

    func testAliasReplacementIsNonRecursiveAndBounded() {
        let table = CaptionAliases("AB = CD\nCD = EF\nfoo = short\nfoo bar = long")
        XCTAssertEqual(table.applying(to: "AB, foo bar, CAB, CD"), "CD, long, CAB, EF")
        XCTAssertFalse(CaptionAliases("name = value\nNAME = another").valid)
        XCTAssertNil(CaptionAliases.learnedRule(original: "a", replacement: "b"))
        XCTAssertNil(CaptionAliases.learnedRule(original: "my phone number is", replacement: "my friend is calling"))
    }
}
