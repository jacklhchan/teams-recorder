import Foundation

/// A closed window is not a quit. Explicit quit must never tear down a writer
/// whose local file is still being recorded or finalized.
enum RecorderTerminationState: Equatable {
    case ready
    case starting
    case recording
    case finalizing

    static func make(isRecording: Bool, isFinalizing: Bool, isStarting: Bool) -> Self {
        if isFinalizing { return .finalizing }
        if isRecording { return .recording }
        if isStarting { return .starting }
        return .ready
    }
}
