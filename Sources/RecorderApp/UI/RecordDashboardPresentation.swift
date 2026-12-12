import Foundation

struct RecordDashboardPresentation: Equatable {
    let startStopDisabled: Bool
    let testDisabled: Bool
    let muteDisabled: Bool

    static func make(
        isRecording: Bool,
        isCaptureLifecycleWorking: Bool,
        isRunningTestRecording: Bool,
        localMicMuted: Bool,
        nativeInputMicMuted: Bool,
        recordingPreflightState: RecordingPreflightState = .idle
    ) -> Self {
        let isRecordingPreflightBlockingStart: Bool = {
            switch recordingPreflightState {
            case .checking, .warning:
                return true
            case .idle, .ready, .blocked:
                return false
            }
        }()
        return .init(
            startStopDisabled: !isRecording
                && (isCaptureLifecycleWorking || isRecordingPreflightBlockingStart),
            testDisabled: isRecording || isRunningTestRecording || isCaptureLifecycleWorking,
            muteDisabled: false
        )
    }

    static func elapsedText(startedAt: Date?, now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(startedAt ?? now)))
        return String(format: "%02d:%02d:%02d", seconds / 3_600, (seconds / 60) % 60, seconds % 60)
    }
}

extension RecoveryCenterSnapshot {
    var dashboardAcknowledgmentKey: String? {
        guard presentation.stateText != "Publish failed", !items.isEmpty,
              items.count == presentation.retainedLocalCount,
              items.allSatisfy({ $0.state == .needsAttention }) else { return nil }
        return items.map { $0.id.uuidString }.sorted().joined(separator: ",")
    }
}


extension RecordingPublicationPresentation {
    var dashboardRetainedCount: Int { waitingCount + needsAttentionCount }
}
