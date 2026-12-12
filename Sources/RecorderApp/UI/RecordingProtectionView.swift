import UniformTypeIdentifiers
import SwiftUI
import UserNotifications

struct RecordingProtectionSettings: View {
    @ObservedObject var recorder: RecordingEngine
    @AppStorage("teamsAudioProtection") private var enabled = true
    @AppStorage(RecordingAlerts.key) private var alerts = false
    @AppStorage(RecordingAlerts.statusKey) private var authorization = ""
    @State private var requesting = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("Protect Teams audio", isOn: $enabled)
                .disabled(recorder.isRecording || recorder.isStopping)
                .onChange(of: enabled) { _, value in recorder.protectTeamsAudio = value }
                .accessibilityIdentifier("teams-protection")
            Text("For Teams-only capture, save separate meeting and mic channels plus a second Teams audio stream in the recording folder. Allow about 370 MB extra per hour. Muted mic audio stays muted.")
                .font(.caption).foregroundStyle(.secondary)
            if enabled {
                Toggle("Notify me of recording problems", isOn: Binding(get: { alerts }, set: changeAlerts))
                    .disabled(requesting)
                if authorization == "denied" {
                    Text("Allow notifications for Recorder in System Settings.")
                        .font(.caption).foregroundStyle(.orange)
                }
            }
        }
    }

    private func changeAlerts(_ value: Bool) {
        guard value else { alerts = false; authorization = ""; return }
        guard PostMeetingNotifications.hasNotificationHost else { authorization = "denied"; return }
        requesting = true
        Task { @MainActor in
            let granted = (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert])) == true
            alerts = granted
            authorization = granted ? "allowed" : "denied"
            requesting = false
        }
    }
}

struct RecordingProtectionTimeline: View {
    let entries: [CaptureHealthEntry]
    init(entries: [CaptureHealthEntry]) { self.entries = entries }
    init(folder: URL) {
        let file = folder.appendingPathComponent("audio-health.json")
        let data = try? OwnerOnlyArtifactWriter.readRegularFile(at: file, maximumBytes: 1_048_576)
        entries = data.flatMap { try? JSONDecoder().decode([CaptureHealthEntry].self, from: $0) } ?? []
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Audio history", systemImage: "waveform.path.ecg").font(.headline)
            if entries.isEmpty { Text("Audio history unavailable.").foregroundStyle(.secondary) }
            ForEach(Array(entries.enumerated()), id: \.offset) { _, entry in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(String(format: "%02d:%02d", entry.seconds / 60, entry.seconds % 60))
                        .monospacedDigit().foregroundStyle(.secondary)
                    Image(systemName: entry.warning ? "exclamationmark.triangle.fill" : "circle.fill")
                        .foregroundStyle(entry.warning ? Color.orange : Color.teal)
                        .font(.caption2).accessibilityHidden(true)
                    Text(entry.message).fixedSize(horizontal: false, vertical: true)
                }
                .font(.callout)
            }
            Text("speech-tracks.caf · Teams left, mic right\nteams-safety.caf · Backup stream when available")
                .font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityIdentifier("audio-health-timeline")
    }
}

struct TrackRemixControls: View {
    let folder: URL
    @State private var teams: Float = 0.48
    @State private var microphone: Float = 0.48
    @State private var working = false
    @State private var feedback: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            Text("Export a new mix").font(.headline)
            LabeledContent("Teams") { Slider(value: $teams).frame(width: 180) }
            LabeledContent("Mic") { Slider(value: $microphone).frame(width: 180) }
            Button(working ? "Exporting…" : "Save new M4A…", action: export)
                .disabled(working || teams + microphone == 0)
            if let feedback { Text(feedback).font(.caption) }
        }
        .disabled(working)
    }

    private func export() {
        let picker = NSSavePanel()
        picker.nameFieldStringValue = "Meeting mix.m4a"
        picker.allowedContentTypes = [.mpeg4Audio]
        guard picker.runModal() == .OK, let target = picker.url else { return }
        guard !FileManager.default.fileExists(atPath: target.path) else {
            feedback = "Choose a new filename to keep the existing file."
            return
        }
        working = true
        feedback = nil
        Task { @MainActor [teams, microphone, folder] in
            defer { working = false }
            do {
                try await Task.detached(priority: .utility) {
                    try TrackRemix.export(folder: folder, to: target, teams: teams, microphone: microphone)
                }.value
                feedback = "Mix saved."
            } catch { feedback = "Could not export this mix. Check the tracks and destination." }
        }
    }
}
