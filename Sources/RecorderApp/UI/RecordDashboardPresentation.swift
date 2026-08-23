import Foundation

struct RecordDashboardPresentation: Equatable {
    let elapsedText: String
    let startStopDisabled: Bool
    let testDisabled: Bool
    let muteDisabled: Bool

    static func make(
        isRecording: Bool,
        startedAt: Date?,
        now: Date,
        isCaptureLifecycleWorking: Bool,
        isRunningTestRecording: Bool,
        localMicMuted: Bool,
        nativeInputMicMuted: Bool,
        recordingPreflightState: RecordingPreflightState = .idle
    ) -> Self {
        let seconds = max(0, Int(now.timeIntervalSince(startedAt ?? now)))
        let isRecordingPreflightBlockingStart: Bool = {
            switch recordingPreflightState {
            case .checking, .warning:
                return true
            case .idle, .ready, .blocked:
                return false
            }
        }()
        return .init(
            elapsedText: String(
                format: "%02d:%02d:%02d",
                seconds / 3_600,
                (seconds / 60) % 60,
                seconds % 60
            ),
            startStopDisabled: !isRecording
                && (isCaptureLifecycleWorking || isRecordingPreflightBlockingStart),
            testDisabled: isRecording || isRunningTestRecording || isCaptureLifecycleWorking,
            muteDisabled: false
        )
    }
}
