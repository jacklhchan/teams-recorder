import SwiftUI

struct RecordDashboardView: View {
    @ObservedObject var model: AppModel
    let openCaptureSettings: () -> Void
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.recorderReduceMotionOverride) private var motionOverride
    private var reduceMotion: Bool { motionOverride ?? systemReduceMotion }
    @AppStorage("recordDashboardAcknowledgedAttention") private var acknowledgedAttention = ""

    var body: some View {
        let presentation = RecordDashboardPresentation.make(
            isRecording: model.recorder.isRecording,
            isCaptureLifecycleWorking: model.isCaptureLifecycleWorking,
            isRunningTestRecording: model.isRunningTestRecording,
            localMicMuted: model.localMicMuted,
            nativeInputMicMuted: model.nativeInputMicMuted,
            recordingPreflightState: model.recordingPreflightState
        )
        dashboard(presentation: presentation)
    }

    private var meetingWindowTitle: String? {
        let candidates = model.teamsScreenCaptureCandidates
        if let selected = model.teamsManualWindowIdentity {
            return candidates.first { $0.identity == selected }?.title
        }
        return candidates.count == 1 ? candidates.first?.title : nil
    }

    private func dashboard(presentation: RecordDashboardPresentation) -> some View {
        let toolbarPresentation = RecordToolbarPresentation.make(
            sourceControlsEnabled: model.sourceControlsEnabled,
            isRecording: model.recorder.isRecording,
            dashboard: presentation
        )

        // Warning and recovery banners can exceed a small window's height.
        // Bound the viewport and scroll its content instead of allowing the
        // detail's intrinsic height to push the split view above the window.
        return ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(alignment: .center, spacing: 14) {
                        RecordDashboardHeader(status: model.statusMessage,
                                              isRecording: model.recorder.isRecording,
                                              startedAt: model.recorder.startedAt)
                            .accessibilityIdentifier("record-state")
                            .background(RecordDashboardFrameMarker(identifier: "record-state"))
                        Spacer(minLength: 4)
                        RecordDashboardControls(model: model, presentation: presentation)
                    }
                    Divider().overlay(.white.opacity(0.12))
                    RecordDashboardMeters(model: model, recorder: model.recorder)
                }
                .padding(20)
                .background {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(LinearGradient(colors: [Color(red: 0.12, green: 0.17, blue: 0.23),
                                                      Color(red: 0.065, green: 0.09, blue: 0.13)],
                                             startPoint: .topLeading, endPoint: .bottomTrailing))
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(model.recorder.isRecording ? Color.red.opacity(0.7) : .clear, lineWidth: 2)
                        .animation(reduceMotion ? nil : .easeInOut(duration: 0.28), value: model.recorder.isRecording)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                .environment(\.colorScheme, .dark)
                if model.recorder.isRecording, !model.isFinalizingRecording,
                   let warning = model.liveRecordingWarnings.first,
                   warning.code == .systemAudioDisconnected || warning.code == .systemAudioSilent || warning.code == .recordingProtection {
                    HStack {
                        Label(warning.message, systemImage: "speaker.slash.fill")
                            .foregroundStyle(.orange)
                        Spacer()
                        if model.showsReconnect {
                            Button("Reconnect", action: model.reconnectSelectedApplication)
                                .disabled(!model.canReconnect)
                                .accessibilityIdentifier("recorder.dashboard.reconnect")
                        }
                    }
                    .font(.callout)
                }
                if model.isFinalizingRecording {
                    ProgressView("Saving recording…").controlSize(.small)
                } else if showCaptureBlocker, let message = blockingCaptureMessage {
                    RecordDashboardCaptureRecovery(message: message, openCaptureSettings: openCaptureSettings)
                } else {
                    RecordDashboardReadiness(
                        model: model,
                        recordingPreflightState: model.recordingPreflightState,
                        activeWarnings: model.activeRecordingReadinessWarnings,
                        openCaptureSettings: openCaptureSettings
                    )
                }
                WebinarModeView(model: model, recorder: model.recorder)
                let acknowledgmentKey = model.recoveryCenterSnapshot.dashboardAcknowledgmentKey
                if model.recordingPublicationPresentation.dashboardRetainedCount > 0 && acknowledgmentKey != acknowledgedAttention {
                    RecordDashboardPendingPublicationBanner(model: model, dismiss: acknowledgmentKey.map { key in
                        { acknowledgedAttention = key }
                    })
                }
                if model.recorder.isRecording,
                   model.teamsLocalMeetingDetectionState == .windowUnavailable {
                    Label("Meeting window not visible — recording continues. Stop recording manually when the meeting ends.",
                          systemImage: "rectangle.dashed")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("recorder.meeting-window-unavailable")
                }
                VStack(alignment: .leading, spacing: 10) {
                    Label("Audio Sources", systemImage: "slider.horizontal.3")
                        .font(.headline).accessibilityAddTraits(.isHeader)
                    if let browser = model.webinarWindow {
                        Label(browser.name + " · Browser audio only", systemImage: "speaker.wave.2")
                    } else {
                        CaptureSourceControlsView(model: model, content: .recording)
                        RecordingMicrophonePicker(model: model)
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.background, in: RoundedRectangle(cornerRadius: 12))
                RecordDashboardHealth(model: model)
                    .accessibilityIdentifier("capture-health")
                    .background(RecordDashboardFrameMarker(identifier: "capture-health"))
                VStack(alignment: .leading, spacing: 10) {
                    Label("Transcript & Glossary", systemImage: "captions.bubble")
                        .font(.headline).accessibilityAddTraits(.isHeader)
                    MeetingCaptionControls(captions: model.captions, recorder: model.recorder, busy: model.isCaptureLifecycleWorking)
                    MeetingGlossaryControls(glossary: model.captions.glossary, windowTitle: meetingWindowTitle)
                        .disabled(model.isCaptureLifecycleWorking || model.recorder.isStopping)
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.background, in: RoundedRectangle(cornerRadius: 12))
                RecordDashboardFooter(model: model)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(
            RecorderDestinationAccessibilityMarker(
                identifier: "recorder.destination.record"
            )
        )
        .accessibilityIdentifier("recorder.destination.record")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    model.refreshAllCaptureState()
                } label: {
                    Label("Refresh Capture", systemImage: "arrow.clockwise")
                }
                .accessibilityIdentifier(RecorderActionID.refreshCapture)
                .disabled(toolbarPresentation.refreshDisabled)

                Button {
                    model.toggleRecorderMicMute()
                } label: {
                    Label(
                        micMuteTitle,
                        systemImage: model.localMicMuted
                            ? "mic.slash.fill"
                            : "mic.fill"
                    )
                }
                .accessibilityIdentifier(RecorderActionID.muteMic)
                .accessibilityValue(
                    model.localMicMuted
                        ? "local-muted"
                        : (model.nativeInputMicMuted ? "input-muted" : "active")
                )
                .disabled(toolbarPresentation.muteDisabled || model.webinarWindow != nil)
            }

            ToolbarSpacer(.fixed)

            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button(action: model.runTestRecording) {
                        Label(
                            model.isRunningTestRecording
                                ? "Testing..."
                                : "Test 10 Seconds",
                            systemImage: "waveform.badge.magnifyingglass"
                        )
                    }
                    .accessibilityIdentifier(RecorderActionID.testAudio)
                    .disabled(toolbarPresentation.testDisabled)

                    Divider()

                    Button(action: model.chooseOutputFolder) {
                        Label("Choose Output Folder", systemImage: "folder")
                    }
                    .accessibilityIdentifier(RecorderActionID.chooseOutputFolder)
                    .disabled(
                        toolbarPresentation.chooseOutputFolderDisabled
                    )

                    Button(action: model.openRecordingFolder) {
                        Label("Open Output Folder", systemImage: "arrow.up.right.square")
                    }
                    .accessibilityIdentifier(RecorderActionID.openOutputFolder)
                } label: {
                    Label("More", systemImage: "ellipsis.circle")
                }
                .accessibilityIdentifier(RecorderActionID.moreRecordActions)
            }
        }
    }

    private var micMuteTitle: String {
        if model.localMicMuted { return "Unmute Recorder Mic" }
        if model.nativeInputMicMuted { return "Muted by Input" }
        return "Mute Recorder Mic"
    }

    private var showCaptureBlocker: Bool {
        guard !model.recorder.isRecording else { return false }
        switch model.recordingPreflightState {
        case .idle, .ready: return blockingCaptureMessage != nil
        case .checking, .warning, .blocked: return false
        }
    }

    private var blockingCaptureMessage: String? {
        if model.systemAudioPermission == .denied
            || model.systemAudioPermission == .restricted
            || model.systemAudioPermission == .notDetermined
        {
            return "Screen and system audio permission is required before recording."
        }
        if model.microphonePermission == .denied
            || model.microphonePermission == .restricted
            || model.microphonePermission == .notDetermined
        {
            return "Microphone permission is required before recording."
        }
        if case .disconnected = model.resolvedCaptureSelection {
            return model.captureSelection.selectedBundleIdentifier == nil
                ? "Choose an application under System Audio."
                : "The selected application is disconnected. Choose an available system audio source."
        }
        return nil
    }
}

private struct RecordDashboardReadiness: View {
    @ObservedObject var model: AppModel
    let recordingPreflightState: RecordingPreflightState
    let activeWarnings: [RecordingReadinessIssue]
    let openCaptureSettings: () -> Void

    var body: some View {
        let presentation = readinessPresentation
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if presentation.tone == .checking {
                    RecorderIndeterminateProgress()
                        .frame(width: 18, height: 18)
                        .accessibilityHidden(true)
                } else {
                    Image(systemName: iconName(for: presentation.tone))
                }
                Text(presentation.title)
                    .font(.callout.weight(.semibold))
                    .accessibilityLabel(presentation.title)
                    .background(
                        RecorderDestinationAccessibilityMarker(
                            identifier: "\(RecorderActionID.recordingReadiness).title",
                            label: presentation.title,
                            value: presentation.title
                        )
                    )
                Spacer(minLength: 8)
            }

            if presentation.tone == .checking {
                Text("Please wait while capture, audio, storage, and destination are checked.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            ForEach(Array(presentation.issues.enumerated()), id: \.offset) { index, issue in
                issueRow(issue, index: index)
            }

            if presentation.showsStartAnyway || presentation.showsCancel {
                HStack(spacing: 8) {
                    if presentation.showsStartAnyway,
                       let requestID = presentation.requestID {
                        Button {
                            model.confirmRecordingPreflight(requestID: requestID)
                        } label: {
                            Label("Start Anyway", systemImage: "record.circle")
                                .accessibilityIdentifier(
                                    RecorderActionID.recordingPreflightStartAnyway
                                )
                        }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier(
                            RecorderActionID.recordingPreflightStartAnyway
                        )
                        .accessibilityElement(children: .combine)
                        .accessibilityAddTraits(.isButton)
                        .background(
                            RecorderDestinationAccessibilityMarker(
                                identifier: RecorderActionID.recordingPreflightStartAnyway
                            )
                        )
                    }
                    if presentation.showsCancel,
                       let requestID = presentation.requestID {
                        Button {
                            model.cancelRecordingPreflight(requestID: requestID)
                        } label: {
                            Label("Cancel", systemImage: "xmark")
                                .accessibilityIdentifier(RecorderActionID.recordingPreflightCancel)
                        }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier(RecorderActionID.recordingPreflightCancel)
                        .accessibilityElement(children: .combine)
                        .accessibilityAddTraits(.isButton)
                        .background(
                            RecorderDestinationAccessibilityMarker(
                                identifier: RecorderActionID.recordingPreflightCancel
                            )
                        )
                    }
                }
                .background(
                    RecordDashboardFrameMarker(
                        identifier: "\(RecorderActionID.recordingReadiness).actions"
                    )
                )
            }
        }
        .id(
            "\(presentation.tone)-\(presentation.requestID?.uuidString ?? "idle")-\(presentation.showsStartAnyway)-\(presentation.showsCancel)"
        )
        .padding(10)
        .background(.background, in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(tint(for: presentation.tone).opacity(0.45), lineWidth: 1)
        )
        .accessibilityIdentifier(RecorderActionID.recordingReadiness)
        .background(
            RecordDashboardFrameMarker(identifier: RecorderActionID.recordingReadiness)
        )
        .background(
            Group {
                if presentation.requestID != nil {
                    RecordDashboardFrameMarker(
                        identifier: "\(RecorderActionID.recordingReadiness).request"
                    )
                }
            }
        )
        .background(
            Group {
                if model.recorder.isRecording, !activeWarnings.isEmpty {
                    RecordDashboardFrameMarker(
                        identifier: RecorderActionID.recordingLiveWarning
                    )
                }
            }
        )
    }

    private var readinessPresentation: RecordingReadinessPresentation {
        if model.recorder.isRecording, !activeWarnings.isEmpty {
            return .currentSession(warnings: activeWarnings)
        }
        if model.recorder.isRecording {
            return .init(title: "Recording", tone: .ready, issues: [], requestID: nil, showsStartAnyway: false, showsCancel: false)
        }
        return .make(state: recordingPreflightState)
    }

    @ViewBuilder
    private func issueRow(
        _ issue: RecordingReadinessIssuePresentation,
        index: Int
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(issue.message)
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel(issue.message)
                .background(
                    RecorderDestinationAccessibilityMarker(
                        identifier: "\(RecorderActionID.recordingReadiness).issue.\(index)",
                        label: issue.message,
                        value: issue.message
                    )
                )
            Spacer(minLength: 8)
            if let repairAction = issue.repairAction {
                repairButton(for: repairAction)
            }
        }
    }

    @ViewBuilder
    private func repairButton(
        for action: RecordingReadinessRepairAction
    ) -> some View {
        switch action {
        case .openCaptureSettings:
            Button(action: openCaptureSettings) {
                Label("Open Capture Settings", systemImage: "gearshape")
            }
            .buttonStyle(.bordered)
        case .refreshCapture:
            Button(action: model.refreshAllCaptureState) {
                Label("Refresh Capture", systemImage: "arrow.clockwise")
            }
            .buttonStyle(.bordered)
        case .chooseMicrophone:
            Button(action: openCaptureSettings) {
                Label("Choose Microphone", systemImage: "mic")
            }
            .buttonStyle(.bordered)
        case .chooseOutputFolder:
            Button(action: model.chooseOutputFolder) {
                Label("Choose Output Folder", systemImage: "folder")
            }
            .buttonStyle(.bordered)
        }
    }

    private func iconName(for tone: RecordingReadinessPresentation.Tone) -> String {
        switch tone {
        case .ready:
            return "checkmark.circle.fill"
        case .checking:
            return "hourglass"
        case .warning:
            return "exclamationmark.triangle.fill"
        case .blocked:
            return "xmark.octagon.fill"
        }
    }

    private func tint(for tone: RecordingReadinessPresentation.Tone) -> Color {
        switch tone {
        case .ready:
            return .green
        case .checking:
            return .accentColor
        case .warning:
            return .orange
        case .blocked:
            return .red
        }
    }
}

private struct RecordDashboardPendingPublicationBanner: View {
    @ObservedObject var model: AppModel
    let dismiss: (() -> Void)?

    var body: some View {
        let publication = model.recordingPublicationPresentation
        VStack(alignment: .leading, spacing: 8) {
            Label("\(retainedCopyText(for: publication.dashboardRetainedCount))", systemImage: "externaldrive.badge.exclamationmark")
                .font(.callout.weight(.semibold))
            Text(publication.stateText)
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                if publication.waitingCount > 0 || model.recoveryCenterSnapshot.items.contains(where: \.canRetry) {
                    Button("Retry Now", action: model.retryPendingRecordings)
                        .accessibilityIdentifier(RecorderActionID.storageRetry)
                        .background(RecorderDestinationAccessibilityMarker(
                            identifier: RecorderActionID.storageRetry
                        ))
                }
                Button("Open Local Copies", action: model.openPendingRecordingsFolder)
                    .accessibilityIdentifier(RecorderActionID.storageOpenLocal)
                    .background(RecorderDestinationAccessibilityMarker(
                        identifier: RecorderActionID.storageOpenLocal
                    ))
                if let dismiss {
                    Button("Dismiss", action: dismiss)
                        .help("Hide this notice on Record. The local copy stays available in Recovery.")
                }
            }
            .buttonStyle(.bordered)
        }
        .padding(10)
        .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(.orange.opacity(0.45), lineWidth: 1))
        .accessibilityIdentifier(RecorderActionID.storagePendingBanner)
        .background(RecorderDestinationAccessibilityMarker(
            identifier: RecorderActionID.storagePendingBanner
        ))
        .background(RecorderDestinationAccessibilityMarker(
            identifier: "\(RecorderActionID.storagePendingBanner).retained-copy",
            label: retainedCopyText(for: publication.dashboardRetainedCount)
        ))
    }

    private func retainedCopyText(for count: Int) -> String {
        "\(count) recording\(count == 1 ? "" : "s") retained locally"
    }
}

private struct RecordDashboardHeader: View {
    let status: String
    let isRecording: Bool
    let startedAt: Date?
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.recorderReduceMotionOverride) private var motionOverride
    private var reduceMotion: Bool { motionOverride ?? systemReduceMotion }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Label {
                Text(status).font(.subheadline.weight(.semibold))
                    .lineLimit(2)
            } icon: {
                Image(systemName: isRecording ? "record.circle.fill" : "record.circle")
                    .foregroundStyle(isRecording ? Color.red : .secondary)
                    .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: isRecording)
            Group {
                if let startedAt, isRecording {
                    TimelineView(.periodic(from: startedAt, by: 1)) { timeline in
                        elapsedTime(at: timeline.date)
                    }
                } else {
                    elapsedTime(at: .now)
                }
            }
            .fixedSize()
            .accessibilityIdentifier("elapsed-time")
            .background(RecordDashboardFrameMarker(identifier: "elapsed-time"))
        }
    }

    private func elapsedTime(at date: Date) -> some View {
        let value = RecordDashboardPresentation.elapsedText(startedAt: isRecording ? startedAt : nil, now: date)
        return Text(verbatim: value)
            .font(.system(size: 40, weight: .light, design: .rounded))
            .monospacedDigit()
            .foregroundStyle(.primary)
            .contentTransition(reduceMotion ? .identity : .numericText(countsDown: false))
            .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: value)
            .accessibilityLabel("Elapsed time")
            .accessibilityValue(value)
    }
}

private struct RecordDashboardMeters: View {
    @ObservedObject var model: AppModel
    @ObservedObject var recorder: RecordingEngine

    var body: some View {
        HStack(alignment: .top, spacing: 18) {
            RecordDashboardMeter(title: "System Audio", subtitle: model.systemAudioSubtitle,
                                 state: systemState, level: recorder.systemLevel,
                                 tint: RecorderVisualStyle.systemAudio)
                .accessibilityIdentifier("system-meter")
                .background(RecordDashboardFrameMarker(identifier: "system-meter"))
            Divider()
            RecordDashboardMeter(title: "Mic Input", subtitle: model.webinarWindow != nil ? "Off for webinar" : (model.selectedMicDevice?.name ?? "Microphone"),
                                 state: microphoneState, level: recorder.micLevel,
                                 tint: recorder.micMuted ? .secondary : RecorderVisualStyle.microphone)
                .accessibilityIdentifier("microphone-meter")
                .background(RecordDashboardFrameMarker(identifier: "microphone-meter"))
        }
    }

    private var systemState: String? {
        if model.captureSelection.mode == .selectedApplication && model.captureSelection.selectedBundleIdentifier == nil {
            return "No application selected"
        }
        if model.systemAudioPermission != .granted { return "System audio permission required" }
        if case .disconnected = model.resolvedCaptureSelection { return "Application disconnected" }
        if !recorder.isSystemCaptureConnected { return "System audio disconnected" }
        return recorder.isMonitoring ? nil : "Waiting for capture"
    }

    private var microphoneState: String? {
        guard let device = model.selectedMicDevice else {
            return model.selectedMicrophoneUID == nil ? "No microphone selected" : "Microphone disconnected"
        }
        if model.microphonePermission != .granted { return "Microphone permission required" }
        if !model.devices.contains(where: { $0.uid == device.uid }) || !recorder.isMicrophoneCaptureConnected {
            return "Microphone disconnected"
        }
        if recorder.micMuted || model.nativeInputMicMuted { return "Microphone muted" }
        return recorder.isMonitoring ? nil : "Waiting for capture"
    }
}

private struct RecordDashboardMeter: View {
    let title: String
    let subtitle: String
    let state: String?
    let level: LevelSnapshot
    let tint: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.headline)
                    Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                Spacer()
                Text("\(Int(level.rms)) dBFS")
                    .font(.system(.callout, design: .monospaced, weight: .medium))
                    .foregroundStyle(level.isClipping ? .red : .primary)
            }
            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 4).fill(.secondary.opacity(0.16))
                    RoundedRectangle(cornerRadius: 4)
                        .fill(level.isClipping ? .red : tint)
                        .frame(width: max(4, proxy.size.width * normalizedLevel))
                }
            }
            .frame(height: 4)
            WaveformView(samples: level.samples, tint: tint)
                .frame(height: 32)
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                if let state {
                    Text(state).foregroundStyle(.secondary)
                } else if level.isSilent {
                    Label("Connected · Quiet", systemImage: "speaker.wave.1").foregroundStyle(.secondary)
                } else {
                    Label("Receiving audio", systemImage: "waveform").foregroundStyle(.secondary)
                }
                if level.isClipping {
                    Label("Clipping", systemImage: "waveform.path.badge.exclamationmark")
                        .foregroundStyle(.red)
                }
                Spacer()
                Text("Peak \(Int(level.peak)) dB")
                    .foregroundStyle(.secondary)
                    .font(.system(.caption, design: .monospaced))
            }
        }
    }

    private var normalizedLevel: Double {
        let clamped = min(0, max(-60, Double(level.rms)))
        return (clamped + 60) / 60
    }
}

private struct RecordDashboardCaptureRecovery: View {
    let message: String
    let openCaptureSettings: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(message).font(.caption).lineLimit(2)
            Spacer(minLength: 8)
            Button("Open Capture Settings", action: openCaptureSettings)
                .buttonStyle(.bordered)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier(RecorderActionID.captureRecovery)
                .background(
                    RecordDashboardFrameMarker(
                        identifier: "recorder.probe.capture-recovery"
                    )
                )
        }
        .padding(8)
        .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
    }
}

private struct RecordDashboardControls: View {
    @ObservedObject var model: AppModel
    let presentation: RecordDashboardPresentation

    var body: some View {
        let needsPermission = !model.recorder.isRecording &&
            (model.systemAudioPermission != .granted || model.microphonePermission != .granted)
        Button {
            if needsPermission {
                if model.systemAudioPermission != .granted { model.requestSystemAudioPermission() }
                else { model.requestMicrophonePermission() }
            } else {
                model.startOrStop()
            }
        } label: {
            Label(
                model.isFinalizingRecording ? "Saving recording…" : model.recorder.isRecording
                    ? "Stop Recording"
                    : (needsPermission ? "Set Up Recording Access" : "Start Recording"),
                systemImage: model.isFinalizingRecording ? "clock" : model.recorder.isRecording
                    ? "stop.fill"
                    : "record.circle"
            )
            .font(.headline)
        }
        .buttonStyle(RecorderMotionButtonStyle(
            prominence: .prominent,
            tint: needsPermission ? .accentColor : Color(red: 0.76, green: 0.16, blue: 0.21)
        ))
        .controlSize(.large)
        .accessibilityIdentifier(RecorderActionID.startStop)
        .background(
            RecordDashboardFrameMarker(identifier: RecorderActionID.startStop)
        )
        .background(
            RecorderDestinationAccessibilityMarker(
                identifier: RecorderActionID.primaryActionCluster
            )
        )
        .disabled(presentation.startStopDisabled || model.isFinalizingRecording)
    }
}

private struct RecordDashboardHealth: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            RecordDashboardLiveAudioHealth(recorder: model.recorder)
            if let report = model.lastHealthReport {
                RecordDashboardHealthSummary(report: report)
            }
        }
    }
}

private struct RecordDashboardLiveAudioHealth: View {
    @ObservedObject var recorder: RecordingEngine

    var body: some View {
        let assessment = AudioHealthAdvisor.assessment(
            systemLevel: recorder.systemLevel,
            micLevel: recorder.micLevel,
            isMicMuted: recorder.micMuted,
            isMonitoring: recorder.isMonitoring,
            isRecording: recorder.isRecording
        )
        return HStack(spacing: 18) {
            input(assessment.system, icon: "speaker.wave.2")
            input(assessment.mic, icon: "mic")
            Spacer()
        }
        .padding(10)
        .background(.background, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(.separator.opacity(0.55), lineWidth: 1))
    }

    private func input(_ input: AudioHealthAssessment.Input, icon: String) -> some View {
        Label(input.title, systemImage: icon)
            .foregroundStyle(color(for: input.status))
            .help(input.detail)
    }

    private func color(for status: AudioHealthAssessment.Status) -> Color {
        switch status {
        case .ok: .green
        case .warning: .orange
        case .neutral: .secondary
        }
    }
}

private struct RecordDashboardHealthSummary: View {
    let report: RecordingHealthReport

    var body: some View {
        HStack(spacing: 16) {
            Label(report.systemSignalSeen ? "System audio captured" : "No system audio", systemImage: report.systemSignalSeen ? "checkmark.circle.fill" : "speaker.slash.fill")
                .foregroundStyle(report.systemSignalSeen ? .green : .orange)
            Label(report.micSignalSeen ? "Mic captured" : "No mic signal", systemImage: report.micSignalSeen ? "checkmark.circle.fill" : "mic.slash.fill")
                .foregroundStyle(report.micSignalSeen ? .green : .orange)
            if report.clippingEvents > 0 {
                Label("\(report.clippingEvents) clipping events", systemImage: "waveform.path.badge.exclamationmark")
                    .foregroundStyle(.red)
            }
            if report.droppedBuffers > 0 {
                Label("\(report.droppedBuffers) dropped buffers", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            }
            Spacer()
        }
        .padding(10)
        .background(.background, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(.separator.opacity(0.55), lineWidth: 1))
    }
}

private struct RecordDashboardFooter: View {
    @ObservedObject var model: AppModel

    var body: some View {
        let fullPath = model.recorder.outputFolder?.path ?? model.outputFolder.path
        VStack(alignment: .leading, spacing: 4) {
            Text("Output: \(fullPath)")
                .font(.system(.caption, design: .monospaced))
                .lineLimit(2)
                .truncationMode(.middle)
                .help(fullPath)
                .accessibilityValue(fullPath)
            HStack {
                Label("Writes one combined recording.mp4 file", systemImage: "doc.badge.gearshape")
                Spacer()
                Label("Captures without changing Mac output", systemImage: "speaker.wave.2")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            if model.lastRecordingSavedAsAudioFallback {
                Label("Last recording recovered as audio", systemImage: "waveform.badge.exclamationmark")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct RecordDashboardFrameMarker: NSViewRepresentable {
    let identifier: String

    func makeNSView(context _: Context) -> RecordDashboardFrameMarkerView {
        let view = RecordDashboardFrameMarkerView(frame: .zero)
        view.setAccessibilityIdentifier(identifier)
        return view
    }

    func updateNSView(_: RecordDashboardFrameMarkerView, context _: Context) {}
}

private final class RecordDashboardFrameMarkerView: NSView {}
