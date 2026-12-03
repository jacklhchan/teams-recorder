import SwiftUI

struct RecordingMicrophonePicker: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Label("Microphone", systemImage: "mic")
                Picker("Microphone", selection: Binding(
                    get: { model.selectedMicDevice },
                    set: { model.selectMicrophone($0) }
                )) {
                    Text("Choose microphone").tag(Optional<AudioDevice>.none)
                    // Keep the active choice visible if it was unplugged; a
                    // refresh must not silently select a different input.
                    if let selected = model.selectedMicDevice, !model.devices.contains(selected) {
                        Text("\(selected.displayName) (unavailable)").tag(Optional(selected))
                    }
                    ForEach(model.devices) { device in
                        Text(device.displayName).tag(Optional(device))
                    }
                }
                .labelsHidden()
                .disabled(!model.microphoneSelectionEnabled)
                .accessibilityIdentifier("recorder.record.microphone")
                .background(RecorderDestinationAccessibilityMarker(
                    identifier: "recorder.record.microphone",
                    label: model.selectedMicDevice?.displayName ?? "Choose microphone"
                ))
                Button(action: model.refreshDevices) { Image(systemName: "arrow.clockwise") }
                    .help("Refresh microphones")
                    .disabled(model.isMicrophoneSwitchPending)
            }
            if model.isMicrophoneSwitchPending {
                Text("Switching microphone…").font(.caption)
            } else if let message = model.microphoneSwitchMessage {
                Text(message).font(.caption).foregroundStyle(.secondary)
            } else if model.recorder.isRecording {
                Text("Switch input without starting a new recording. Microphone audio may have a short gap.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
    }
}
