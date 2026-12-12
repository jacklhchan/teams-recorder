import AppKit
import SwiftUI

/// The floating window and the recording-free preview use the same presentation.
struct CaptionWindowPresentation: View {
    let modelTitle: String
    let status: String
    let rows: [CaptionUtterance]
    let confirmed: String
    let provisional: String
    let effectiveText: String
    let reviewed: String?
    let reviewStatus: String
    var controls: CaptionTransportControls?
    var reviewLines: [CaptionReviewLine] = []
    var resolveWord: ((UUID, Int, CaptionWordDecision) throws -> Void)?
    var reviewedProvisional: String?
    var saveWording: ((String, String) throws -> Void)?
    var collapse: (() -> Void)?
    var dismiss: (() -> Void)?
    var reviewProviderTitle = "AI 文字校訂"
    var speakers: [CaptionSpeaker] = []
    var renameSpeaker: ((String, String) throws -> Void)?
    var activeLanguage: MeetingLanguage? = nil
    var changeLanguage: ((MeetingLanguage) -> Void)? = nil
    @State private var renamingSpeaker: CaptionSpeaker?

    private enum Focus: Hashable { case transcript, editButton(String), editor }
    @FocusState private var focus: Focus?
    @State private var showReview = true
    @State private var following = true
    @State private var editing: CaptionUtterance?
    @State private var wordEditor: CaptionWordEditTarget?
    @State private var wording = ""
    @State private var saveError: String?
    @State private var preview = CaptionPreview()
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.recorderReduceMotionOverride) private var reduceMotionOverride
    private var reduceMotion: Bool { reduceMotionOverride ?? systemReduceMotion }

    private var isReviewed: Bool { reviewed != nil && showReview }
    private var shownProvisional: String {
        isReviewed ? reviewedProvisional ?? provisional : provisional
    }
    private var copyText: String {
        guard isReviewed, let reviewed else { return effectiveText }
        return [reviewed.isEmpty ? confirmed : reviewed, shownProvisional]
            .filter { !$0.isEmpty }.joined(separator: "\n")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if reviewed != nil {
                Picker("字幕版本", selection: $showReview) {
                    Text("即時逐字稿").tag(false)
                    Text("AI 校訂稿").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .disabled(editing != nil)
                .padding(.horizontal, 16)
                .padding(.bottom, 10)
                .accessibilityIdentifier("caption.version")
            }
            if let controls {
                controls.padding(.horizontal, 14).padding(.bottom, 8)
            }
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        transcript
                        Color.clear.frame(height: 14).id("caption.bottom")
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.top, 14)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .focusable()
                .focused($focus, equals: .transcript)
                .accessibilityLabel(isReviewed ? "AI 校訂稿" : "即時逐字稿")
                .defaultScrollAnchor(.bottom, for: .initialOffset)
                .defaultScrollAnchor(following ? .bottom : nil, for: .sizeChanges)
                .onScrollPhaseChange { _, newPhase in
                    if newPhase == .interacting { following = false }
                }
                .onKeyPress(keys: [.pageUp, .upArrow, .home]) { _ in
                    following = false
                    return .ignored
                }
                .onChange(of: confirmed) { if !isReviewed { follow(proxy) } }
                .onChange(of: reviewed) { if isReviewed { follow(proxy) } }
                .onChange(of: preview.visible) { follow(proxy) }
                .onChange(of: shownProvisional) { if reduceMotion { follow(proxy) } }
                .onChange(of: showReview) {
                    focus = .transcript
                    follow(proxy)
                }

                // An earlier provisional turn can temporarily hide a selected confirmed row.
                if let editing, !rows.contains(where: { $0.id == editing.id }) {
                    editor(for: editing).padding(.horizontal, 16).padding(.vertical, 8)
                }
                Divider()
                HStack(spacing: 10) {
                    Button {
                        following.toggle()
                        if following {
                            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.20)) { follow(proxy) }
                        }
                    } label: {
                        Label(following ? "暫停跟隨" : "返回最新", systemImage: following ? "pause" : "arrow.down.to.line")
                    }
                    .disabled(editing != nil)
                    .accessibilityValue(following ? "正在跟隨最新字幕" : "已暫停跟隨")
                    .accessibilityIdentifier("caption.follow")
                    .help(following ? "暫停自動捲動，繼續接收字幕" : "捲到最新字幕並繼續跟隨")
                    Spacer()
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(copyText, forType: .string)
                    } label: {
                        Label("複製", systemImage: "doc.on.doc")
                    }
                    .disabled(copyText.isEmpty)
                    .accessibilityLabel(isReviewed ? "複製校訂稿" : "複製目前逐字稿")
                    .accessibilityIdentifier("caption.copy")
                }
                .buttonStyle(.borderless)
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
            }
        }
        // Keep in-progress input alive when overlapping speech temporarily hides its row.
        .sheet(item: $wordEditor, onDismiss: { focus = .transcript }) { target in
            CaptionWordEditor(target: target) { draft in
                guard let resolveWord else { throw CaptionWordError.stale }
                try resolveWord(target.lineID, target.part.id, .edit(draft))
            }
        }
        .sheet(item: $renamingSpeaker) { speaker in
            SpeakerNameEditor(speaker: speaker) { name in
                guard let renameSpeaker else { throw CaptionWordError.stale }
                try renameSpeaker(speaker.id, name)
            }
        }
        .task(id: shownProvisional) {
            preview.update(shownProvisional)
            while !reduceMotion && !preview.isComplete {
                do { try await Task.sleep(for: .milliseconds(24)) } catch { return }
                preview.advance()
            }
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: isReviewed ? "text.badge.checkmark" : "waveform")
                .font(.title2.weight(.medium))
                .foregroundStyle(Color.accentColor)
                .frame(width: 32, height: 32)
                .background(.tint.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: isReviewed)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(isReviewed ? "AI 校訂稿" : "即時逐字稿")
                    .font(.headline)
                    .fixedSize(horizontal: false, vertical: true)
                let engine = isReviewed ? reviewProviderTitle : modelTitle
                let state = controls?.inputWarning?.message ?? (isReviewed ? reviewStatus : status)
                Text([controls?.inputWarning == nil ? engine : "", state].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .gesture(WindowDragGesture())
            Spacer(minLength: 0)
            if let changeLanguage, let activeLanguage {
                Menu {
                    if let controls {
                        Button(action: controls.autoLanguage) {
                            if controls.mixedLanguage { Label("Auto · 粵 / 普 / EN", systemImage: "checkmark") }
                            else { Text("Auto · 粵 / 普 / EN") }
                        }
                    }
                    ForEach(MeetingLanguage.allCases, id: \.self) { language in
                        Button {
                            changeLanguage(language)
                        } label: {
                            if language == activeLanguage, controls?.mixedLanguage != true {
                                Label(language.displayName, systemImage: "checkmark")
                            } else {
                                Text(language.displayName)
                            }
                        }
                    }
                } label: {
                    Label(activeLanguage.displayName, systemImage: "globe").labelStyle(.iconOnly)
                }
                .fixedSize()
                .help("切換即時字幕語言（目前：\(controls?.mixedLanguage == true ? "Auto" : activeLanguage.displayName)）")
                .accessibilityLabel("Spoken language")
                .accessibilityValue(controls?.mixedLanguage == true ? "Auto" : activeLanguage.displayName)
                .accessibilityIdentifier("caption.language")
                .disabled(editing != nil)
            }
            if renameSpeaker != nil && !speakers.isEmpty {
                Menu {
                    ForEach(speakers) { speaker in
                        Button(speaker.name) { renamingSpeaker = speaker }
                    }
                } label: {
                    Label("講者改名", systemImage: "person.2").labelStyle(.iconOnly)
                }
                .fixedSize()
                .help("為今次會議的講者改名")
                .accessibilityIdentifier("caption.speakers")
            }
            if let collapse {
                Button(action: collapse) { Image(systemName: "arrow.down.right.and.arrow.up.left") }
                    .accessibilityLabel("縮細字幕卡").accessibilityIdentifier("caption.collapse")
                    .help("縮細字幕卡").disabled(editing != nil)
            }
            if let dismiss {
                Button(action: dismiss) { Image(systemName: "xmark") }
                    .accessibilityLabel("關閉字幕視窗").help("關閉字幕視窗")
                    .disabled(editing != nil)
            }
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    @ViewBuilder private var transcript: some View {
        let structured = !isReviewed && !rows.isEmpty
        let annotated = isReviewed && !reviewLines.isEmpty
        let fallback = isReviewed && !(reviewed ?? "").isEmpty ? reviewed ?? "" : confirmed
        let confirmedRows = annotated ? [] : (structured ? rows : renderedRows(fallback))
        if annotated {
            ForEach(reviewLines) { line in
                CaptionReviewLineView(line: line, resolve: resolveWord, pauseFollowing: { following = false }) { target in
                    wordEditor = target
                }
            }
        } else {
            ForEach(confirmedRows) { row in
                if editing?.id == row.id {
                    editor(for: row)
                } else {
                    line(row, editable: structured && saveWording != nil)
                }
            }
        }
        if !shownProvisional.isEmpty {
            let text = reduceMotion || preview.visible.isEmpty || !shownProvisional.hasPrefix(preview.visible)
                ? shownProvisional : preview.visible
            VStack(alignment: .leading, spacing: 7) {
                Label("暫定字幕", systemImage: "ellipsis")
                    .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                ForEach(renderedRows(text)) { row in
                    line(row, editable: false)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("caption.provisional")
        } else if confirmedRows.isEmpty && !annotated {
            Text(isReviewed ? "等候校訂結果…" : "等候語音…")
                .foregroundStyle(.secondary)
        }
    }

    private func line(_ row: CaptionUtterance, editable: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            if !row.speaker.isEmpty {
                if let id = row.speakerId, id.hasPrefix("remote-"), renameSpeaker != nil {
                    Button(row.speaker) { renamingSpeaker = CaptionSpeaker(id: id, name: row.speaker) }
                        .buttonStyle(.link)
                        .font(.callout.weight(.semibold))
                        .help("為今次會議的講者改名")
                        .lineLimit(2)
                        .captionActionIdentifier("caption.speaker." + row.id)
                } else {
                    Text(row.speaker)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(row.speaker == "我" ? Color.accentColor : Color.secondary)
                }
            }
            Text(LiveCaptionPresentation.display(row.text))
                .font(.title2)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            if editable {
                Button {
                    following = false
                    editing = row
                    wording = row.text
                    saveError = nil
                } label: {
                    Image(systemName: "pencil").frame(width: 24, height: 24)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .disabled(editing != nil)
                .accessibilityLabel("修改" + row.speaker + "的字幕")
                .help("修改這句字幕")
                .focused($focus, equals: .editButton(row.id))
            }
        }
        .accessibilityElement(children: .contain)
    }

    private func editor(for row: CaptionUtterance) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(row.speaker.isEmpty ? "修改字幕" : "修改" + row.speaker + "的字幕")
                .font(.callout.weight(.semibold))
            TextField("字幕文字", text: $wording, axis: .vertical)
                .lineLimit(2...5)
                .textFieldStyle(.roundedBorder)
                .focused($focus, equals: .editor)
                .onAppear { focus = .editor }
                .accessibilityIdentifier("caption.editor")
            if let saveError { Text(saveError).font(.callout).foregroundStyle(.primary) }
            HStack {
                Spacer()
                Button("取消") { finishEditing(row.id) }.keyboardShortcut(.cancelAction)
                Button("儲存") {
                    do {
                        guard let saveWording else { return }
                        try saveWording(row.id, wording)
                        finishEditing(row.id)
                    } catch { saveError = error.localizedDescription }
                }
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(saveWording == nil || wording.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    private func finishEditing(_ id: String) {
        editing = nil
        saveError = nil
        Task { @MainActor in
            await Task.yield()
            focus = rows.contains(where: { $0.id == id }) ? .editButton(id) : .transcript
        }
    }

    private func follow(_ proxy: ScrollViewProxy) {
        if following && editing == nil && wordEditor == nil { proxy.scrollTo("caption.bottom", anchor: .bottom) }
    }

    private func renderedRows(_ text: String) -> [CaptionUtterance] {
        text.split(separator: "\n").enumerated().map { index, body in
            let speaker = (["我", "對方"] + speakers.map(\.name)).first { body.hasPrefix($0 + "：") }
            return CaptionUtterance(id: "display-\(index)",
                                    text: speaker.map { String(body.dropFirst($0.count + 1)) } ?? String(body),
                                    speaker: speaker ?? "")
        }
    }
}

private struct SpeakerNameEditor: View {
    let save: (String) throws -> Void
    @State private var name: String
    @FocusState private var focused: Bool
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss

    init(speaker: CaptionSpeaker, save: @escaping (String) throws -> Void) {
        self.save = save
        _name = State(initialValue: speaker.name)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("講者改名").font(.headline)
            TextField("今次會議的講者名稱", text: $name)
                .focused($focused)
                .accessibilityIdentifier("caption.speaker.name")
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("儲存") {
                    do { try save(name); dismiss() } catch { self.error = error.localizedDescription }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .captionActionIdentifier("caption.speaker.save")
            }
        }.padding().frame(minWidth: 280)
        .onAppear { focused = true }
    }
}

#if DEBUG
struct CaptionWindowFixture: View {
    @State private var rows = [
        CaptionUtterance(id: "a", text: "聽朝十點開會，你得唔得閒？", speaker: "我"),
        CaptionUtterance(id: "b", text: "得呀，我會帶埋份時間表。", speaker: "對方"),
        CaptionUtterance(id: "c", text: "好，我哋到時逐項睇。", speaker: "我")
    ]

    @State private var sampleReview = CaptionReviewLine(prefix: "我：", parts:
        CaptionReviewPart.diff(original: "我哋用 forty gate 做測試。", corrected: "我哋用 FortiGate 做測試。"))

    var body: some View {
        let partial = "對方：我諗仲有一樣要傾"
        let text = rows.map(\.line).joined(separator: "\n")
        CaptionWindowPresentation(modelTitle: "香港粵語 Qwen 1.7B v2.1", status: "正在辨識粵語",
                                  rows: rows, confirmed: text, provisional: partial,
                                  effectiveText: text + "\n" + partial, reviewed: text, reviewStatus: "已完成校訂",
                                  reviewLines: [sampleReview], resolveWord: { _, index, decision in
                                      switch decision {
                                      case .discard: sampleReview.parts[index].text = sampleReview.parts[index].original
                                      case .edit(let text): sampleReview.parts[index].text = text
                                      }
                                  }, saveWording: { id, wording in
                                      if let i = rows.firstIndex(where: { $0.id == id }) {
                                          rows[i] = .init(id: id, text: wording, speaker: rows[i].speaker)
                                      }
                                  })
    }
}

private struct CaptionWindow_Previews: PreviewProvider {
    static var previews: some View {
        CaptionWindowFixture().frame(width: 340, height: 360)
        CaptionWindowFixture().frame(width: 560, height: 430).preferredColorScheme(.dark)
    }
}
#endif
