import CoreMedia
import XCTest
@testable import RecorderApp

final class VideoGateTests: XCTestCase {
    func testGateStartsWithBlackAndDropsFramesWhileOff() {
        var gate = VideoGate(activeFilterRevision: revision(7))
        XCTAssertEqual(gate.start(at: time(0)), [.appendBlack(time(0))])
        XCTAssertEqual(gate.submitFrame(at: time(960), isComplete: true, sourceAvailable: true, filterRevision: revision(7)), [.drop])
        XCTAssertTrue(gate.recordedScreenIntervals.isEmpty)
    }

    func testGateStartAlwaysAppendsBlackAtZero() {
        var gate = VideoGate(activeFilterRevision: revision(7))
        XCTAssertEqual(gate.start(at: time(960)), [.appendBlack(.zero)])
    }

    func testEnableDisableReenableCreatesTwoIntervals() {
        var gate = startedGate()
        _ = gate.setScreenIntent(true, at: time(480))
        XCTAssertEqual(gate.submitFrame(at: time(960), isComplete: true, sourceAvailable: true, filterRevision: revision(7)), [.appendReal(time(960))])
        gate.commitRealFrame(at: time(960))
        XCTAssertEqual(gate.setScreenIntent(false, at: time(1_440)), [.appendClosingBlack(time(1_440))])
        gate.commitClosingBlack(at: time(1_440))
        _ = gate.setScreenIntent(true, at: time(1_920))
        XCTAssertEqual(gate.submitFrame(at: time(2_400), isComplete: true, sourceAvailable: true, filterRevision: revision(7)), [.appendReal(time(2_400))])
        gate.commitRealFrame(at: time(2_400))
        XCTAssertEqual(gate.recordedScreenIntervals, [RecordedScreenInterval(startSeconds: 0.02, endSeconds: 0.03)])
    }

    func testReusableIdleFrameCanOpenAnIntervalAfterCompleteFrameWasDropped() {
        var gate = startedGate()
        _ = gate.setScreenIntent(true, at: time(0))

        let actions = gate.submitFrame(
            at: time(960),
            isComplete: false,
            sourceAvailable: true,
            filterRevision: revision(7)
        )

        XCTAssertEqual(actions, [.appendReal(time(960))])
    }

    func testStaleFilterRevisionCannotEnterRecording() {
        var gate = startedGate()
        _ = gate.setScreenIntent(true, at: time(0))
        XCTAssertEqual(gate.submitFrame(at: time(960), isComplete: true, sourceAvailable: true, filterRevision: revision(6)), [.drop])
        XCTAssertTrue(gate.recordedScreenIntervals.isEmpty)
    }

    func testStaleRevisionClosesActiveIntervalWithOneBlack() {
        var gate = startedGate()
        _ = gate.setScreenIntent(true, at: time(0))
        XCTAssertEqual(gate.submitFrame(at: time(960), isComplete: true, sourceAvailable: true, filterRevision: revision(7)), [.appendReal(time(960))])
        gate.commitRealFrame(at: time(960))

        let staleSession = CaptureFilterRevision(sessionGeneration: 2, revision: 7)
        XCTAssertEqual(gate.submitFrame(at: time(1_440), isComplete: true, sourceAvailable: true, filterRevision: staleSession), [.appendClosingBlack(time(1_440))])
        gate.commitClosingBlack(at: time(1_440))
        XCTAssertEqual(gate.recordedScreenIntervals, [RecordedScreenInterval(startSeconds: 0.02, endSeconds: 0.03)])
    }

    func testBackwardCloseDoesNotAppendBackwardBlackPTS() {
        var gate = startedGate()
        _ = gate.setScreenIntent(true, at: time(0))
        _ = gate.submitFrame(at: time(960), isComplete: true, sourceAvailable: true, filterRevision: revision(7))
        gate.commitRealFrame(at: time(960))

        XCTAssertEqual(gate.submitFrame(at: time(959), isComplete: true, sourceAvailable: true, filterRevision: revision(6)), [.appendClosingBlack(time(1_040))])
    }

    func testUserDisablingScreenWhenVideoLeadsAudioCommitsBlackOnNextEncodedTick() {
        var gate = startedGate()
        _ = gate.setScreenIntent(true, at: time(0))
        gate.commitRealFrame(at: time(4_800))

        XCTAssertEqual(gate.setScreenIntent(false, at: time(3_840)), [.appendClosingBlack(time(4_880))])
        gate.commitClosingBlack(at: time(4_880))
        XCTAssertEqual(gate.recordedScreenIntervals, [
            RecordedScreenInterval(startSeconds: 0.1, endSeconds: Double(4_880) / 48_000)
        ])
        XCTAssertEqual(gate.submitFrame(at: time(5_000), isComplete: true, sourceAvailable: true, filterRevision: revision(7)), [.drop])
    }

    func testMidRecordingCloseUsesNextEncodedTickAndKeepsLogicalIntervalEnd() {
        var gate = startedGate()
        _ = gate.setScreenIntent(true, at: time(0))
        _ = gate.submitFrame(at: time(4_800), isComplete: true, sourceAvailable: true, filterRevision: revision(7))
        gate.commitRealFrame(at: time(4_800))

        XCTAssertEqual(
            gate.setScreenIntent(false, at: time(4_801)),
            [.appendClosingBlack(time(4_880))]
        )
        gate.commitClosingBlack(at: time(4_880))
        XCTAssertEqual(
            gate.recordedScreenIntervals,
            [RecordedScreenInterval(
                startSeconds: 0.1,
                endSeconds: Double(4_801) / 48_000
            )]
        )
    }

    func testFinishExtendsVideoTrackToAudioDuration() {
        var gate = startedGate()
        _ = gate.setScreenIntent(true, at: time(0))
        _ = gate.submitFrame(at: time(4_800), isComplete: true, sourceAvailable: true, filterRevision: revision(7))
        gate.commitRealFrame(at: time(4_800))
        XCTAssertEqual(gate.finish(atAudioEnd: time(9_600)), [.appendClosingBlack(time(4_880))])
        gate.commitClosingBlack(at: time(4_880))
        XCTAssertEqual(
            gate.recordedScreenIntervals,
            [RecordedScreenInterval(startSeconds: 0.1, endSeconds: 0.2)]
        )
    }

    func testFinishOmitsDegenerateFinalBlack() {
        var gate = startedGate()
        _ = gate.setScreenIntent(true, at: time(0))
        _ = gate.submitFrame(at: time(9_599), isComplete: true, sourceAvailable: true, filterRevision: revision(7))
        gate.commitRealFrame(at: time(9_599))
        XCTAssertEqual(gate.finish(atAudioEnd: time(9_600)), [])
    }

    func testUncommittedClosingBlackFailsClosedAcrossReenableAndFinish() {
        var gate = startedGate()
        _ = gate.setScreenIntent(true, at: time(0))
        _ = gate.submitFrame(at: time(4_800), isComplete: true, sourceAvailable: true, filterRevision: revision(7))
        gate.commitRealFrame(at: time(4_800))

        XCTAssertEqual(
            gate.setScreenIntent(false, at: time(9_600)),
            [.appendClosingBlack(time(9_600))]
        )
        XCTAssertEqual(gate.setScreenIntent(true, at: time(14_400)), [])
        XCTAssertEqual(
            gate.submitFrame(
                at: time(16_000),
                isComplete: true,
                sourceAvailable: true,
                filterRevision: revision(7)
            ),
            [.drop]
        )
        XCTAssertEqual(gate.finish(atAudioEnd: time(19_200)), [])
        XCTAssertTrue(gate.recordedScreenIntervals.isEmpty)
    }

    private func startedGate() -> VideoGate {
        var gate = VideoGate(activeFilterRevision: revision(7))
        _ = gate.start(at: time(0))
        return gate
    }

    private func time(_ frame: Int64) -> CMTime {
        CMTime(value: CMTimeValue(frame), timescale: 48_000)
    }

    private func revision(_ revision: UInt64) -> CaptureFilterRevision {
        CaptureFilterRevision(sessionGeneration: 1, revision: revision)
    }
}
