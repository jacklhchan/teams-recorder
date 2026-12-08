import CoreAudio
import XCTest
@testable import RecorderApp

@MainActor
final class InputMuteAudioSessionTests: XCTestCase {
    func testRecordingEngineActivatesSwitchesAndDeactivatesInputMuteSession() async throws {
        let capture = SpyMicrophoneSwitchCaptureSource()
        let session = SpyInputMuteAudioSession()
        let engine = RecordingEngine(
            captureSource: capture,
            inputMuteAudioSession: session
        )

        try await engine.startMonitoring(selection: .allSystemAudio, microphoneUID: "airpods-uid")
        XCTAssertEqual(session.events, [.activate("airpods-uid")])

        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("input-mute-session-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        _ = try await engine.start(
            selection: .allSystemAudio,
            microphoneUID: "airpods-uid",
            baseFolder: folder
        )

        let outcome = await engine.switchMicrophone(to: "usb-mic-uid")
        XCTAssertEqual(outcome, .switched(previousUID: "airpods-uid", currentUID: "usb-mic-uid"))
        XCTAssertEqual(session.events, [.activate("airpods-uid"), .activate("usb-mic-uid")])

        _ = await engine.stop()
        XCTAssertEqual(
            session.events,
            [.activate("airpods-uid"), .activate("usb-mic-uid"), .deactivate]
        )
    }

    func testInProcessInputMuteSessionSkipsVirtualMicUID() {
        XCTAssertNil(
            InProcessInputMuteSession.defaultResolveDeviceID(for: VirtualMicInstallation.deviceUID)
        )
    }

    func testAppModelReconcilesMutedAirPodsWhenInputSessionActivates() async {
        let session = SpyInputMuteAudioSession()
        let capture = SpyMicrophoneSwitchCaptureSource()
        let recorder = RecordingEngine(
            captureSource: capture,
            inputMuteAudioSession: session
        )
        let controller = MutableFakeInputMuteController(initiallyMuted: false)
        let model = AppModel(
            recorder: recorder,
            inputDevices: { [] },
            defaultInputDeviceID: { nil },
            performStartupWork: false,
            inputMuteControllerFactory: { _ in controller }
        )
        model.installInputMuteHandling()
        XCTAssertFalse(model.nativeInputMicMuted)

        controller.liveMuted = true
        session.triggerActivated()
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(20))

        XCTAssertTrue(model.nativeInputMicMuted)
        XCTAssertTrue(recorder.micMuted)

        session.triggerHardwareMute(false)
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(20))

        XCTAssertFalse(model.nativeInputMicMuted)
        XCTAssertFalse(recorder.micMuted)
    }
}

private final class SpyInputMuteAudioSession: InputMuteAudioSessionControlling, @unchecked Sendable {
    enum Event: Equatable {
        case activate(String?)
        case deactivate
    }

    private let lock = NSLock()
    private var recordedEvents: [Event] = []
    private var onActivated: (@Sendable () -> Void)?
    private var onHardwareMuteChange: (@Sendable (Bool) -> Void)?

    var events: [Event] {
        lock.lock()
        defer { lock.unlock() }
        return recordedEvents
    }

    func setHandlers(
        onActivated: (@Sendable () -> Void)?,
        onHardwareMuteChange: (@Sendable (Bool) -> Void)?
    ) {
        lock.lock()
        self.onActivated = onActivated
        self.onHardwareMuteChange = onHardwareMuteChange
        lock.unlock()
    }

    func activate(microphoneUID: String?) {
        lock.lock()
        recordedEvents.append(.activate(microphoneUID))
        lock.unlock()
    }

    func deactivate() {
        lock.lock()
        recordedEvents.append(.deactivate)
        lock.unlock()
    }

    func triggerActivated() {
        lock.lock()
        let handler = onActivated
        lock.unlock()
        handler?()
    }

    func triggerHardwareMute(_ muted: Bool) {
        lock.lock()
        let handler = onHardwareMuteChange
        lock.unlock()
        handler?(muted)
    }
}

private final class MutableFakeInputMuteController: InputMuteControlling {
    var liveMuted: Bool
    private(set) var isMuted: Bool

    init(initiallyMuted: Bool) {
        liveMuted = initiallyMuted
        isMuted = initiallyMuted
    }

    func refreshMutedState() -> Bool {
        isMuted = liveMuted
        return liveMuted
    }

    func install(onChange _: @escaping (Bool) -> Void) throws {
        isMuted = liveMuted
    }

    func setMuted(_ muted: Bool) throws {
        liveMuted = muted
        isMuted = muted
    }

    func uninstall() {}
}

private final class SpyMicrophoneSwitchCaptureSource: CaptureSourceProtocol {
    var screenVideoFormat: ScreenVideoFormat { ScreenVideoFormat(width: 1600, height: 900, pixelFormat: kCVPixelFormatType_32BGRA) }
    var supportsLiveMicrophoneSwitch: Bool { true }

    func refreshContent() async throws -> [CaptureApplication] { [] }

    func refreshTeamsWindows() async throws -> [TeamsWindowSnapshot] { [] }

    func reconnect(selection _: ResolvedCaptureSelection) async throws {}

    func updateVideoTarget(_: TeamsWindowIdentity?) async throws -> CaptureFilterRevision {
        CaptureFilterRevision(sessionGeneration: 1, revision: 1)
    }

    func start(
        selection _: ResolvedCaptureSelection,
        microphoneUID _: String?,
        onAudio _: @escaping (AudioFrameBlock) -> Void,
        onVideo _: @escaping (ScreenVideoFrame) -> Void,
        onEvent _: @escaping (CaptureEvent) -> Void
    ) async throws {}

    func switchMicrophone(
        to microphoneUID: String?,
        lifecycle _: MicrophoneSwitchLifecycleToken
    ) async -> MicrophoneSwitchOutcome {
        .switched(previousUID: nil, currentUID: microphoneUID)
    }

    func stop() async {}
}
