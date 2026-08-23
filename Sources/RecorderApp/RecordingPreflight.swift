enum RecordingPreflightKind: Equatable {
    case manual
    case teamsAutomatic
}

enum RecordingSignalObservation: Equatable {
    case detected
    case silent
    case unavailable
}

enum RecordingCaptureObservation: Equatable {
    case ready
    case selectedApplicationDisconnected
    case unavailable
}

enum RecordingLifecycleObservation: Equatable {
    case idle
    case transitionOwned
}

enum RecordingStorageObservation: Equatable {
    case decision(RecordingStorageDecision)
    case localAdmissionUnavailable
    case capacityUnavailable
}

enum RecordingReadinessSeverity: Equatable {
    case warning
    case blocked
}

enum RecordingReadinessIssueCode: String, Equatable {
    case screenPermission
    case microphonePermission
    case captureUnavailable
    case lifecycleBusy
    case localAdmissionUnavailable
    case localStorageCritical
    case storageWarning
    case storageAudioOnly
    case storageUnavailable
    case microphoneNotSelected
    case microphoneSilent
    case microphoneSignalUnavailable
    case systemAudioSilent
    case systemAudioSignalUnavailable
    case destinationUnavailable
    case readinessTimedOut
}

enum RecordingReadinessRepairAction: Equatable {
    case openCaptureSettings
    case refreshCapture
    case chooseMicrophone
    case chooseOutputFolder
}

struct RecordingReadinessIssue: Equatable {
    let code: RecordingReadinessIssueCode
    let severity: RecordingReadinessSeverity
    let message: String
    let repairAction: RecordingReadinessRepairAction?
}

struct RecordingReadinessSnapshot: Equatable {
    let kind: RecordingPreflightKind
    let screenPermission: CapturePermissionState
    let microphonePermission: CapturePermissionState
    let capture: RecordingCaptureObservation
    let lifecycle: RecordingLifecycleObservation
    let expectsMicrophone: Bool
    let expectsSystemAudio: Bool
    let microphoneSelected: Bool
    let microphoneSignal: RecordingSignalObservation
    let systemSignal: RecordingSignalObservation
    let storage: RecordingStorageObservation
    let destination: RecordingDestinationState
}

enum RecordingReadinessDecision: Equatable {
    case ready
    case warning([RecordingReadinessIssue])
    case blocked([RecordingReadinessIssue])
}

enum RecordingReadinessEvaluator {
    static func evaluate(_ snapshot: RecordingReadinessSnapshot) -> RecordingReadinessDecision {
        var blockers: [RecordingReadinessIssue] = []

        appendPermissionBlockers(snapshot, to: &blockers)

        switch snapshot.capture {
        case .ready:
            break
        case .selectedApplicationDisconnected:
            blockers.append(RecordingReadinessIssue(
                code: .captureUnavailable,
                severity: .blocked,
                message: "The selected application is disconnected.",
                repairAction: .refreshCapture
            ))
        case .unavailable:
            blockers.append(RecordingReadinessIssue(
                code: .captureUnavailable,
                severity: .blocked,
                message: "The capture source is unavailable.",
                repairAction: .refreshCapture
            ))
        }

        if snapshot.lifecycle == .transitionOwned {
            blockers.append(RecordingReadinessIssue(
                code: .lifecycleBusy,
                severity: .blocked,
                message: "Another recording transition is in progress.",
                repairAction: nil
            ))
        }

        switch snapshot.storage {
        case .localAdmissionUnavailable:
            blockers.append(RecordingReadinessIssue(
                code: .localAdmissionUnavailable,
                severity: .blocked,
                message: "The local recording folder is not ready for a safe recording.",
                repairAction: nil
            ))
        case .capacityUnavailable:
            blockers.append(RecordingReadinessIssue(
                code: .storageUnavailable,
                severity: .blocked,
                message: "Available local storage could not be confirmed safely.",
                repairAction: nil
            ))
        case let .decision(decision) where decision == .stop:
            blockers.append(RecordingReadinessIssue(
                code: .localStorageCritical,
                severity: .blocked,
                message: "Recording cannot start safely because local storage is critically low.",
                repairAction: nil
            ))
        case .decision:
            break
        }

        guard blockers.isEmpty else {
            return .blocked(blockers)
        }

        var warnings: [RecordingReadinessIssue] = []

        if snapshot.expectsMicrophone {
            if !snapshot.microphoneSelected {
                warnings.append(RecordingReadinessIssue(
                    code: .microphoneNotSelected,
                    severity: .warning,
                    message: "No microphone is selected; the system default may be used.",
                    repairAction: .chooseMicrophone
                ))
            }

            switch snapshot.microphoneSignal {
            case .detected:
                break
            case .silent:
                warnings.append(RecordingReadinessIssue(
                    code: .microphoneSilent,
                    severity: .warning,
                    message: "No microphone signal is currently detected.",
                    repairAction: .chooseMicrophone
                ))
            case .unavailable:
                warnings.append(RecordingReadinessIssue(
                    code: .microphoneSignalUnavailable,
                    severity: .warning,
                    message: "Microphone signal could not be confirmed.",
                    repairAction: .chooseMicrophone
                ))
            }
        }

        if snapshot.expectsSystemAudio {
            switch snapshot.systemSignal {
            case .detected:
                break
            case .silent:
                warnings.append(RecordingReadinessIssue(
                    code: .systemAudioSilent,
                    severity: .warning,
                    message: "No system-audio signal is currently detected.",
                    repairAction: .openCaptureSettings
                ))
            case .unavailable:
                warnings.append(RecordingReadinessIssue(
                    code: .systemAudioSignalUnavailable,
                    severity: .warning,
                    message: "System-audio signal could not be confirmed.",
                    repairAction: .openCaptureSettings
                ))
            }
        }

        switch snapshot.destination {
        case .ready:
            break
        case .needsFolderAccess, .unavailable:
            warnings.append(RecordingReadinessIssue(
                code: .destinationUnavailable,
                severity: .warning,
                message: "The recording will be kept locally until destination access is restored.",
                repairAction: .chooseOutputFolder
            ))
        }

        switch snapshot.storage {
        case let .decision(decision) where decision == .warn:
            warnings.append(RecordingReadinessIssue(
                code: .storageWarning,
                severity: .warning,
                message: "Storage is low; recording can continue with all selected capture sources.",
                repairAction: nil
            ))
        case let .decision(decision) where decision == .audioOnly:
            warnings.append(RecordingReadinessIssue(
                code: .storageAudioOnly,
                severity: .warning,
                message: "Storage is low; recording can start with screen capture disabled.",
                repairAction: nil
            ))
        case .decision, .localAdmissionUnavailable, .capacityUnavailable:
            break
        }

        return warnings.isEmpty ? .ready : .warning(warnings)
    }

    private static func appendPermissionBlockers(
        _ snapshot: RecordingReadinessSnapshot,
        to blockers: inout [RecordingReadinessIssue]
    ) {
        switch snapshot.screenPermission {
        case .granted:
            break
        case .notDetermined, .denied, .restricted:
            blockers.append(RecordingReadinessIssue(
                code: .screenPermission,
                severity: .blocked,
                message: "Screen & System Audio permission is required.",
                repairAction: .openCaptureSettings
            ))
        }

        guard snapshot.expectsMicrophone else {
            return
        }

        switch snapshot.microphonePermission {
        case .granted:
            break
        case .notDetermined, .denied, .restricted:
            blockers.append(RecordingReadinessIssue(
                code: .microphonePermission,
                severity: .blocked,
                message: "Microphone permission is required.",
                repairAction: .openCaptureSettings
            ))
        }
    }
}
