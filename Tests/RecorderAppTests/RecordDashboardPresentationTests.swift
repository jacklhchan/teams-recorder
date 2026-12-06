import XCTest
@testable import RecorderApp

@MainActor
final class RecordDashboardPresentationTests: XCTestCase {
    func testNormalPublicationStaysInRecoveryWithoutFlashingWarningOnRecord() {
        let publishing = RecordingPublicationPresentation(stateText: "Publishing", pendingCount: 1, waitingCount: 0, needsAttentionCount: 0)
        XCTAssertEqual(publishing.retainedLocalCount, 1)
        XCTAssertEqual(publishing.dashboardRetainedCount, 0)
        let mixed = RecordingPublicationPresentation(stateText: "Needs attention", pendingCount: 3, waitingCount: 1, needsAttentionCount: 2)
        XCTAssertEqual(mixed.dashboardRetainedCount, 3)
    }

    func testDismissingOldAttentionDoesNotHideNewOrPendingRecordings() {
        let first = RecoveryCenterItem(id: UUID(), source: .manual, createdAt: .now, state: .needsAttention, safeStatusText: "", canRetry: false)
        let second = RecoveryCenterItem(id: UUID(), source: .manual, createdAt: .now, state: .needsAttention, safeStatusText: "", canRetry: false)
        let old = RecoveryCenterSnapshot(presentation: .init(stateText: "Needs attention", pendingCount: 0, waitingCount: 0, needsAttentionCount: 1), items: [first])
        XCTAssertNotNil(old.dashboardAcknowledgmentKey)
        let new = RecoveryCenterSnapshot(presentation: .init(stateText: "Needs attention", pendingCount: 0, waitingCount: 0, needsAttentionCount: 2), items: [first, second])
        XCTAssertNotEqual(old.dashboardAcknowledgmentKey, new.dashboardAcknowledgmentKey)
        let pending = RecoveryCenterSnapshot(presentation: .init(stateText: "Publishing", pendingCount: 1, waitingCount: 0, needsAttentionCount: 1), items: [first])
        XCTAssertNil(pending.dashboardAcknowledgmentKey)
    }

    func testElapsedTimeUsesHoursMinutesSeconds() {
        let now = Date(timeIntervalSince1970: 4_000)
        let elapsed = RecordDashboardPresentation.elapsedText(
            startedAt: now.addingTimeInterval(-3_661), now: now
        )
        XCTAssertEqual(elapsed, "01:01:01")
    }

    func testElapsedTimeShowsZeroWhenIdleOrBeforeTheFirstTick() {
        let now = Date(timeIntervalSince1970: 4_000)
        XCTAssertEqual(RecordDashboardPresentation.elapsedText(startedAt: nil, now: now), "00:00:00")
        XCTAssertEqual(RecordDashboardPresentation.elapsedText(startedAt: now.addingTimeInterval(1), now: now), "00:00:00")
    }

    func testCurrentDisabledPoliciesRemainExact() {
        XCTAssertTrue(
            RecordDashboardPresentation.make(
                isRecording: false,
                isCaptureLifecycleWorking: true,
                isRunningTestRecording: false,
                localMicMuted: false,
                nativeInputMicMuted: false
            ).startStopDisabled
        )
        XCTAssertFalse(
            RecordDashboardPresentation.make(
                isRecording: false,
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
                isCaptureLifecycleWorking: true,
                isRunningTestRecording: false,
                localMicMuted: false,
                nativeInputMicMuted: false,
                recordingPreflightState: .warning(request, [])
            ).startStopDisabled
        )
    }

}
