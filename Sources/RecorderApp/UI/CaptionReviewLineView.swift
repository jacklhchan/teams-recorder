import SwiftUI

struct CaptionReviewLineView: View {
    let line: CaptionReviewLine
    let resolve: ((UUID, Int, CaptionWordDecision) throws -> Void)?
    let pauseFollowing: () -> Void
    let beginEditing: (CaptionWordEditTarget) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if !line.prefix.isEmpty {
                Text(line.prefix).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            }
            if line.parts.contains(where: \.isChange) {
                CaptionWordLayout {
                    ForEach(line.parts) { part in
                        if part.isChange {
                            CaptionChangeButton(part: part, actionID: "caption.word.\(line.id).\(part.id)", editable: resolve != nil, pauseFollowing: pauseFollowing) {
                                beginEditing(CaptionWordEditTarget(lineID: line.id, part: part))
                            } discard: {
                                guard let resolve else { throw CaptionWordError.stale }
                                try resolve(line.id, part.id, .discard)
                            }
                        } else {
                            let words = CaptionReviewPart.tokens(part.text)
                            ForEach(words.indices, id: \.self) { index in
                                Text(verbatim: words[index]).font(.title3)
                            }
                        }
                    }
                }
            } else {
                Text(verbatim: line.parts.map(\.text).joined())
                    .font(.title3).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct CaptionChangeButton: View {
    let part: CaptionReviewPart
    let actionID: String
    let editable: Bool
    let pauseFollowing: () -> Void
    let edit: () -> Void
    let discard: () throws -> Void
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.recorderReduceMotionOverride) private var reduceMotionOverride
    private var reduceMotion: Bool { reduceMotionOverride ?? systemReduceMotion }
    @State private var hovering = false
    @State private var open = false
    private enum CloseAction { case edit, discard }
    @State private var closeAction: CloseAction?
    @State private var error: String?

    var body: some View {
        Button(action: showActions) {
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: part.text.isEmpty ? "刪除" : display(part.text))
                    .font(.title3.weight(.medium))
                    .foregroundStyle(Color.accentColor)
                if !part.original.isEmpty {
                    Text(verbatim: display(part.original))
                        .strikethrough().font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 2)
            .background(Color.accentColor.opacity(open ? 0.20 : (hovering ? 0.15 : 0.08)),
                        in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(Color.accentColor.opacity(open || hovering ? 0.55 : 0), lineWidth: 1)
                    .allowsHitTesting(false)
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: hovering)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: open)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .captionActionIdentifier(actionID, onPress: showActions)
        .disabled(!editable)
        .onHover { hovering = editable && $0 }
        .help("修改字詞或撤回這項校訂")
        .accessibilityLabel("原文「" + part.original + "」，校訂為「" + part.text + "」")
        .popover(isPresented: $open, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Button(action: startEdit) { Label("編輯", systemImage: "pencil") }
                    .buttonStyle(.borderedProminent)
                    .captionActionIdentifier("caption.word.edit", onPress: startEdit)
                    Button(action: startDiscard) { Label("撤回", systemImage: "xmark") }
                    .buttonStyle(.bordered)
                    .help("捨棄這項 AI 修改，還原原文")
                    .captionActionIdentifier("caption.word.discard", onPress: startDiscard)
                }
                if let error {
                    Label(error, systemImage: "exclamationmark.circle")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            .padding(12)
            .onDisappear {
                guard let action = closeAction else { return }
                Task { @MainActor in
                    closeAction = nil
                    switch action {
                    case .edit:
                        edit()
                    case .discard:
                        do {
                            try withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) { try discard() }
                        } catch {
                            self.error = error.localizedDescription
                            open = true
                        }
                    }
                }
            }
        }
    }

    private func showActions() {
        guard editable, closeAction == nil else { return }
        pauseFollowing()
        error = nil
        open = true
    }

    private func startEdit() {
        guard open, closeAction == nil else { return }
        closeAction = .edit
        open = false
    }

    private func startDiscard() {
        guard open, closeAction == nil else { return }
        // Restoring the original removes this button from the row.
        closeAction = .discard
        open = false
    }

    private func display(_ value: String) -> String {
        value.allSatisfy(\.isWhitespace) ? "空格" : value
    }
}

struct CaptionWordEditTarget: Identifiable {
    let lineID: UUID
    let part: CaptionReviewPart
    struct ID: Hashable {
        let line: UUID
        let part: Int
    }
    var id: ID { ID(line: lineID, part: part.id) }
}

struct CaptionWordEditor: View {
    let target: CaptionWordEditTarget
    let save: (String) throws -> Void
    @State private var draft: String
    @State private var error: String?
    @FocusState private var focused: Bool
    @Environment(\.dismiss) private var dismiss

    init(target: CaptionWordEditTarget, save: @escaping (String) throws -> Void) {
        self.target = target
        self.save = save
        _draft = State(initialValue: target.part.text)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("修改校訂字詞", systemImage: "pencil.line").font(.headline)
            if !target.part.original.isEmpty {
                Text(verbatim: target.part.original)
                    .strikethrough()
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("原文「" + target.part.original + "」")
            }
            TextField("修改字詞", text: $draft)
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .onSubmit(commit)
                .accessibilityIdentifier("caption.word.editor")
            if let error {
                Label(error, systemImage: "exclamationmark.circle")
                    .font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("儲存", action: commit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .captionActionIdentifier("caption.word.save", onPress: commit)
            }
        }
        .padding(20)
        .frame(width: 300)
        .onAppear { focused = true }
    }

    private func commit() {
        do {
            try save(draft)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// Keep the original directly beneath its replacement, wrapping each pair as one item.
private struct CaptionWordLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(width: proposal.width ?? .infinity, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let layout = arrange(width: bounds.width, subviews: subviews)
        for (view, frame) in zip(subviews, layout.frames) {
            view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                       anchor: .topLeading, proposal: ProposedViewSize(frame.size))
        }
    }

    private func arrange(width: CGFloat, subviews: Subviews) -> (size: CGSize, frames: [CGRect]) {
        var frames: [CGRect] = []
        var x: CGFloat = 0, y: CGFloat = 0, height: CGFloat = 0, used: CGFloat = 0
        for view in subviews {
            var size = view.sizeThatFits(.unspecified)
            if size.width > width { size = view.sizeThatFits(.init(width: width, height: nil)) }
            if x > 0 && x + size.width > width {
                x = 0
                y += height + 4
                height = 0
            }
            frames.append(CGRect(origin: .init(x: x, y: y), size: size))
            x += size.width
            used = max(used, x)
            height = max(height, size.height)
        }
        return (.init(width: width.isFinite ? width : used, height: y + height), frames)
    }
}

extension View {
    @ViewBuilder
    func captionActionIdentifier(_ id: String, onPress: (() -> Void)? = nil) -> some View {
        #if DEBUG
        if let onPress {
            accessibilityIdentifier(id).background(RecorderSettingsAccessibilityMarker(identifier: id + ".marker", onPress: onPress))
        } else {
            accessibilityIdentifier(id).background(RecorderPanelRenderLocationMarker(productionIdentifier: id))
        }
        #else
        accessibilityIdentifier(id)
        #endif
    }
}
