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

    func testCompletionRequiresAcceptedSpeechInEveryGap() {
        let gaps = [CaptionSessionClock.Gap(mic: 0, remote: 0, end: 48_000),
                    CaptionSessionClock.Gap(mic: 96_000, remote: 120_000, end: 144_000)]
        let first = CaptionTimeline.Cue(seconds: 0.2, speaker: "我", text: "one")
        let second = CaptionTimeline.Cue(seconds: 2.5, speaker: "對方", text: "two")
        var partial = CaptionTimeline()
        XCTAssertFalse(partial.merge([first], rows: [], partials: [], protected: [], gaps: gaps))
        XCTAssertEqual(partial.cues, [first])
        var complete = CaptionTimeline()
        XCTAssertTrue(complete.merge([first, second], rows: [], partials: [], protected: [], gaps: gaps))
        XCTAssertEqual(complete.cues, [first, second])
    }

    func testProtectedOrUnresolvedPartialPreventsCompletionEvenWithOtherSpeech() {
        let gap = CaptionSessionClock.Gap(mic: 0, remote: 0, end: 96_000)
        let row = CaptionUtterance(id: "generation/1600:1", text: "User edit", speaker: "對方")
        let existing = CaptionTimeline.Cue(seconds: 0.1, speaker: row.speaker, text: row.text)
        let same = CaptionTimeline.Cue(seconds: 0.1, speaker: "對方", text: "ASR")
        let extra = CaptionTimeline.Cue(seconds: 1.2, speaker: "我", text: "more")
        var protected = CaptionTimeline(cues: [existing])
        XCTAssertFalse(protected.merge([same, extra], rows: [row], partials: [row.id], protected: [0], gaps: [gap]))
        XCTAssertEqual(protected.cues, [existing, extra])
        var missing = CaptionTimeline(cues: [existing])
        XCTAssertFalse(missing.merge([extra], rows: [row], partials: [row.id], protected: [], gaps: [gap]))
        var edited = CaptionTimeline(cues: [.init(seconds: 0.1, speaker: row.speaker, text: "Reviewed")])
        XCTAssertFalse(edited.merge([same, extra], rows: [row], partials: [row.id], protected: [], gaps: [gap]))
        XCTAssertEqual(edited.cues.first?.text, "Reviewed")
        var unprotected = CaptionTimeline(cues: [existing])
        XCTAssertTrue(unprotected.merge([same], rows: [row], partials: [row.id], protected: [], gaps: [gap]))
    }
}
