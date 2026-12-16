import SwiftUI

/// Retained local copies are visible before they join the published library.
/// These rows are status-only: playback/editing still uses validated published
/// sessions, and paths/private recording names stay out of recovery projections.
struct LocalRecordingProgressView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        if model.isFinalizingRecording || !model.recoveryCenterSnapshot.items.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label("Local recordings", systemImage: "internaldrive")
                        .font(.headline)
                    Spacer()
                    Button("Open Local Copies", action: model.openPendingRecordingsFolder)
                }
                Text("Closing the window keeps processing. Quitting pauses pending publication until the app is reopened.")
                    .font(.caption).foregroundStyle(.secondary)
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        if model.isFinalizingRecording {
                            HStack {
                                ProgressView().controlSize(.small)
                                VStack(alignment: .leading) {
                                    Text("Finishing local recording…").font(.callout.weight(.medium))
                                    Text("Completing and checking the recording file. Keep the app running.")
                                        .font(.caption)
                                }
                            }
                            .background(RecorderDestinationAccessibilityMarker(
                                identifier: "recorder.recordings.finalizing",
                                label: "Finishing local recording"
                            ))
                        }
                        ForEach(model.recoveryCenterSnapshot.items.sorted { $0.createdAt > $1.createdAt }) { item in
                            VStack(alignment: .leading, spacing: 2) {
                                HStack {
                                    Text(item.createdAt, format: .dateTime.month().day().hour().minute().second())
                                    switch item.source {
                                    case .teamsAutomatic: Text("Teams recording")
                                    case .webinar: Text("Webinar recording")
                                    case .manual, .imported: Text("Recording")
                                    }
                                    Spacer()
                                    Text(item.state == .needsAttention ? "Needs attention" : "Saved locally")
                                }
                                .font(.callout.weight(.medium))
                                Text(item.safeStatusText).font(.caption).foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                            .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                            .background(RecorderDestinationAccessibilityMarker(
                                identifier: "recorder.recordings.local.\(item.id.uuidString)",
                                label: (item.state == .needsAttention ? "Needs attention. " : "Saved locally. ") + item.safeStatusText
                            ))
                        }
                    }
                }
                .frame(maxHeight: 170)
            }
            .padding(12)
            .background(.background)
            .background(RecorderDestinationAccessibilityMarker(
                identifier: "recorder.recordings.local-progress", label: "Local recordings"
            ))
        }
    }
}
