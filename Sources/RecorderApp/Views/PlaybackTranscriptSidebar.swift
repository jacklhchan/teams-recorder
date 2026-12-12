import SwiftUI

struct PlaybackTranscriptSidebar: View {
    let timeline: PlaybackTimeline
    let progress: TimeInterval
    let seek: (TimeInterval) -> Void
    @State private var follow = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let active = timeline.active(at: progress)
        VStack(spacing: 6) {
            HStack {
                Label(timeline.hasSpeech || !timeline.plainText.isEmpty ? "Transcript" : "Bookmarks",
                      systemImage: "text.alignleft")
                    .font(.headline)
                Spacer()
                if timeline.hasSpeech {
                    Toggle("Follow", isOn: $follow)
                        .toggleStyle(.button)
                        .controlSize(.small)
                        .accessibilityIdentifier("recorder.playback.follow")
                }
            }
            .padding(.horizontal, 6)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(timeline.rows.indices, id: \.self) { index in
                            cue(timeline.rows[index], index: index, highlighted: index == active)
                                .id(index)
                        }
                        if !timeline.plainText.isEmpty {
                            Text("No timing information available")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text(timeline.plainText)
                                .textSelection(.enabled)
                        }
                    }
                }
                .onChange(of: follow ? active : nil, initial: true) { _, next in
                    guard let next else { return }
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
                        proxy.scrollTo(next, anchor: .center)
                    }
                }
            }
        }
        .padding(10)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .accessibilityIdentifier("recorder.playback.transcript")
    }

    private func cue(_ row: PlaybackTimeline.Row, index: Int, highlighted: Bool) -> some View {
        Button { seek(row.seconds) } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    if row.bookmark {
                        Image(systemName: "bookmark.fill").foregroundStyle(.orange)
                    } else if highlighted {
                        Image(systemName: "waveform").foregroundStyle(.tint)
                    }
                    Text(row.timestamp).monospacedDigit()
                    if !row.speaker.isEmpty { Text(row.speaker).lineLimit(1) }
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(highlighted ? Color.accentColor : Color.secondary)
                Text(row.text)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.accentColor.opacity(highlighted ? 0.14 : 0), in: RoundedRectangle(cornerRadius: 9))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: highlighted)
        .accessibilityAddTraits(highlighted ? .isSelected : [])
        .accessibilityHint("Jump to this point in the recording")
        .accessibilityIdentifier("recorder.playback.cue.\(index)")
        .background(RecorderPanelRenderLocationMarker(productionIdentifier: "recorder.playback.cue.\(index)"))
    }
}
