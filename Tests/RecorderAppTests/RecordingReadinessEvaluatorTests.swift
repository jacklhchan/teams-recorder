import XCTest
@testable import RecorderApp

@MainActor
final class RecordingReadinessEvaluatorTests: XCTestCase {
    func testSmartGatingDecisionTable() {
        let cases: [(RecordingReadinessSnapshot, RecordingReadinessDecision)] = [
            (snapshot(), .ready),
            (snapshot(screenPermission: .denied), .blocked([
                .init(code: .screenPermission, severity: .blocked, message: "Screen & System Audio permission is required.", repairAction: .openCaptureSettings)
            ])),
            (snapshot(microphonePermission: .denied), .blocked([
                .init(code: .microphonePermission, severity: .blocked, message: "Microphone permission is required.", repairAction: .openCaptureSettings)
            ])),
            (snapshot(capture: .selectedApplicationDisconnected), .blocked([
                .init(code: .captureUnavailable, severity: .blocked, message: "The selected application is disconnected.", repairAction: .refreshCapture)
            ])),
            (snapshot(lifecycle: .transitionOwned), .blocked([
                .init(code: .lifecycleBusy, severity: .blocked, message: "Another recording transition is in progress.", repairAction: nil)
            ])),
            (snapshot(storage: .localAdmissionUnavailable), .blocked([
                .init(code: .localAdmissionUnavailable, severity: .blocked, message: "The local recording folder is not ready for a safe recording.", repairAction: nil)
            ])),
            (snapshot(storage: .capacityUnavailable), .blocked([
                .init(code: .storageUnavailable, severity: .blocked, message: "Available local storage could not be confirmed safely.", repairAction: nil)
            ])),
            (snapshot(storage: .decision(.stop)), .blocked([
                .init(code: .localStorageCritical, severity: .blocked, message: "Recording cannot start safely because local storage is critically low.", repairAction: nil)
            ])),
            (snapshot(microphoneSelected: false), .warning([
                .init(code: .microphoneNotSelected, severity: .warning, message: "No microphone is selected; the system default may be used.", repairAction: .chooseMicrophone)
            ])),
            (snapshot(systemSignal: .silent), .warning([
                .init(code: .systemAudioSilent, severity: .warning, message: "No system-audio signal is currently detected.", repairAction: .openCaptureSettings)
            ])),
            (snapshot(destination: .needsFolderAccess), .warning([
                .init(code: .destinationUnavailable, severity: .warning, message: "The recording will be kept locally until destination access is restored.", repairAction: .chooseOutputFolder)
            ])),
            (snapshot(storage: .decision(.audioOnly)), .warning([
                .init(code: .storageAudioOnly, severity: .warning, message: "Storage is low; recording can start with screen capture disabled.", repairAction: nil)
            ]))
        ]

        for (input, expected) in cases {
            XCTAssertEqual(RecordingReadinessEvaluator.evaluate(input), expected)
        }
    }

    func testUnexpectedMicrophoneDoesNotProduceSelectionOrSignalWarnings() {
        let decision = RecordingReadinessEvaluator.evaluate(snapshot(
            expectsMicrophone: false,
            microphoneSelected: false,
            microphoneSignal: .silent
        ))

        XCTAssertEqual(decision, .ready)
    }

    func testUnexpectedSystemAudioDoesNotProduceSignalWarnings() {
        let decision = RecordingReadinessEvaluator.evaluate(snapshot(
            expectsSystemAudio: false,
            systemSignal: .silent
        ))

        XCTAssertEqual(decision, .ready)
    }

    func testUnavailableSignalTelemetryWarnsRatherThanBlocks() {
        let microphoneDecision = RecordingReadinessEvaluator.evaluate(snapshot(
            microphoneSignal: .unavailable
        ))
        let systemDecision = RecordingReadinessEvaluator.evaluate(snapshot(
            systemSignal: .unavailable
        ))

        XCTAssertEqual(microphoneDecision.severity, .warning)
        XCTAssertEqual(microphoneDecision.issueCodes, [.microphoneSignalUnavailable])
        XCTAssertEqual(systemDecision.severity, .warning)
        XCTAssertEqual(systemDecision.issueCodes, [.systemAudioSignalUnavailable])
    }

    func testIssueMessagesDoNotLeakPathUIDOrErrorSentinels() {
        let pathSentinel = "/private/recordings/path-sentinel"
        let uidSentinel = "device-uid-sentinel"
        let errorSentinel = "raw-error-sentinel"
        let snapshots = [
            snapshot(screenPermission: .denied),
            snapshot(microphonePermission: .restricted),
            snapshot(capture: .unavailable),
            snapshot(lifecycle: .transitionOwned),
            snapshot(storage: .localAdmissionUnavailable),
            snapshot(storage: .capacityUnavailable),
            snapshot(storage: .decision(.stop)),
            snapshot(microphoneSelected: false, microphoneSignal: .silent),
            snapshot(systemSignal: .silent),
            snapshot(destination: .unavailable),
            snapshot(storage: .decision(.warn)),
            snapshot(storage: .decision(.audioOnly)),
            snapshot(microphoneSignal: .unavailable),
            snapshot(systemSignal: .unavailable)
        ]

        let messages = snapshots.flatMap { decisionMessages(RecordingReadinessEvaluator.evaluate($0)) }

        XCTAssertFalse(messages.isEmpty)
        for message in messages {
            XCTAssertFalse(message.contains(pathSentinel))
            XCTAssertFalse(message.contains(uidSentinel))
            XCTAssertFalse(message.contains(errorSentinel))
        }
    }

    private func snapshot(
        kind: RecordingPreflightKind = .manual,
        screenPermission: CapturePermissionState = .granted,
        microphonePermission: CapturePermissionState = .granted,
        capture: RecordingCaptureObservation = .ready,
        lifecycle: RecordingLifecycleObservation = .idle,
        expectsMicrophone: Bool = true,
        expectsSystemAudio: Bool = true,
        microphoneSelected: Bool = true,
        microphoneSignal: RecordingSignalObservation = .detected,
        systemSignal: RecordingSignalObservation = .detected,
        storage: RecordingStorageObservation = .decision(.normal),
        destination: RecordingDestinationState = .ready
    ) -> RecordingReadinessSnapshot {
        RecordingReadinessSnapshot(
            kind: kind,
            screenPermission: screenPermission,
            microphonePermission: microphonePermission,
            capture: capture,
            lifecycle: lifecycle,
            expectsMicrophone: expectsMicrophone,
            expectsSystemAudio: expectsSystemAudio,
            microphoneSelected: microphoneSelected,
            microphoneSignal: microphoneSignal,
            systemSignal: systemSignal,
            storage: storage,
            destination: destination
        )
    }

    private func decisionMessages(_ decision: RecordingReadinessDecision) -> [String] {
        switch decision {
        case .ready:
            return []
        case let .warning(issues), let .blocked(issues):
            return issues.map(\.message)
        }
    }
}

private extension RecordingReadinessDecision {
    var severity: RecordingReadinessSeverity {
        switch self {
        case .ready:
            fatalError("ready has no severity")
        case .warning:
            return .warning
        case .blocked:
            return .blocked
        }
    }

    var issueCodes: [RecordingReadinessIssueCode] {
        switch self {
        case .ready:
            return []
        case let .warning(issues), let .blocked(issues):
            return issues.map(\.code)
        }
    }
}
