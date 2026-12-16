import SwiftUI

struct WebinarModeView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var recorder: RecordingEngine
    @State private var choosing = false

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "rectangle.inset.filled.and.person.filled")
                .font(.title2).foregroundStyle(Color.accentColor)
            VStack(alignment: .leading, spacing: 3) {
                Text("Webinar Mode").font(.headline)
                if let window = model.webinarWindow {
                    Text(window.name + " · " + videoStatus + " · Mic off · 普通話")
                    if let image = recorder.screenThumbnail {
                        Image(decorative: image, scale: 1).resizable().scaledToFit()
                            .frame(maxWidth: 192, maxHeight: 108).clipShape(RoundedRectangle(cornerRadius: 6))
                    }
                } else if let plan = model.webinarSchedule {
                    Text(plan.window.name + " · " + plan.deadline.start.formatted(date: .abbreviated, time: .shortened))
                        .fontWeight(.medium)
                    Text(plan.window.title).lineLimit(1).truncationMode(.middle)
                    Text("Keep Recorder open and the webinar visible in its own window.").foregroundStyle(.secondary)
                } else if let issue = model.webinarIssue {
                    Text(issue).foregroundStyle(.orange)
                } else {
                    Text("Browser video & audio · 普通話字幕 · " + model.webinarRoute.title)
                        .foregroundStyle(.secondary)
                }
            }
            .font(.callout)
            Spacer(minLength: 4)
            if model.webinarSchedule != nil {
                Button("Cancel Schedule", action: model.cancelWebinarSchedule)
            } else if model.webinarWindow == nil {
                if let last = model.lastWebinarPreview {
                    Button("Show Test") { NSWorkspace.shared.activateFileViewerSelecting([last]) }
                }
                Button("Choose Window…") { choosing = true }
                    .disabled(!model.sourceControlsEnabled)
                    .accessibilityIdentifier("recorder.webinar.choose")
            }
        }
        .padding(14)
        .background(.background, in: RoundedRectangle(cornerRadius: 12))
        .sheet(isPresented: $choosing) { WebinarSetup(model: model) }
    }

    private var videoStatus: String {
        switch recorder.meetingScreenCaptureState {
        case .capturing: "Video active"
        case .failed, .targetLost, .frameUnavailable: "Check video"
        default: "Waiting for video"
        }
    }
}

private struct WebinarSetup: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var windows: [WebinarWindow] = []
    @State private var selection: WebinarWindow?
    @State private var scheduled = false
    @State private var start = Calendar.current.date(byAdding: .minute, value: 5, to: Date()) ?? Date()
    @State private var loading = true
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Webinar Mode").font(.title2.bold())
            Text("Choose a dedicated browser window. Recorder captures the visible tab and audio from the entire browser. Keep other tabs quiet and the window open.").foregroundStyle(.secondary)
            HStack {
                Picker("Window", selection: $selection) {
                    Text(loading ? "Looking for windows…" : "Choose a browser window").tag(nil as WebinarWindow?)
                    ForEach(windows) { window in
                        Text(window.name + " · " + (window.title.isEmpty ? "Untitled" : window.title) + "  #" + String(window.id.windowID))
                            .tag(Optional(window))
                    }
                }.accessibilityIdentifier("recorder.webinar.window")
                Button { Task { await refresh() } } label: { Label("Refresh", systemImage: "arrow.clockwise").labelStyle(.iconOnly) }
                    .disabled(loading)
            }
            Picker("Start", selection: $scheduled) {
                Text("Now").tag(false)
                Text("Schedule").tag(true)
            }.pickerStyle(.segmented)
            if scheduled {
                DatePicker("Start time", selection: $start, displayedComponents: [.date, .hourAndMinute])
                Text("Local time · Keep Recorder open and Mac awake. If another recording is active, it continues and the webinar is skipped.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Divider()
            Label("Mic off · Live captions in Mandarin · Stop manually", systemImage: "captions.bubble")
            Label(model.webinarRoute.detail, systemImage: "waveform")
            if let error { Text(error).foregroundStyle(.orange) }
            HStack {
                Button("Test 20 Seconds") { submit(preview: true) }
                    .disabled(selection == nil || !model.sourceControlsEnabled)
                    .help("Record a temporary local preview without sending anything to Astra or Dot.")
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(scheduled ? "Schedule Recording" : "Start Webinar") { submit(preview: false) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(selection == nil || !model.sourceControlsEnabled)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: 490, alignment: .leading)
        .padding(24)
        .task { await refresh() }
    }

    @MainActor private func refresh() async {
        loading = true
        error = nil
        selection = nil
        windows = []
        defer { loading = false }
        do {
            windows = try await WebinarWindow.available()
            if windows.isEmpty { error = "Open a Safari, Chrome, Edge, Firefox, Brave or Arc window on this desktop, then refresh." }
        } catch {
            self.error = "Check Screen & System Audio Recording access, then refresh."
        }
    }

    private func submit(preview: Bool) {
        guard let selection else { return }
        let when = scheduled && !preview ? Calendar.current.dateInterval(of: .minute, for: start)?.start : nil
        if scheduled && !preview && (when ?? .distantPast) <= Date() {
            error = "Choose a future start time."
            return
        }
        guard model.scheduleWebinar(selection, start: when, preview: preview) else {
            error = "Recorder is busy or the time has passed. Check the window and try again."
            return
        }
        dismiss()
    }
}
