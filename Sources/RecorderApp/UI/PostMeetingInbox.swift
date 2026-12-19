import Combine
import SwiftUI

private struct PostMeetingNotificationsKey: EnvironmentKey {
    static let defaultValue: PostMeetingNotifications? = nil
}

extension EnvironmentValues {
    var postMeetingNotifications: PostMeetingNotifications? {
        get { self[PostMeetingNotificationsKey.self] }
        set { self[PostMeetingNotificationsKey.self] = newValue }
    }
}

struct PostMeetingInbox: View {
    @ObservedObject var model: AppModel
    @Environment(\.postMeetingNotifications) private var notifications
    @State private var selectedID: UUID?
    @State private var review: PostMeetingPreview?
    @State private var notesPreview: PostMeetingPreview?
    @State private var feedback: String?

    private var jobs: [TeamsPostMeetingJob] {
        model.postMeetingJobs.filter { $0.stage != .completed && $0.stage != .skipped }
    }

    private var selected: TeamsPostMeetingJob? {
        jobs.first { $0.id == selectedID } ?? jobs.first { $0.stage == .ready } ?? jobs.first
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if let job = selected {
                HStack(spacing: 10) {
                    Image(systemName: "text.bubble").foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(job.dotRequestID == nil ? label(job) : "Astra transcript queued for Your dot").font(.subheadline.weight(.semibold))
                        Text(job.errorMessage ?? title(job)).lineLimit(2).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                    if jobs.count > 1 {
                        Menu("\(jobs.count) meetings") {
                            ForEach(jobs, id: \.id) { entry in
                                Button("\(title(entry)) · \(label(entry))") { selectedID = entry.id }
                            }
                        }.fixedSize()
                    }
                    if job.stage == .ready {
                        if !job.isWebinar {
                            Button(notesLabel(job.notes?.phase)) { openReview(job.id, notes: true) }
                                .accessibilityIdentifier("recorder.teams.post-meeting.notes")
                                .help("Proofread and prepare meeting minutes with Codex")
                        }
                        if job.astraCommitSHA != nil || job.dotRequestID != nil {
                            HandoffControls(model: model, delivery: model.dsh, meeting: job.id)
                        }
                        Button("Review…") { openReview(job.id) }
                            .accessibilityIdentifier("recorder.teams.post-meeting.review")
                    } else if job.stage == .needsAttention {
                        Button("Retry") { model.retryPostMeeting(job.id) }
                    }
                    Button(job.dotRequestID == nil && job.astraCommitSHA == nil ? "Skip" : "Dismiss") { model.skipPostMeeting(job.id) }
                        .help(job.dotRequestID == nil && job.astraCommitSHA == nil ? "Skip this meeting without sharing its transcript" : "Dismiss the reminder. Manage delivery and permissions in settings.")
                }
                .padding(.horizontal, 12).padding(.vertical, 7)
            }
            if let feedback {
                HStack {
                    Text(feedback).font(.callout).textSelection(.enabled)
                    Spacer()
                    Button { self.feedback = nil } label: { Image(systemName: "xmark") }
                        .buttonStyle(.borderless).accessibilityLabel("Dismiss status")
                }.padding(.horizontal, 12).padding(.vertical, 5)
            }
            if selected != nil || feedback != nil { Divider() }
        }
        .sheet(item: $notesPreview) { item in
            TeamsNotesSheet(model: model, preview: item, close: { notesPreview = nil }, shared: {
                feedback = $0
                notesPreview = nil
            })
        }
        .sheet(item: $review) { item in
            PostMeetingReviewSheet(
                preview: item, instructions: model.housekeepingInstructions,
                pluginAvailable: model.dotSharingFeature.pluginHandoffAvailable,
                localOnly: model.privacyModeEnabled,
                openTranscript: { try openEditableTranscript(item.id) },
                reload: { try model.postMeetingTranscript(item.id) },
                confirm: { displayed in
                    if await model.confirmPostMeeting(item.id, expectedTranscript: displayed) {
                        feedback = model.statusMessage
                        review = nil
                        return nil
                    }
                    return model.statusMessage
                },
                close: { review = nil }
            )
        }
        .onReceive(notifications?.$requestedReviewID.eraseToAnyPublisher() ?? Just(nil).eraseToAnyPublisher()) { id in
            guard let id else { return }
            // @Published sends the new value before committing it. Consume
            // the request after publication, including a cold-launch request.
            Task { @MainActor in
                if notifications?.requestedReviewID == id { routeNotification(id) }
            }
        }
        .onChange(of: jobs.filter { $0.stage == .ready }.map(\.id)) {
            if let id = notesPreview?.id, !jobs.contains(where: { $0.id == id && $0.stage == .ready }) { notesPreview = nil }
            if let id = review?.id, !jobs.contains(where: { $0.id == id && $0.stage == .ready }) { review = nil }
        }
        .onChange(of: model.outputFolder) {
            review = nil
            notesPreview = nil
            selectedID = nil
            feedback = nil
            if let id = notifications?.requestedReviewID { notifications?.consumeReview(id) }
        }
    }

    private func openEditableTranscript(_ id: UUID) throws {
        guard let job = jobs.first(where: { $0.id == id && $0.stage == .ready }) else {
            throw DotSharingError.unavailable
        }
        _ = try model.postMeetingTranscript(id)
        let document = try TeamsPostMeetingTranscriptSource.reviewDocument(in: job.folderURL)
        NSWorkspace.shared.open(document.url)
    }

    private func notesLabel(_ phase: TeamsNotesPhase?) -> String {
        switch phase {
        case .queued: "Queued…"
        case .generating: "Drafting…"
        case .saved: "Notes…"
        case .failed: "Retry notes…"
        case .none: "Codex…"
        }
    }

    private func openReview(_ id: UUID, notes: Bool = false) {
        guard let job = jobs.first(where: { $0.id == id && $0.stage == .ready }) else { return }
        do {
            let text = try model.postMeetingTranscript(id)
            feedback = nil
            selectedID = id
            let item = PostMeetingPreview(id: id, title: title(job), transcript: text,
                                          meetingStart: job.meetingStart, timeZoneID: job.timezoneID)
            if notes { notesPreview = item } else { review = item }
        } catch {
            feedback = error.localizedDescription
        }
    }

    private func routeNotification(_ id: UUID) {
        notifications?.consumeReview(id)
        guard jobs.contains(where: { $0.id == id && $0.stage == .ready }) else {
            feedback = "This meeting is not currently available for review in this workspace."
            return
        }
        openReview(id)
    }

    private func title(_ job: TeamsPostMeetingJob) -> String {
        model.sessions.first { $0.folderURL.standardizedFileURL == job.folderURL.standardizedFileURL }?.displayName
            ?? job.folderURL.lastPathComponent
    }

    private func label(_ job: TeamsPostMeetingJob) -> String {
        let source = job.isWebinar ? "Webinar" : "Teams"
        return switch job.stage {
        case .pending: "\(source) transcript waiting"
        case .transcribing: "Preparing \(source) transcript"
        case .ready: "\(source) transcript ready to review"
        case .needsAttention: "\(source) transcript needs attention"
        case .completed: "Completed"
        case .skipped: "Skipped"
        }
    }
}

struct PostMeetingSettingsControls: View {
    @ObservedObject var model: AppModel
    @Environment(\.postMeetingNotifications) private var notifications

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("Prepare transcripts after Teams meetings and webinars", isOn: Binding(
                get: { model.teamsPostMeetingEnabled }, set: { model.setTeamsPostMeetingEnabled($0) }
            ))
            .accessibilityIdentifier("recorder.teams.post-meeting.enabled")
            .background(RecorderDestinationAccessibilityMarker(identifier: "recorder.teams.post-meeting.enabled.marker"))
            Text("Teams can use completed live captions or your saved provider. Webinars require Codex and use Mandarin for post-call transcription.")
                .font(.caption).foregroundStyle(.secondary)
            PostCallSpeakerPicker()
            HandoffControls(model: model, delivery: model.dsh)
            if model.teamsPostMeetingEnabled {
                Toggle("Send new Teams and webinar audio to Codex · GPT-6.3 Astra High", isOn: Binding(
                    get: { model.codexPostCallEnabled }, set: { model.setCodexPostCallEnabled($0) }
                ))
                .disabled(model.privacyModeEnabled && !model.codexPostCallEnabled)
                .accessibilityIdentifier("recorder.teams.post-meeting.codex.audio")
                if model.codexPostCallEnabled {
                    Toggle("Astra 完稿後自動交畀 Your dot", isOn: Binding(
                        get: { model.autoDotSince != nil }, set: { model.setAutoDotEnabled($0) }
                    ))
                    .disabled(model.privacyModeEnabled && model.autoDotSince == nil)
                    .accessibilityIdentifier("recorder.teams.post-meeting.dot.auto")
                    Text("只限啟用後開始嘅 Teams 自動錄音同 Webinar。每次 Astra 完稿後，會議名、時間、指示同原版會後稿會按版本排隊。私隱模式會暫停讀取。")
                        .font(.caption).foregroundStyle(.secondary)
                    Text("Uses your ChatGPT login and keeps a separate post-call transcript. Privacy Mode pauses uploads.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                PostMeetingLanguageNote(captions: model.captions)
                Toggle("Automatically prepare meeting notes with Codex", isOn: Binding(
                    get: { model.autoTeamsNotesEnabled }, set: { model.setAutoTeamsNotesEnabled($0) }
                ))
                .disabled(model.privacyModeEnabled && !model.autoTeamsNotesEnabled)
                .accessibilityIdentifier("recorder.teams.post-meeting.codex.enabled")
                .background(RecorderDestinationAccessibilityMarker(identifier: "recorder.teams.post-meeting.codex.enabled.marker"))
                Text("For new Teams meetings, send the finished transcript to Codex using your ChatGPT login. Save a proofread copy, minutes, owners and deadlines beside the recording. Privacy Mode pauses processing.")
                    .font(.caption).foregroundStyle(.secondary)
                Picker("Notes template", selection: $model.teamsNotesTemplate) {
                    ForEach(TeamsNotesTemplate.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("recorder.teams.post-meeting.codex.template")
                Text("Instructions for Your dot").font(.subheadline)
                TextField("What should Your dot do with the transcript?", text: Binding(
                    get: { model.housekeepingInstructions }, set: { model.housekeepingInstructions = $0 }
                ), axis: .vertical)
                .lineLimit(2...5).textFieldStyle(.roundedBorder)
                .accessibilityLabel("Instructions for Your dot")
            }
            if let notifications { PostMeetingNotificationToggle(notices: notifications) }
        }
    }
}

private struct PostMeetingLanguageNote: View {
    @ObservedObject var captions: MeetingCaptions
    var body: some View {
        Text("Teams uses your Live Transcript language (\(captions.selectedLanguage.displayName)).")
            .font(.caption).foregroundStyle(.secondary)
    }
}

private struct PostMeetingNotificationToggle: View {
    @ObservedObject var notices: PostMeetingNotifications
    var body: some View {
        Toggle("Notify me when a transcript is ready", isOn: Binding(
            get: { notices.enabled }, set: { value in Task { await notices.setEnabled(value) } }
        ))
        .disabled(notices.requestingPermission)
        .accessibilityIdentifier("recorder.teams.post-meeting.notifications")
        if let feedback = notices.feedback { Text(feedback).font(.caption).foregroundStyle(.secondary) }
    }
}
