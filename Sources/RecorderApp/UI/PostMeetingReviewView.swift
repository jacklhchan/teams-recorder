import AppKit
import SwiftUI

struct PostMeetingPreview: Identifiable {
    let id: UUID
    let title: String
    let transcript: String
    var meetingStart: Date? = nil
    var timeZoneID: String? = nil
}

struct PostMeetingReviewSheet: View {
    let preview: PostMeetingPreview
    let instructions: String
    let pluginAvailable: Bool
    let localOnly: Bool
    let openTranscript: (() throws -> Void)?
    let reload: () throws -> String
    let confirm: (String) async -> String?
    let close: () -> Void

    @State private var transcript: String
    @State private var errorMessage: String?
    @State private var submitting = false

    init(preview: PostMeetingPreview, instructions: String, pluginAvailable: Bool,
         localOnly: Bool, openTranscript: (() throws -> Void)?,
         reload: @escaping () throws -> String, confirm: @escaping (String) async -> String?,
         close: @escaping () -> Void) {
        self.preview = preview
        self.instructions = instructions
        self.pluginAvailable = pluginAvailable
        self.localOnly = localOnly
        self.openTranscript = openTranscript
        self.reload = reload
        self.confirm = confirm
        self.close = close
        _transcript = State(initialValue: preview.transcript)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(openTranscript == nil ? "Review notes and proofread transcript" : "Review Teams transcript").font(.title2.bold())
            Text(preview.title).font(.headline).textSelection(.enabled)
            if let date = preview.meetingStart, let zoneID = preview.timeZoneID,
               let zone = TimeZone(identifier: zoneID) {
                Text(date, format: Date.FormatStyle(date: .abbreviated, time: .shortened, timeZone: zone).timeZone())
                    .font(.caption).foregroundStyle(.secondary)
            }
            PostMeetingTranscriptText(text: transcript)
                .frame(minHeight: 160, maxHeight: .infinity)
            HStack {
                if let openTranscript {
                    Button("Open Editable Transcript") {
                        do { try openTranscript(); errorMessage = nil }
                        catch { errorMessage = error.localizedDescription }
                    }
                    .disabled(submitting)
                }
                Button("Reload Preview", action: reloadPreview)
                    .accessibilityIdentifier("recorder.teams.post-meeting.reload")
                    .background(RecorderSettingsAccessibilityMarker(
                        identifier: "recorder.teams.post-meeting.reload.marker", onPress: reloadPreview
                    ))
                    .disabled(submitting)
            }
            if !instructions.isEmpty {
                Text("Instructions for Your dot").font(.headline)
                ScrollView { Text(instructions).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled) }
                    .frame(maxHeight: 55)
            }
            Text(pluginAvailable
                 ? "Confirm to queue this transcript and your instructions for Your dot."
                 : "Confirm to copy this transcript and your instructions, then open Your dot. Paste the message and press Send there.")
                .font(.callout).foregroundStyle(.secondary)
            if localOnly { Text(PrivacyModePolicy.localOnlyMessage).font(.callout) }
            if let errorMessage { Text(errorMessage).font(.callout).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                Spacer()
                Button("Later", action: close).keyboardShortcut(.cancelAction).disabled(submitting)
                Button(pluginAvailable ? "一鍵交畀 Dot" : "Copy and Open Your dot", action: confirmPreview)
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("recorder.teams.post-meeting.confirm")
                    .background(RecorderSettingsAccessibilityMarker(
                        identifier: "recorder.teams.post-meeting.confirm.marker", onPress: confirmPreview
                    ))
                    .disabled(localOnly || submitting || transcript.isEmpty)
            }
        }
        .padding(22)
        .frame(minWidth: 500, idealWidth: 580, minHeight: 410, idealHeight: 480)
        .interactiveDismissDisabled(submitting)
    }

    private func reloadPreview() {
        guard !submitting else { return }
        do { transcript = try reload(); errorMessage = nil }
        catch { errorMessage = error.localizedDescription }
    }

    private func confirmPreview() {
        guard !localOnly, !submitting, !transcript.isEmpty else { return }
        submitting = true
        let displayed = transcript
        Task {
            errorMessage = await confirm(displayed)
            submitting = false
        }
    }
}

private struct PostMeetingTranscriptText: NSViewRepresentable {
    let text: String

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.borderType = .bezelBorder
        if let view = scroll.documentView as? NSTextView {
            view.isEditable = false
            view.isRichText = false
            view.isSelectable = true
            view.font = .systemFont(ofSize: NSFont.systemFontSize)
            view.textContainerInset = .init(width: 8, height: 8)
            view.setAccessibilityLabel("Transcript to share")
            view.setAccessibilityIdentifier("recorder.teams.post-meeting.preview")
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? NSTextView, view.string != text else { return }
        view.string = text
    }
}

/// This view has no sharing side effects. Sharing requires a second, explicit
/// preview of the entire generated document in PostMeetingReviewSheet.
struct TeamsNotesSheet: View {
    @ObservedObject var model: AppModel
    let preview: PostMeetingPreview
    let close: () -> Void
    let shared: (String) -> Void
    @State private var template: TeamsNotesTemplate
    @State private var draft: String?
    @State private var stale = false
    @State private var confirmation: PostMeetingPreview?

    init(model: AppModel, preview: PostMeetingPreview, close: @escaping () -> Void,
         shared: @escaping (String) -> Void) {
        self.model = model
        self.preview = preview
        self.close = close
        self.shared = shared
        let saved = model.postMeetingJobs.first { $0.id == preview.id }?.notes
        _template = State(initialValue: saved?.template ?? model.teamsNotesTemplate)
    }

    private var job: TeamsPostMeetingJob? {
        model.postMeetingJobs.first { $0.id == preview.id && $0.stage == .ready }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Meeting notes", systemImage: "text.badge.checkmark").font(.title2.bold())
                Spacer()
                Button("Done", action: close).keyboardShortcut(.cancelAction)
            }
            Text(preview.title).font(.headline).lineLimit(2)
            Picker("Template", selection: $template) {
                ForEach(TeamsNotesTemplate.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .disabled(job?.notes?.phase == .generating || job?.notes?.phase == .queued)
            Text("Codex uses your ChatGPT login to proofread the transcript and prepare minutes, decisions and action items. Recorder saves a separate Markdown file in the recording folder. You choose what to share.")
                .font(.callout).foregroundStyle(.secondary)
            if model.privacyModeEnabled { Text(PrivacyModePolicy.localOnlyMessage).font(.callout) }
            if let message = job?.notes?.message { Text(message).font(.callout).foregroundStyle(.orange) }
            if stale {
                Text("The saved notes or source transcript changed. Review the current source before generating another draft.")
                    .font(.callout).foregroundStyle(.orange)
            }
            Text(draft == nil ? "Original transcript" : "Codex draft · \(job?.notes?.template.rawValue ?? "")")
                .font(.subheadline.weight(.semibold))
            PostMeetingTranscriptText(text: draft ?? preview.transcript)
                .frame(minHeight: 140, maxHeight: .infinity)
            HStack {
                if job?.notes?.phase == .generating || job?.notes?.phase == .queued {
                    if job?.notes?.phase == .generating {
                        ProgressView().controlSize(.small)
                        Text("Proofreading and drafting…")
                    } else { Text("Waiting to prepare notes") }
                    Spacer()
                    Button("Cancel") { model.cancelTeamsNotes(preview.id) }
                } else {
                    Button(draft != nil ? "New draft" : job?.notes?.phase == .failed ? "Retry" : "Generate with Codex") {
                        model.runTeamsNotes(preview.id, template: template,
                                            expectedDigest: TeamsNotesState.digest(Data(preview.transcript.utf8)))
                    }
                    .disabled(model.privacyModeEnabled || model.notesRunningID != nil || job == nil)
                    .accessibilityIdentifier("recorder.teams.notes.generate")
                    if model.notesRunningID != nil { Text("Another meeting is processing.").font(.caption) }
                    Spacer()
                    if let draft, let job, let notes = job.notes {
                        Button("Show in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([notes.url(in: job.folderURL)])
                        }
                        if !model.dotSharingFeature.astraOnly {
                            Button("Review for Your dot…") {
                                confirmation = PostMeetingPreview(id: preview.id, title: preview.title,
                                    transcript: draft, meetingStart: preview.meetingStart, timeZoneID: preview.timeZoneID)
                            }
                            .disabled(model.privacyModeEnabled)
                            .buttonStyle(.borderedProminent)
                            .accessibilityIdentifier("recorder.teams.notes.review")
                        }
                    }
                }
            }
        }
        .padding(22)
        .frame(minWidth: 560, idealWidth: 660, minHeight: 430, idealHeight: 570)
        .onChange(of: job?.notes, initial: true) {
            draft = job?.notes?.phase == .saved ? try? model.postMeetingNotes(preview.id) : nil
            stale = job?.notes?.phase == .saved && draft == nil
        }
        .sheet(item: $confirmation) { item in
            PostMeetingReviewSheet(
                preview: item, instructions: model.housekeepingInstructions,
                pluginAvailable: model.dotSharingFeature.pluginHandoffAvailable,
                localOnly: model.privacyModeEnabled, openTranscript: nil,
                reload: { try model.postMeetingNotes(item.id) },
                confirm: { displayed in
                    guard await model.confirmPostMeeting(item.id, expectedTranscript: displayed, usingNotes: true)
                    else { return model.statusMessage }
                    confirmation = nil
                    shared(model.statusMessage)
                    return nil
                }, close: { confirmation = nil }
            )
        }
    }
}
