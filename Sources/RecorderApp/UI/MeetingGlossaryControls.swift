import SwiftUI

struct MeetingGlossaryControls: View {
    @ObservedObject var glossary: MeetingGlossary
    let windowTitle: String?
    @State private var showingImport = false
    @State private var termsDraft = ""
    @State private var termStatus: String?
    @State private var termError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Picker("客戶／項目", selection: Binding(
                    get: { glossary.selectedProject },
                    set: { glossary.select($0) }
                )) {
                    Text("未選擇項目").tag(nil as ProjectGlossary.ID?)
                    ForEach(glossary.projects) { item in
                        Text(item.name).tag(Optional(item.id))
                    }
                }
                .pickerStyle(.menu)
                .accessibilityIdentifier("recorder.record.glossary-project")
                .background(RecorderDestinationAccessibilityMarker(
                    identifier: "recorder.record.glossary-project.marker", label: "客戶／項目"
                ).allowsHitTesting(false))

                Button("匯入詞彙表") { showingImport = true }
                    .accessibilityIdentifier("recorder.record.import-glossary")
                    .background(RecorderDestinationAccessibilityMarker(
                        identifier: "recorder.record.import-glossary.marker", label: "匯入詞彙表"
                    ).allowsHitTesting(false))
            }
            if glossary.selectedProject == nil, !glossary.projects.isEmpty {
                if let suggested = glossary.suggestion(windowTitle: windowTitle) {
                    Button("使用建議項目：\(suggested.name)") { glossary.select(suggested.id) }
                }
                TextField("議程或會議主題（選填）", text: Binding(
                    get: { glossary.agenda }, set: { glossary.updateAgenda($0) }
                ))
                .accessibilityLabel("議程或會議主題")
            }
            HStack(spacing: 8) {
                TextField("今次會議用語（逗號分隔，最多 6 個）", text: $termsDraft)
                    .accessibilityLabel("今次會議用語")
                    .accessibilityIdentifier("recorder.record.meeting-terms")
                    .background(RecorderDestinationAccessibilityMarker(
                        identifier: "recorder.record.meeting-terms.marker", label: "今次會議用語"
                    ).allowsHitTesting(false))
                    .onSubmit(applyTerms)
                Button("套用") { applyTerms() }
                    .disabled(termsDraft == glossary.meetingTermsText)
            }
            if glossary.selectedProject != nil, !glossary.vocabulary.temporaryTerms.isEmpty {
                Button("加入項目詞庫") { saveTermsToProject() }
                    .disabled(termsDraft != glossary.meetingTermsText)
            }
            if let termError {
                Text(termError).foregroundStyle(.red).font(.caption)
            } else if let termStatus {
                Text(termStatus).foregroundStyle(.secondary).font(.caption)
            }
        }
        .frame(maxWidth: 480, alignment: .leading)
        .onAppear { termsDraft = glossary.meetingTermsText }
        .onChange(of: glossary.meetingTermsText) { _, text in
            termsDraft = text
            termError = nil
            termStatus = nil
        }
        .onChange(of: glossary.selectedProject) { _, _ in
            termError = nil
            termStatus = nil
        }
        .onChange(of: glossary.meetingID) { _, _ in
            termsDraft = ""
            termError = nil
            termStatus = nil
        }
        .sheet(isPresented: $showingImport) {
            MeetingGlossaryImportSheet(glossary: glossary)
        }
    }

    private func applyTerms() {
        if glossary.updateMeetingTerms(termsDraft) {
            termError = nil
        } else {
            termError = "每次可套用最多 6 個用語，每個用語最多 120 bytes。"
        }
    }

    private func saveTermsToProject() {
        do {
            let added = try glossary.saveMeetingTermsToSelectedProject()
            termStatus = added == 0 ? "已經在項目詞庫" : "已加入 \(added) 個用語"
            termError = nil
        } catch {
            termError = error.localizedDescription
        }
    }
}

private struct MeetingGlossaryImportSheet: View {
    @ObservedObject var glossary: MeetingGlossary
    @Environment(\.dismiss) private var dismiss
    @State private var json = ""
    @State private var preview: ProjectGlossary?
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("匯入專案詞彙表").font(.headline)
            Text("將 Your dot 整理嘅 JSON 貼入。aliases 可填常見誤辨寫法，keywords 可填相關話題。")
                .fixedSize(horizontal: false, vertical: true)
            Text(#"{"customer":"ExampleCo","project":"Campus Wi-Fi","terms":[{"term":"GateGuard","aliases":["Gate guard"],"keywords":["防火牆"]}]}"#)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
            TextEditor(text: $json)
                .font(.system(.body, design: .monospaced))
                .frame(height: 120)
                .border(.quaternary)
                .accessibilityLabel("詞彙表 JSON")
                .onChange(of: json) { _, _ in
                    preview = nil
                    error = nil
                }
            if let preview {
                let existing = glossary.projects.first { $0.id == preview.id }
                Text(existing == nil
                     ? "\(preview.name) · \(preview.terms.count) 個詞"
                     : "\(preview.name) · 將取代目前第 \(existing?.version ?? 1) 版")
                    .font(.subheadline.weight(.semibold))
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(preview.terms, id: \.term) { entry in
                            Text(([entry.term] + (entry.aliases ?? []) + (entry.keywords ?? []))
                                .joined(separator: " · "))
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 120)
            }
            if let error {
                Text(error).foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("預覽") {
                    do {
                        preview = try ProjectGlossary.decode(json)
                        error = nil
                    } catch {
                        preview = nil
                        self.error = error.localizedDescription
                    }
                }
                .disabled(json.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("確認匯入") {
                    guard let preview else { return }
                    do {
                        try glossary.save(preview)
                        dismiss()
                    } catch {
                        self.error = error.localizedDescription
                    }
                }
                .disabled(preview == nil)
            }
        }
        .padding(20)
        .frame(width: 540)
    }
}
