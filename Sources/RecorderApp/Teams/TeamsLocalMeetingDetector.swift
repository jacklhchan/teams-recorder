enum TeamsLocalMeetingDetectionState: Equatable, Sendable {
    case waiting
    case confirming(secondsRemaining: Int)
    case detected(TeamsWindowConfidence)
    case ending(secondsRemaining: Int)
    case ambiguous
    case windowUnavailable
}

enum TeamsLocalMeetingObservation: Equatable, Sendable {
    case resolved(TeamsWindowResolution)
    case unknown
}

struct TeamsLocalMeetingUpdate: Equatable, Sendable {
    let state: TeamsLocalMeetingDetectionState
    let meetingTransition: Bool?
}

struct TeamsLocalMeetingDetector {
    private let confirmObservations: Int
    private let endObservations: Int
    private var candidateIdentity: TeamsWindowIdentity?
    private var positiveCount = 0
    private var missingCount = 0
    private var meetingIsDetected = false
    private var observedCallAudio = false
    private(set) var state: TeamsLocalMeetingDetectionState = .waiting

    init(confirmObservations: Int = 3, endObservations: Int = 30) {
        precondition(confirmObservations > 0 && endObservations > 0)
        self.confirmObservations = confirmObservations
        self.endObservations = endObservations
    }

    mutating func observe(
        _ observation: TeamsLocalMeetingObservation,
        isRecording: Bool = false
    ) -> TeamsLocalMeetingUpdate {
        switch observation {
        case .unknown:
            return update()
        case .resolved(.ambiguous):
            guard !meetingIsDetected else { return update() }
            clearCandidate()
            state = .ambiguous
            return update()
        case .resolved(.waiting):
            // A hidden/minimized/sharing window is not evidence that a call ended.
            // Keep the detected session latched until it returns or is explicitly reset.
            if meetingIsDetected && isRecording {
                missingCount = 0
                state = .windowUnavailable
                return update()
            }
            return observeMissingWindow()
        case .resolved(.ready(let match)):
            return observeReadyWindow(match)
        }
    }

    /// The picker resolves a video target. Automation also needs evidence of a
    /// call, since chat pop-outs can have the exact same dimensions as a call.
    mutating func observeScan(_ scan: TeamsWindowRefreshOutcome, isRecording: Bool) -> TeamsLocalMeetingUpdate {
        guard case .resolved(let resolution, let windows, let audio) = scan else {
            missingCount = 0
            if !meetingIsDetected { clearCandidate(); state = .waiting }
            return update()
        }
        if case .ambiguous = resolution {
            missingCount = 0
            return observe(.resolved(resolution), isRecording: isRecording)
        }
        if case .ready(let match) = resolution {
            let title = match.window.title
            if !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               !TeamsMeetingWindowResolver.isUtilityOrPrejoinTitle(title),
               (audio == .duplex || TeamsMeetingWindowResolver.hasExplicitCallTitle(title)
                || (meetingIsDetected && candidateIdentity == match.window.identity)) {
                if meetingIsDetected { candidateIdentity = match.window.identity }
                let result = observeReadyWindow(match)
                if meetingIsDetected && (audio == .duplex || audio == .active) { observedCallAudio = true }
                return result
            }
        }
        guard meetingIsDetected else {
            clearCandidate()
            state = .waiting
            return update()
        }
        // A disappeared call window is ambiguous on macOS: minimizing, sharing
        // and a failed scan must preserve the current recording or skipped meeting.
        let previous = windows.first { $0.identity == candidateIdentity }
        let navigation = windows.contains { $0.isOnScreen && $0.layer == 0 && TeamsMeetingWindowResolver.isNavigationTitle($0.title) }
        let returnedToNavigation = previous.map { $0.isOnScreen && TeamsMeetingWindowResolver.isNavigationTitle($0.title) } ?? false
        let hasPossibleCallWindow = windows.contains {
            $0.layer == 0 && !TeamsMeetingWindowResolver.isUtilityOrPrejoinTitle($0.title)
                && $0.frame.width >= TeamsMeetingWindowResolver.minimumWidth && $0.frame.height >= TeamsMeetingWindowResolver.minimumHeight
        }
        let hasStoppedIO = audio == .idle || (audio == .unregistered && observedCallAudio)
        if hasStoppedIO, navigation, !hasPossibleCallWindow, returnedToNavigation || previous == nil {
            // For a skipped/countdown meeting, seeing the very same window switch
            // back to Teams navigation is an explicit boundary for the next call.
            if returnedToNavigation && !isRecording { return finishDetectedMeeting() }
            return observeMissingWindow()
        }
        missingCount = 0
        state = .windowUnavailable
        return update()
    }

    mutating func reset() -> TeamsLocalMeetingUpdate {
        clearCandidate()
        missingCount = 0
        meetingIsDetected = false
        observedCallAudio = false
        state = .waiting
        return update()
    }

    private mutating func observeReadyWindow(
        _ match: TeamsWindowMatch
    ) -> TeamsLocalMeetingUpdate {
        missingCount = 0
        if meetingIsDetected {
            state = .detected(match.confidence)
            return update()
        }

        if candidateIdentity == match.window.identity {
            positiveCount += 1
        } else {
            candidateIdentity = match.window.identity
            positiveCount = 1
        }

        guard positiveCount >= confirmObservations else {
            state = .confirming(
                secondsRemaining: confirmObservations - positiveCount
            )
            return update()
        }

        meetingIsDetected = true
        state = .detected(match.confidence)
        return update(transition: true)
    }

    private mutating func observeMissingWindow() -> TeamsLocalMeetingUpdate {
        guard meetingIsDetected else {
            clearCandidate()
            state = .waiting
            return update()
        }

        missingCount += 1
        guard missingCount >= endObservations else {
            state = .ending(secondsRemaining: endObservations - missingCount)
            return update()
        }

        return finishDetectedMeeting()
    }

    private mutating func finishDetectedMeeting() -> TeamsLocalMeetingUpdate {
        clearCandidate()
        missingCount = 0
        meetingIsDetected = false
        observedCallAudio = false
        state = .waiting
        return update(transition: false)
    }

    private mutating func clearCandidate() {
        candidateIdentity = nil
        positiveCount = 0
    }

    private func update(transition: Bool? = nil) -> TeamsLocalMeetingUpdate {
        TeamsLocalMeetingUpdate(state: state, meetingTransition: transition)
    }
}
