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
    var preparedDotID: String? = nil
    var pendingDotSHA: String? = nil
    var dotRequestID: String? = nil
    let workspaceURL: URL
    let workspaceIdentity: PostMeetingFileIdentity
    let folderIdentity: PostMeetingFileIdentity
    let recordingIdentity: PostMeetingFileIdentity
    let recordingRevision: PostMeetingAudioRevision?
}

private enum PostMeetingQueueError: LocalizedError {
    case unavailableStore, missingJob, invalidTransition
    var errorDescription: String? {
        switch self {
        case .unavailableStore: "The Teams post-meeting queue could not be read."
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
        guard enabled, completion.source == .teamsAutomatic,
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
        var records = try readJobs()
        guard !records.contains(where: { $0.id == completion.itemID }) else { return false }
        records.append(.init(id: completion.itemID, folderURL: folder, recordingURL: media, language: language,
                             createdAt: Date(), meetingStart: started, timezoneID: zone, stage: .pending,
                             codexAuthorization: codexSince.flatMap { $0 > 0 && started.timeIntervalSince1970 >= $0 ? $0 : nil },
                             workspaceURL: root, workspaceIdentity: workspaceID,
                             folderIdentity: folderID, recordingIdentity: mediaSnapshot.identity,
                             recordingRevision: mediaSnapshot.revision))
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
                  queuedNotes: TeamsNotesState? = nil, pendingDotSHA: String? = nil) throws {
        let root = workspace.resolvingSymlinksInPath().standardizedFileURL
        var records = try readJobs()
        guard let index = records.firstIndex(where: { $0.id == id && $0.workspaceURL.path == root.path }) else {
            throw PostMeetingQueueError.missingJob
        }
        guard records[index].stage.allows(stage) else { throw PostMeetingQueueError.invalidTransition }
        if stage == .ready, records[index].stage != .ready {
            records[index].notes = queuedNotes
            records[index].pendingDotSHA = pendingDotSHA
        }
        records[index].stage = stage
        records[index].errorMessage = stage == .needsAttention ? errorMessage : nil
        try save(records)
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
              TeamsPostMeetingTranscriptSource.resolve(in: job.folderURL) == .canonical else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let manifest = try decoder.decode(TranscriptionPublicationManifest.self,
            from: TranscriptionArtifactPublisher.readQualityManifest(in: job.folderURL))
        let snapshot = try SecureTranscriptDocumentReader().readCanonical(in: job.folderURL, allowLegacy: false)
        guard manifest.model == "gpt-6.3-astra", manifest.reasoningEffort == "high",
              snapshot.revision.sha256 == committedSHA,
              let text = String(data: snapshot.data, encoding: .utf8), manifest.quality?.matches(text) == true
        else { return nil }
        if let prepared = job.preparedDotID, let prior = try? store.readRequest(id: prepared) {
            guard prior.transcript.utf8.elementsEqual(text.utf8) else { return nil }
            return prepared
        }
        let title = RecordingSession.resolvedDisplayName(
            metadata: RecordingSessionMetadataStoreAdapter().load(in: job.folderURL),
            fallbackFolderName: job.folderURL.lastPathComponent)
        let request = try DotShareRequest.make(title: title, meetingStart: job.meetingStart,
            timeZoneID: job.timezoneID, instructions: instructions, transcript: text)
        guard jobIsCurrent(job, in: workspace), try store.sharingAllowed() else { return nil }
        if let prepared = job.preparedDotID {
            guard prepared == request.id else { return nil }
        } else {
            records[index].preparedDotID = request.id
            try save(records)
        }
        return try store.enqueue(request).id
    }

    func recordDotRequest(_ id: String, for job: TeamsPostMeetingJob, in workspace: URL) throws {
        var records = try readJobs()
        guard let index = records.firstIndex(where: { $0.id == job.id }), records[index].preparedDotID == id,
              records[index].stage == .ready, records[index].pendingDotSHA == job.pendingDotSHA,
              records[index].folderIdentity == job.folderIdentity, job.pendingDotSHA != nil, jobIsCurrent(job, in: workspace)
        else { throw PostMeetingQueueError.invalidTransition }
        records[index].preparedDotID = nil
        records[index].pendingDotSHA = nil
        records[index].dotRequestID = id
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
