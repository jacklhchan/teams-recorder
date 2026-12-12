import Foundation
import XCTest
@testable import RecorderApp

final class RecordingLiveHealthTests: XCTestCase {
    func testSilenceAt9999SecondsDoesNotWarn() {
        var tracker = RecordingLiveHealthTracker()
        let start = Date(timeIntervalSince1970: 100)

        XCTAssertEqual(
            tracker.update(input(
                epoch: 1,
                now: start,
                expectsSystemAudio: true,
                expectsMicrophone: false,
                systemLevel: silentLevel
            )),
            []
        )
        XCTAssertEqual(
            tracker.update(input(
                epoch: 1,
                now: start.addingTimeInterval(9.999),
                expectsSystemAudio: true,
                expectsMicrophone: false,
                systemLevel: silentLevel
            )),
            []
        )
    }

    func testSilenceAtExactlyTenSecondsWarnsForExpectedInput() {
        var tracker = RecordingLiveHealthTracker()
        let start = Date(timeIntervalSince1970: 100)

        _ = tracker.update(input(
            epoch: 1,
            now: start,
            expectsSystemAudio: true,
            expectsMicrophone: false,
            systemLevel: silentLevel
        ))

        XCTAssertEqual(
            tracker.update(input(
                epoch: 1,
                now: start.addingTimeInterval(10),
                expectsSystemAudio: true,
                expectsMicrophone: false,
                systemLevel: silentLevel
            )),
            [RecordingLiveHealthWarning(
                code: .systemAudioSilent,
                message: "No system-audio signal has been detected for 10 seconds."
            )]
        )
    }

    func testDetectedSignalResetsContinuousSilenceInterval() {
        var tracker = RecordingLiveHealthTracker()
        let start = Date(timeIntervalSince1970: 100)

        _ = tracker.update(input(
            epoch: 1,
            now: start,
            expectsSystemAudio: true,
            expectsMicrophone: false,
            systemLevel: silentLevel
        ))
        _ = tracker.update(input(
            epoch: 1,
            now: start.addingTimeInterval(5),
            expectsSystemAudio: true,
            expectsMicrophone: false,
            systemLevel: detectedLevel
        ))

        XCTAssertEqual(
            tracker.update(input(
                epoch: 1,
                now: start.addingTimeInterval(9.999),
                expectsSystemAudio: true,
                expectsMicrophone: false,
                systemLevel: silentLevel
            )),
            []
        )
        XCTAssertEqual(
            tracker.update(input(
                epoch: 1,
                now: start.addingTimeInterval(20),
                expectsSystemAudio: true,
                expectsMicrophone: false,
                systemLevel: silentLevel
            )),
            [RecordingLiveHealthWarning(
                code: .systemAudioSilent,
                message: "No system-audio signal has been detected for 10 seconds."
            )]
        )
    }

    func testMutedMicrophoneSuppressesMicrophoneSilenceWarning() {
        var tracker = RecordingLiveHealthTracker()
        let start = Date(timeIntervalSince1970: 100)

        XCTAssertEqual(
            tracker.update(input(
                epoch: 1,
                now: start,
                expectsSystemAudio: false,
                expectsMicrophone: true,
                microphoneLevel: silentLevel,
                microphoneMuted: true
            )),
            []
        )
        XCTAssertEqual(
            tracker.update(input(
                epoch: 1,
                now: start.addingTimeInterval(20),
                expectsSystemAudio: false,
                expectsMicrophone: true,
                microphoneLevel: silentLevel,
                microphoneMuted: true
            )),
            []
        )
    }

    func testModeNotExpectingInputSuppressesItsSilenceWarning() {
        var tracker = RecordingLiveHealthTracker()
        let start = Date(timeIntervalSince1970: 100)

        XCTAssertEqual(
            tracker.update(input(
                epoch: 1,
                now: start,
                expectsSystemAudio: false,
                expectsMicrophone: false,
                systemLevel: silentLevel,
                microphoneLevel: silentLevel
            )),
            []
        )
        XCTAssertEqual(
            tracker.update(input(
                epoch: 1,
                now: start.addingTimeInterval(20),
                expectsSystemAudio: false,
                expectsMicrophone: false,
                systemLevel: silentLevel,
                microphoneLevel: silentLevel
            )),
            []
        )
    }

    func testClippingCountWarnsAtThreeEventsOnly() {
        var tracker = RecordingLiveHealthTracker()
        let start = Date(timeIntervalSince1970: 100)

        XCTAssertEqual(
            tracker.update(input(epoch: 1, now: start, clippingEvents: 0)),
            []
        )
        XCTAssertEqual(
            tracker.update(input(epoch: 1, now: start.addingTimeInterval(1), clippingEvents: 1)),
            []
        )
        XCTAssertEqual(
            tracker.update(input(epoch: 1, now: start.addingTimeInterval(2), clippingEvents: 2)),
            []
        )
        XCTAssertEqual(
            tracker.update(input(epoch: 1, now: start.addingTimeInterval(3), clippingEvents: 3)),
            [RecordingLiveHealthWarning(code: .clipping, message: "Input may be too loud")]
        )
    }

    func testRecordingEpochChangeResetsSilenceIntervalsAndClippingPresentation() {
        var tracker = RecordingLiveHealthTracker()
        let start = Date(timeIntervalSince1970: 100)

        _ = tracker.update(input(
            epoch: 1,
            now: start,
            expectsSystemAudio: true,
            expectsMicrophone: false,
            systemLevel: silentLevel,
            clippingEvents: 3
        ))
        XCTAssertEqual(
            tracker.update(input(
                epoch: 1,
                now: start.addingTimeInterval(10),
                expectsSystemAudio: true,
                expectsMicrophone: false,
                systemLevel: silentLevel,
                clippingEvents: 3
            )).map(\.code),
            [.systemAudioSilent, .clipping]
        )

        XCTAssertEqual(
            tracker.update(input(
                epoch: 2,
                now: start.addingTimeInterval(10),
                expectsSystemAudio: true,
                expectsMicrophone: false,
                systemLevel: silentLevel,
                clippingEvents: 0
            )),
            []
        )
        XCTAssertEqual(
            tracker.update(input(
                epoch: 2,
                now: start.addingTimeInterval(20),
                expectsSystemAudio: true,
                expectsMicrophone: false,
                systemLevel: silentLevel,
                clippingEvents: 0
            )).map(\.code),
            [.systemAudioSilent]
        )
    }

    private static let silentLevel = LevelSnapshot(rms: -60, peak: -12)
    private static let detectedLevel = LevelSnapshot(rms: -20, peak: -12)

    private var silentLevel: LevelSnapshot { Self.silentLevel }
    private var detectedLevel: LevelSnapshot { Self.detectedLevel }

    private func input(
        epoch: UInt64?,
        now: Date,
        expectsSystemAudio: Bool = true,
        expectsMicrophone: Bool = true,
        systemLevel: LevelSnapshot = silentLevel,
        microphoneLevel: LevelSnapshot = silentLevel,
        microphoneMuted: Bool = false,
        clippingEvents: Int = 0
    ) -> RecordingLiveHealthInput {
        RecordingLiveHealthInput(
            recordingEpoch: epoch,
            now: now,
            expectsSystemAudio: expectsSystemAudio,
            expectsMicrophone: expectsMicrophone,
            systemLevel: systemLevel,
            microphoneLevel: microphoneLevel,
            microphoneMuted: microphoneMuted,
            clippingEvents: clippingEvents
        )
    }
}
