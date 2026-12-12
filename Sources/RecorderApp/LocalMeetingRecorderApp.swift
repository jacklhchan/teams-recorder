import AppKit
import Combine
import UserNotifications
import SwiftUI

enum AppLaunchMode: Equatable {
    case interactive
    case backgroundControl

    init(arguments: [String]) {
        self = arguments.contains("--background-control")
            ? .backgroundControl
            : .interactive
    }
}

@main
struct LocalMeetingRecorderApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var navigation = RecorderNavigationState(selection: .record)

    var body: some Scene {
        Window("Local Meeting Recorder", id: "main") {
            ContentView(model: appDelegate.runtime.model, navigationOverride: $navigation)
                .environment(\.postMeetingNotifications, appDelegate.postMeetingNotifications)
                .background(PostMeetingWindowOpener(delegate: appDelegate))
                .background(
                    MainWindowIdentifierView()
                        .frame(width: 0, height: 0)
                )
        }
        .windowStyle(.titleBar)
        .commands {
            CommandMenu("Recording") {
                RecorderQuickActions(model: appDelegate.runtime.model, statusMenu: false, navigate: select)
            }
        }

        MenuBarExtra {
            RecorderQuickActions(model: appDelegate.runtime.model, statusMenu: true, navigate: select)
        } label: {
            RecorderMenuIcon(model: appDelegate.runtime.model)
        }
    }

    private func select(_ destination: RecorderDestination) {
        navigation.select(destination)
    }
}

private struct RecorderMenuIcon: View {
    let model: AppModel
    @State private var active = false
    @State private var warning = false

    var body: some View {
        Image(systemName: warning && active ? "exclamationmark.triangle.fill" : active ? "record.circle.fill" : "waveform")
            .accessibilityLabel(warning && active ? "Recorder needs attention" : active ? "Recording" : "Recorder")
            .onReceive(model.recorder.$isRecording.removeDuplicates()) { active = $0 }
            .onReceive(model.$liveRecordingWarnings.map { !$0.isEmpty }.removeDuplicates()) { warning = $0 }
    }
}

private struct RecorderQuickActions: View {
    @ObservedObject var model: AppModel
    let statusMenu: Bool
    let navigate: (RecorderDestination) -> Void
    @Environment(\.openWindow) private var openWindow

    private func show(_ destination: RecorderDestination? = nil) {
        NSApp.setActivationPolicy(.regular)
        if let destination { navigate(destination) }
        openWindow(id: "main")
        NSApp.activate(ignoringOtherApps: true)
    }

    var body: some View {
        let command = RecordingMenuButton(model: model, selectDashboard: { show(.record) })
        let active = model.recorder.isRecording && !model.isFinalizingRecording
        if statusMenu {
            Button("Open Recorder") { show() }
            if active, let warning = model.liveRecordingWarnings.first {
                Text(warning.message)
            }
            Divider()
            Button(command.actionTitle) { command.perform { show(.record) } }
                .disabled(!command.isEnabled)
        } else {
            RecordingMenuButton(model: model) { navigate(.record) }
        }
        Button(model.localMicMuted ? "Unmute Recorder Microphone" : "Mute Recorder Microphone") {
            guard model.recorder.isRecording, !model.isFinalizingRecording else { return }
            model.toggleRecorderMicMute(source: "Recording menu")
        }
        .disabled(!active)
        Button(active && !model.captions.isEnabled(on: model.recorder) ? "Set Up Live Transcript…" : "Open Live Transcript") {
            guard model.recorder.isRecording, !model.isFinalizingRecording else { return }
            if model.captions.isEnabled(on: model.recorder) { model.captions.showWindow() }
            else { show(.record) }
        }
        .disabled(!active)
        .keyboardShortcut(statusMenu ? nil : KeyboardShortcut("t", modifiers: [.command, .shift]))
        if model.showsReconnect {
            Button("Reconnect Meeting Audio", action: model.reconnectSelectedApplication)
                .disabled(!model.canReconnect)
        }
        Divider()
        Button("Show Recordings") { show(.recordings) }
            .keyboardShortcut(statusMenu ? nil : KeyboardShortcut("l", modifiers: [.command, .shift]))
        if statusMenu {
            Button("Recording Health") { show(.health) }
            Divider()
            Button("Quit Recorder") { NSApp.terminate(nil) }
        }
    }
}

struct RecordingMenuButton: View {
    @ObservedObject var model: AppModel
    let selectDashboard: () -> Void
    @Environment(\.openWindow) private var openWindow

    var actionTitle: String {
        if model.isFinalizingRecording { return "Saving Recording…" }
        return model.recorder.isRecording ? "Stop Recording" : "Start Recording"
    }

    var isEnabled: Bool {
        !model.isFinalizingRecording && (model.recorder.isRecording ||
            (!model.isCaptureLifecycleWorking && !model.isRecordingPreflightWorking))
    }

    var body: some View {
        Button(actionTitle) {
            perform {
                selectDashboard()
                openWindow(id: "main")
            }
        }
        .keyboardShortcut("r", modifiers: [.command, .shift])
        .disabled(!isEnabled)
    }

    func perform(showDashboard: () -> Void) {
        guard isEnabled else { return }
        if !model.recorder.isRecording {
            showDashboard()
            if case .warning = model.recordingPreflightState { return }
        }
        model.startOrStop()
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    let postMeetingNotifications = PostMeetingNotifications()
    fileprivate var reopenMainWindow: (() -> Void)?
    private var postMeetingObservation: AnyCancellable?
    private var runtimeStorage: AppRuntime?
    private let launchMode = AppLaunchMode(arguments: CommandLine.arguments)

    @MainActor
    var runtime: AppRuntime {
        if let runtimeStorage {
            return runtimeStorage
        }
        let runtime = AppRuntime()
        runtimeStorage = runtime
        return runtime
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        guard PostMeetingNotifications.hasNotificationHost else { return }
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let review = UNNotificationAction(identifier: PostMeetingNotifications.reviewAction,
                                          title: "Review Transcript", options: [.foreground])
        let later = UNNotificationAction(identifier: PostMeetingNotifications.laterAction,
                                         title: "Later", options: [])
        center.setNotificationCategories([UNNotificationCategory(
            identifier: PostMeetingNotifications.category, actions: [review, later],
            intentIdentifiers: [], options: []
        )])
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [PostMeetingNotifications.category, RecordingAlerts.category].contains(notification.request.content.categoryIdentifier) ? [.banner, .list] : []
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        let request = response.notification.request
        guard let id = PostMeetingNotifications.reviewID(
            category: request.content.categoryIdentifier, request: request.identifier, action: response.actionIdentifier
        ) else { return }
        await MainActor.run {
            self.postMeetingNotifications.requestReview(id)
            NSApp.setActivationPolicy(.regular)
            if let window = self.mainWindow { window.makeKeyAndOrderFront(nil) }
            else { self.reopenMainWindow?() }
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if launchMode == .interactive, PostMeetingNotifications.hasNotificationHost {
            Task { @MainActor in
                await RecordingAlerts.checkAuthorization(defaults: .standard) {
                    (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert])) == true
                }
            }
        }
        postMeetingObservation = runtime.model.$postMeetingJobs
            .map { Set($0.filter { $0.stage == .ready }.map(\.id)) }
            .removeDuplicates()
            .sink { [weak self] ids in self?.postMeetingNotifications.updateReadyIDs(ids) }
        switch launchMode {
        case .interactive:
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
            DispatchQueue.main.async {
                self.mainWindow?.makeKeyAndOrderFront(nil)
            }
        case .backgroundControl:
            NSApp.setActivationPolicy(.accessory)
            DispatchQueue.main.async {
                self.mainWindow?.orderOut(nil)
            }
        }
    }

    func applicationShouldHandleReopen(
        _ sender: NSApplication,
        hasVisibleWindows flag: Bool
    ) -> Bool {
        sender.setActivationPolicy(.regular)
        sender.activate(ignoringOtherApps: true)
        mainWindow?.makeKeyAndOrderFront(nil)
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let state = runtimeStorage?.model.terminationState ?? .ready
        guard state != .ready else { return .terminateNow }
        sender.activate(ignoringOtherApps: true)
        mainWindow?.makeKeyAndOrderFront(nil)
        let alert = NSAlert()
        alert.alertStyle = .warning
        switch state {
        case .starting:
            alert.messageText = "Recording is starting"
            alert.informativeText = "Wait for recording to start, then stop it before quitting. Closing the window keeps the app running."
        case .recording:
            alert.messageText = "Recording is still active"
            alert.informativeText = "Stop the recording and allow the local file to finish before quitting. You can close the window and keep recording."
        case .finalizing:
            alert.messageText = "Finishing your recording"
            alert.informativeText = "The local recording file is still being finalized. Keep the app running until this finishes. You can close the window; processing will continue."
        case .ready:
            return .terminateNow
        }
        alert.addButton(withTitle: "Keep App Running")
        alert.runModal()
        return .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        postMeetingObservation?.cancel()
        reopenMainWindow = nil
        runtimeStorage?.shutdown()
    }

    private var mainWindow: NSWindow? {
        NSApp.windows.first {
            $0.identifier == .localMeetingRecorderMain
        }
    }
}

extension NSUserInterfaceItemIdentifier {
    static let localMeetingRecorderMain =
        NSUserInterfaceItemIdentifier("local-meeting-recorder-main")
}

private struct PostMeetingWindowOpener: View {
    let delegate: AppDelegate
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Color.clear.frame(width: 0, height: 0)
            .onAppear { delegate.reopenMainWindow = { openWindow(id: "main") } }
    }
}

private struct MainWindowIdentifierView: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        MainWindowIdentifierNSView()
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}

private final class MainWindowIdentifierNSView: NSView {
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.identifier = .localMeetingRecorderMain
    }
}
