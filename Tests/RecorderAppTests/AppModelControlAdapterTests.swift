import XCTest
@testable import RecorderApp
@testable import RecorderControl

@MainActor
final class AppModelControlAdapterTests: XCTestCase {
    func testSetAutoOnIsIdempotent() async {
        let model = makeModel()
        let adapter = AppModelControlAdapter(model: model)

        let first = await adapter.handle(.init(
            requestID: "auto-1", command: .setAuto, argument: "on"
        ))
        let second = await adapter.handle(.init(
            requestID: "auto-2", command: .setAuto, argument: "on"
        ))

        XCTAssertTrue(first.ok)
        XCTAssertTrue(second.ok)
        XCTAssertTrue(model.teamsAutoMeetingEnabled)
    }

    func testStopWhenNothingIsActiveIsSuccessfulNoOp() async {
        let model = makeModel()
        let response = await AppModelControlAdapter(model: model).handle(.init(
            requestID: "stop-1", command: .stop
        ))

        XCTAssertTrue(response.ok)
        XCTAssertNil(response.error)
    }

    func testTeamsAutoLiveTranscriptIsOptInAndPersists() {
        let suite = UUID().uuidString
        let prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite) }
        let model = AppModel(defaults: prefs, performStartupWork: false)
        XCTAssertFalse(model.teamsAutoLiveTranscriptEnabled)
        model.setTeamsAutoLiveTranscriptEnabled(true)
        let restored = AppModel(defaults: prefs, performStartupWork: false)
        XCTAssertTrue(restored.teamsAutoLiveTranscriptEnabled)
        XCTAssertFalse(restored.captions.reviewRequested)
        restored.setTeamsAutoLiveTranscriptEnabled(false)
        XCTAssertFalse(AppModel(defaults: prefs, performStartupWork: false).teamsAutoLiveTranscriptEnabled)
    }

    func testTeamsSubjectRejectsGenericNavigationAndParticipantWindows() {
        let subject = TeamsMeetingWindowResolver.meetingSubject
        XCTAssertEqual(subject("(3) Design – Phase 2 | Contoso | Microsoft Teams"), "Design – Phase 2")
        XCTAssertEqual(subject("Meeting | 預算檢討 | Microsoft Teams"), "預算檢討")
        XCTAssertEqual(subject("Phase 2 - Microsoft Teams"), "Phase 2")
        for title in ["Teams meeting", "", "會議 | Microsoft Teams", "Chat | Alice | Microsoft Teams", "Call with Alice", "Alice | Chat | Microsoft Teams", "Meeting join", "Notification"] {
            XCTAssertNil(subject(title), title)
        }
    }

    func testMeetingTitleIsPreservedDuringFinalizationAndManualClearingWins() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = RecordingPendingStore(root: root)
        try store.prepareRoot()
        let folder = root.appendingPathComponent("Session")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let session = try store.openSession(for: folder.lastPathComponent)
        try store.setTeamsMeetingTitleIfUnset("Synthetic Planning", in: session)
        let finalMedia = RecordingSessionMetadata(mediaKind: .audio, source: .teamsAutomatic)
        try store.saveRecordingMetadata(finalMedia, in: session)
        var metadata = try store.retentionMetadata(in: session)
        XCTAssertEqual(metadata.title, "Synthetic Planning")
        XCTAssertEqual(metadata.titleOrigin, .teamsMeeting)
        for manual in ["My own title", nil] {
            metadata.applyTitleEdit(.manual(manual))
            try store.saveRecordingMetadata(metadata, in: session)
            try store.setTeamsMeetingTitleIfUnset("Different meeting", in: session)
            try store.saveRecordingMetadata(finalMedia, in: session)
            metadata = try store.retentionMetadata(in: session)
            XCTAssertEqual(metadata.title, manual)
            XCTAssertEqual(metadata.titleOrigin, .manual)
        }
    }

    func testStopDuringActiveAutomaticRecordingSuppressesCurrentMeeting() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
            "AppModelControlAdapterTests-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let ticker = TeamsTestTicker()
        let coordinator = TeamsAutoMeetingCoordinator(
            startCountdownSeconds: 1,
            tick: { await ticker.waitForTick() }
        )
        let source = ControlAdapterCaptureSource()
        source.processAudio = .duplex
        let engine = RecordingEngine(
            captureSource: source,
            writerFactory: { _ in ControlAdapterWriter() }
        )
        let microphone = AudioDevice(
            id: 2,
            uid: "control-auto-stop-mic",
            name: "Control Auto Stop Microphone",
            manufacturer: "Tests",
            channelCount: 1
        )
        let paths = AppPaths(homeDirectory: folder, applicationSupportRoot: folder)
        try RecordingPendingStore(root: paths.pendingRecordingsDirectory).prepareRoot()
        let model = makeModel(
            microphone: microphone,
            outputFolder: folder,
            recorder: engine,
            teamsAutoMeetingCoordinator: coordinator,
            appPaths: paths
        )
        model.systemAudioPermission = .granted
        model.microphonePermission = .granted
        model.setTeamsAutoLiveTranscriptEnabled(true)
        let adapter = AppModelControlAdapter(model: model)

        _ = await adapter.handle(.init(
            requestID: "auto-on", command: .setAuto, argument: "on"
        ))
        let app = CaptureApplication(processID: 42, bundleIdentifier: "com.microsoft.teams2", name: "Teams")
        source.teamsWindows = [.init(identity: .init(processID: app.processID, windowID: 17),
                                    title: "Weekly sync", frame: CGRect(x: 0, y: 0, width: 1280, height: 720),
                                    isOnScreen: true, layer: 0)]
        model.captureSelection = .init(mode: .selectedApplication, selectedBundleIdentifier: app.bundleIdentifier)
        model.availableCaptureApplications = [app]
        model.resolvedCaptureSelection = .application(app)
        for _ in 0..<3 { await model.refreshTeamsScreenCaptureNow() }
        XCTAssertEqual(model.teamsLocalMeetingDetectionState, .detected(.high))
        guard await ticker.fireAndWaitForAcknowledgement() else {
            return XCTFail("Countdown did not consume its tick")
        }
        await waitUntil {
            engine.isRecording
                && model.recordingOwnership == .teamsAutomatic
                && !model.isCaptureLifecycleWorking
        }

        XCTAssertTrue(model.captions.isEnabled(on: engine))
        XCTAssertFalse(model.captions.reviewSessionEnabled)
        let admitted = try XCTUnwrap(engine.copyAdmittedPendingSession())
        let captureMetadata = try RecordingPendingStore(root: paths.pendingRecordingsDirectory).retentionMetadata(in: admitted)
        XCTAssertEqual(captureMetadata.title, "Weekly sync")
        XCTAssertEqual(captureMetadata.titleOrigin, .teamsMeeting)

        let response = await adapter.handle(.init(requestID: "auto-stop", command: .stop))
        await waitUntil { !engine.isRecording && !model.isCaptureLifecycleWorking }

        XCTAssertTrue(response.ok)
        XCTAssertEqual(model.teamsAutoMeetingState, .suppressedUntilMeetingEnd)
    }

    func testStartWhileAlreadyRecordingDoesNotStartCaptureTwice() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
            "AppModelControlAdapterTests-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = ControlAdapterCaptureSource()
        let engine = RecordingEngine(
            captureSource: source,
            writerFactory: { _ in ControlAdapterWriter() }
        )
        let microphone = AudioDevice(
            id: 1,
            uid: "control-start-mic",
            name: "Control Start Microphone",
            manufacturer: "Tests",
            channelCount: 1
        )
        let paths = AppPaths(homeDirectory: folder, applicationSupportRoot: folder)
        try RecordingPendingStore(root: paths.pendingRecordingsDirectory).prepareRoot()
        let model = makeModel(
            microphone: microphone,
            outputFolder: folder,
            recorder: engine,
            appPaths: paths
        )
        model.systemAudioPermission = .granted
        model.microphonePermission = .granted
        let adapter = AppModelControlAdapter(model: model)

        model.setTeamsAutoLiveTranscriptEnabled(true)
        let first = await adapter.handle(.init(requestID: "start-1", command: .start))
        XCTAssertTrue(first.ok)
        await waitUntil { engine.isRecording }
        XCTAssertFalse(model.captions.isEnabled(on: engine))
        XCTAssertEqual(engine.copyAdmittedPendingSession()?.displayURL.deletingLastPathComponent().standardizedFileURL,
                       paths.pendingRecordingsDirectory.standardizedFileURL)
        let second = await adapter.handle(.init(requestID: "start-2", command: .start))
        XCTAssertTrue(second.ok)

        XCTAssertEqual(source.startCount, 1)
        _ = await adapter.handle(.init(requestID: "stop-1", command: .stop))
        await waitUntil { !engine.isRecording && !model.isCaptureLifecycleWorking }
    }

    func testRepeatedMicCommandsKeepRequestedState() async {
        let model = makeModel()
        let adapter = AppModelControlAdapter(model: model)

        _ = await adapter.handle(.init(
            requestID: "mute-1", command: .setMic, argument: "mute"
        ))
        let mutedAgain = await adapter.handle(.init(
            requestID: "mute-2", command: .setMic, argument: "mute"
        ))
        _ = await adapter.handle(.init(
            requestID: "unmute-1", command: .setMic, argument: "unmute"
        ))
        let unmutedAgain = await adapter.handle(.init(
            requestID: "unmute-2", command: .setMic, argument: "unmute"
        ))

        XCTAssertTrue(mutedAgain.ok)
        XCTAssertTrue(unmutedAgain.ok)
        XCTAssertFalse(model.localMicMuted)
    }

    func testUnsupportedProtocolReturnsStableErrorWithoutMutation() async {
        let model = makeModel()
        let response = await AppModelControlAdapter(model: model).handle(.init(
            protocolVersion: 99,
            requestID: "old-client",
            command: .setAuto,
            argument: "on"
        ))

        XCTAssertFalse(response.ok)
        XCTAssertEqual(response.error?.code, "unsupported_protocol")
        XCTAssertFalse(model.teamsAutoMeetingEnabled)
    }

    func testStatusStartAndStopRejectNonNilArguments() async {
        let model = makeModel()
        let adapter = AppModelControlAdapter(model: model)

        for command in [RecorderControlCommand.status, .start, .stop] {
            let response = await adapter.handle(.init(
                requestID: "bad-\(command)", command: command, argument: "unexpected"
            ))

            XCTAssertFalse(response.ok, "\(command) should reject an argument")
            XCTAssertEqual(response.error?.code, "invalid_argument")
        }
    }

    func testStatusProjectsControlSafeAppStateWithoutSensitiveDetails() async throws {
        let microphone = AudioDevice(
            id: 7,
            uid: "mic-secret-uid",
            name: "Control Microphone",
            manufacturer: "Tests",
            channelCount: 1
        )
        let output = URL(fileURLWithPath: "/Users/private/meeting", isDirectory: true)
        let model = makeModel(microphone: microphone, outputFolder: output)
        model.systemAudioPermission = .granted
        model.microphonePermission = .granted
        model.setRecorderMicMuted(true)
        model.statusMessage = "provider=https://private.example prompt=secret token=abc"

        let response = await AppModelControlAdapter(model: model).handle(.init(
            requestID: "status-1", command: .status
        ))
        let status = try XCTUnwrap(response.status)

        XCTAssertTrue(response.ok)
        XCTAssertEqual(status.selectedMicrophoneName, "Control Microphone")
        XCTAssertEqual(status.activeRecordingStorageState, "inactive")
        XCTAssertEqual(status.operationStatusCode, "idle")
        XCTAssertEqual(status.systemAudioPermission, "granted")
        XCTAssertEqual(status.microphonePermission, "granted")
        XCTAssertFalse(status.autoModeEnabled)
        XCTAssertNil(status.recordingOwnership)
        XCTAssertTrue(status.localMicMuted)
        XCTAssertFalse(status.nativeInputMicMuted)
        XCTAssertTrue(status.effectiveMicMuted)
        XCTAssertEqual(status.teamsMicState, "notMonitored")
        XCTAssertEqual(status.outputStorageState, "configured")

        let encoded = try String(decoding: JSONEncoder().encode(status), as: UTF8.self)
        for secret in ["/Users/private/meeting", "mic-secret-uid", "private.example", "prompt=secret", "token=abc"] {
            XCTAssertFalse(encoded.contains(secret))
        }
    }

    func testStatusProjectsCountdownSecondsOnlyDuringCountdowns() async throws {
        let idleModel = makeModel()
        let idleStatus = try await controlStatus(
            AppModelControlAdapter(model: idleModel),
            requestID: "countdown-idle"
        )
        XCTAssertNil(idleStatus.autoMeetingCountdownSeconds)

        let startTicker = TeamsTestTicker()
        let startCoordinator = TeamsAutoMeetingCoordinator(
            startCountdownSeconds: 4,
            tick: { await startTicker.waitForTick() }
        )
        startCoordinator.setEnabled(true)
        startCoordinator.handleMeetingState(isInMeeting: true)
        let startModel = makeModel(
            teamsAutoMeetingCoordinator: startCoordinator,
            autoModeEnabled: true
        )
        let startStatus = try await controlStatus(
            AppModelControlAdapter(model: startModel),
            requestID: "countdown-start"
        )
        XCTAssertEqual(startStatus.autoMeetingState, "startCountdown")
        XCTAssertEqual(startStatus.autoMeetingCountdownSeconds, 4)

        let ticker = TeamsTestTicker()
        let stopCoordinator = TeamsAutoMeetingCoordinator(
            startCountdownSeconds: 1,
            stopDebounceSeconds: 7,
            tick: { await ticker.waitForTick() }
        )
        stopCoordinator.setEnabled(true)
        stopCoordinator.handleMeetingState(isInMeeting: true)
        guard await ticker.fireAndWaitForAcknowledgement() else {
            return XCTFail("Countdown did not consume its tick")
        }
        await waitUntil { stopCoordinator.state == .starting }
        stopCoordinator.automaticStartSucceeded()
        let stopModel = makeModel(
            teamsAutoMeetingCoordinator: stopCoordinator,
            autoModeEnabled: true
        )
        stopCoordinator.handleMeetingState(isInMeeting: false)

        let stopStatus = try await controlStatus(
            AppModelControlAdapter(model: stopModel),
            requestID: "countdown-stop"
        )
        XCTAssertEqual(stopStatus.autoMeetingState, "stopCountdown")
        XCTAssertEqual(stopStatus.autoMeetingCountdownSeconds, 7)
    }

    func testStatusProjectsVirtualMicPublisherStateSeparatelyFromInstallation() async throws {
        let stoppedModel = makeModel()
        let stoppedStatus = try await controlStatus(
            AppModelControlAdapter(model: stoppedModel),
            requestID: "publisher-stopped"
        )
        XCTAssertEqual(stoppedStatus.virtualMicState, "absent")
        XCTAssertEqual(stoppedStatus.virtualMicPublisherState, "stopped")

        for (state, expected) in [
            (VirtualMicPublisherState.ready, "ready"),
            (.unavailable, "unavailable")
        ] {
            let publisher = ControlAdapterVirtualMicPublisher(startState: state)
            let engine = RecordingEngine(
                captureSource: ControlAdapterCaptureSource(),
                virtualMicPublisher: publisher
            )
            try await engine.startMonitoring(
                selection: .allSystemAudio,
                microphoneUID: nil
            )
            let model = makeModel(recorder: engine)
            let status = try await controlStatus(
                AppModelControlAdapter(model: model),
                requestID: "publisher-\(expected)"
            )

            XCTAssertEqual(status.virtualMicState, "absent")
            XCTAssertEqual(status.virtualMicPublisherState, expected)
            await engine.stopMonitoring()
        }
    }

    private func makeModel(
        microphone: AudioDevice? = nil,
        outputFolder: URL = URL(fileURLWithPath: "/tmp", isDirectory: true),
        recorder: RecordingEngine? = nil,
        teamsAutoMeetingCoordinator: TeamsAutoMeetingCoordinator? = nil,
        autoModeEnabled: Bool = false,
        appPaths: AppPaths = .forAppModel
    ) -> AppModel {
        let suiteName = "AppModelControlAdapterTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        defaults.set(autoModeEnabled, forKey: "teamsAutoMeetingEnabled")
        return AppModel(
            defaults: defaults,
            appPaths: appPaths,
            recorder: recorder,
            inputDevices: { microphone.map { [$0] } ?? [] },
            defaultInputDeviceID: { microphone?.id },
            performStartupWork: false,
            initialOutputFolder: outputFolder,
            virtualMicStateProvider: { .absent },
            volumeCapacityProvider: ControlAdapterStorageProvider(),
            teamsAutoMeetingCoordinator: teamsAutoMeetingCoordinator
        )
    }

    private func controlStatus(
        _ adapter: AppModelControlAdapter,
        requestID: String
    ) async throws -> RecorderControlStatus {
        let response = await adapter.handle(.init(
            requestID: requestID,
            command: .status
        ))
        return try XCTUnwrap(response.status)
    }

    private func waitUntil(_ condition: @escaping @MainActor () -> Bool) async {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(1))
        while !condition(), clock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition())
    }
}

private final class ControlAdapterCaptureSource: CaptureSourceProtocol, @unchecked Sendable {
    let screenVideoFormat = ScreenVideoFormat(width: 1, height: 1, pixelFormat: 0)
    private(set) var startCount = 0

    func refreshContent() async throws -> [CaptureApplication] { [] }
    var processAudio = TeamsProcessAudioActivity.unknown
    func teamsAudioActivity(processID: pid_t) async -> TeamsProcessAudioActivity { processAudio }
    var teamsWindows: [TeamsWindowSnapshot] = []
    func refreshTeamsWindows() async throws -> [TeamsWindowSnapshot] { teamsWindows }
    func reconnect(selection _: ResolvedCaptureSelection) async throws {}
    func updateVideoTarget(_: TeamsWindowIdentity?) async throws -> CaptureFilterRevision {
        .init(sessionGeneration: 0, revision: 0)
    }
    func start(
        selection _: ResolvedCaptureSelection,
        microphoneUID _: String?,
        onAudio _: @escaping (AudioFrameBlock) -> Void,
        onVideo _: @escaping (ScreenVideoFrame) -> Void,
        onEvent _: @escaping (CaptureEvent) -> Void
    ) async throws {
        startCount += 1
    }
    func stop() async {}
}

private final class ControlAdapterWriter: MixedAudioWriting {
    func write(_: MixedAudioBlock) throws {}
    func close() throws {}
}

private struct ControlAdapterStorageProvider: VolumeCapacityProviding {
    func availableBytes(onVolumeContaining _: URL) throws -> Int64 {
        Int64(10) * 1_024 * 1_024 * 1_024
    }
}

private final class ControlAdapterVirtualMicPublisher: VirtualMicPublishing {
    private let startState: VirtualMicPublisherState
    private(set) var state: VirtualMicPublisherState = .stopped

    init(startState: VirtualMicPublisherState) {
        self.startState = startState
    }

    func start() {
        state = startState
    }

    func publishMicrophone(left _: [Float], right _: [Float]) {}
    func setMuted(_: Bool) {}

    func stop() {
        state = .stopped
    }
}
