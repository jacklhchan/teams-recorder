import CoreAudio
import Foundation

enum VirtualMicInstallationState: Equatable {
    case absent
    case upgradeRequired
    case installedNeedsReboot
    case ready
    case removalNeedsReboot
}

enum VirtualMicStatusTone: Equatable {
    case neutral
    case ready
    case warning
}

struct VirtualMicStatusPresentation: Equatable {
    let title: String
    let detail: String
    let tone: VirtualMicStatusTone

    static func make(
        installation: VirtualMicInstallationState,
        publisher: VirtualMicPublisherState,
        inputMuteControlAvailable: Bool
    ) -> VirtualMicStatusPresentation {
        switch installation {
        case .absent:
            return .init(
                title: "Not installed",
                detail: "Local Recorder Virtual Mic",
                tone: .neutral
            )
        case .upgradeRequired:
            return .init(
                title: "Driver update required",
                detail: "Install the updated virtual mic driver, then restart your Mac",
                tone: .warning
            )
        case .installedNeedsReboot:
            return .init(
                title: "Restart required",
                detail: "Restart your Mac to load the updated virtual mic driver",
                tone: .warning
            )
        case .removalNeedsReboot:
            return .init(
                title: "Restart required",
                detail: "Virtual microphone removal pending",
                tone: .warning
            )
        case .ready:
            switch publisher {
            case .ready:
                return .init(
                    title: "Virtual mic active",
                    detail: inputMuteControlAvailable
                        ? "Recorder mute controls output"
                        : "App mute controls output",
                    tone: .ready
                )
            case .unavailable:
                return .init(
                    title: "Bridge unavailable",
                    detail: "Local recording continues",
                    tone: .warning
                )
            case .stopped:
                return .init(
                    title: "Driver ready",
                    detail: "Virtual mic idle",
                    tone: .neutral
                )
            }
        }
    }
}

struct VirtualMicInstallation {
    static let driverURL = URL(
        fileURLWithPath: "/Library/Audio/Plug-Ins/HAL/LocalRecorderVirtualMic.driver",
        isDirectory: true
    )
    static let deviceUID = "local.meeting.recorder.virtual-mic.v1"

    static let secureModelUID = "local.meeting.recorder.virtual-mic.model.v2"
    private static let minimumDriverBuild = 2

    static func currentState(
        at url: URL = driverURL,
        inputDevices: () -> [AudioDevice] = AudioDeviceManager.inputDevices,
        modelUID: (AudioDeviceID) -> String? = AudioDeviceManager.modelUID
    ) -> VirtualMicInstallationState {
        let loaded = inputDevices().first { $0.uid == deviceUID }
        guard FileManager.default.fileExists(atPath: url.path) else {
            return loaded == nil ? .absent : .removalNeedsReboot
        }
        // Read the installed file directly. Bundle caches Info.plist across a
        // driver replacement while Core Audio may still advertise the old model.
        let plist = url.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plist),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let version = info["CFBundleVersion"] as? String,
              let build = Int(version), build >= minimumDriverBuild else {
            return .upgradeRequired
        }
        guard let loaded, modelUID(loaded.id) == secureModelUID else { return .installedNeedsReboot }
        return .ready
    }
}
