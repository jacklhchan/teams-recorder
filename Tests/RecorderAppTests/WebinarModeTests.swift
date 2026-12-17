import XCTest
@testable import RecorderApp

@MainActor
final class WebinarModeTests: XCTestCase {
    func testOneShotDeadlineNeverStartsEarlyLateOrOverAnotherRecording() {
        let start = Date(timeIntervalSince1970: 1000)
        let deadline = WebinarDeadline(start: start)
        XCTAssertEqual(deadline.evaluate(at: start.addingTimeInterval(-1), busy: false), .wait)
        XCTAssertEqual(deadline.evaluate(at: start, busy: false), .start)
        XCTAssertEqual(deadline.evaluate(at: start, busy: true), .busy)
        XCTAssertEqual(deadline.evaluate(at: start.addingTimeInterval(61), busy: false), .expired)
    }

    func testWebinarMandarinIncludesRetriesAndDoesNotPersist() throws {
        let suite = "webinar-" + UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        prefs.set(true, forKey: "liveTranscriptMixedLanguage")
        let captions = MeetingCaptions(preferences: prefs)
        let fixture = URL(fileURLWithPath: "/fixture")
        captions.configureSessionLanguage(webinar: true)
        XCTAssertEqual(captions.activeLanguage, .mandarin)
        XCTAssertEqual(captions.liveLanguageCode, "zh")
        XCTAssertTrue(captions.workerArguments(script: fixture, model: fixture).contains("zh"))
        XCTAssertTrue(prefs.bool(forKey: "liveTranscriptMixedLanguage"))
        XCTAssertEqual(captions.selectedLanguage, .cantonese)
        captions.configureSessionLanguage(webinar: false)
        XCTAssertEqual(captions.liveLanguageCode, "auto")
        XCTAssertEqual(captions.activeLanguage, .cantonese)
    }

    func testWebinarShowsActualDestinationsAndPausedUploads() {
        XCTAssertEqual(WebinarRoute(codex: true, dot: false, privacy: false).title, "Astra only")
        XCTAssertEqual(WebinarRoute(codex: true, dot: true, privacy: false).title, "Astra → Dot")
        XCTAssertEqual(WebinarRoute(codex: false, dot: false, privacy: false).title, "Local recording")
        XCTAssertTrue(WebinarRoute(codex: true, dot: true, privacy: true).title.contains("paused"))
    }

    func testWebinarDoesNotInheritTeamsOrManualAdmission() {
        XCTAssertEqual(RecordingOwnership.webinar.source, .webinar)
        XCTAssertEqual(RecordingOwnership.manual.source, .manual)
        XCTAssertEqual(RecordingOwnership.teamsAutomatic.source, .teamsAutomatic)
    }
}
