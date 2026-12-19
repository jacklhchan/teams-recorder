import CryptoKit
import Darwin
import Foundation

extension MeetingLanguage: Codable {}

enum TeamsPostMeetingStage: String, Codable, Sendable {
    case pending, transcribing, ready, needsAttention, completed, skipped

    fileprivate func allows(_ next: Self) -> Bool {
        if self == next { return true }
        switch self {
        case .pending, .needsAttention:
            return [.pending, .transcribing, .ready, .needsAttention, .skipped].contains(next)
        case .transcribing:
            return [.pending, .ready, .needsAttention, .skipped].contains(next)
        case .ready:
            return [.pending, .completed, .needsAttention, .skipped].contains(next)
        case .completed, .skipped:
            return false
        }
    }
}

struct PostMeetingFileIdentity: Codable, Equatable, Sendable {
    let device: dev_t
    let inode: ino_t
    let birthSeconds: Int
    let birthNanoseconds: Int

    init?(_ url: URL, kind: mode_t) {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        self.init(info, kind: kind)
    }

    init?(_ info: stat, kind: mode_t) {
        guard info.st_mode & S_IFMT == kind,
              kind != S_IFREG || info.st_nlink == 1 else { return nil }
        device = info.st_dev
        inode = info.st_ino
        birthSeconds = info.st_birthtimespec.tv_sec
        birthNanoseconds = info.st_birthtimespec.tv_nsec
    }
}

struct ManualAstraInput: Equatable, Sendable {
    let folder: PostMeetingFileIdentity
    let media: PostMeetingFileIdentity
    let revision: PostMeetingAudioRevision

    // Run off the main actor. Use the same opened file for both identity
    // checks and the hash, even if a sync provider replaces the path.
    func digest(at url: URL) throws -> String {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw PostMeetingQueueError.unavailableStore }
        defer { close(fd) }
        func matches() -> Bool {
            var info = stat()
            return fstat(fd, &info) == 0 && PostMeetingFileIdentity(info, kind: S_IFREG) == media
                && PostMeetingAudioRevision(info) == revision
        }
        guard matches() else { throw PostMeetingQueueError.invalidTransition }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        var hash = SHA256()
        while let chunk = try handle.read(upToCount: 1_048_576), !chunk.isEmpty {
            try Task.checkCancellation()
            hash.update(data: chunk)
        }
        guard matches() else { throw PostMeetingQueueError.invalidTransition }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    init?(session: RecordingSession) {
        var info = stat()
        guard session.metadata.source.isPostMeetingSource,
              let folder = PostMeetingFileIdentity(session.folderURL, kind: S_IFDIR),
              lstat(session.recordingURL.path, &info) == 0,
              let media = PostMeetingFileIdentity(info, kind: S_IFREG) else { return nil }
        self.folder = folder
        self.media = media
        revision = PostMeetingAudioRevision(info)
    }
}

struct TeamsPostMeetingJob: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let folderURL: URL
    let recordingURL: URL
    let language: MeetingLanguage
    let createdAt: Date
    let meetingStart: Date
    let timezoneID: String
    var stage: TeamsPostMeetingStage
    var errorMessage: String?
    var notes: TeamsNotesState? = nil
    // Missing on pre-411 jobs. Bind routing to the opt-in active when the meeting started.
    var codexAuthorization: Double? = nil
    var manualDotRevision: PostMeetingAudioRevision? = nil
    var preparedDotID: String? = nil
    // Shared version anchor. Only a successful Astra callback may populate it.
    var astraCommitSHA: String? = nil
    var astraMediaRevision: PostMeetingAudioRevision? = nil
    var pendingDotSHA: String? = nil
    var dotRequestID: String? = nil
    let workspaceURL: URL
    let workspaceIdentity: PostMeetingFileIdentity
    let folderIdentity: PostMeetingFileIdentity
    let recordingIdentity: PostMeetingFileIdentity
    let recordingRevision: PostMeetingAudioRevision?
    var verifiedMediaSHA: String? = nil
    // Older queue records are all Teams jobs.
    var source: RecordingSource? = nil
    var isWebinar: Bool { source == .webinar }

    func reviewTranscript() throws -> String {
        if isWebinar {
            guard let original = try TeamsPostMeetingTranscriptSource.originalAstra(in: folderURL) else {
                throw DotSharingError.unavailable
            }
            return original.text
        }
        let snapshot = try TeamsPostMeetingTranscriptSource.reviewDocument(in: folderURL)
        guard let text = String(data: snapshot.data, encoding: .utf8) else { throw DotSharingError.unavailable }
        return text
    }

    func manualAstraDigest(folder: URL, recording: URL, since: Double, codex: Double) -> String? {
        guard folder.standardizedFileURL.path == folderURL.path, recording.standardizedFileURL.path == recordingURL.path,
              [.ready, .pending, .needsAttention].contains(stage), dotRequestID == nil, preparedDotID == nil,
              codexAuthorization == codex, since >= codex, codex > 0,
              meetingStart.timeIntervalSince1970 >= since, createdAt.timeIntervalSince1970 >= since else { return nil }
        return verifiedMediaSHA
    }
}

private enum PostMeetingQueueError: LocalizedError {
    case unavailableStore, missingJob, invalidTransition
    var errorDescription: String? {
        switch self {
        case .unavailableStore: "The post-meeting queue could not be read."
        case .missingJob: "This meeting is outside the current queue."
        case .invalidTransition: "This meeting's review decision has already changed."
        }
    }
}

@MainActor
final class TeamsPostMeetingQueue {
    private let storeURL: URL
    private var didRecoverInterruptedJobs = false

    init(storeURL: URL) {
        self.storeURL = storeURL
    }

    func jobs(in workspace: URL) -> [TeamsPostMeetingJob] {
        let root = workspace.resolvingSymlinksInPath().standardizedFileURL
        return ((try? readJobs()) ?? []).filter { $0.workspaceURL.path == root.path }
    }

    func next(in workspace: URL) -> TeamsPostMeetingJob? {
        jobs(in: workspace).first { $0.stage == .pending }
    }

    @discardableResult
    func enqueue(
        completion: RecordingPublicationCompleted, workspace: URL, enabled: Bool,
        language: MeetingLanguage, enabledSince: Date? = nil, codexSince: Double? = nil
    ) throws -> Bool {
        guard enabled, completion.source.isPostMeetingSource,
              workspace.isFileURL, completion.folderURL.isFileURL, completion.recordingURL.isFileURL else { return false }
        let root = workspace.resolvingSymlinksInPath().standardizedFileURL
        let suppliedFolder = completion.folderURL.standardizedFileURL
        let suppliedRecording = completion.recordingURL.standardizedFileURL
        guard suppliedFolder.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path == root.path,
              suppliedRecording.deletingLastPathComponent().path == suppliedFolder.path else { return false }
        let folder = root.appendingPathComponent(suppliedFolder.lastPathComponent, isDirectory: true)
        let media = folder.appendingPathComponent(suppliedRecording.lastPathComponent)
        guard let workspaceID = PostMeetingFileIdentity(root, kind: S_IFDIR),
              let folderID = PostMeetingFileIdentity(folder, kind: S_IFDIR),
              let mediaSnapshot = Self.mediaSnapshot(at: media) else { return false }
        let zone = TimeZone.current.identifier
        let started = completion.health.startedAt ?? DotShareDraft.recordingStart(
            for: RecordingSessionStore.session(for: folder, recordingURL: media), timeZoneID: zone
        )
        guard let started, enabledSince.map({ started >= $0 }) ?? true else { return false }
        let authorization = codexSince.flatMap { $0 > 0 && started.timeIntervalSince1970 >= $0 ? $0 : nil }
        // Webinars must never fall back to the saved provider or completed live captions.
        guard completion.source != .webinar || authorization != nil else { return false }
        var records = try readJobs()
        guard !records.contains(where: { $0.id == completion.itemID }) else { return false }
        records.append(.init(id: completion.itemID, folderURL: folder, recordingURL: media,
                             language: completion.source == .webinar ? .mandarin : language,
                             createdAt: Date(), meetingStart: started, timezoneID: zone, stage: .pending,
                             codexAuthorization: authorization,
                             workspaceURL: root, workspaceIdentity: workspaceID,
                             folderIdentity: folderID, recordingIdentity: mediaSnapshot.identity,
                             recordingRevision: mediaSnapshot.revision, verifiedMediaSHA: completion.verifiedMediaSHA,
                             source: completion.source))
        try save(records)
        return true
    }

    private static func mediaSnapshot(at url: URL) -> (identity: PostMeetingFileIdentity, revision: PostMeetingAudioRevision)? {
        var info = stat()
        guard lstat(url.path, &info) == 0, let identity = PostMeetingFileIdentity(info, kind: S_IFREG) else { return nil }
        return (identity, PostMeetingAudioRevision(info))
    }

    func jobIsCurrent(_ job: TeamsPostMeetingJob, in workspace: URL) -> Bool {
        let root = workspace.resolvingSymlinksInPath().standardizedFileURL
        return job.workspaceURL.path == root.path
            && job.folderURL.deletingLastPathComponent().path == root.path
            && job.recordingURL.deletingLastPathComponent().path == job.folderURL.path
            && PostMeetingFileIdentity(root, kind: S_IFDIR) == job.workspaceIdentity
            && PostMeetingFileIdentity(job.folderURL, kind: S_IFDIR) == job.folderIdentity
            && PostMeetingFileIdentity(job.recordingURL, kind: S_IFREG) == job.recordingIdentity
    }

    func setStage(_ stage: TeamsPostMeetingStage, for id: UUID, in workspace: URL, errorMessage: String? = nil,
                  queuedNotes: TeamsNotesState? = nil, pendingDotSHA: String? = nil, astraSHA: String? = nil) throws {
        let root = workspace.resolvingSymlinksInPath().standardizedFileURL
        var records = try readJobs()
        guard let index = records.firstIndex(where: { $0.id == id && $0.workspaceURL.path == root.path }) else {
            throw PostMeetingQueueError.missingJob
        }
        guard records[index].stage.allows(stage) else { throw PostMeetingQueueError.invalidTransition }
        if stage == .ready, records[index].stage != .ready {
            records[index].notes = queuedNotes
            records[index].pendingDotSHA = pendingDotSHA
            if records[index].codexAuthorization != nil, let sha = astraSHA ?? pendingDotSHA {
                records[index].astraCommitSHA = sha
                records[index].astraMediaRevision = Self.mediaSnapshot(at: records[index].recordingURL)?.revision
            }
        }
        records[index].stage = stage
        records[index].errorMessage = stage == .needsAttention ? errorMessage : nil
        try save(records)
    }

    func dshText(_ item: DSHItem, in workspace: URL, since: Double, codex: Double) throws -> String {
        guard let job = try readJobs().first(where: { $0.id == item.id }),
              job.codexAuthorization == codex, codex > 0, since >= codex,
              job.meetingStart == item.started, job.meetingStart.timeIntervalSince1970 >= since,
              job.createdAt.timeIntervalSince1970 >= since, job.astraCommitSHA == item.digest,
              [.ready, .completed, .skipped].contains(job.stage), jobIsCurrent(job, in: workspace),
              let revision = job.astraMediaRevision, Self.mediaSnapshot(at: job.recordingURL)?.revision == revision,
              let source = try TeamsPostMeetingTranscriptSource.originalAstra(in: job.folderURL),
              source.sha256 == item.digest, jobIsCurrent(job, in: workspace) else { throw DSHFailure.source }
        return source.text
    }

    // Use the app's own successful ASR callback as proof. A transcript or a
    // manifest discovered in the synced folder cannot authorize a new share.
    private struct ManualCommit: Codable {
        let folder: PostMeetingFileIdentity
        let media: PostMeetingFileIdentity
        let revision: PostMeetingAudioRevision
        let mediaSHA: String?
        let sha: String
        let since: Double
        let codex: Double
    }

    private var commitsURL: URL { storeURL.deletingLastPathComponent().appendingPathComponent("manual-astra.json") }

    private func manualCommits() throws -> [ManualCommit] {
        guard FileManager.default.fileExists(atPath: commitsURL.path) else { return [] }
        return try JSONDecoder().decode([ManualCommit].self, from: OwnerOnlyArtifactWriter.readRegularFile(at: commitsURL))
    }

    func rememberManualAstra(session: RecordingSession, revision: TranscriptDocumentRevision,
                             dotSince: Double, codexSince: Double, mediaSHA: String? = nil) throws {
        guard let input = ManualAstraInput(session: session),
              let original = try TeamsPostMeetingTranscriptSource.originalAstra(in: session.folderURL),
              original.sha256 == revision.sha256 else { return }
        var commits = try manualCommits().filter { $0.folder != input.folder && $0.since == dotSince }
        commits.append(.init(folder: input.folder, media: input.media, revision: input.revision, mediaSHA: mediaSHA,
                             sha: revision.sha256, since: dotSince, codex: codexSince))
        try FileManager.default.createDirectory(at: commitsURL.deletingLastPathComponent(),
            withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try OwnerOnlyArtifactWriter.writeAtomically(try JSONEncoder().encode(Array(commits.suffix(64))), to: commitsURL)
    }

    // A manual run can finish before publication recovery creates the post-meeting job.
    // Only a validated, consent-bound job may consume the local commit.
    func reconcileAstra(in workspace: URL, dotSince: Double, codexSince: Double,
                        store: DotShareOutbox, dotEnabledSince: Double? = nil, dotEnabled: Bool = true) throws -> Bool {
        let commits = try manualCommits()
        var records = try readJobs()
        var changed = false
        for index in records.indices {
            let job = records[index]
            guard [.ready, .needsAttention, .pending].contains(job.stage),
                  job.codexAuthorization == codexSince, dotSince >= codexSince, codexSince > 0,
                  job.meetingStart.timeIntervalSince1970 >= dotSince, job.createdAt.timeIntervalSince1970 >= dotSince,
                  job.workspaceURL.path == workspace.resolvingSymlinksInPath().standardizedFileURL.path else { continue }
            let commit = commits.first { $0.folder == job.folderIdentity && $0.media == job.recordingIdentity
                && $0.since == dotSince && $0.codex == codexSince }
            let dotStart = dotEnabledSince ?? dotSince
            let shareDot = dotEnabled && job.meetingStart.timeIntervalSince1970 >= dotStart &&
                job.createdAt.timeIntervalSince1970 >= dotStart
            guard (commit != nil && commit?.sha != job.astraCommitSHA) ||
                    (shareDot && job.stage == .pending && job.dotRequestID == nil),
                  jobIsCurrent(job, in: workspace),
                  let original = try TeamsPostMeetingTranscriptSource.originalAstra(in: job.folderURL) else { continue }
            let folderStart = DotShareDraft.recordingStart(folder: job.folderURL, timeZoneID: job.timezoneID)
            let prior = shareDot && commit == nil
                ? try store.existingAstraRequest(start: job.meetingStart, folderStart: folderStart, text: original.text) : nil
            if prior == nil {
                guard let commit, commit.sha == original.sha256 else { continue }
                let unchanged = job.verifiedMediaSHA.map { $0 == commit.mediaSHA } ?? (commit.revision == job.recordingRevision)
                guard unchanged, Self.mediaSnapshot(at: job.recordingURL)?.revision == commit.revision else {
                    if job.stage != .needsAttention {
                        records[index].stage = .needsAttention
                        records[index].errorMessage = "Recording changed. Automatic sharing was stopped."
                        changed = true
                    }
                    continue
                }
                records[index].manualDotRevision = shareDot ? commit.revision : nil
                records[index].astraCommitSHA = original.sha256
                records[index].astraMediaRevision = commit.revision
            }
            records[index].stage = .ready
            records[index].errorMessage = nil
            if shareDot {
                if let old = job.dotRequestID ?? job.preparedDotID, old != prior {
                    try store.supersede(id: old)
                }
                records[index].preparedDotID = nil
                records[index].dotRequestID = prior
                records[index].pendingDotSHA = prior == nil ? original.sha256 : nil
            }
            changed = true
        }
        if changed { try save(records) }
        return changed
    }

    // Persist the ASR commit digest, never a transcript, in the restartable queue.
    func enqueueAstraForDot(_ job: TeamsPostMeetingJob, workspace: URL, committedSHA: String,
                            dotSince: Double?, codexSince: Double?, instructions: String,
                            store: DotShareOutbox) throws -> String? {
        var records = try readJobs()
        guard job.stage == .ready, job.pendingDotSHA == committedSHA, job.dotRequestID == nil,
              let index = records.firstIndex(where: { $0.id == job.id }), records[index] == job,
              let since = dotSince, let codex = codexSince, since > 0, codex > 0,
              job.codexAuthorization == codex, job.meetingStart.timeIntervalSince1970 >= max(since, codex),
              job.createdAt.timeIntervalSince1970 >= max(since, codex),
              jobIsCurrent(job, in: workspace), try store.sharingAllowed(),
              let original = try TeamsPostMeetingTranscriptSource.originalAstra(in: job.folderURL),
              original.sha256 == committedSHA else { return nil }
        if let manual = job.manualDotRevision {
            guard Self.mediaSnapshot(at: job.recordingURL)?.revision == manual else { return nil }
        }
        let text = original.text
        if let prepared = job.preparedDotID, let prior = try? store.readRequest(id: prepared) {
            guard prior.transcript.utf8.elementsEqual(text.utf8) else { return nil }
            return prepared
        }
        let title = RecordingSession.resolvedDisplayName(
            metadata: RecordingSessionMetadataStoreAdapter().load(in: job.folderURL),
            fallbackFolderName: job.folderURL.lastPathComponent)
        let request = try DotShareRequest.make(title: title, meetingStart: job.meetingStart,
            timeZoneID: job.timezoneID, instructions: instructions, transcript: text,
            meetingKey: DotShareRequest.digest(Data(job.id.uuidString.utf8)))
        guard jobIsCurrent(job, in: workspace), try store.sharingAllowed() else { return nil }
        if let prepared = job.preparedDotID {
            guard prepared == request.id else { return nil }
        } else {
            records[index].preparedDotID = request.id
            try save(records)
        }
        return try store.enqueueAutomatic(request, meetingID: job.id.uuidString, authorizedSince: since).id
    }

    func recordDotRequest(_ id: String, for job: TeamsPostMeetingJob, in workspace: URL) throws {
        var records = try readJobs()
        guard let index = records.firstIndex(where: { $0.id == job.id }), records[index].preparedDotID == id,
              records[index].stage == .ready, records[index].pendingDotSHA == job.pendingDotSHA,
              records[index].folderIdentity == job.folderIdentity, job.pendingDotSHA != nil, jobIsCurrent(job, in: workspace)
        else { throw PostMeetingQueueError.invalidTransition }
        records[index].preparedDotID = nil
        records[index].manualDotRevision = nil
        records[index].pendingDotSHA = nil
        records[index].dotRequestID = id
        try save(records)
    }

    func completeManualHandoff(_ job: TeamsPostMeetingJob, requestID: String?, in workspace: URL) throws {
        var records = try readJobs()
        guard let i = records.firstIndex(where: { $0.id == job.id }), records[i].stage == .ready,
              jobIsCurrent(job, in: workspace), records[i].astraCommitSHA == job.astraCommitSHA else {
            throw PostMeetingQueueError.invalidTransition
        }
        if let requestID { records[i].dotRequestID = requestID }
        records[i].stage = .completed
        try save(records)
    }

    func setNotes(_ notes: TeamsNotesState, for job: TeamsPostMeetingJob, in workspace: URL) throws {
        var records = try readJobs()
        guard let index = records.firstIndex(where: { $0.id == job.id && $0.workspaceURL == job.workspaceURL }),
              records[index].stage == .ready, records[index].folderIdentity == job.folderIdentity,
              job.workspaceURL.path == workspace.resolvingSymlinksInPath().standardizedFileURL.path
        else { throw PostMeetingQueueError.invalidTransition }
        records[index].notes = notes
        try save(records)
    }

    private func readJobs() throws -> [TeamsPostMeetingJob] {
        var info = stat()
        guard lstat(storeURL.path, &info) == 0 else {
            guard errno == ENOENT else { throw PostMeetingQueueError.unavailableStore }
            didRecoverInterruptedJobs = true
            return []
        }
        let data = try OwnerOnlyArtifactWriter.readRegularFile(at: storeURL)
        var jobs = try JSONDecoder().decode([TeamsPostMeetingJob].self, from: data)
        if !didRecoverInterruptedJobs {
            let interrupted = jobs.indices.filter { jobs[$0].stage == .transcribing }
            let unfinished = jobs.indices.filter { jobs[$0].stage == .ready && jobs[$0].notes?.phase == .generating }
            if !interrupted.isEmpty || !unfinished.isEmpty {
                for index in unfinished {
                    jobs[index].notes?.phase = .failed
                    jobs[index].notes?.message = "Notes were interrupted. Retry when ready."
                }
                for index in interrupted { jobs[index].stage = .pending }
                try save(jobs)
            }
            didRecoverInterruptedJobs = true
        }
        return jobs
    }

    private func save(_ jobs: [TeamsPostMeetingJob]) throws {
        try FileManager.default.createDirectory(at: storeURL.deletingLastPathComponent(),
                                               withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try OwnerOnlyArtifactWriter.writeAtomically(try JSONEncoder().encode(jobs), to: storeURL)
    }
}
