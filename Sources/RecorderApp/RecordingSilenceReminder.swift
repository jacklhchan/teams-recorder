import Foundation

enum RecordingSilenceClock {
    private static let origin = ContinuousClock.now

    static var now: TimeInterval {
        let elapsed = origin.duration(to: .now).components
        return Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
    }
}

/// Observes source PCM before mixing and padding. Missing packets cannot establish silence.
struct RecordingSilenceEvidence {
    private struct Input {
        var lastPacket: TimeInterval?
        var quietSince: TimeInterval?

        mutating func observe(quiet: Bool, at now: TimeInterval) {
            if !quiet {
                quietSince = nil
            } else if quietSince == nil || !isFresh(at: now) {
                quietSince = now
            }
            lastPacket = now
        }

        func isFresh(at now: TimeInterval) -> Bool {
            guard let lastPacket else { return false }
            return now >= lastPacket && now - lastPacket <= 2
        }
    }

    private var system = Input()
    private var microphone = Input()

    mutating func observe(_ block: AudioFrameBlock, at now: TimeInterval) {
        // Peak below -55 dBFS on both channels. NaN/Inf also break the interval.
        let peakLimit: Float = 0.00177828
        let quiet = block.frameCount > 0
            && block.left.allSatisfy { abs($0) < peakLimit }
            && block.right.allSatisfy { abs($0) < peakLimit }
        switch block.source {
        case .system: system.observe(quiet: quiet, at: now)
        case .microphone: microphone.observe(quiet: quiet, at: now)
        }
    }

    func quietSince(at now: TimeInterval) -> TimeInterval? {
        guard system.isFresh(at: now), microphone.isFresh(at: now),
              let s = system.quietSince, let m = microphone.quietSince else { return nil }
        return max(s, m)
    }
}

struct RecordingSilenceEpisode: Equatable {
    let epoch: UInt64
    let quietSince: TimeInterval
}

struct RecordingSilenceMonitor {
    enum Action: Equatable {
        case idle
        case remind(RecordingSilenceEpisode, secondsLeft: Int?)
        case stop(RecordingSilenceEpisode)
    }
    private var episode: RecordingSilenceEpisode?
    private var presentedAt: TimeInterval?
    private var lastVisibleAt: TimeInterval?
    private var suppressed = false

    mutating func update(_ current: RecordingSilenceEpisode?, now: TimeInterval,
                         threshold: TimeInterval, autoStop: Bool) -> Action {
        if episode != current {
            episode = current
            presentedAt = nil
            lastVisibleAt = nil
            suppressed = false
        }
        guard let current, !suppressed, now - current.quietSince >= threshold else { return .idle }
        guard autoStop else { return .remind(current, secondsLeft: nil) }
        guard let presentedAt, let lastVisibleAt, now - lastVisibleAt <= 3 else { return .remind(current, secondsLeft: 60) }
        let remaining = max(0, Int(ceil(presentedAt + 60 - now)))
        if remaining > 0 { return .remind(current, secondsLeft: remaining) }
        suppressed = true
        return .stop(current)
    }

    mutating func observePresentation(_ shown: RecordingSilenceEpisode, visible: Bool, at now: TimeInterval) {
        guard shown == episode else { return }
        guard visible else {
            presentedAt = nil
            lastVisibleAt = nil
            return
        }
        if lastVisibleAt.map({ now - $0 > 3 }) ?? true { presentedAt = now }
        lastVisibleAt = now
    }

    mutating func keepRecording(_ shown: RecordingSilenceEpisode) {
        guard shown == episode else { return }
        suppressed = true
    }
}

struct RecordingSilenceReminder: Equatable {
    let episode: RecordingSilenceEpisode
    let minutes: Int
    let secondsLeft: Int?
}
