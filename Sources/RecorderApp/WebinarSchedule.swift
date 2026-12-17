import Foundation

struct WebinarDeadline: Equatable {
    enum Decision { case wait, start, busy, expired }
    let start: Date

    func evaluate(at now: Date, busy: Bool) -> Decision {
        if now < start { return .wait }
        // Never start an unrelated session after a long sleep or clock jump.
        if now.timeIntervalSince(start) > 60 { return .expired }
        return busy ? .busy : .start
    }
}

struct WebinarSchedule: Identifiable {
    let id = UUID()
    let window: WebinarWindow
    let deadline: WebinarDeadline
}

/// Keep a one-shot schedule alive across view changes. Never re-arm stale
/// process/window IDs after a relaunch, and never wake a closed laptop.
final class WebinarActivity {
    private let token = ProcessInfo.processInfo.beginActivity(
        options: [.idleSystemSleepDisabled, .userInitiated], reason: "Scheduled webinar recording"
    )
    deinit { ProcessInfo.processInfo.endActivity(token) }
}

struct WebinarRoute: Equatable {
    let codex: Bool
    let dot: Bool
    let privacy: Bool

    var title: String {
        guard codex else { return "Local recording" }
        return (dot ? "Astra → Dot" : "Astra only") + (privacy ? " (paused)" : "")
    }

    var detail: String {
        guard codex else { return "Local recording. Automatic Astra transcription is off." }
        let route = dot ? "Astra transcribes audio after Stop. Only the Astra transcript goes to Dot."
                        : "Astra transcribes audio after Stop. Automatic Dot delivery is off."
        return privacy ? "Privacy Mode pauses uploads until you turn it off. " + route : route
    }
}
