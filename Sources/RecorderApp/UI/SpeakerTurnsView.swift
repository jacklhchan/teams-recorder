import SwiftUI

private struct PlayTranscriptTurnKey: EnvironmentKey {
    static let defaultValue: ((TimeInterval) -> Void)? = nil
}

extension EnvironmentValues {
    var playTranscriptTurn: ((TimeInterval) -> Void)? {
        get { self[PlayTranscriptTurnKey.self] }
        set { self[PlayTranscriptTurnKey.self] = newValue }
    }
}

/// Edits the regular editor draft. Save and discard keep their existing revision checks.
struct SpeakerTurnsView: View {
    @Binding var text: String
    let report: TranscriptQualityReport?
    @Environment(\.playTranscriptTurn) private var play
    @State private var rows = [PlaybackTimeline.Row]()
    @State private var names = [String]()
    @State private var selected: String?
    @State private var newName = ""
    @State private var expanded = true
    @State private var refresh = false

    var body: some View {
        VStack(spacing: 0) {
            if !rows.isEmpty {
                DisclosureGroup(isExpanded: $expanded) {
                    VStack(alignment: .leading, spacing: 9) {
                        HStack {
                            Text("撳時間回播，撳講者名可以全稿改名。")
                                .font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            if !names.isEmpty {
                                Menu("講者改名", systemImage: "person.crop.circle.badge.pencil") {
                                    ForEach(names, id: \.self) { name in
                                        Button(name) { select(name) }
                                    }
                                }
                                .fixedSize()
                                .accessibilityIdentifier("recorder.transcript.speakers.rename")
                            }
                        }
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 10) {
                                ForEach(rows.indices, id: \.self) { index in
                                    let row = rows[index]
                                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                                        Button { play?(row.seconds) } label: {
                                            Label(row.timestamp, systemImage: "play.fill")
                                                .font(.caption.monospacedDigit())
                                        }
                                        .buttonStyle(.borderless)
                                        .disabled(play == nil)
                                        .accessibilityIdentifier("recorder.transcript.turn.\(index)")
                                        #if DEBUG
                                        .background(RecorderPanelRenderLocationMarker(productionIdentifier: "recorder.transcript.turn.\(index)"))
                                        #endif
                                        Button(row.speaker) { select(row.speaker) }
                                            .font(.callout.weight(.medium))
                                            .lineLimit(1).frame(width: 80, alignment: .leading)
                                            .buttonStyle(.borderless)
                                            .disabled(row.speaker == "Speaker ?")
                                            .help(row.speaker == "Speaker ?" ? "聲音不足以辨認，可直接編輯下方逐字稿。" : row.speaker)
                                        Text(row.text).textSelection(.enabled)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                    }
                                }
                            }
                        }
                        .frame(height: min(240, CGFloat(rows.count * 48 + 12)))
                    }.padding(.top, 8)
                } label: {
                    Label("講者與時間  ·  \(rows.count) 段", systemImage: "person.2.fill")
                        .font(.headline)
                }
                .padding(12)
                .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 10))
            }
        }
        .onChange(of: report?.transcriptSHA256) { _, _ in refresh.toggle() }
        .task(id: Update(text: text, refresh: refresh)) {
            let draft = text
            guard draft.contains("] "), draft.contains("：") else { rows = []; names = []; return }
            do { try await Task.sleep(for: .milliseconds(160)) } catch { return }
            let result = await Task.detached(priority: .utility) { [report] in
                let timeline = PlaybackTimeline.make(sidecar: nil, quality: report, text: draft, duration: 0)
                return (timeline.rows.filter { !$0.speaker.isEmpty }, SpeakerLine.names(draft))
            }.value
            guard !Task.isCancelled, draft == text else { return }
            rows = result.0
            names = result.1
        }
        .sheet(isPresented: Binding(get: { selected != nil }, set: { if !$0 { selected = nil } })) {
            if let selected {
                let changed = SpeakerLine.renaming(text, from: selected, to: newName)
                VStack(alignment: .leading, spacing: 14) {
                    Text("更改 \(selected) 嘅名稱").font(.headline)
                    TextField("講者名稱", text: $newName)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityIdentifier("recorder.transcript.speakers.name")
                    Text("套用至呢份草稿嘅所有同名發言。儲存後生效，已交畀 Dot 嘅副本會保留原樣。")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    if changed == nil && !newName.isEmpty && newName != selected {
                        Text("請用未被使用嘅名稱，最多 48 字，唔包括冒號、方括號或換行。")
                            .font(.caption).foregroundStyle(.orange)
                    }
                    HStack {
                        Spacer()
                        Button("取消") { self.selected = nil }.keyboardShortcut(.cancelAction)
                        Button("套用全稿") {
                            if let changed { text = changed; self.selected = nil }
                        }
                        .keyboardShortcut(.defaultAction).disabled(changed == nil)
                    }
                }
                .frame(width: 340).padding(22)
            }
        }
    }

    private struct Update: Equatable { let text: String; let refresh: Bool }
    private func select(_ name: String) {
        newName = name.hasPrefix("Speaker ") ? "" : name
        selected = name
    }
}
