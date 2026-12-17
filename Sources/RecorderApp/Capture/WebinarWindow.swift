import AppKit
import ScreenCaptureKit

/// A browser window is pinned across scheduling and capture. A title can change
/// while the webinar loads, so it is display metadata only.
struct WebinarWindow: Identifiable, Codable, Hashable, Sendable {
    let identity: TeamsWindowIdentity
    let title: String
    let name: String
    let bundleIdentifier: String
    let launchDate: Date

    var id: TeamsWindowIdentity { identity }
    var application: CaptureApplication {
        CaptureApplication(processID: identity.processID, bundleIdentifier: bundleIdentifier,
                           name: name, webinarWindow: self)
    }

    static func supports(_ bundle: String) -> Bool {
        switch bundle {
        case "com.apple.Safari", "com.google.Chrome", "com.microsoft.edgemac",
             "company.thebrowser.Browser", "org.mozilla.firefox", "com.brave.Browser": true
        default: false
        }
    }

    static func available() async throws -> [WebinarWindow] {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        return content.windows.compactMap { window in
            guard let owner = window.owningApplication, supports(owner.bundleIdentifier),
                  window.windowLayer == 0, window.isOnScreen, !window.frame.isEmpty,
                  let process = NSRunningApplication(processIdentifier: owner.processID),
                  process.bundleIdentifier == owner.bundleIdentifier, !process.isTerminated,
                  let launch = process.launchDate else { return nil }
            return WebinarWindow(identity: .init(processID: owner.processID, windowID: window.windowID),
                                 title: window.title ?? "", name: owner.applicationName,
                                 bundleIdentifier: owner.bundleIdentifier, launchDate: launch)
        }
    }

    func matches(windowID: CGWindowID, processID: pid_t, bundleIdentifier: String, launchDate: Date?) -> Bool {
        Self.supports(bundleIdentifier) && self.bundleIdentifier == bundleIdentifier &&
            identity.processID == processID && identity.windowID == windowID && self.launchDate == launchDate
    }

    func resolve(in content: SCShareableContent) -> SCWindow? {
        guard let process = NSRunningApplication(processIdentifier: identity.processID),
              process.bundleIdentifier == bundleIdentifier, !process.isTerminated else { return nil }
        return content.windows.first { window in
            guard window.windowLayer == 0, let owner = window.owningApplication else { return false }
            return matches(windowID: window.windowID, processID: owner.processID,
                           bundleIdentifier: owner.bundleIdentifier, launchDate: process.launchDate)
        }
    }
}

extension ResolvedCaptureSelection {
    var webinarWindow: WebinarWindow? {
        guard case let .application(app) = self else { return nil }
        return app.webinarWindow
    }
}
