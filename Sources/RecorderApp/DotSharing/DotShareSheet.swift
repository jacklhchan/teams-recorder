import AppKit
import SwiftUI

struct DotShareSheet: View {
    @ObservedObject var feature: DotSharingFeatureModel
    @ObservedObject private var privacy: PrivacyModePolicy
    let draft: DotShareDraft
    let canSend: () -> Bool
    private let transcriptByteCount: Int
    private let transcriptIsValid: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var title: String
    @State private var meetingStart: Date
    @State private var timeZoneID: String
    @State private var dateConfirmed: Bool
    @State private var instructions = ""
    @State private var errorMessage: String?
    @State private var submitting = false
    @State private var queued = false

    init(feature: DotSharingFeatureModel, draft: DotShareDraft, canSend: @escaping () -> Bool) {
        self.feature = feature
        self.draft = draft
        self.canSend = canSend
        transcriptByteCount = draft.transcript.utf8.count
        transcriptIsValid = !draft.transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && transcriptByteCount <= DotShareRequest.maximumTranscriptBytes
        _privacy = ObservedObject(wrappedValue: feature.privacyPolicy)
        _title = State(initialValue: draft.title)
        _meetingStart = State(initialValue: draft.meetingStart ?? Date())
        _timeZoneID = State(initialValue: draft.timeZoneID)
        _dateConfirmed = State(initialValue: draft.meetingStart != nil)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Send to Your dot").font(.title2.bold())
            Text(feature.pluginHandoffAvailable ? "檢查會議資料同全文，撳「一鍵交畀 Dot」就可以，唔使複製貼上。" : "Review the meeting time and add what you want done. Copy the complete message, then paste it into Your dot and press Send.")
                .foregroundStyle(.secondary)
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 12) {
                GridRow {
                    Text("Meeting name")
                    TextField("Meeting name", text: $title).accessibilityIdentifier("recorder.dot.meeting-title")
                }
                GridRow {
                    Text("Meeting date & time")
                    DatePicker("Meeting date & time", selection: $meetingStart, displayedComponents: [.date, .hourAndMinute])
                        .labelsHidden().environment(\.timeZone, TimeZone(identifier: timeZoneID) ?? .current)
                        .accessibilityIdentifier("recorder.dot.meeting-start")
                        .background(RecorderDestinationAccessibilityMarker(identifier: "recorder.dot.meeting-start.marker"))
                }
                GridRow {
                    Text("Time zone")
                    TextField("Asia/Hong_Kong", text: $timeZoneID).accessibilityIdentifier("recorder.dot.time-zone")
                }
            }.textFieldStyle(.roundedBorder)
            if draft.meetingStart == nil {
                Toggle("I have checked the meeting date and time", isOn: $dateConfirmed)
                    .accessibilityIdentifier("recorder.dot.confirm-meeting-time")
                Text("This recording has no reliable meeting timestamp. Check the displayed time before sending.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text("Time is pre-filled from the original recording name. You can correct it above.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text("What would you like Your dot to do?").font(.headline)
            TextEditor(text: $instructions).font(.body).frame(height: 100)
                .scrollContentBackground(.hidden).padding(8)
                .background(.background, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(.separator))
                .accessibilityIdentifier("recorder.dot.instructions")
                .background(RecorderDestinationAccessibilityMarker(identifier: "recorder.dot.instructions.marker"))
            Text("For example: list decisions, owners, deadlines, and unresolved questions. This field is optional.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Text("Full transcript").font(.headline)
                Spacer()
                Text("\(transcriptByteCount.formatted()) bytes").font(.caption).foregroundStyle(.secondary)
            }
            ScrollView {
                Text(verbatim: draft.transcript).font(.system(.body, design: .monospaced))
                    .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(12)
            }.frame(minHeight: 150, maxHeight: 220)
                .background(.background, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(.separator))
                .accessibilityIdentifier("recorder.dot.full-transcript-preview")
            Text(feature.astraOnly ? DotSharingFeatureModel.astraOnlyMessage : "The message includes the complete current editor text, including unsaved edits. The saved transcript is unchanged. No plugin or Tunnel is required for manual sharing.")
                .font(.caption).foregroundStyle(.secondary)
            if privacy.isEnabled { Text(PrivacyModePolicy.localOnlyMessage).foregroundStyle(.orange) }
            if let errorMessage { Text(errorMessage).foregroundStyle(.red) }
            HStack {
                Button(queued ? "完成" : "Cancel") { dismiss() }.disabled(submitting).keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("recorder.dot.cancel")
                    .background(RecorderDestinationAccessibilityMarker(identifier: "recorder.dot.cancel.marker"))
                Spacer()
                if queued {
                    Label("已排隊，等候 Dot 讀取", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                } else {
                    Button("Copy and Open Your dot") { submit() }
                        .disabled(submitting)
                        .disabled(privacy.isEnabled || !dateConfirmed || !canSend() || !fieldsAreValid)
                        .accessibilityIdentifier("recorder.dot.confirm-send")
                        .accessibilityLabel("Copy and Open Your dot")
                        .background(RecorderDestinationAccessibilityMarker(identifier: "recorder.dot.confirm-send.marker", label: "Copy and Open Your dot"))
                    if feature.pluginHandoffAvailable {
                        Button(submitting ? "排隊中…" : "一鍵交畀 Dot") { submit(direct: true) }
                            .buttonStyle(.borderedProminent)
                            .disabled(submitting || privacy.isEnabled || !dateConfirmed || !canSend() || !fieldsAreValid)
                            .accessibilityIdentifier("recorder.dot.queue")
                    }
                }
            }
        }.interactiveDismissDisabled(submitting).padding(24).frame(width: 700).fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("recorder.dot.send-sheet")
            .background(RecorderDestinationAccessibilityMarker(identifier: "recorder.dot.send-sheet.marker"))
    }

    private var fieldsAreValid: Bool {
        transcriptIsValid && TimeZone(identifier: timeZoneID) != nil
            && !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && title.utf8.count <= 4_096 && instructions.utf8.count <= 32 * 1_024
            && meetingStart.timeIntervalSince1970.isFinite
            && (0...32_503_680_000).contains(meetingStart.timeIntervalSince1970)
    }

    private func submit(direct: Bool = false) {
        guard !queued, !submitting, canSend(), dateConfirmed, let request = try? DotShareRequest.make(
            title: title, meetingStart: meetingStart, timeZoneID: timeZoneID,
            instructions: instructions, transcript: draft.transcript) else {
            errorMessage = "Check the meeting details. The recording must still be available."
            return
        }
        if direct && feature.pluginHandoffAvailable {
            submitting = true
            errorMessage = nil
            Task { @MainActor in
                defer { submitting = false }
                guard canSend() else { errorMessage = "Recording unavailable."; return }
                let outcome = await feature.handoffConfirmed(request, sourceFolder: draft.sessionID, webinar: draft.webinar)
                if outcome.route == .pluginOutbox { queued = true }
                else { errorMessage = outcome.message }
            }
            return
        }
        let result = feature.prepareManualSend(request, sourceFolder: draft.sessionID, webinar: draft.webinar)
        if result.accepted { dismiss() } else { errorMessage = result.message }
    }
}

struct DotSharingSettingsView: View {
    @ObservedObject var feature: DotSharingFeatureModel
    @ObservedObject private var privacy: PrivacyModePolicy

    init(feature: DotSharingFeatureModel) {
        self.feature = feature
        _privacy = ObservedObject(wrappedValue: feature.privacyPolicy)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Your dot").font(.title2.bold())
            if feature.astraOnly { Text(DotSharingFeatureModel.astraOnlyMessage) }
            Text(feature.pluginHandoffAvailable ? "逐字稿右上角撳紙飛機，再揀「一鍵交畀 Dot」。手動複製亦可以保留。" : "Use Send to Your dot in a transcript. Review its meeting date, time and time zone, add your task details, then choose Copy and Open Your dot. Paste the complete message and press Send.")
            Text("Manual sharing works without a plugin, Tunnel or event subscription.")
            Text(feature.status).font(.caption).foregroundStyle(.secondary)
            GroupBox("Manual sharing") {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Your dot opens in your browser after the complete message is copied. Paste it, review it and press Send.")
                    HStack {
                        Button("Open sharing guide") {
                            if let url = Bundle.main.url(forResource: "your-dot-setup", withExtension: "md") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                        Link("Open Your dot", destination: URL(string: "https://chatgpt.com/dots/home")!)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(8)
            }
            if privacy.isEnabled { Text("Privacy Mode pauses delivery and transcript reads.").foregroundStyle(.orange) }
            if !feature.receipts.isEmpty {
                Text("Previously queued plugin requests").font(.headline)
                Text("These requests use the separate plugin connection. Their status does not track messages you paste into Your dot.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach(feature.receipts) { receipt in
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(receipt.meetingTitle).font(.headline)
                        Text(receipt.meetingStartedAt).font(.caption)
                        Text(privacy.isEnabled && receipt.state != .delivered ? "Paused by Privacy Mode" : (feature.pluginHandoffAvailable && receipt.state == .waitingForConnection ? "已排隊，請喺 Dot 查看整理結果" : receipt.state.label))
                            .font(.caption).foregroundStyle(.secondary)
                        if receipt.state == .failed {
                            Text(receipt.message).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    if receipt.canRetry {
                        Button("Retry") { Task { await feature.retry(receipt) } }.disabled(privacy.isEnabled)
                    }
                }.padding(12).background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
            }
        }.task {
            while !Task.isCancelled {
                await feature.refresh()
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
    }
}
