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
            if CommandLine.arguments.contains("--teams-screen-viability-probe") {
                TeamsCaptureViabilityProbeView()
            } else {
                ContentView(model: appDelegate.runtime.model, navigationOverride: $navigation)
                    .environment(\.postMeetingNotifications, appDelegate.postMeetingNotifications)
                    .background(PostMeetingWindowOpener(delegate: appDelegate))
                    .background(
                        MainWindowIdentifierView()
                            .frame(width: 0, height: 0)
                    )
            }
        }
        .windowStyle(.titleBar)
        .commands {
            CommandMenu("Recording") {
                if !CommandLine.arguments.contains("--teams-screen-viability-probe") {
                    RecordingMenuButton(model: appDelegate.runtime.model) {
                        navigation.select(.record, hasUnsavedChanges: false)
                    }
                }
            }
        }
    }
}

struct RecordingMenuButton: View {
    @ObservedObject var model: AppModel
    let selectDashboard: () -> Void
    @Environment(\.openWindow) private var openWindow

    var isEnabled: Bool {
        !model.isFinalizingRecording && (model.recorder.isRecording ||
            (!model.isCaptureLifecycleWorking && !model.isRecordingPreflightWorking))
    }

    var body: some View {
        Button("Start / Stop Recording") {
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
        guard !CommandLine.arguments.contains("--teams-screen-viability-probe"),
              PostMeetingNotifications.hasNotificationHost else { return }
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
        notification.request.content.categoryIdentifier == PostMeetingNotifications.category ? [.banner, .list] : []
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
        if !CommandLine.arguments.contains("--teams-screen-viability-probe") {
            postMeetingObservation = runtime.model.$postMeetingJobs
                .map { Set($0.filter { $0.stage == .ready }.map(\.id)) }
                .removeDuplicates()
                .sink { [weak self] ids in self?.postMeetingNotifications.updateReadyIDs(ids) }
        }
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
