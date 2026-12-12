import AppKit
import SwiftUI

/// A recording may be running with only Teams in front. Present without activating Recorder.
@MainActor
final class RecordingSilenceReminderPanel {
    private var panel: NSPanel?
    private var displayed: RecordingSilenceReminder?

    func present(_ reminder: RecordingSilenceReminder,
                 keep: @escaping (RecordingSilenceEpisode) -> Void,
                 stop: @escaping (RecordingSilenceEpisode) -> Void) -> Bool {
        guard let screen = NSScreen.main else { return false }
        let window = panel ?? makePanel()
        panel = window
        let content = RecordingSilenceReminderView(
            reminder: reminder,
            keep: { keep(reminder.episode) },
            stop: { stop(reminder.episode) }
        )
        if displayed != reminder {
            if let host = window.contentView as? NSHostingView<RecordingSilenceReminderView> {
                host.rootView = content
            } else {
                window.contentView = NSHostingView(rootView: content)
            }
        }
        if displayed?.episode != reminder.episode || !window.isVisible {
            window.setFrameTopLeftPoint(NSPoint(x: screen.visibleFrame.maxX - window.frame.width - 18,
                                                y: screen.visibleFrame.maxY - 18))
            window.orderFrontRegardless()
            NSAccessibility.post(element: window, notification: .announcementRequested, userInfo: [
                .announcement: "兩路音訊持續靜音。請選擇繼續或停止錄音。"
            ])
        }
        displayed = reminder
        return window.isVisible && window.occlusionState.contains(.visible)
    }

    func dismiss() {
        panel?.orderOut(nil)
        displayed = nil
    }

    private func makePanel() -> NSPanel {
        let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 370, height: 140),
                             styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: true)
        window.title = "錄音靜音提醒"
        window.level = .floating
        window.hidesOnDeactivate = false
        window.becomesKeyOnlyIfNeeded = true
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.isReleasedWhenClosed = false
        return window
    }
}

private struct RecordingSilenceReminderView: View {
    let reminder: RecordingSilenceReminder
    let keep: () -> Void
    let stop: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("咪高峰及系統音訊已靜音 \(reminder.minutes) 分鐘", systemImage: "waveform.slash")
                .font(.headline)
            if let remaining = reminder.secondsLeft {
                Text("將於 \(remaining) 秒後停止並儲存錄音。").monospacedDigit()
            } else {
                Text("錄音會繼續，直至你選擇停止。")
            }
            HStack {
                Spacer()
                Button("停止並儲存", action: stop)
                Button("繼續錄音", action: keep).buttonStyle(.borderedProminent)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
