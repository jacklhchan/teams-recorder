import XCTest
@testable import RecorderApp

final class RecordingReadinessPresentationTests: XCTestCase {
    func testIdleProjectsCompactReadyState() {
        XCTAssertEqual(
            RecordingReadinessPresentation.make(state: .idle),
            .init(
                title: "Ready to record",
                tone: .ready,
                issues: [],
                requestID: nil,
                showsStartAnyway: false,
                showsCancel: false
            )
        )
    }

    func testCheckingProjectsRequestAndCancel() {
        let request = RecordingPreflightRequest(id: UUID(), kind: .manual)

        XCTAssertEqual(
            RecordingReadinessPresentation.make(state: .checking(request)),
            .init(
                title: "Checking recording readiness…",
                tone: .checking,
                issues: [],
                requestID: request.id,
                showsStartAnyway: false,
                showsCancel: true
            )
        )
    }

    func testWarningProjectsEveryIssueInSourceOrderWithItsRepairAction() {
        let request = RecordingPreflightRequest(id: UUID(), kind: .manual)
        let issues = [
            RecordingReadinessIssue(
                code: .microphoneSilent,
                severity: .warning,
                message: "No microphone signal is currently detected.",
                repairAction: .chooseMicrophone
            ),
            RecordingReadinessIssue(
                code: .destinationUnavailable,
                severity: .warning,
                message: "The recording will be kept locally until destination access is restored.",
                repairAction: .chooseOutputFolder
            )
        ]

        XCTAssertEqual(
            RecordingReadinessPresentation.make(state: .warning(request, issues)),
            .init(
                title: "Ready with warnings",
                tone: .warning,
                issues: issues.map {
                    .init(message: $0.message, repairAction: $0.repairAction)
                },
                requestID: request.id,
                showsStartAnyway: true,
                showsCancel: true
            )
        )
    }

    func testBlockedProjectsEveryIssueInSourceOrderWithoutStartAnyway() {
        let request = RecordingPreflightRequest(id: UUID(), kind: .manual)
        let issues = [
            RecordingReadinessIssue(
                code: .screenPermission,
                severity: .blocked,
                message: "Screen & System Audio permission is required.",
                repairAction: .openCaptureSettings
            ),
            RecordingReadinessIssue(
                code: .captureUnavailable,
                severity: .blocked,
                message: "The capture source is unavailable.",
                repairAction: .refreshCapture
            )
        ]

        XCTAssertEqual(
            RecordingReadinessPresentation.make(state: .blocked(request, issues)),
            .init(
                title: "Cannot record safely",
                tone: .blocked,
                issues: issues.map {
                    .init(message: $0.message, repairAction: $0.repairAction)
                },
                requestID: request.id,
                showsStartAnyway: false,
                showsCancel: true
            )
        )
    }
}
