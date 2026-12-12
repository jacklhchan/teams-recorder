import Foundation

struct RecordingLiveHealthInput: Equatable {
    let recordingEpoch: UInt64?
    let now: Date
    let expectsSystemAudio: Bool
    let expectsMicrophone: Bool
    let systemLevel: LevelSnapshot
    let microphoneLevel: LevelSnapshot
    let microphoneMuted: Bool
    let clippingEvents: Int
}

enum RecordingLiveHealthWarningCode: Equatable {
    case recordingProtection
    case systemAudioDisconnected
    case systemAudioSilent
    case microphoneSilent
    case clipping
}

struct RecordingLiveHealthWarning: Equatable {
    let code: RecordingLiveHealthWarningCode
    let message: String
}

struct RecordingLiveHealthTracker {
    private static let silenceThreshold: TimeInterval = 10
    private static let systemAudioMessage =
        "No system-audio signal has been detected for 10 seconds."
    private static let microphoneMessage =
        "No microphone signal has been detected for 10 seconds."
    private static let clippingMessage = "Input may be too loud"

    private var recordingEpoch: UInt64?
    private var systemSilentSince: Date?
    private var microphoneSilentSince: Date?

    mutating func update(
        _ input: RecordingLiveHealthInput
    ) -> [RecordingLiveHealthWarning] {
        guard let epoch = input.recordingEpoch else {
            reset()
            return []
        }

        if recordingEpoch != epoch {
            reset()
            recordingEpoch = epoch
        }

        var warnings: [RecordingLiveHealthWarning] = []
        if input.expectsSystemAudio {
            if input.systemLevel.isSilent {
                if systemSilentSince == nil {
                    systemSilentSince = input.now
                }
                if hasReachedThreshold(
                    since: systemSilentSince,
                    now: input.now
                ) {
                    warnings.append(.init(
                        code: .systemAudioSilent,
                        message: Self.systemAudioMessage
                    ))
                }
            } else {
                systemSilentSince = nil
            }
        } else {
            systemSilentSince = nil
        }

        if input.expectsMicrophone, !input.microphoneMuted {
            if input.microphoneLevel.isSilent {
                if microphoneSilentSince == nil {
                    microphoneSilentSince = input.now
                }
                if hasReachedThreshold(
                    since: microphoneSilentSince,
                    now: input.now
                ) {
                    warnings.append(.init(
                        code: .microphoneSilent,
                        message: Self.microphoneMessage
                    ))
                }
            } else {
                microphoneSilentSince = nil
            }
        } else {
            microphoneSilentSince = nil
        }

        if input.clippingEvents >= 3 {
            warnings.append(.init(
                code: .clipping,
                message: Self.clippingMessage
            ))
        }
        return warnings
    }

    private func hasReachedThreshold(
        since: Date?,
        now: Date
    ) -> Bool {
        guard let since else { return false }
        return now.timeIntervalSince(since) >= Self.silenceThreshold
    }

    private mutating func reset() {
        recordingEpoch = nil
        systemSilentSince = nil
        microphoneSilentSince = nil
    }
}
