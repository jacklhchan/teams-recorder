import SwiftUI

struct PostCallSpeakerPicker: View {
    @AppStorage(PostCallSpeakerMode.preference) private var mode: PostCallSpeakerMode = .balanced

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Picker("Astra 會後講者辨識", selection: $mode) {
                ForEach(PostCallSpeakerMode.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("recorder.post-call.speakers")
            Text(mode.detail).font(.caption).foregroundStyle(.secondary)
            Text("套用到之後嘅自動及手動 Astra 轉錄。有獨立聲軌時，咪高峰主導嘅發言會標示為 Mic。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if mode != .lightweight && !LocalSpeakerAnalysis().available {
                Text("未安裝本機講者模型，將使用 Lightweight。").font(.caption).foregroundStyle(.orange)
            }
        }
    }
}
