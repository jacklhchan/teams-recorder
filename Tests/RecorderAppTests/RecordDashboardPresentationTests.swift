import XCTest
@testable import RecorderApp

@MainActor
final class RecordDashboardPresentationTests: XCTestCase {
    func testElapsedTimeUsesHoursMinutesSeconds() {
        let now = Date(timeIntervalSince1970: 4_000)
        let presentation = RecordDashboardPresentation.make(
            isRecording: true,
            startedAt: now.addingTimeInterval(-3_661),
            now: now,
            isCaptureLifecycleWorking: false,
            isRunningTestRecording: false,
            localMicMuted: false,
            nativeInputMicMuted: false
        )

        XCTAssertEqual(presentation.elapsedText, "01:01:01")
    }

    func testCurrentDisabledPoliciesRemainExact() {
        XCTAssertTrue(
            RecordDashboardPresentation.make(
                isRecording: false,
                startedAt: nil,
                now: .now,
                isCaptureLifecycleWorking: true,
                isRunningTestRecording: false,
                localMicMuted: false,
                nativeInputMicMuted: false
            ).startStopDisabled
        )
        XCTAssertFalse(
            RecordDashboardPresentation.make(
                isRecording: false,
                startedAt: nil,
                now: .now,
                isCaptureLifecycleWorking: false,
                isRunningTestRecording: false,
                localMicMuted: false,
                nativeInputMicMuted: true
            ).muteDisabled
        )
    }

    func testPreflightDisablesStartWhileCheckingOrAwaitingWarningConfirmation() {
        let request = RecordingPreflightRequest(id: UUID(), kind: .manual)

        for state in [
            RecordingPreflightState.checking(request),
            .warning(request, [])
        ] {
            XCTAssertTrue(
                RecordDashboardPresentation.make(
                    isRecording: false,
                    startedAt: nil,
                    now: .now,
                    isCaptureLifecycleWorking: false,
                    isRunningTestRecording: false,
                    localMicMuted: false,
                    nativeInputMicMuted: false,
                    recordingPreflightState: state
                ).startStopDisabled
            )
        }
    }

    func testPreflightNeverDisablesStopWhileRecording() {
        let request = RecordingPreflightRequest(id: UUID(), kind: .manual)

        XCTAssertFalse(
            RecordDashboardPresentation.make(
                isRecording: true,
                startedAt: .now,
                now: .now,
                isCaptureLifecycleWorking: true,
                isRunningTestRecording: false,
                localMicMuted: false,
                nativeInputMicMuted: false,
                recordingPreflightState: .warning(request, [])
            ).startStopDisabled
        )
    }

}
