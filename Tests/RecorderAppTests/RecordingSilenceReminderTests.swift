import XCTest
@testable import RecorderApp

final class RecordingSilenceReminderTests: XCTestCase {
    func testNeedsFreshUninterruptedPCMFromBothSourcesAndBothStereoChannels() throws {
        var evidence = RecordingSilenceEvidence()
        func feed(_ source: AudioSourceKind, _ now: Double, _ left: Float = 0, _ right: Float = 0) throws {
            let block = try AudioFrameBlock.stereo(source: source, startFrame: 0, left: [left], right: [right])
            evidence.observe(block, at: now)
        }
        try feed(.system, 0)
        XCTAssertNil(evidence.quietSince(at: 0))
        try feed(.microphone, 1)
        XCTAssertEqual(evidence.quietSince(at: 1), 1)
        try feed(.system, 1.1, 0, 0.3)
        try feed(.system, 1.2)
        XCTAssertEqual(evidence.quietSince(at: 1.2), 1.2)
        try feed(.microphone, 1.3, .nan)
        XCTAssertNil(evidence.quietSince(at: 1.3))
        try feed(.microphone, 1.4)
        XCTAssertNil(evidence.quietSince(at: 20))
        try feed(.microphone, 20)
        try feed(.system, 20.1)
        XCTAssertEqual(evidence.quietSince(at: 20.1), 20.1)
        evidence.observe(try .stereo(source: .system, startFrame: 0, left: [], right: []), at: 21)
        XCTAssertNil(evidence.quietSince(at: 21))
    }

    func testContinueSuppressesSameSilenceAndAStaleActionCannotCancelNewEpisode() throws {
        var monitor = RecordingSilenceMonitor()
        let first = RecordingSilenceEpisode(epoch: 1, quietSince: 0)
        let later = RecordingSilenceEpisode(epoch: 1, quietSince: 900)
        XCTAssertEqual(monitor.update(first, now: 299, threshold: 300, autoStop: false), .idle)
        XCTAssertEqual(monitor.update(first, now: 300, threshold: 300, autoStop: false), .remind(first, secondsLeft: nil))
        XCTAssertEqual(monitor.update(first, now: 500, threshold: 300, autoStop: false), .remind(first, secondsLeft: nil))
        monitor.keepRecording(first)
        XCTAssertEqual(monitor.update(first, now: 800, threshold: 300, autoStop: false), .idle)
        XCTAssertEqual(monitor.update(later, now: 1200, threshold: 300, autoStop: false), .remind(later, secondsLeft: nil))
        monitor.keepRecording(first)
        XCTAssertEqual(monitor.update(later, now: 1201, threshold: 300, autoStop: false), .remind(later, secondsLeft: nil))
    }

    func testCountdownStartsWhenActuallyPresentedAndResetsOnLostSignalOrNewRecording() {
        var monitor = RecordingSilenceMonitor()
        let first = RecordingSilenceEpisode(epoch: 1, quietSince: 0)
        let next = RecordingSilenceEpisode(epoch: 2, quietSince: 420)
        XCTAssertEqual(monitor.update(first, now: 399, threshold: 300, autoStop: true), .remind(first, secondsLeft: 60))
        XCTAssertEqual(monitor.update(first, now: 450, threshold: 300, autoStop: true), .remind(first, secondsLeft: 60))
        for t in 450...509 { monitor.observePresentation(first, visible: true, at: Double(t)) }
        XCTAssertEqual(monitor.update(first, now: 509.1, threshold: 300, autoStop: true), .remind(first, secondsLeft: 1))
        XCTAssertEqual(monitor.update(nil, now: 510, threshold: 300, autoStop: true), .idle)
        XCTAssertEqual(monitor.update(next, now: 720, threshold: 300, autoStop: true), .remind(next, secondsLeft: 60))
        for t in 720...780 { monitor.observePresentation(next, visible: true, at: Double(t)) }
        XCTAssertEqual(monitor.update(next, now: 780, threshold: 300, autoStop: true), .stop(next))
        XCTAssertEqual(monitor.update(next, now: 781, threshold: 300, autoStop: true), .idle)
    }
    func testHiddenPanelOrSuspendedUIRequiresANewFullMinute() {
        var monitor = RecordingSilenceMonitor()
        let episode = RecordingSilenceEpisode(epoch: 2, quietSince: 0)
        _ = monitor.update(episode, now: 300, threshold: 300, autoStop: true)
        monitor.observePresentation(episode, visible: true, at: 300)
        monitor.observePresentation(episode, visible: true, at: 420)
        XCTAssertEqual(monitor.update(episode, now: 420, threshold: 300, autoStop: true), .remind(episode, secondsLeft: 60))
        for t in 421...475 { monitor.observePresentation(episode, visible: true, at: Double(t)) }
        monitor.observePresentation(episode, visible: false, at: 476)
        XCTAssertEqual(monitor.update(episode, now: 480, threshold: 300, autoStop: true), .remind(episode, secondsLeft: 60))
    }
}
