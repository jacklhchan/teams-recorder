import XCTest
@testable import RecorderApp

final class VirtualMicStatusTests: XCTestCase {
    func testReadyPresentationOnlyClaimsObservableBridgeAndMuteState() {
        XCTAssertEqual(
            VirtualMicStatusPresentation.make(
                installation: .ready,
                publisher: .ready,
                inputMuteControlAvailable: true
            ),
            .init(
                title: "Virtual mic active",
                detail: "Recorder mute controls output",
                tone: .ready
            )
        )
    }

    func testUnavailablePublisherKeepsDriverStatusActionable() {
        XCTAssertEqual(
            VirtualMicStatusPresentation.make(
                installation: .ready,
                publisher: .unavailable,
                inputMuteControlAvailable: false
            ),
            .init(
                title: "Bridge unavailable",
                detail: "Local recording continues",
                tone: .warning
            )
        )
    }

    func testReadyPresentationUsesAppMuteCopyWhenInputHandlerIsUnavailable() {
        XCTAssertEqual(
            VirtualMicStatusPresentation.make(
                installation: .ready,
                publisher: .ready,
                inputMuteControlAvailable: false
            ),
            .init(
                title: "Virtual mic active",
                detail: "App mute controls output",
                tone: .ready
            )
        )
    }

    func testReadyDriverWithStoppedPublisherIsIdle() {
        XCTAssertEqual(
            VirtualMicStatusPresentation.make(
                installation: .ready,
                publisher: .stopped,
                inputMuteControlAvailable: true
            ),
            .init(
                title: "Driver ready",
                detail: "Virtual mic idle",
                tone: .neutral
            )
        )
    }

    func testEnumeratedRemovedDriverRequiresRestart() {
        XCTAssertEqual(
            VirtualMicStatusPresentation.make(
                installation: .removalNeedsReboot,
                publisher: .stopped,
                inputMuteControlAvailable: false
            ),
            .init(
                title: "Restart required",
                detail: "Virtual microphone removal pending",
                tone: .warning
            )
        )
    }

    func testInstalledDriverThatIsNotEnumeratedRequiresRestart() {
        XCTAssertEqual(
            VirtualMicStatusPresentation.make(
                installation: .installedNeedsReboot,
                publisher: .stopped,
                inputMuteControlAvailable: true
            ),
            .init(
                title: "Restart required",
                detail: "Restart your Mac to load the updated virtual mic driver",
                tone: .warning
            )
        )
    }

    func testInstallationUsesExactDriverPathAndDeviceUID() {
        XCTAssertEqual(
            VirtualMicInstallation.driverURL.path,
            "/Library/Audio/Plug-Ins/HAL/LocalRecorderVirtualMic.driver"
        )
        XCTAssertEqual(
            VirtualMicInstallation.deviceUID,
            "local.meeting.recorder.virtual-mic.v1"
        )
    }

    func testUpgradePresentationTakesPrecedenceOverPublisherReady() {
        let presentation = VirtualMicStatusPresentation.make(
            installation: .upgradeRequired, publisher: .ready, inputMuteControlAvailable: true
        )
        XCTAssertEqual(presentation.title, "Driver update required")
        XCTAssertEqual(presentation.tone, .warning)
    }

    func testInstalledAndLoadedVersionAreVerifiedIndependently() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let driver = root.appendingPathComponent("LocalRecorderVirtualMic.driver")
        let contents = driver.appendingPathComponent("Contents")
        let device = AudioDevice(id: 7, uid: VirtualMicInstallation.deviceUID, name: "Virtual Mic", manufacturer: "", channelCount: 1)
        var devices: [AudioDevice] = []
        var loadedModel: String?
        func state() -> VirtualMicInstallationState {
            VirtualMicInstallation.currentState(at: driver, inputDevices: { devices }, modelUID: {
                XCTAssertEqual($0, device.id)
                return loadedModel
            })
        }
        func install(_ build: String) throws {
            let data = try PropertyListSerialization.data(fromPropertyList: ["CFBundleVersion": build], format: .xml, options: 0)
            try data.write(to: contents.appendingPathComponent("Info.plist"), options: .atomic)
        }

        XCTAssertEqual(state(), .absent)
        devices = [device]
        XCTAssertEqual(state(), .removalNeedsReboot)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        XCTAssertEqual(state(), .upgradeRequired)
        try install("1")
        loadedModel = "local.meeting.recorder.virtual-mic.model.v1"
        XCTAssertEqual(state(), .upgradeRequired)
        try install("2")
        XCTAssertEqual(state(), .installedNeedsReboot)
        loadedModel = nil
        XCTAssertEqual(state(), .installedNeedsReboot)
        devices = []
        XCTAssertEqual(state(), .installedNeedsReboot)
        devices = [device]
        loadedModel = "local.meeting.recorder.virtual-mic.model.v2"
        XCTAssertEqual(state(), .ready)
    }
}
