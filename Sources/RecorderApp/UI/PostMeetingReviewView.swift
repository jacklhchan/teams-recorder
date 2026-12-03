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
    let openTranscript: () throws -> Void
    let reload: () throws -> String
    let confirm: (String) async -> String?
    let close: () -> Void

    @State private var transcript: String
    @State private var errorMessage: String?
    @State private var submitting = false

    init(preview: PostMeetingPreview, instructions: String, pluginAvailable: Bool,
         localOnly: Bool, openTranscript: @escaping () throws -> Void,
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
            Text("Review Teams transcript").font(.title2.bold())
            Text(preview.title).font(.headline).textSelection(.enabled)
            if let date = preview.meetingStart, let zoneID = preview.timeZoneID,
               let zone = TimeZone(identifier: zoneID) {
                Text(date, format: Date.FormatStyle(date: .abbreviated, time: .shortened, timeZone: zone).timeZone())
                    .font(.caption).foregroundStyle(.secondary)
            }
            PostMeetingTranscriptText(text: transcript)
                .frame(minHeight: 160, maxHeight: .infinity)
            HStack {
                Button("Open Editable Transcript") {
                    do { try openTranscript(); errorMessage = nil }
                    catch { errorMessage = error.localizedDescription }
                }
                .disabled(submitting)
                Button("Reload Preview") {
                    do { transcript = try reload(); errorMessage = nil }
                    catch { errorMessage = error.localizedDescription }
                }
                .disabled(submitting)
                .accessibilityIdentifier("recorder.teams.post-meeting.reload")
                .background(RecorderDestinationAccessibilityMarker(identifier: "recorder.teams.post-meeting.reload.marker"))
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
                Button(pluginAvailable ? "Confirm and Queue for Your dot" : "Copy and Open Your dot") {
                    guard !submitting else { return }
                    submitting = true
                    let displayed = transcript
                    Task {
                        errorMessage = await confirm(displayed)
                        submitting = false
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(localOnly || submitting || transcript.isEmpty)
                .accessibilityIdentifier("recorder.teams.post-meeting.confirm")
                .background(RecorderDestinationAccessibilityMarker(identifier: "recorder.teams.post-meeting.confirm.marker"))
            }
        }
        .padding(22)
        .frame(minWidth: 500, idealWidth: 580, minHeight: 410, idealHeight: 480)
        .interactiveDismissDisabled(submitting)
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
