import SwiftUI

struct HandoffControls: View {
    @ObservedObject var model: AppModel
    @ObservedObject var delivery: DSHDelivery
    var meeting: UUID?
    @State private var open = false

    var body: some View {
        if meeting == nil {
            Toggle("同時交畀 DSH", isOn: Binding(get: { delivery.enabled }, set: { delivery.enable($0) }))
                .disabled(!delivery.enabled && (model.privacyModeEnabled || !model.codexPostCallEnabled))
                .accessibilityIdentifier("recorder.dsh.enabled")
            Text("只限開啟後開始嘅會議。確認項目先會交 Astra 定稿同之後嘅修訂。關閉會停止待送工作，已收妥嘅稿可逐場撤權。")
                .font(.caption).foregroundStyle(.secondary)
            if let message = delivery.message { Text(message).font(.caption) }
        }
        Button {
            open = true
        } label: {
            Label(meeting == nil ? "交收紀錄同項目…" : "交收…", systemImage: "tray.2")
        }
        .disabled(model.privacyModeEnabled)
        .sheet(isPresented: $open) { HandoffView(model: model, delivery: delivery, meeting: meeting) }
    }
}

private struct HandoffView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var delivery: DSHDelivery
    let meeting: UUID?
    @Environment(\.dismiss) private var dismiss
    @State private var jobs: [TeamsPostMeetingJob] = []
    @State private var chosen = Set<UUID>()
    @State private var project: DSHWorkspace?
    @State private var feedback: String?
    @State private var receipts = [UUID: DotDeliveryStatus]()
    @State private var withdrawing: UUID?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Astra 會後稿交收").font(.title2.bold())
                Spacer()
                Button("重新核對") { reload(); project = nil; delivery.refresh() }
                Button("完成") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            Text("可勾選同一系列嘅多場會議。DSH 只保存已確認嘅稿，唔會自動摘要。")
                .foregroundStyle(.secondary)
            if let note = feedback ?? delivery.message { Text(note).foregroundStyle(.secondary) }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(jobs) { job in
                        row(job)
                        Divider()
                    }
                    if jobs.isEmpty { Text("暫時未有交收紀錄。") }
                }
            }
            if delivery.enabled {
                Picker("DSH 項目", selection: $project) {
                    Text("請選擇客戶同項目").tag(nil as DSHWorkspace?)
                    ForEach(delivery.projects) { option in
                        Text(option.label).tag(Optional(option))
                    }
                }
                if let project { Text(project.label).font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) }
                HStack {
                    Text("已選 \(chosen.count) 場").foregroundStyle(.secondary)
                    Spacer()
                    Button("確認並交畀 DSH") {
                        if let project { delivery.confirm(chosen, project: project) }
                        chosen.removeAll()
                    }.disabled(chosen.isEmpty || project.map { !delivery.projects.contains($0) } != false)
                }
            }
        }
        .padding(22).frame(width: 720, height: 530)
        .onAppear {
            reload()
            if let meeting, delivery.items.contains(where: { $0.id == meeting && $0.phase == .waiting }) {
                chosen.insert(meeting)
            }
            delivery.refresh()
        }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(4))
                if !Task.isCancelled { reload() }
            }
        }
        .onChange(of: model.privacyModeEnabled) { if model.privacyModeEnabled { dismiss() } }
        .onChange(of: model.outputFolder) { dismiss() }
        .alert("撤回 DSH 讀取權？", isPresented: Binding(get: { withdrawing != nil },
            set: { if !$0 { withdrawing = nil } }), presenting: withdrawing) { id in
            Button("撤權", role: .destructive) { delivery.revoke(id); chosen.remove(id) }
            Button("取消", role: .cancel) {}
        } message: { _ in Text("即時停止待送工作。Mac mini 確認後會移除已交收嘅稿，Your dot 不受影響。") }
    }

    private func reload() {
        guard !model.privacyModeEnabled else { return }
        jobs = model.handoffJobs().sorted {
            if ($0.id == meeting) != ($1.id == meeting) { return $0.id == meeting }
            return $0.meetingStart > $1.meetingStart
        }
        var result = [UUID: DotDeliveryStatus]()
        for job in jobs {
            if let id = job.dotRequestID { result[job.id] = try? model.dotSharingFeature.store.deliveryStatus(id: id) }
        }
        receipts = result
    }

    @ViewBuilder private func row(_ job: TeamsPostMeetingJob) -> some View {
        let item = delivery.items.first { $0.id == job.id }
        let title = model.sessions.first { $0.folderURL.path == job.folderURL.path }?.displayName ?? job.folderURL.lastPathComponent
        HStack {
            if let item, [.waiting, .revoked].contains(item.phase), let since = delivery.state.since,
               item.started.timeIntervalSince1970 >= since {
                Toggle(title, isOn: Binding(get: { chosen.contains(job.id) }, set: {
                    if $0 { chosen.insert(job.id) } else { chosen.remove(job.id) }
                })).toggleStyle(.checkbox)
            } else { Text(title) }
            Spacer()
            Text(job.meetingStart.formatted()).font(.caption)
        }.fontWeight(.semibold)
        HStack {
            Text("Your dot").frame(width: 82, alignment: .leading)
            if let id = job.dotRequestID {
                if let status = receipts[job.id] {
                    Text(status.message)
                    if let last = status.lastSuccess { Text(last.formatted()).font(.caption) }
                    if status.canRetry {
                        Button("重試通知") {
                            do { try model.dotSharingFeature.store.retryDelivery(id: id); reload() }
                            catch { feedback = "未能重試 Your dot，請檢查連接。" }
                        }
                    }
                } else { Text("無法核對回條") }
            } else if job.pendingDotSHA != nil && model.autoDotSince != nil {
                Text("等候核實定稿同排隊")
                Button("重試") { model.retryDotHandoff() }
            } else { Text("未排隊") }
        }
        HStack(alignment: .top) {
            Text("DSH").frame(width: 82, alignment: .leading)
            if let item {
                VStack(alignment: .leading, spacing: 3) {
                    Text("\(item.phase.rawValue) · v\(item.revision) · \(item.digest.dropFirst(7).prefix(10))")
                    if let target = item.target { Text(target.label).font(.caption).textSelection(.enabled) }
                    if let error = item.failure { Text(error).foregroundStyle(.orange) }
                    if let last = item.success { Text("上次收妥 \(last.formatted())").font(.caption) }
                }
                Spacer()
                if item.failure != nil { Button("重試") { delivery.retry(job.id) } }
                if ![.revoked, .withdrawing].contains(item.phase) {
                    Button("撤權") { withdrawing = job.id }
                }
            } else { Text("未授權") }
        }
    }
}
