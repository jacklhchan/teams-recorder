import Foundation

struct AppPaths: Sendable {
    let homeDirectory: URL
    let applicationSupportRoot: URL

    static let live = AppPaths(
        homeDirectory: FileManager.default.homeDirectoryForCurrentUser,
        applicationSupportRoot: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    )

    // An AppModel constructed by XCTest must never publish fake media into the real recovery queue.
    static var forAppModel: AppPaths {
        if ProcessInfo.processInfo.processName == "xctest" || Bundle.allBundles.contains(where: { $0.bundleURL.pathExtension == "xctest" }) {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("RecorderTest-" + UUID().uuidString, isDirectory: true)
            return AppPaths(homeDirectory: root, applicationSupportRoot: root)
        }
        return .live
    }

    var recordingsDirectory: URL {
        homeDirectory.appendingPathComponent("Downloads", isDirectory: true)
    }

    var appSupportDirectory: URL {
        applicationSupportRoot.appendingPathComponent("Local Meeting Recorder", isDirectory: true)
    }

    var setupLogURL: URL {
        appSupportDirectory.appendingPathComponent("setup.log")
    }

    var diagnosticsDirectory: URL {
        appSupportDirectory.appendingPathComponent("Diagnostics", isDirectory: true)
    }

    var pendingRecordingsDirectory: URL {
        appSupportDirectory.appendingPathComponent("Pending Recordings", isDirectory: true)
    }

    var recordingPublicationManifestURL: URL {
        pendingRecordingsDirectory.appendingPathComponent("publication-queue-v1.json")
    }

    var omlxSettingsURL: URL {
        homeDirectory.appendingPathComponent(".omlx/settings.json")
    }
}
