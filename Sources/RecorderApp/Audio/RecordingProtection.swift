import Foundation
import UserNotifications

/// Both streams use host presentation timestamps. Only one supplies mixer
/// input at a time, and no silent spare can mask a functioning primary.
struct TeamsAudioRoute {
    private(set) var usingSpare = false
    private var lastPrimarySignal: TimeInterval?
    private var lastSpare: TimeInterval?

    mutating func accept(spare: Bool, signal: Bool, at now: TimeInterval) -> Bool {
        if lastPrimarySignal == nil { lastPrimarySignal = now }
        if spare {
            lastSpare = now
            if signal, now - (lastPrimarySignal ?? now) >= 2 { usingSpare = true }
        } else {
            if signal { lastPrimarySignal = now }
            if signal || now - (lastSpare ?? now) >= 0.5 { usingSpare = false }
        }
        return usingSpare == spare
    }
}

struct RecordingGrowth {
    private var previous: Int64?
    private var lastChange: TimeInterval = 0

    mutating func stalled(bytes: Int64, at now: TimeInterval) -> Bool {
        if previous != bytes {
            previous = bytes
            lastChange = now
        }
        return now - lastChange >= 15
    }
}

struct CaptureHealthEntry: Codable, Equatable {
    let seconds: Int
    let message: String
    let warning: Bool
}

/// File I/O never waits on the capture callback. Each writer fails independently.
final class ProtectionFiles: @unchecked Sendable {
    enum Track: String { case split = "speech-tracks.caf", spare = "teams-safety.caf" }
    private let session: RecordingPendingSession
    private let queue = DispatchQueue(label: "recorder.protection.files", qos: .utility)
    private let lock = NSLock()
    private var writers: [Track: MixedAudioWriting] = [:]
    private var failed: Set<Track> = []
    private var firstSplitFrame: Int64?
    private var spareEndFrame: Int64?
    private var takeoverTime: TimeInterval?
    private var pendingFrames = 0
    private var closed = false
    private var lastSpare: TimeInterval?
    private var spareActive = false
    private var lastPrimary: TimeInterval?

    init(session: RecordingPendingSession) { self.session = session }

    func submit(_ block: MixedAudioBlock, to track: Track) {
        lock.withLock {
            guard !closed, !failed.contains(track) else { return }
            // Count frames, not callbacks. A 12s pre-roll can arrive in one
            // block, and a fragmented stream can deliver many tiny slices.
            guard pendingFrames + block.left.count <= 48_000 * 20 else { failed.insert(track); return }
            pendingFrames += block.left.count
            queue.async { [self] in
                defer { lock.withLock { pendingFrames -= block.left.count } }
                do {
                    if writers[track] == nil {
                        try RecordingPendingStore(root: session.displayURL.deletingLastPathComponent())
                            .validateRetainedSession(session)
                        let url = session.displayURL.appendingPathComponent(track.rawValue)
                        var info = stat()
                        guard lstat(url.path, &info) != 0, errno == ENOENT else { throw CocoaError(.fileWriteFileExists) }
                        writers[track] = try AACMixedAudioWriter.safetyWriter(url: url)
                    }
                    guard let writer = writers[track] else { throw CocoaError(.fileWriteUnknown) }
                    if track == .split {
                        if firstSplitFrame == nil { firstSplitFrame = block.startFrame }
                        try writer.write(block)
                    } else {
                        try appendSpare(block, to: writer)
                    }
                } catch {
                    lock.withLock { _ = failed.insert(track) }
                }
            }
        }
    }

    // The spare starts after pre-roll and may restart. Preserve its host
    // timestamp offset; never collapse a dropout or append a packet twice.
    private func appendSpare(_ block: MixedAudioBlock, to writer: MixedAudioWriting) throws {
        var cursor = spareEndFrame ?? firstSplitFrame ?? block.startFrame
        let end = block.startFrame + Int64(block.left.count)
        guard end > cursor else { return }
        guard block.startFrame <= cursor + 48_000 * 60 else { throw CocoaError(.fileWriteUnknown) }
        while cursor < block.startFrame {
            let length = min(48_000, Int(block.startFrame - cursor))
            try writer.write(.silence(startFrame: cursor, frameCount: length))
            cursor += Int64(length)
        }
        let skip = Int(cursor - block.startFrame)
        if skip == 0 { try writer.write(block) }
        else {
            try writer.write(.init(startFrame: cursor, left: Array(block.left.dropFirst(skip)),
                                   right: Array(block.right.dropFirst(skip))))
        }
        spareEndFrame = end
    }

    var backupSince: TimeInterval? { lock.withLock { takeoverTime } }

    func observe(spare: Bool, usingSpare: Bool, at now: TimeInterval) {
        lock.withLock {
            if spare { lastSpare = now } else { lastPrimary = now }
            if usingSpare != spareActive { takeoverTime = usingSpare ? now : nil }
            spareActive = usingSpare
        }
    }

    var status: (primary: TimeInterval?, spare: TimeInterval?, usingSpare: Bool, failed: Bool) {
        lock.withLock { (lastPrimary, lastSpare, spareActive, !failed.isEmpty) }
    }

    func finish(entries: [CaptureHealthEntry]) async -> [CaptureHealthEntry] {
        await withCheckedContinuation { done in
            lock.withLock {
                closed = true
                queue.async { [self] in
                    for (track, writer) in writers {
                        do { try writer.close() } catch { lock.withLock { _ = failed.insert(track) } }
                    }
                    writers = [:]
                    var report = entries
                    for track in lock.withLock({ failed }) {
                        report.append(.init(seconds: entries.last?.seconds ?? 0,
                                            message: "Incomplete track · " + track.rawValue, warning: true))
                    }
                    do {
                        try OwnerOnlyArtifactWriter.writeAtomically(JSONEncoder().encode(report),
                            named: "audio-health.json", in: session.fileDescriptor)
                    } catch {
                        report.append(.init(seconds: entries.last?.seconds ?? 0,
                                            message: "Could not save audio health history", warning: true))
                    }
                    done.resume(returning: report)
                }
            }
        }
    }
}

struct RecordingAlertCooldown {
    private var until = [String: TimeInterval]()

    mutating func messages(_ issues: [String], previous: Set<String>, at now: TimeInterval) -> [String] {
        let messages = issues.filter { !previous.contains($0) && now >= (until[$0] ?? 0) }
        for message in messages { until[message] = now + 60 }
        return messages
    }
}

enum RecordingAlerts {
    static let category = "recorder.audio-health"
    static let key = "recordingHealthAlerts"
    static let statusKey = "recordingHealthAuthorization"

    @MainActor
    static func checkAuthorization(defaults: UserDefaults, request: () async -> Bool) async {
        guard defaults.bool(forKey: key) else { return }
        let granted = await request()
        defaults.set(granted ? "allowed" : "denied", forKey: statusKey)
        if !granted { defaults.set(false, forKey: key) }
    }

    static func content(stopped: Bool = false) -> UNNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = "Recorder · Check audio"
        content.body = stopped
            ? "Recording stopped unexpectedly. Check the saved audio before restarting."
            : "Audio capture or storage needs attention. Check Recorder for details."
        content.categoryIdentifier = category
        return content
    }

    static func postMeetingFailureContent() -> UNNotificationContent {
        let content = UNMutableNotificationContent()
        content.categoryIdentifier = category
        content.title = "Recorder · Meeting processing needs attention"
        content.body = "Open Recorder to check recording recovery, transcription or Dot delivery."
        return content
    }

    static func notifyPostMeetingFailure(id: UUID, defaults: UserDefaults) {
        guard PostMeetingNotifications.hasNotificationHost, defaults.bool(forKey: key) else { return }
        let request = UNNotificationRequest(identifier: "recorder.processing." + id.uuidString,
            content: postMeetingFailureContent(), trigger: nil)
        UNUserNotificationCenter.current().add(request, withCompletionHandler: nil)
    }

    static func notify(stopped: Bool = false) {
        guard PostMeetingNotifications.hasNotificationHost,
              UserDefaults.standard.bool(forKey: key) else { return }
        let request = UNNotificationRequest(identifier: category, content: content(stopped: stopped), trigger: nil)
        UNUserNotificationCenter.current().add(request, withCompletionHandler: nil)
    }
}

@MainActor
final class RecordingProtection {
    let files: ProtectionFiles
    var opening: TimeInterval = 0
    private let started: TimeInterval
    private let session: RecordingPendingSession
    private let receive: (AudioFrameBlock) -> Void
    private var events = [CaptureHealthEntry(seconds: 0, message: "Recording started", warning: false)]
    private var currentIssues = Set<String>()
    private var growth = RecordingGrowth()
    private var spare: TeamsSafetyStream?
    private weak var source: ScreenCaptureSource?
    private var app: CaptureApplication?
    private var attempts = 0
    private var attemptedAt: TimeInterval?
    private var cooldown = RecordingAlertCooldown()
    private var disconnected = false

    init(session: RecordingPendingSession, now: TimeInterval, receive: @escaping (AudioFrameBlock) -> Void) {
        self.session = session
        files = ProtectionFiles(session: session)
        started = now
        self.receive = receive
    }

    func connect(_ source: ScreenCaptureSource, application: CaptureApplication) {
        self.source = source
        app = application
        disconnected = false
        attempts = 0
        startSpare(at: RecordingSilenceClock.now)
    }

    private func startSpare(at now: TimeInterval) {
        stopStream()
        attempts += 1
        attemptedAt = now
        guard let app, let process = source?.pinnedTeamsProcess(for: app), !process.isTerminated else { return }
        let tap = TeamsSafetyStream(application: app, process: process, receive: receive) { [weak self] tap, denied in
            guard let self, self.spare === tap else { return }
            self.stopStream()
            if denied { self.attempts = 2 }
        }
        spare = tap
        Task { await tap.start() }
    }

    func stopStream() {
        spare?.stop()
        spare = nil
    }

    func disconnect() {
        disconnected = true
        stopStream()
    }

    private func record(_ message: String, at now: TimeInterval, warning: Bool = false) {
        guard events.count < 2000 else { return }
        events.append(.init(seconds: max(0, Int(now - started + opening)), message: message, warning: warning))
    }

    func tick(at now: TimeInterval, teamsWarning: RecordingLiveHealthWarning?) -> RecordingLiveHealthWarning? {
        let info = files.status
        var issues: [String] = []
        var fileStat = stat()
        let bytes = fstatat(session.fileDescriptor, "recording.audio-backup.caf", &fileStat, AT_SYMLINK_NOFOLLOW) == 0
            ? fileStat.st_size : 0
        if growth.stalled(bytes: bytes, at: now) { issues.append("Audio file has not grown for 15s. Check storage.") }
        if info.failed { issues.append("An extra audio track could not be saved.") }
        if !disconnected, now - (info.primary ?? started) >= 5 {
            issues.append("Primary Teams capture stopped delivering audio.")
        }
        if info.usingSpare && !disconnected { issues.append("Using backup Teams audio.") }
        if let attemptedAt, !disconnected, now - attemptedAt >= 8,
           spare == nil || now - (info.spare ?? started) >= 5 {
            if attempts < 2 {
                record("Restarting backup capture", at: now)
                startSpare(at: now)
            } else { issues.append("Teams backup unavailable. Check capture permission.") }
        }
        let secondary = issues.first
        if let teamsWarning { issues.insert(teamsWarning.message, at: 0) }
        let updated = Set(issues)
        for issue in issues where !currentIssues.contains(issue) { record(issue, at: now, warning: true) }
        if !currentIssues.isEmpty, updated.isEmpty { record("Audio checks recovered", at: now) }
        let alerts = cooldown.messages(issues, previous: currentIssues, at: now)
        if !alerts.isEmpty { RecordingAlerts.notify() }
        currentIssues = updated
        return secondary.map { .init(code: .recordingProtection, message: $0) }
    }

    func finish(at now: TimeInterval) async -> [CaptureHealthEntry] {
        stopStream()
        record("Recording ended", at: now)
        return await files.finish(entries: events)
    }
}
