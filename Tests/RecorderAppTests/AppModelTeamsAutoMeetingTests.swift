import Combine
import XCTest
@testable import RecorderApp

@MainActor
final class AppModelTeamsAutoMeetingTests: XCTestCase {
    func testLateSupersededWindowScanPreservesNewMeetingTitleAndOpening() async throws {
        let fixture = makeRecordingFixture()
        let app = CaptureApplication(processID: 42, bundleIdentifier: "com.microsoft.teams2", name: "Teams")
        try await fixture.engine.startMonitoring(selection: .application(app), microphoneUID: fixture.model.selectedMicDevice?.uid)
        fixture.model.setTeamsPreRollEnabled(true)
        fixture.model.setTeamsAutoMeetingEnabled(true)
        await detectTeamsMeeting(in: fixture)
        for source in [AudioSourceKind.system, .microphone] {
            fixture.source.emitAudio(try .stereo(source: source, startFrame: 0, left: [0.7], right: [0.7]))
        }

        let barrier = AutoMeetingPauseInstallationBarrier()
        fixture.source.teamsRefreshPauseInstallationBarrier = barrier
        fixture.source.pauseTeamsRefresh = true
        let oldScan = Task { await fixture.model.refreshTeamsScreenCaptureNow() }
        await barrier.waitForArrival()
        fixture.source.resumeTeamsRefresh()
        fixture.source.teamsWindows = [localTeamsWindow(id: 72, title: "Synthetic Second Meeting")]
        await fixture.model.refreshTeamsScreenCaptureNow()
        for source in [AudioSourceKind.system, .microphone] {
            fixture.source.emitAudio(try .stereo(source: source, startFrame: 10, left: [0.2, 0.3], right: [0.2, 0.3]))
        }
        await barrier.release()
        await oldScan.value
        fixture.model.startTeamsCountdownNow()
        await waitUntil { fixture.engine.isRecording && !fixture.model.isCaptureLifecycleWorking }
        XCTAssertEqual(fixture.engine.openingAudioDuration, 2.0 / 48_000)
        let session = try XCTUnwrap(fixture.engine.copyAdmittedPendingSession())
        let metadata = try RecordingPendingStore(root: fixture.pendingRoot).retentionMetadata(in: session)
        XCTAssertEqual(metadata.title, "Synthetic Second Meeting")
        _ = fixture.model.stopRecordingFromControl()
        await waitUntil { !fixture.engine.isRecording && !fixture.model.isCaptureLifecycleWorking }
    }

    func testOpeningAudioTransfersPreviewMonitorToReplacementWindow() async throws {
        for interrupted in [false, true] {
            let fixture = makeRecordingFixture()
            fixture.model.setTeamsPreRollEnabled(true)
            fixture.model.setTeamsAutoMeetingEnabled(true)
            await detectTeamsMeeting(in: fixture)
            for kind in [AudioSourceKind.system, .microphone] {
                fixture.source.emitAudio(try .stereo(source: kind, startFrame: 0, left: [0.7], right: [0.7]))
            }
            if interrupted {
                fixture.source.pauseStop = true
                fixture.source.teamsWindows = []
                await fixture.model.refreshTeamsScreenCaptureNow()
                await waitUntil { fixture.source.hasPausedStop }
            }
            fixture.source.teamsWindows = [localTeamsWindow(id: 72, title: "Synthetic Second Meeting")]
            let previousScans = fixture.source.teamsRefreshCount
            let replacement = Task { await fixture.model.refreshTeamsScreenCaptureNow() }
            await waitUntil { fixture.source.teamsRefreshCount > previousScans }
            fixture.source.resumeStop()
            await replacement.value
            for kind in [AudioSourceKind.system, .microphone] {
                fixture.source.emitAudio(try .stereo(source: kind, startFrame: 1, left: [0.2, 0.3], right: [0.2, 0.3]))
            }
            fixture.model.startTeamsCountdownNow()
            await waitUntil { fixture.engine.isRecording && !fixture.model.isCaptureLifecycleWorking }
            XCTAssertEqual(fixture.source.stopCount, interrupted ? 1 : 0)
            XCTAssertEqual(fixture.source.startCount, interrupted ? 2 : 1)
            XCTAssertEqual(fixture.engine.openingAudioDuration, 2.0 / 48_000)
            _ = fixture.model.stopRecordingFromControl()
            await waitUntil { !fixture.engine.isRecording && !fixture.model.isCaptureLifecycleWorking }
        }
    }

    func testOpeningAudioSurvivesStartNowAndCountdownButClearsWhenWindowDisappears() async throws {
        for scenario in ["startNow", "countdown", "windowDisappears", "disable", "skip"] {
            let fixture = makeRecordingFixture()
            XCTAssertFalse(fixture.model.teamsPreRollEnabled)
            fixture.model.setTeamsPreRollEnabled(true)
            XCTAssertTrue(fixture.defaults.bool(forKey: "teamsPreRollEnabled"))
            fixture.model.setTeamsAutoMeetingEnabled(true)
            await detectTeamsMeeting(in: fixture)
            XCTAssertTrue(fixture.engine.isMonitoring)
            for source in [AudioSourceKind.system, .microphone] {
                fixture.source.emitAudio(try .stereo(source: source, startFrame: 64,
                                                    left: [0.3, 0.2], right: [0.3, 0.2]))
            }
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: fixture.pendingRoot.path).isEmpty)
            if scenario == "skip" {
                fixture.model.cancelTeamsAutoMeetingCountdown()
                XCTAssertEqual(fixture.model.teamsAutoMeetingState, .suppressedUntilMeetingEnd)
                XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: fixture.pendingRoot.path).isEmpty)
                _ = fixture.model.rearmTeamsAutoMeeting()
            } else if scenario == "windowDisappears" {
                fixture.source.teamsWindows = []
                await fixture.model.refreshTeamsScreenCaptureNow()
            } else if scenario == "disable" {
                fixture.model.setTeamsPreRollEnabled(false)
            }
            if scenario == "countdown" { await fire(fixture.ticker, count: 5) }
            else { fixture.model.startTeamsCountdownNow() }
            await waitUntil { fixture.engine.isRecording && !fixture.model.isCaptureLifecycleWorking }
            XCTAssertEqual(fixture.engine.openingAudioDuration, ["startNow", "countdown"].contains(scenario) ? 2.0 / 48_000 : 0, scenario)
            _ = fixture.model.stopRecordingFromControl()
            await waitUntil { !fixture.engine.isRecording && !fixture.model.isCaptureLifecycleWorking }
        }
    }

    func testOpeningAudioCancelStopsOnlyMonitorStartedForPreview() async throws {
        for existing in [false, true] {
            let fixture = makeRecordingFixture()
            let app = CaptureApplication(processID: 42, bundleIdentifier: "com.microsoft.teams2", name: "Teams")
            if existing {
                try await fixture.engine.startMonitoring(selection: .application(app), microphoneUID: fixture.model.selectedMicDevice?.uid)
            }
            fixture.model.setTeamsPreRollEnabled(true)
            fixture.model.setTeamsAutoMeetingEnabled(true)
            await detectTeamsMeeting(in: fixture)
            XCTAssertTrue(fixture.engine.isMonitoring)
            fixture.model.cancelTeamsAutoMeetingCountdown()
            if !existing { await waitUntil { !fixture.engine.isMonitoring } }
            XCTAssertEqual(fixture.engine.isMonitoring, existing)
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: fixture.pendingRoot.path).isEmpty)
            await fixture.engine.stopMonitoring()
        }
    }

    func testStartNowUsesAutomaticAdmissionAndCreatesOnlyOneRecording() async {
        let fixture = makeRecordingFixture()
        fixture.model.setTeamsAutoMeetingEnabled(true)
        await detectTeamsMeeting(in: fixture)
        fixture.model.startTeamsCountdownNow()
        fixture.model.startTeamsCountdownNow()
        await waitUntil { fixture.engine.isRecording && !fixture.model.isCaptureLifecycleWorking }
        XCTAssertEqual(fixture.model.recordingOwnership, .teamsAutomatic)
        XCTAssertEqual(fixture.model.teamsAutoMeetingState, .automaticRecording)
        XCTAssertEqual(fixture.source.startCount, 1)
        XCTAssertEqual(fixture.permissionRequestCount.value, 0)
        fixture.model.startOrStop()
        await waitUntil { !fixture.engine.isRecording && !fixture.model.isCaptureLifecycleWorking }
    }

    func testRearmNowForSuppressedActiveMeetingReusesCoordinatorCountdown() async {
        let fixture = makeRecordingFixture()
        fixture.model.setTeamsAutoMeetingEnabled(true)
        emitMeeting(true, in: fixture)
        await Task.yield()
        fixture.model.cancelTeamsAutoMeetingCountdown()
        await fire(fixture.ticker)
        await Task.yield()

        XCTAssertEqual(
            fixture.model.teamsAutoMeetingState,
            .suppressedUntilMeetingEnd
        )
        XCTAssertEqual(fixture.model.rearmTeamsAutoMeeting(), .accepted)
        XCTAssertEqual(
            fixture.model.teamsAutoMeetingState,
            .startCountdown(secondsRemaining: 5)
        )
        XCTAssertEqual(fixture.model.rearmTeamsAutoMeeting(), .noOp)

        await Task.yield()
        await fire(fixture.ticker, count: 5)
        await waitUntil { fixture.model.teamsAutoMeetingState == .automaticRecording }

        XCTAssertEqual(fixture.source.startCount, 1)
    }

    func testThreeEligibleWindowRefreshesBeginExistingCountdown() async {
        let fixture = makeRecordingFixture()
        let teamsApplication = CaptureApplication(
            processID: 42,
            bundleIdentifier: "com.microsoft.teams2",
            name: "Microsoft Teams"
        )
        fixture.model.captureSelection = .init(
            mode: .selectedApplication,
            selectedBundleIdentifier: teamsApplication.bundleIdentifier
        )
        fixture.model.availableCaptureApplications = [teamsApplication]
        fixture.model.resolvedCaptureSelection = .application(teamsApplication)
        fixture.source.teamsWindows = [localTeamsWindow(id: 71)]
        fixture.model.setTeamsAutoMeetingEnabled(true)
        await waitUntil {
            fixture.model.teamsLocalMeetingDetectionState
                == .confirming(secondsRemaining: 2)
        }

        for _ in 0..<2 {
            await fixture.model.refreshTeamsScreenCaptureNow()
        }

        XCTAssertEqual(
            fixture.model.teamsAutoMeetingState,
            .startCountdown(secondsRemaining: 5)
        )
        XCTAssertEqual(
            fixture.model.teamsLocalMeetingDetectionState,
            .detected(.high)
        )
    }

    func testThirtyMissingWindowRefreshesCancelDetectedMeeting() async {
        let fixture = makeRecordingFixture()
        let teamsApplication = CaptureApplication(
            processID: 42,
            bundleIdentifier: "com.microsoft.teams2",
            name: "Microsoft Teams"
        )
        fixture.model.captureSelection = .init(
            mode: .selectedApplication,
            selectedBundleIdentifier: teamsApplication.bundleIdentifier
        )
        fixture.model.availableCaptureApplications = [teamsApplication]
        fixture.model.resolvedCaptureSelection = .application(teamsApplication)
        fixture.source.teamsWindows = [localTeamsWindow(id: 71)]
        fixture.model.setTeamsAutoMeetingEnabled(true)
        await waitUntil {
            fixture.model.teamsLocalMeetingDetectionState
                == .confirming(secondsRemaining: 2)
        }
        for _ in 0..<2 {
            await fixture.model.refreshTeamsScreenCaptureNow()
        }
        fixture.source.processAudio = .idle
        fixture.source.teamsWindows = [localTeamsWindow(id: 88, title: "Calendar | Microsoft Teams")]

        for _ in 0..<30 {
            await fixture.model.refreshTeamsScreenCaptureNow()
        }

        XCTAssertEqual(
            fixture.model.teamsLocalMeetingDetectionState,
            .waiting
        )
        XCTAssertEqual(fixture.model.teamsAutoMeetingState, .waitingForMeeting)
    }

    func testSharingWindowLossKeepsAutomaticRecordingUntilTeamsTerminates() async {
        let fixture = makeRecordingFixture()
        let app = CaptureApplication(processID: 42, bundleIdentifier: "com.microsoft.teams2", name: "Microsoft Teams")
        fixture.model.captureSelection = .init(mode: .selectedApplication, selectedBundleIdentifier: app.bundleIdentifier)
        fixture.model.availableCaptureApplications = [app]
        fixture.model.resolvedCaptureSelection = .application(app)
        fixture.source.teamsWindows = [localTeamsWindow(id: 71)]
        fixture.model.setTeamsAutoMeetingEnabled(true)
        await waitUntil { fixture.model.teamsLocalMeetingDetectionState == .confirming(secondsRemaining: 2) }
        for _ in 0..<2 { await fixture.model.refreshTeamsScreenCaptureNow() }
        await fire(fixture.ticker, count: 5)
        await waitUntil { fixture.engine.isRecording && !fixture.model.isCaptureLifecycleWorking }
        let original = fixture.engine.continuitySnapshot
        fixture.source.teamsWindows = []
        for _ in 0..<60 { await fixture.model.refreshTeamsScreenCaptureNow() }
        await Task.yield()
        XCTAssertTrue(fixture.engine.isRecording)
        XCTAssertEqual(fixture.model.teamsAutoMeetingState, .automaticRecording)
        XCTAssertEqual(fixture.engine.continuitySnapshot.recordingEpoch, original.recordingEpoch)
        XCTAssertEqual(fixture.engine.continuitySnapshot.recordingURL, original.recordingURL)
        fixture.source.teamsWindows = [localTeamsWindow(id: 72)]
        await fixture.model.refreshTeamsScreenCaptureNow()
        XCTAssertTrue(fixture.engine.isRecording)
        fixture.model.handleTeamsApplicationLifecycleChange(processID: 42, isTerminated: true)
        await waitUntil { !fixture.engine.isRecording && !fixture.model.isCaptureLifecycleWorking }
    }

    func testCalendarEndRearmsASecondMeetingUsingTheSameWindowIdentity() async {
        let fixture = makeRecordingFixture()
        let teamsApplication = CaptureApplication(
            processID: 42,
            bundleIdentifier: "com.microsoft.teams2",
            name: "Microsoft Teams"
        )
        fixture.model.captureSelection = .init(
            mode: .selectedApplication,
            selectedBundleIdentifier: teamsApplication.bundleIdentifier
        )
        fixture.model.availableCaptureApplications = [teamsApplication]
        fixture.model.resolvedCaptureSelection = .application(teamsApplication)
        fixture.source.processAudio = .duplex
        fixture.source.teamsWindows = [localTeamsWindow(id: 71)]
        fixture.model.setTeamsAutoMeetingEnabled(true)
        await waitUntil {
            fixture.model.teamsLocalMeetingDetectionState
                == .confirming(secondsRemaining: 2)
        }
        for _ in 0..<2 {
            await fixture.model.refreshTeamsScreenCaptureNow()
        }
        fixture.model.cancelTeamsAutoMeetingCountdown()
        fixture.source.processAudio = .idle
        XCTAssertEqual(
            fixture.model.teamsAutoMeetingState,
            .suppressedUntilMeetingEnd
        )

        fixture.source.teamsWindows = [localTeamsWindow(
            id: 71,
            title: "Calendar | pccw.com | Microsoft Teams"
        )]
        // A brief return to the same Teams calendar is enough to clear a skip
        // before the next meeting starts on that same window identity.
        await fixture.model.refreshTeamsScreenCaptureNow()
        XCTAssertEqual(
            fixture.model.teamsAutoMeetingState,
            .waitingForMeeting
        )

        fixture.source.processAudio = .duplex
        fixture.source.teamsWindows = [localTeamsWindow(
            id: 71,
            title: "Second sync | pccw.com | Microsoft Teams"
        )]
        for _ in 0..<3 {
            await fixture.model.refreshTeamsScreenCaptureNow()
        }
        XCTAssertEqual(
            fixture.model.teamsAutoMeetingState,
            .startCountdown(secondsRemaining: 5)
        )
    }

    func testAllSystemAudioDetectsTeamsButAnotherSelectedAppDoesNot() async {
        let fixture = makeRecordingFixture()
        let teams = CaptureApplication(processID: 42, bundleIdentifier: "com.microsoft.teams2", name: "Teams")
        let other = CaptureApplication(processID: 54, bundleIdentifier: "com.example.Unrelated", name: "Other")
        fixture.source.discoverableApplications = [teams, other]
        fixture.model.availableCaptureApplications = [teams, other]
        fixture.model.resolvedCaptureSelection = .allSystemAudio
        fixture.source.teamsWindows = [localTeamsWindow(id: 10)]
        fixture.source.processAudio = .idle
        fixture.model.setTeamsAutoMeetingEnabled(true)
        for _ in 0..<4 { await fixture.model.refreshTeamsScreenCaptureNow() }
        XCTAssertEqual(fixture.model.teamsAutoMeetingState, .waitingForMeeting)
        fixture.source.processAudio = .duplex
        for _ in 0..<3 { await fixture.model.refreshTeamsScreenCaptureNow() }
        XCTAssertEqual(fixture.model.teamsAutoMeetingState, .startCountdown(secondsRemaining: 5))
        await waitUntil { fixture.model.sourceControlsEnabled }
        fixture.model.selectCaptureMode(.selectedApplication)
        await waitUntil { fixture.model.sourceControlsEnabled }
        fixture.model.selectCaptureApplication(bundleIdentifier: other.bundleIdentifier)
        await waitUntil { fixture.model.sourceControlsEnabled }
        for _ in 0..<4 { await fixture.model.refreshTeamsScreenCaptureNow() }
        XCTAssertEqual(fixture.model.resolvedCaptureSelection, .application(other))
        XCTAssertFalse(fixture.engine.isRecording)
        XCTAssertEqual(fixture.model.teamsAutoMeetingState, .waitingForMeeting)
    }

    func testTrueLeaveStopsWhileTheTeamsAppRemainsOpen() async {
        let fixture = makeRecordingFixture()
        let teams = CaptureApplication(processID: 42, bundleIdentifier: "com.microsoft.teams2", name: "Teams")
        fixture.model.captureSelection = .init(mode: .selectedApplication, selectedBundleIdentifier: teams.bundleIdentifier)
        fixture.model.resolvedCaptureSelection = .application(teams)
        fixture.model.availableCaptureApplications = [teams]
        fixture.source.teamsWindows = [localTeamsWindow(id: 17)]
        fixture.model.setTeamsAutoMeetingEnabled(true)
        await waitUntil { fixture.model.teamsLocalMeetingDetectionState == .confirming(secondsRemaining: 2) }
        for _ in 0..<2 { await fixture.model.refreshTeamsScreenCaptureNow() }
        await fire(fixture.ticker, count: 5)
        await waitUntil { fixture.engine.isRecording && !fixture.model.isCaptureLifecycleWorking }
        fixture.source.processAudio = .idle
        fixture.source.teamsWindows = [localTeamsWindow(id: 17, title: "行事曆 | Microsoft Teams")]
        for _ in 0..<30 { await fixture.model.refreshTeamsScreenCaptureNow() }
        await waitUntil { !fixture.engine.isRecording }
        XCTAssertEqual(fixture.source.stopCount, 1)
    }

    func testMissingDestinationBlocksAutomaticStartWithoutOpeningCapture() async {
        let fixture = makeRecordingFixture(hasDestinationIdentity: false)
        fixture.model.setTeamsAutoMeetingEnabled(true)
        emitMeeting(true, in: fixture)
        await fire(fixture.ticker, count: 5)
        await waitUntil { if case .startBlocked = fixture.model.teamsAutoMeetingState { return true }; return false }
        XCTAssertEqual(fixture.source.startCount, 0)
        XCTAssertFalse(fixture.engine.isRecording)
    }

    func testAutoModeDefaultsOffAndPersistsChanges() {
        withDefaults { defaults in
            let model = makeModel(defaults: defaults)

            XCTAssertFalse(model.teamsAutoMeetingEnabled)

            model.setTeamsAutoMeetingEnabled(true)
            XCTAssertTrue(defaults.bool(forKey: "teamsAutoMeetingEnabled"))

            model.setTeamsAutoMeetingEnabled(false)
            XCTAssertFalse(defaults.bool(forKey: "teamsAutoMeetingEnabled"))
        }
    }


    func testCountdownStartsAutomaticRecordingWithoutRequestingPermission() async {
        let fixture = makeRecordingFixture()

        await startAutomaticRecording(fixture)

        XCTAssertEqual(fixture.permissionRequestCount.value, 0)
        XCTAssertEqual(fixture.model.recordingOwnership, .teamsAutomatic)
        XCTAssertFalse(fixture.model.isTeamsScreenCaptureRequested)
        XCTAssertEqual(fixture.source.startCount, 1)
        fixture.model.startOrStop()
        await waitUntil { !fixture.engine.isRecording }
    }

    func testAutomaticPreflightReadyStartsOnce() async {
        let fixture = makeRecordingFixture()

        await startAutomaticRecording(fixture)
        emitMeeting(true, in: fixture)
        await settle()

        XCTAssertEqual(fixture.source.startCount, 1)
        XCTAssertEqual(fixture.model.recordingOwnership, .teamsAutomatic)

        fixture.model.startOrStop()
        await waitUntil { !fixture.engine.isRecording }
    }

    func testAutomaticPreflightWarningStartsWithoutConfirmation() async {
        let fixture = makeRecordingFixture()

        await startAutomaticRecording(fixture)

        XCTAssertEqual(fixture.permissionRequestCount.value, 0)
        XCTAssertEqual(fixture.source.startCount, 1)
        XCTAssertFalse(fixture.model.activeRecordingReadinessWarnings.isEmpty)
        XCTAssertTrue(
            fixture.model.activeRecordingReadinessWarnings.allSatisfy {
                $0.severity == .warning
            }
        )

        fixture.model.startOrStop()
        await waitUntil { !fixture.engine.isRecording }
    }

    func testAutomaticWarningPreflightRequestIsConsumedBeforeStart() async {
        let fixture = makeRecordingFixture()
        fixture.source.pauseStart = true
        var oldRequestID: UUID?
        let stateObservation = fixture.model.$recordingPreflightState.sink { state in
            guard case let .checking(request) = state else { return }
            oldRequestID = request.id
        }
        defer { stateObservation.cancel() }

        fixture.model.setTeamsAutoMeetingEnabled(true)
        emitMeeting(true, in: fixture)
        await fire(fixture.ticker, count: 5)
        await waitUntil {
            fixture.source.hasPausedStart && oldRequestID != nil
        }

        guard let oldRequestID else {
            return XCTFail("Expected automatic warning request")
        }
        XCTAssertEqual(fixture.model.recordingPreflightState, .idle)
        let automaticStateBeforeConfirmation = fixture.model.teamsAutoMeetingState
        let sourceStartsBeforeConfirmation = fixture.source.startCount

        fixture.model.confirmRecordingPreflight(requestID: oldRequestID)

        XCTAssertEqual(fixture.model.recordingPreflightState, .idle)
        XCTAssertEqual(fixture.source.startCount, sourceStartsBeforeConfirmation)
        XCTAssertNil(fixture.model.recordingOwnership)
        XCTAssertEqual(
            fixture.model.teamsAutoMeetingState,
            automaticStateBeforeConfirmation
        )

        fixture.source.resumeStart()
        await waitUntil {
            fixture.engine.isRecording
                && !fixture.model.isCaptureLifecycleWorking
        }
        XCTAssertEqual(fixture.model.recordingOwnership, .teamsAutomatic)
        XCTAssertEqual(fixture.model.teamsAutoMeetingState, .automaticRecording)

        fixture.model.startOrStop()
        await waitUntil { !fixture.engine.isRecording }
    }

    func testAutomaticReadyPreflightRequestIsInertBeforeStart() async throws {
        let fixture = makeRecordingFixture()
        try await fixture.engine.startMonitoring(
            selection: .allSystemAudio,
            microphoneUID: "test-microphone"
        )
        let audio = Array(repeating: Float(0.5), count: 16)
        fixture.source.emitAudio(
            try AudioFrameBlock.stereo(
                source: .microphone,
                startFrame: 0,
                left: audio,
                right: audio
            )
        )
        fixture.source.emitAudio(
            try AudioFrameBlock.stereo(
                source: .system,
                startFrame: 0,
                left: audio,
                right: audio
            )
        )
        await waitUntil {
            !fixture.engine.micLevel.isSilent
                && !fixture.engine.systemLevel.isSilent
        }

        var oldRequestID: UUID?
        let stateObservation = fixture.model.$recordingPreflightState.sink { state in
            guard case let .checking(request) = state else { return }
            oldRequestID = request.id
        }
        defer { stateObservation.cancel() }

        fixture.model.setTeamsAutoMeetingEnabled(true)
        emitMeeting(true, in: fixture)
        await fire(fixture.ticker, count: 5)
        await waitUntil {
            fixture.engine.isRecording
                && fixture.model.recordingOwnership == .teamsAutomatic
                && oldRequestID != nil
        }

        guard let oldRequestID else {
            return XCTFail("Expected automatic ready request")
        }
        XCTAssertEqual(fixture.model.recordingPreflightState, .idle)
        let automaticStateBeforeConfirmation = fixture.model.teamsAutoMeetingState
        let sourceStartsBeforeConfirmation = fixture.source.startCount

        fixture.model.confirmRecordingPreflight(requestID: oldRequestID)

        XCTAssertEqual(fixture.model.recordingPreflightState, .idle)
        XCTAssertEqual(fixture.source.startCount, sourceStartsBeforeConfirmation)
        XCTAssertEqual(fixture.model.recordingOwnership, .teamsAutomatic)
        XCTAssertEqual(
            fixture.model.teamsAutoMeetingState,
            automaticStateBeforeConfirmation
        )

        await waitUntil { !fixture.model.isCaptureLifecycleWorking }
        fixture.model.startOrStop()
        await waitUntil { !fixture.engine.isRecording }
    }

    func testAutomaticResolutionNeverPublishesActionableReadyOrWarningState() async throws {
        let warningFixture = makeRecordingFixture()
        var warningOrReadyPublications = 0
        let warningObservation = warningFixture.model.$recordingPreflightState.sink {
            [warningFixture] state in
            let requestID: UUID?
            switch state {
            case let .ready(request):
                requestID = request.id
            case let .warning(request, _):
                requestID = request.id
            default:
                requestID = nil
            }
            guard let requestID else { return }
            warningOrReadyPublications += 1
            warningFixture.model.confirmRecordingPreflight(requestID: requestID)
        }

        warningFixture.model.setTeamsAutoMeetingEnabled(true)
        emitMeeting(true, in: warningFixture)
        await fire(warningFixture.ticker, count: 5)
        await waitUntil {
            warningFixture.engine.isRecording
                && !warningFixture.model.isCaptureLifecycleWorking
        }
        warningObservation.cancel()

        XCTAssertEqual(warningOrReadyPublications, 0)
        XCTAssertEqual(warningFixture.model.recordingPreflightState, .idle)
        XCTAssertEqual(warningFixture.source.startCount, 1)
        XCTAssertEqual(warningFixture.model.recordingOwnership, .teamsAutomatic)
        XCTAssertFalse(warningFixture.model.activeRecordingReadinessWarnings.isEmpty)

        warningFixture.model.startOrStop()
        await waitUntil { !warningFixture.engine.isRecording }

        let readyFixture = makeRecordingFixture()
        try await readyFixture.engine.startMonitoring(
            selection: .allSystemAudio,
            microphoneUID: "test-microphone"
        )
        let audio = Array(repeating: Float(0.5), count: 16)
        readyFixture.source.emitAudio(
            try AudioFrameBlock.stereo(
                source: .microphone,
                startFrame: 0,
                left: audio,
                right: audio
            )
        )
        readyFixture.source.emitAudio(
            try AudioFrameBlock.stereo(
                source: .system,
                startFrame: 0,
                left: audio,
                right: audio
            )
        )
        await waitUntil {
            !readyFixture.engine.micLevel.isSilent
                && !readyFixture.engine.systemLevel.isSilent
        }

        var readyOrWarningPublications = 0
        let readyObservation = readyFixture.model.$recordingPreflightState.sink {
            [readyFixture] state in
            let requestID: UUID?
            switch state {
            case let .ready(request):
                requestID = request.id
            case let .warning(request, _):
                requestID = request.id
            default:
                requestID = nil
            }
            guard let requestID else { return }
            readyOrWarningPublications += 1
            readyFixture.model.confirmRecordingPreflight(requestID: requestID)
        }

        readyFixture.model.setTeamsAutoMeetingEnabled(true)
        emitMeeting(true, in: readyFixture)
        await fire(readyFixture.ticker, count: 5)
        await waitUntil {
            readyFixture.engine.isRecording
                && !readyFixture.model.isCaptureLifecycleWorking
        }
        readyObservation.cancel()

        XCTAssertEqual(readyOrWarningPublications, 0)
        XCTAssertEqual(readyFixture.model.recordingPreflightState, .idle)
        XCTAssertEqual(readyFixture.source.startCount, 1)
        XCTAssertEqual(readyFixture.model.recordingOwnership, .teamsAutomatic)
        XCTAssertTrue(readyFixture.model.activeRecordingReadinessWarnings.isEmpty)

        readyFixture.model.startOrStop()
        await waitUntil { !readyFixture.engine.isRecording }
    }

    func testAutomaticPreflightCriticalStorageBlocksWithoutRetryLoop() async {
        let provider = AutoMeetingStorageProvider(results: [
            .value((Int64(256) * 1_024 * 1_024) - 1),
            .value(Int64(6) * 1_024 * 1_024 * 1_024)
        ])
        let fixture = makeRecordingFixture(storageProvider: provider)
        fixture.model.setTeamsAutoMeetingEnabled(true)
        emitMeeting(true, in: fixture)
        await fire(fixture.ticker, count: 5)
        await waitUntil {
            !fixture.model.isRecordingPreflightWorking
                && !fixture.model.isCaptureLifecycleWorking
        }
        emitMeeting(true, in: fixture)
        await settle()

        XCTAssertEqual(
            fixture.model.teamsAutoMeetingState,
            .startBlocked("Recording cannot start: less than 256 MB available.")
        )
        XCTAssertEqual(fixture.source.startCount, 0)
        XCTAssertEqual(fixture.permissionRequestCount.value, 0)
    }

    func testAutomaticPreflightMeetingEndCancelsLateCompletion() async {
        let provider = AutoMeetingStorageProvider(results: [
            .blocked(Int64(6) * 1_024 * 1_024 * 1_024)
        ])
        let fixture = makeRecordingFixture(storageProvider: provider)
        fixture.model.setTeamsAutoMeetingEnabled(true)
        emitMeeting(true, in: fixture)
        await fire(fixture.ticker, count: 5)
        await provider.waitForBlockedRequest()

        emitMeeting(false, in: fixture)
        provider.resumeBlockedRequest()
        await waitUntil {
            !fixture.model.isRecordingPreflightWorking
                && !fixture.model.isCaptureLifecycleWorking
        }

        XCTAssertEqual(fixture.model.teamsAutoMeetingState, .waitingForMeeting)
        XCTAssertFalse(fixture.engine.isRecording)
        XCTAssertNil(fixture.model.recordingOwnership)
        XCTAssertEqual(fixture.source.startCount, 0)
        XCTAssertEqual(fixture.writer.closeCount, 0)
    }

    func testAutomaticRecordingPersistsTeamsAutomaticSourceMetadata() async throws {
        let fixture = makeRecordingFixture()

        await startAutomaticRecording(fixture)
        fixture.model.startOrStop()
        await waitUntil {
            !fixture.engine.isRecording
                && !fixture.model.isCaptureLifecycleWorking
        }

        let request = try XCTUnwrap(fixture.publication.requests.first)
        let sessionFolder = fixture.pendingRoot.appendingPathComponent(
            request.sessionDirectoryName,
            isDirectory: true
        )
        XCTAssertEqual(
            RecordingSessionMetadataStore.load(in: sessionFolder).source,
            .teamsAutomatic
        )
    }

    func testManualStartDuringCountdownOwnsRecordingAndMeetingEndDoesNotStopIt() async {
        let fixture = makeRecordingFixture()
        fixture.model.setTeamsAutoMeetingEnabled(true)
        await detectTeamsMeeting(in: fixture)
        await waitUntil {
            fixture.model.teamsAutoMeetingState
                == .startCountdown(secondsRemaining: 5)
        }

        await startManualRecordingAfterReadinessWarning(fixture)
        await waitUntil {
            fixture.engine.isRecording
                && !fixture.model.isCaptureLifecycleWorking
        }
        emitMeeting(false, in: fixture)

        XCTAssertTrue(fixture.engine.isRecording)
        XCTAssertEqual(fixture.model.recordingOwnership, .manual)
        XCTAssertEqual(fixture.source.startCount, 1)
        fixture.model.startOrStop()
        await waitUntil { !fixture.engine.isRecording }
    }


    func testAuthorizedMeetingStartDuringManualRecordingSuppressesAutomation() async {
        let fixture = makeRecordingFixture()
        fixture.model.setTeamsAutoMeetingEnabled(true)
        await startManualRecordingAfterReadinessWarning(fixture)
        await waitUntil {
            fixture.engine.isRecording
                && fixture.model.recordingOwnership == .manual
                && !fixture.model.isCaptureLifecycleWorking
        }

        await detectTeamsMeeting(in: fixture)

        XCTAssertTrue(fixture.engine.isRecording)
        XCTAssertEqual(fixture.model.recordingOwnership, .manual)
        XCTAssertEqual(
            fixture.model.teamsAutoMeetingState,
            .suppressedUntilMeetingEnd
        )
        XCTAssertEqual(fixture.source.startCount, 1)
        fixture.model.startOrStop()
        await waitUntil { !fixture.engine.isRecording }
    }

    func testTestRecordingUsesManualOwnershipAndSuppressesCountdown() async {
        let delay = TeamsTestTicker()
        let fixture = makeRecordingFixture(testRecordingDelay: {
            await delay.waitForTick()
        })
        fixture.model.setTeamsAutoMeetingEnabled(true)
        emitMeeting(true, in: fixture)
        await waitUntil {
            fixture.model.teamsAutoMeetingState
                == .startCountdown(secondsRemaining: 5)
        }

        fixture.model.runTestRecording()
        await waitUntil {
            fixture.engine.isRecording
                && !fixture.model.isCaptureLifecycleWorking
        }

        XCTAssertEqual(fixture.model.recordingOwnership, .manual)
        XCTAssertEqual(
            fixture.model.teamsAutoMeetingState,
            .suppressedUntilMeetingEnd
        )
        guard await delay.fireAndWaitForAcknowledgement() else {
            return XCTFail("Test recording did not reach its stop delay")
        }
        await waitUntil { !fixture.engine.isRecording }
    }


    func testManualStopSuppressesAutomaticRestartForCurrentMeeting() async {
        let fixture = makeRecordingFixture()
        await startAutomaticRecording(fixture)

        fixture.model.startOrStop()
        await waitUntil {
            !fixture.engine.isRecording
                && !fixture.model.isCaptureLifecycleWorking
        }
        emitMeeting(true, in: fixture)

        XCTAssertNil(fixture.model.recordingOwnership)
        XCTAssertEqual(
            fixture.model.teamsAutoMeetingState,
            .suppressedUntilMeetingEnd
        )
        XCTAssertEqual(fixture.source.startCount, 1)
        XCTAssertEqual(fixture.writer.closeCount, 1)
    }

    func testManualStopThenSecondMeetingWhileFirstWindowRemainsHidden() async throws {
        let fixture = makeRecordingFixture()
        fixture.model.setTeamsAutoMeetingEnabled(true)
        await detectTeamsMeeting(in: fixture)
        await fire(fixture.ticker, count: 5)
        await waitUntil { fixture.engine.isRecording && !fixture.model.isCaptureLifecycleWorking }
        fixture.model.startOrStop()
        await waitUntil { !fixture.engine.isRecording && !fixture.model.isCaptureLifecycleWorking }

        let hidden = localTeamsWindow(id: 71, isOnScreen: false)
        let calendar = localTeamsWindow(id: 80, title: "Calendar | Microsoft Teams")
        fixture.source.teamsWindows = [hidden, calendar]
        fixture.source.processAudio = .idle
        await fixture.model.refreshTeamsScreenCaptureNow()

        // Restoring the same window, even after an idle sample, respects Stop.
        fixture.source.teamsWindows = [localTeamsWindow(id: 71), calendar]
        fixture.source.processAudio = .duplex
        for _ in 0..<5 { await fixture.model.refreshTeamsScreenCaptureNow() }
        XCTAssertEqual(fixture.model.teamsAutoMeetingState, .suppressedUntilMeetingEnd)
        XCTAssertEqual(fixture.source.startCount, 1)

        // A brief gap between calls, then a new window with the same meeting title.
        fixture.source.teamsWindows = [hidden, calendar]
        fixture.source.processAudio = .idle
        await fixture.model.refreshTeamsScreenCaptureNow()
        fixture.source.teamsWindows = [hidden, calendar, localTeamsWindow(id: 72)]
        fixture.source.processAudio = .duplex
        for _ in 0..<5 { await fixture.model.refreshTeamsScreenCaptureNow() }
        guard fixture.model.teamsAutoMeetingState == .startCountdown(secondsRemaining: 5) else {
            return XCTFail("The second meeting did not start its countdown: \(fixture.model.teamsAutoMeetingState)")
        }
        await fire(fixture.ticker, count: 5)
        await waitUntil { fixture.engine.isRecording && !fixture.model.isCaptureLifecycleWorking }
        XCTAssertEqual(fixture.model.recordingOwnership, .teamsAutomatic)
        XCTAssertEqual(fixture.source.startCount, 2)
        fixture.model.startOrStop()
        await waitUntil { !fixture.engine.isRecording && !fixture.model.isCaptureLifecycleWorking }
        let requests = fixture.publication.requests
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(Set(requests.map(\.sessionDirectoryName)).count, 2)
    }

    func testStoppedMeetingRearmsAcrossPrejoinOnReusedWindowWithHiddenLeftover() async {
        let fixture = makeRecordingFixture()
        fixture.model.setTeamsAutoMeetingEnabled(true)
        await detectTeamsMeeting(in: fixture)
        fixture.model.cancelTeamsAutoMeetingCountdown()
        let leftover = localTeamsWindow(id: 83, isOnScreen: false)
        fixture.source.processAudio = .idle
        fixture.source.teamsWindows = [leftover, localTeamsWindow(id: 71, title: "Meeting join | Microsoft Teams")]
        await fixture.model.refreshTeamsScreenCaptureNow()
        fixture.source.processAudio = .duplex
        fixture.source.teamsWindows = [leftover, localTeamsWindow(id: 71)]
        for _ in 0..<3 { await fixture.model.refreshTeamsScreenCaptureNow() }
        XCTAssertEqual(fixture.model.teamsAutoMeetingState, .startCountdown(secondsRemaining: 5))
    }

    func testNewPrejoinRearmsOnlyAfterStoppedCallWindowLeavesEvenWithDuplexPreview() async {
        let fixture = makeRecordingFixture()
        fixture.model.setTeamsAutoMeetingEnabled(true)
        await detectTeamsMeeting(in: fixture)
        fixture.model.cancelTeamsAutoMeetingCountdown()
        let join = localTeamsWindow(id: 90, title: "Meeting join | Microsoft Teams")
        fixture.source.teamsWindows = [localTeamsWindow(id: 71), join]
        for _ in 0..<4 { await fixture.model.refreshTeamsScreenCaptureNow() }
        XCTAssertEqual(fixture.model.teamsAutoMeetingState, .suppressedUntilMeetingEnd)
        fixture.source.teamsWindows = [join]
        await fixture.model.refreshTeamsScreenCaptureNow()
        fixture.source.teamsWindows = [localTeamsWindow(id: 90)]
        for _ in 0..<3 { await fixture.model.refreshTeamsScreenCaptureNow() }
        XCTAssertEqual(fixture.model.teamsAutoMeetingState, .startCountdown(secondsRemaining: 5))
    }

    func testNewCallWindowCanAppearBeforeBothAudioStreamsOpen() async {
        let fixture = makeRecordingFixture()
        fixture.model.setTeamsAutoMeetingEnabled(true)
        await detectTeamsMeeting(in: fixture)
        fixture.model.cancelTeamsAutoMeetingCountdown()
        fixture.source.teamsWindows = []
        fixture.source.processAudio = .idle
        await fixture.model.refreshTeamsScreenCaptureNow()
        fixture.source.teamsWindows = [localTeamsWindow(id: 90, title: "Meeting")]
        fixture.source.processAudio = .active
        await fixture.model.refreshTeamsScreenCaptureNow()
        fixture.source.processAudio = .duplex
        for _ in 0..<5 { await fixture.model.refreshTeamsScreenCaptureNow() }
        XCTAssertEqual(fixture.model.teamsAutoMeetingState, .startCountdown(secondsRemaining: 5))
    }

    func testOneCalendarOnlyScanDoesNotUndoStopWhenOriginalCallReturns() async {
        let fixture = makeRecordingFixture()
        fixture.model.setTeamsAutoMeetingEnabled(true)
        await detectTeamsMeeting(in: fixture)
        fixture.model.cancelTeamsAutoMeetingCountdown()
        fixture.source.processAudio = .idle
        fixture.source.teamsWindows = [localTeamsWindow(id: 81, title: "Calendar | Microsoft Teams")]
        await fixture.model.refreshTeamsScreenCaptureNow()
        fixture.source.processAudio = .duplex
        fixture.source.teamsWindows = [localTeamsWindow(id: 71)]
        for _ in 0..<4 { await fixture.model.refreshTeamsScreenCaptureNow() }
        XCTAssertEqual(fixture.model.teamsAutoMeetingState, .suppressedUntilMeetingEnd)
    }

    func testSecondWindowIsAlreadyVisibleAtFirstIdleSample() async {
        let fixture = makeRecordingFixture()
        fixture.model.setTeamsAutoMeetingEnabled(true)
        await detectTeamsMeeting(in: fixture)
        fixture.model.cancelTeamsAutoMeetingCountdown()
        fixture.source.teamsWindows = [localTeamsWindow(id: 71, isOnScreen: false), localTeamsWindow(id: 92)]
        for _ in 0..<4 { await fixture.model.refreshTeamsScreenCaptureNow() }
        XCTAssertEqual(fixture.model.teamsAutoMeetingState, .suppressedUntilMeetingEnd)
        fixture.source.processAudio = .idle
        await fixture.model.refreshTeamsScreenCaptureNow()
        fixture.source.processAudio = .duplex
        for _ in 0..<5 { await fixture.model.refreshTeamsScreenCaptureNow() }
        XCTAssertEqual(fixture.model.teamsAutoMeetingState, .startCountdown(secondsRemaining: 5))
    }


    func testDisablingAutoTransfersActiveRecordingToManualWithoutStopping() async {
        let fixture = makeRecordingFixture()
        await startAutomaticRecording(fixture)

        fixture.model.setTeamsAutoMeetingEnabled(false)

        XCTAssertTrue(fixture.engine.isRecording)
        XCTAssertEqual(fixture.model.recordingOwnership, .manual)
        XCTAssertEqual(fixture.source.stopCount, 0)
        fixture.model.startOrStop()
        await waitUntil { !fixture.engine.isRecording }
    }

    func testReadinessBlockedDoesNotRequestPermissionOrRetryUntilFalse() async {
        let fixture = makeRecordingFixture()
        fixture.model.systemAudioPermission = .denied
        fixture.model.setTeamsAutoMeetingEnabled(true)
        emitMeeting(true, in: fixture)
        await fire(fixture.ticker, count: 5)
        await waitUntil {
            if case .startBlocked = fixture.model.teamsAutoMeetingState { return true }
            return false
        }
        emitMeeting(true, in: fixture)

        XCTAssertEqual(fixture.permissionRequestCount.value, 0)
        XCTAssertEqual(
            fixture.model.teamsAutoMeetingState,
            .startBlocked(
                "Screen & System Audio permission is required."
            )
        )
        XCTAssertEqual(fixture.source.startCount, 0)
    }

    func testAutomaticStartFailureDoesNotRetryUntilFalse() async {
        let fixture = makeRecordingFixture()
        fixture.source.startError = AutoMeetingRecordingError.startFailed
        fixture.model.setTeamsAutoMeetingEnabled(true)
        emitMeeting(true, in: fixture)
        await fire(fixture.ticker, count: 5)
        await waitUntil {
            if case .startFailed = fixture.model.teamsAutoMeetingState { return true }
            return false
        }
        emitMeeting(true, in: fixture)

        guard case .startFailed = fixture.model.teamsAutoMeetingState else {
            return XCTFail("Expected automatic start failure")
        }
        XCTAssertEqual(fixture.permissionRequestCount.value, 0)
        XCTAssertEqual(fixture.source.startCount, 1)
        XCTAssertFalse(fixture.engine.isRecording)
    }

    func testWaitUntilAllowsDelayedMainActorCompletion() async {
        var didFinish = false
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(100))
            didFinish = true
        }

        await waitUntil { didFinish }
    }

    func testLifecycleBusyBlocksAutomaticStartWithoutRetry() async {
        let fixture = makeRecordingFixture()
        fixture.source.pauseRefresh = true
        fixture.model.refreshCaptureApplications()
        await waitUntil { fixture.source.hasPausedRefresh }
        fixture.model.setTeamsAutoMeetingEnabled(true)
        emitMeeting(true, in: fixture)
        await fire(fixture.ticker, count: 5)

        await waitUntil {
            fixture.model.teamsAutoMeetingState == .startBlocked("Another recording transition is in progress.")
        }
        emitMeeting(true, in: fixture)
        XCTAssertEqual(fixture.source.startCount, 0)

        fixture.source.resumeRefresh()
        await waitUntil { !fixture.model.isCaptureLifecycleWorking }
    }

    func testFalseDuringBlockedStoragePreflightCannotLeaveLateRecording() async {
        let provider = AutoMeetingStorageProvider(results: [
            .blocked(Int64(6) * 1_024 * 1_024 * 1_024)
        ])
        let fixture = makeRecordingFixture(storageProvider: provider)
        fixture.model.setTeamsAutoMeetingEnabled(true)
        emitMeeting(true, in: fixture)
        await fire(fixture.ticker, count: 5)
        await provider.waitForBlockedRequest()

        emitMeeting(false, in: fixture)
        provider.resumeBlockedRequest()
        await waitUntil { !fixture.model.isCaptureLifecycleWorking }

        XCTAssertFalse(fixture.engine.isRecording)
        XCTAssertNil(fixture.model.recordingOwnership)
        XCTAssertEqual(fixture.source.startCount, 0)
        XCTAssertEqual(fixture.writer.closeCount, 0)
    }

    func testFalseDuringSourceStartFinalizesLateRecordingExactlyOnce() async {
        let fixture = makeRecordingFixture()
        fixture.source.pauseStart = true
        fixture.model.setTeamsAutoMeetingEnabled(true)
        emitMeeting(true, in: fixture)
        await fire(fixture.ticker, count: 5)
        await waitUntil { fixture.source.hasPausedStart }

        emitMeeting(false, in: fixture)
        fixture.source.resumeStart()
        await waitUntil {
            !fixture.engine.isRecording
                && !fixture.model.isCaptureLifecycleWorking
                && fixture.writer.closeCount == 1
        }

        XCTAssertNil(fixture.model.recordingOwnership)
        XCTAssertEqual(fixture.source.startCount, 1)
        XCTAssertEqual(fixture.source.stopCount, 1)
        XCTAssertEqual(fixture.writer.closeCount, 1)
    }

    func testManualStartTakesOverPausedAutomaticSourceStart() async {
        let fixture = makeRecordingFixture()
        fixture.source.pauseStart = true
        fixture.model.setTeamsAutoMeetingEnabled(true)
        emitMeeting(true, in: fixture)
        await fire(fixture.ticker, count: 5)
        await waitUntil { fixture.source.hasPausedStart }
        XCTAssertFalse(fixture.engine.isRecording)

        fixture.model.startOrStop()
        fixture.source.resumeStart()
        await waitUntil {
            fixture.engine.isRecording
                && fixture.model.recordingOwnership == .manual
                && !fixture.model.isCaptureLifecycleWorking
        }

        XCTAssertEqual(
            fixture.model.teamsAutoMeetingState,
            .suppressedUntilMeetingEnd
        )
        XCTAssertEqual(fixture.source.startCount, 1)
        XCTAssertEqual(fixture.source.stopCount, 0)
        XCTAssertEqual(fixture.writer.closeCount, 0)

        fixture.model.startOrStop()
        await waitUntil { !fixture.engine.isRecording }
    }

    func testManualStopDuringAutomaticPostStartOwnershipGapKeepsSingleFinalizationOwner() async {
        let fixture = makeRecordingFixture()
        let teamsApplication = CaptureApplication(
            processID: 42,
            bundleIdentifier: "com.microsoft.teams2",
            name: "Microsoft Teams"
        )
        fixture.model.setTeamsAutoMeetingEnabled(true)
        emitMeeting(true, in: fixture)
        await settle()
        fixture.model.captureSelection = .init(
            mode: .selectedApplication,
            selectedBundleIdentifier: teamsApplication.bundleIdentifier
        )
        fixture.model.availableCaptureApplications = [teamsApplication]
        fixture.model.resolvedCaptureSelection = .application(teamsApplication)
        fixture.source.pauseTeamsRefresh = true
        fixture.source.resumeTeamsRefreshOnCancellation = true
        await fire(fixture.ticker, count: 5)
        await waitUntil {
            fixture.source.hasPausedTeamsRefresh
                && fixture.engine.isRecording
        }
        XCTAssertNil(fixture.model.recordingOwnership)

        fixture.source.pauseStop = true
        fixture.model.startOrStop()
        await waitUntil { fixture.source.hasPausedStop }
        await settle()

        XCTAssertTrue(fixture.model.isFinalizingRecording)
        XCTAssertTrue(fixture.model.isCaptureLifecycleWorking)
        XCTAssertTrue(fixture.engine.isRecording)
        XCTAssertEqual(fixture.source.stopCount, 1)
        XCTAssertEqual(fixture.writer.closeCount, 0)
        XCTAssertNotEqual(fixture.model.statusMessage, "No active recording.")
        XCTAssertEqual(
            fixture.model.teamsAutoMeetingState,
            .suppressedUntilMeetingEnd
        )

        fixture.source.resumeStop()
        await waitUntil {
            !fixture.engine.isRecording
                && !fixture.model.isCaptureLifecycleWorking
        }

        emitMeeting(true, in: fixture)
        await settle()

        XCTAssertFalse(fixture.engine.isRecording)
        XCTAssertNil(fixture.model.recordingOwnership)
        XCTAssertEqual(fixture.source.startCount, 1)
        XCTAssertEqual(fixture.source.stopCount, 1)
        XCTAssertEqual(fixture.writer.closeCount, 1)
        XCTAssertNotEqual(fixture.model.statusMessage, "No active recording.")
    }

    func testDisableDuringSourceStartFinalizesLateRecordingWithoutStoppingTransferredWork() async {
        let fixture = makeRecordingFixture()
        fixture.source.pauseStart = true
        fixture.model.setTeamsAutoMeetingEnabled(true)
        emitMeeting(true, in: fixture)
        await fire(fixture.ticker, count: 5)
        await waitUntil { fixture.source.hasPausedStart }

        fixture.model.setTeamsAutoMeetingEnabled(false)
        fixture.source.resumeStart()
        await waitUntil {
            !fixture.engine.isRecording
                && !fixture.model.isCaptureLifecycleWorking
        }

        XCTAssertEqual(fixture.model.teamsAutoMeetingState, .disabled)
        XCTAssertNil(fixture.model.recordingOwnership)
        XCTAssertEqual(fixture.source.stopCount, 1)
        XCTAssertEqual(fixture.writer.closeCount, 1)
    }

    func testTerminalStopDuringPostStartRefreshFailsAttemptAndClearsLifecycle() async {
        await assertStopDuringAutomaticStart(.streamFailed, expected: .startFailed("Capture stopped during automatic startup."))
    }

    func testUserStoppingMacOSCaptureDuringPostStartRefreshSuppressesCurrentMeeting() async {
        await assertStopDuringAutomaticStart(.streamStoppedByUser, expected: .suppressedUntilMeetingEnd)
    }

    private func assertStopDuringAutomaticStart(_ event: CaptureEvent, expected: TeamsAutoMeetingState) async {
        let fixture = makeRecordingFixture()
        fixture.model.setTeamsAutoMeetingEnabled(true)
        await detectTeamsMeeting(in: fixture)
        fixture.source.pauseTeamsRefresh = true
        await fire(fixture.ticker, count: 5)
        await waitUntil {
            fixture.source.hasPausedTeamsRefresh
                && fixture.engine.isRecording
        }
        XCTAssertNil(fixture.model.recordingOwnership)

        fixture.source.emit(event)
        await waitUntil { !fixture.engine.isRecording }
        fixture.source.resumeTeamsRefresh()
        await waitUntil { !fixture.model.isCaptureLifecycleWorking }

        XCTAssertEqual(fixture.model.teamsAutoMeetingState, expected)
        XCTAssertNil(fixture.model.recordingOwnership)
        XCTAssertEqual(fixture.source.stopCount, 1)
        XCTAssertEqual(fixture.writer.closeCount, 1)
    }

    func testStorageForcedStopClearsOwnershipAndSuppressesRestart() async {
        let storageTicker = TeamsTestTicker()
        let provider = AutoMeetingStorageProvider(results: [
            .value(Int64(6) * 1_024 * 1_024 * 1_024), // Preflight
            .value(Int64(6) * 1_024 * 1_024 * 1_024), // Start admission
            .value((Int64(256) * 1_024 * 1_024) - 1)
        ])
        let fixture = makeRecordingFixture(
            storageProvider: provider,
            storageMonitorTick: { await storageTicker.waitForTick() }
        )
        await startAutomaticRecording(fixture)

        await storageTicker.fire()
        await waitUntil {
            !fixture.engine.isRecording
                && !fixture.model.isCaptureLifecycleWorking
        }
        emitMeeting(true, in: fixture)

        XCTAssertNil(fixture.model.recordingOwnership)
        XCTAssertEqual(
            fixture.model.teamsAutoMeetingState,
            .suppressedUntilMeetingEnd
        )
        XCTAssertEqual(fixture.source.startCount, 1)
        XCTAssertEqual(fixture.writer.closeCount, 1)
    }

    func testTerminalEngineStopClearsOwnershipAndSuppressesRestart() async {
        let fixture = makeRecordingFixture()
        await startAutomaticRecording(fixture)

        fixture.source.emit(.streamFailed)
        await waitUntil { !fixture.engine.isRecording }
        await waitUntil { fixture.model.recordingOwnership == nil }
        emitMeeting(true, in: fixture)

        XCTAssertEqual(
            fixture.model.teamsAutoMeetingState,
            .suppressedUntilMeetingEnd
        )
        XCTAssertEqual(fixture.source.startCount, 1)
        XCTAssertEqual(fixture.source.stopCount, 1)
        XCTAssertEqual(fixture.writer.closeCount, 1)
    }

    func testPausedStopCanResumeBeforeContinuationInstallation() async {
        let source = AutoMeetingRecordingCaptureSource()
        let barrier = AutoMeetingPauseInstallationBarrier()
        source.pauseStop = true
        source.stopPauseInstallationBarrier = barrier

        let stopped = Task { await source.stop() }
        await barrier.waitForArrival()
        XCTAssertTrue(source.hasPausedStop)

        source.resumeStop()
        await barrier.release()
        await stopped.value

        XCTAssertEqual(source.stopCount, 1)
    }

    func testPausedStartCanResumeBeforeContinuationInstallation() async throws {
        let source = AutoMeetingRecordingCaptureSource()
        let barrier = AutoMeetingPauseInstallationBarrier()
        source.pauseStart = true
        source.startPauseInstallationBarrier = barrier

        let started = Task {
            try await source.start(
                selection: .allSystemAudio,
                microphoneUID: nil,
                onAudio: { _ in },
                onVideo: { _ in },
                onEvent: { _ in }
            )
        }
        await barrier.waitForArrival()
        XCTAssertTrue(source.hasPausedStart)

        source.resumeStart()
        await barrier.release()
        try await started.value

        XCTAssertEqual(source.startCount, 1)
    }

    func testPausedRefreshCanResumeBeforeContinuationInstallation() async throws {
        let source = AutoMeetingRecordingCaptureSource()
        let barrier = AutoMeetingPauseInstallationBarrier()
        source.pauseRefresh = true
        source.refreshPauseInstallationBarrier = barrier

        let refresh = Task { try await source.refreshContent() }
        await barrier.waitForArrival()
        XCTAssertTrue(source.hasPausedRefresh)

        source.resumeRefresh()
        await barrier.release()
        _ = try await refresh.value
    }

    func testPausedTeamsRefreshCanResumeBeforeContinuationInstallation() async throws {
        let source = AutoMeetingRecordingCaptureSource()
        let barrier = AutoMeetingPauseInstallationBarrier()
        source.pauseTeamsRefresh = true
        source.teamsRefreshPauseInstallationBarrier = barrier

        let refresh = Task { try await source.refreshTeamsWindows() }
        await barrier.waitForArrival()
        XCTAssertTrue(source.hasPausedTeamsRefresh)

        source.resumeTeamsRefresh()
        await barrier.release()
        _ = try await refresh.value

        XCTAssertEqual(source.teamsRefreshCount, 1)
    }

    func testPauseGateResumesConcurrentWaitersAfterFalseBeforeInstallation() async {
        let gate = AutoMeetingPauseGate()
        let barrier = AutoMeetingPauseInstallationBarrier()
        gate.setPauseRequested(true)
        gate.setInstallationBarrier(barrier)

        let first = Task { await gate.waitIfRequested() }
        let second = Task { await gate.waitIfRequested() }
        await barrier.waitForArrivals(2)

        gate.setPauseRequested(false)
        await barrier.release()

        let firstResult = await first.value
        let secondResult = await second.value
        XCTAssertTrue(firstResult)
        XCTAssertTrue(secondResult)
    }

    func testPauseGateResumesAllInstalledConcurrentWaiters() async {
        let gate = AutoMeetingPauseGate()
        gate.setPauseRequested(true)

        let first = Task { await gate.waitIfRequested() }
        let second = Task { await gate.waitIfRequested() }
        await waitUntil { gate.waitingCount == 2 }

        gate.setPauseRequested(false)

        let firstResult = await first.value
        let secondResult = await second.value
        XCTAssertTrue(firstResult)
        XCTAssertTrue(secondResult)
    }


    func testTerminalStopDuringTestRecordingPostStartRefreshClearsStateAndDelay() async {
        let delay = TeamsTestTicker()
        let fixture = makeRecordingFixture(testRecordingDelay: {
            await delay.waitForTick()
        })
        let teamsApplication = CaptureApplication(
            processID: 42,
            bundleIdentifier: "com.microsoft.teams2",
            name: "Microsoft Teams"
        )
        fixture.model.captureSelection = .init(
            mode: .selectedApplication,
            selectedBundleIdentifier: teamsApplication.bundleIdentifier
        )
        fixture.model.availableCaptureApplications = [teamsApplication]
        fixture.model.resolvedCaptureSelection = .application(teamsApplication)
        fixture.source.pauseTeamsRefresh = true

        fixture.model.runTestRecording()
        await waitUntil {
            fixture.source.hasPausedTeamsRefresh
                && fixture.engine.isRecording
        }
        XCTAssertTrue(fixture.model.isRunningTestRecording)
        XCTAssertNil(fixture.model.recordingOwnership)

        fixture.source.emit(.streamFailed)
        await waitUntil { !fixture.engine.isRecording }
        await delay.fire()
        fixture.source.resumeTeamsRefresh()
        await waitUntil { !fixture.model.isCaptureLifecycleWorking }
        await settle()
        let acknowledgedDelayTicks = await delay.acknowledgedTickCount()

        XCTAssertFalse(fixture.model.isRunningTestRecording)
        XCTAssertNil(fixture.model.recordingOwnership)
        XCTAssertEqual(acknowledgedDelayTicks, 0)
        XCTAssertEqual(fixture.source.stopCount, 1)
        XCTAssertEqual(fixture.writer.closeCount, 1)
    }

    private func makeRecordingFixture(
        initialOutputFolder: URL? = nil,
        hasDestinationIdentity: Bool = true,
        storageProvider: AutoMeetingStorageProvider = .normal,
        storageMonitorTick: @escaping @Sendable () async -> Void = {
            try? await Task.sleep(for: .seconds(3_600))
        },
        testRecordingDelay: @escaping @Sendable () async -> Void = {
            try? await Task.sleep(for: .seconds(3_600))
        }
    ) -> AutoMeetingRecordingFixture {
        let fixtureOutputFolder: URL
        if let initialOutputFolder {
            fixtureOutputFolder = initialOutputFolder
        } else {
            fixtureOutputFolder = FileManager.default.temporaryDirectory
                .appendingPathComponent(
                    "AppModelTeamsAutoMeetingTests-\(UUID().uuidString)",
                    isDirectory: true
                )
            try! FileManager.default.createDirectory(
                at: fixtureOutputFolder,
                withIntermediateDirectories: true
            )
            addTeardownBlock {
                try? FileManager.default.removeItem(at: fixtureOutputFolder)
            }
        }
        let storageRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "AppModelTeamsAutoMeetingStorage-\(UUID().uuidString)",
                isDirectory: true
            )
        try! FileManager.default.createDirectory(
            at: storageRoot,
            withIntermediateDirectories: true
        )
        addTeardownBlock {
            try? FileManager.default.removeItem(at: storageRoot)
        }
        let appPaths = AppPaths(
            homeDirectory: storageRoot,
            applicationSupportRoot: storageRoot
        )
        try! FileManager.default.createDirectory(
            at: appPaths.pendingRecordingsDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let destinationStore = AutoMeetingDestinationStore(url: fixtureOutputFolder, hasIdentity: hasDestinationIdentity)
        let publication = AutoMeetingPublicationCoordinator()
        let source = AutoMeetingRecordingCaptureSource()
        let writer = AutoMeetingRecordingWriter()
        let engine = RecordingEngine(
            captureSource: source,
            writerFactory: { _ in writer },
            mixerBlockFrames: 4
        )
        let ticker = TeamsTestTicker()
        let coordinator = TeamsAutoMeetingCoordinator(
            tick: { await ticker.waitForTick() }
        )
        let permissionRequestCount = AutoMeetingIntBox()
        let suiteName = "AppModelTeamsAutoMeetingLifecycle.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suiteName)
        }
        let microphone = AudioDevice(
            id: 1,
            uid: "test-microphone",
            name: "Test Microphone",
            manufacturer: "Tests",
            channelCount: 1
        )
        let model = AppModel(
            defaults: defaults,
            appPaths: appPaths,
            recorder: engine,
            recordingDestinationStore: destinationStore,
            recordingPublicationCoordinator: publication,
            inputDevices: { [microphone] },
            defaultInputDeviceID: { microphone.id },
            performStartupWork: false,
            initialOutputFolder: fixtureOutputFolder,
            permissionRequestHandler: { _, _ in
                permissionRequestCount.value += 1
            },
            volumeCapacityProvider: storageProvider,
            storagePolicy: RecordingStoragePolicy(),
            storageMonitorTick: storageMonitorTick,
            testRecordingDelay: testRecordingDelay,
            teamsAutoMeetingCoordinator: coordinator
        )
        model.systemAudioPermission = .granted
        model.microphonePermission = .granted
        return AutoMeetingRecordingFixture(
            model: model,
            engine: engine,
            source: source,
            writer: writer,
            coordinator: coordinator,
            ticker: ticker,
            permissionRequestCount: permissionRequestCount,
            defaults: defaults,
            pendingRoot: appPaths.pendingRecordingsDirectory,
            publication: publication
        )
    }

    func testCountdownTickWithoutAWaitingTimerEndsAtItsDeadline() async {
        let ticker = TeamsTestTicker()
        let consumed = await ticker.fireAndWaitForAcknowledgement(timeout: .milliseconds(10))
        XCTAssertFalse(consumed)
    }

    private func startManualRecordingAfterReadinessWarning(_ fixture: AutoMeetingRecordingFixture) async {
        fixture.model.startOrStop()
        await waitUntil {
            if case .warning = fixture.model.recordingPreflightState { return true }
            return false
        }
        guard case let .warning(request, issues) = fixture.model.recordingPreflightState else { return }
        XCTAssertTrue(issues.contains { $0.code == .microphoneSignalUnavailable })
        fixture.model.confirmRecordingPreflight(requestID: request.id)
    }

    private func detectTeamsMeeting(in fixture: AutoMeetingRecordingFixture) async {
        let app = CaptureApplication(processID: 42, bundleIdentifier: "com.microsoft.teams2", name: "Teams")
        fixture.source.teamsWindows = [localTeamsWindow(id: 71)]
        fixture.model.captureSelection = .init(mode: .selectedApplication, selectedBundleIdentifier: app.bundleIdentifier)
        fixture.model.availableCaptureApplications = [app]
        fixture.model.resolvedCaptureSelection = .application(app)
        for _ in 0..<3 { await fixture.model.refreshTeamsScreenCaptureNow() }
        XCTAssertEqual(fixture.model.teamsLocalMeetingDetectionState, .detected(.high))
    }

    private func startAutomaticRecording(
        _ fixture: AutoMeetingRecordingFixture
    ) async {
        fixture.model.setTeamsAutoMeetingEnabled(true)
        emitMeeting(true, in: fixture)
        await fire(fixture.ticker, count: 5)
        await waitUntil {
            fixture.engine.isRecording
                && !fixture.model.isCaptureLifecycleWorking
        }
    }

    private func emitMeeting(
        _ isInMeeting: Bool,
        in fixture: AutoMeetingRecordingFixture
    ) {
        if isInMeeting {
            fixture.coordinator.handleMeetingState(isInMeeting: true)
            if fixture.engine.isRecording,
               fixture.model.recordingOwnership == .manual {
                fixture.coordinator.manualRecordingStarted()
            }
        } else {
            fixture.coordinator.handleConfirmedMeetingEnd()
        }
    }

    private func fire(
        _ ticker: TeamsTestTicker,
        count: Int = 1,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        for _ in 0..<count {
            guard await ticker.fireAndWaitForAcknowledgement() else {
                return XCTFail("Countdown did not consume its tick", file: file, line: line)
            }
        }
    }

    private func waitUntil(
        _ condition: @MainActor () -> Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(1))
        while clock.now < deadline {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        if condition() { return }
        XCTFail("Condition was not reached", file: file, line: line)
    }

    private func makeModel(
        defaults: UserDefaults,
        recorder: RecordingEngine? = nil
    ) -> AppModel {
        AppModel(
            defaults: defaults,
            recorder: recorder,
            inputDevices: { [] },
            defaultInputDeviceID: { nil },
            performStartupWork: false,
            teamsAutoMeetingCoordinator: TeamsAutoMeetingCoordinator()
        )
    }

    private func withDefaults(
        _ body: (UserDefaults) throws -> Void
    ) rethrows {
        let suiteName = "AppModelTeamsAutoMeetingTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        try body(defaults)
    }

    private func withDefaults(
        _ body: (UserDefaults) async throws -> Void
    ) async rethrows {
        let suiteName = "AppModelTeamsAutoMeetingTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        try await body(defaults)
    }


    private func localTeamsWindow(
        id: CGWindowID,
        title: String = "Weekly sync",
        isOnScreen: Bool = true
    ) -> TeamsWindowSnapshot {
        TeamsWindowSnapshot(
            identity: .init(processID: 42, windowID: id),
            title: title,
            frame: CGRect(x: 0, y: 0, width: 1_280, height: 720),
            isOnScreen: isOnScreen,
            layer: 0
        )
    }

    private func settle() async {
        await Task.yield()
        await Task.yield()
    }
}


private struct AutoMeetingRecordingFixture {
    let model: AppModel
    let engine: RecordingEngine
    let source: AutoMeetingRecordingCaptureSource
    let writer: AutoMeetingRecordingWriter
    let coordinator: TeamsAutoMeetingCoordinator
    let ticker: TeamsTestTicker
    let permissionRequestCount: AutoMeetingIntBox
    let defaults: UserDefaults
    let pendingRoot: URL
    let publication: AutoMeetingPublicationCoordinator
}

@MainActor
private final class AutoMeetingPublicationCoordinator: RecordingPublicationCoordinating {
    func recordCaptureStart(_ request: RecordingPublicationRequest) throws {}
    func recoverStoppedCapture(_ id: UUID) {}

    var presentation = RecordingPublicationPresentation(
        stateText: "Up to date",
        pendingCount: 0,
        waitingCount: 0,
        needsAttentionCount: 0
    )
    var onPresentationChange: ((RecordingPublicationPresentation) -> Void)?
    var recoveryCenterSnapshot = RecoveryCenterSnapshot(
        presentation: .init(
            stateText: "Up to date",
            pendingCount: 0,
            waitingCount: 0,
            needsAttentionCount: 0
        ),
        items: []
    )
    var onRecoveryCenterSnapshotChange: ((RecoveryCenterSnapshot) -> Void)?
    var onCompleted: ((RecordingPublicationCompleted) throws -> Void)?
    private(set) var requests: [RecordingPublicationRequest] = []

    func enqueue(_ request: RecordingPublicationRequest) { requests.append(request) }
    func resume() {}
    func retryNow() {}
    func shutdown() {}
}

private final class AutoMeetingDestinationStore: RecordingDestinationStoring {
    private(set) var currentIdentity: RecordingDestinationIdentity? = .init(id: UUID())
    private var url: URL

    init(url: URL, hasIdentity: Bool = true) {
        self.url = url
        if !hasIdentity { currentIdentity = nil }
    }

    func restore(defaultURL: URL) -> RecordingDestinationSelection {
        .init(identity: currentIdentity, url: url, state: .ready)
    }

    func save(_ url: URL) throws { self.url = url }

    func access(identity: RecordingDestinationIdentity) throws -> RecordingDestinationAccess {
        RecordingDestinationAccess(url: url, close: {})
    }

    func prune(keeping identities: Set<RecordingDestinationIdentity>) {}
}

private final class AutoMeetingIntBox {
    var value = 0
}

private enum AutoMeetingRecordingError: LocalizedError {
    case startFailed

    var errorDescription: String? { "automatic source start failed" }
}

private actor AutoMeetingPauseInstallationBarrier {
    private var arrivalCount = 0
    private var released = false
    private var arrivalContinuations:
        [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []
    private var releaseContinuations: [CheckedContinuation<Void, Never>] = []

    func waitForArrival() async {
        await waitForArrivals(1)
    }

    func waitForArrivals(_ count: Int) async {
        guard arrivalCount < count else { return }
        await withCheckedContinuation {
            arrivalContinuations.append((count: count, continuation: $0))
        }
    }

    func arriveAndWaitForRelease() async {
        arrivalCount += 1
        let arrivals = arrivalContinuations.filter { $0.count <= arrivalCount }
        arrivalContinuations.removeAll { $0.count <= arrivalCount }
        arrivals.forEach { $0.continuation.resume() }

        guard !released else { return }
        await withCheckedContinuation { releaseContinuations.append($0) }
    }

    func release() {
        released = true
        let releases = releaseContinuations
        releaseContinuations.removeAll()
        releases.forEach { $0.resume() }
    }
}

private final class AutoMeetingPauseGate: @unchecked Sendable {
    private let lock = NSLock()
    private var pauseRequested = false
    private var paused = false
    private var continuations: [CheckedContinuation<Void, Never>] = []
    private var installationBarrier: AutoMeetingPauseInstallationBarrier?

    var isPauseRequested: Bool {
        lock.withLock { pauseRequested }
    }

    var hasPaused: Bool {
        lock.withLock { paused }
    }

    var currentInstallationBarrier: AutoMeetingPauseInstallationBarrier? {
        lock.withLock { installationBarrier }
    }

    var waitingCount: Int {
        lock.withLock { continuations.count }
    }

    func setPauseRequested(_ requested: Bool) {
        let continuations = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            pauseRequested = requested
            if requested {
                paused = false
                return []
            }
            let continuations = self.continuations
            self.continuations.removeAll()
            return continuations
        }
        continuations.forEach { $0.resume() }
    }

    func setInstallationBarrier(_ barrier: AutoMeetingPauseInstallationBarrier?) {
        lock.withLock { installationBarrier = barrier }
    }

    func waitIfRequested() async -> Bool {
        let pause = lock.withLock { () -> (Bool, AutoMeetingPauseInstallationBarrier?) in
            guard pauseRequested else { return (false, nil) }
            paused = true
            return (true, installationBarrier)
        }
        guard pause.0 else { return false }

        if let barrier = pause.1 {
            await barrier.arriveAndWaitForRelease()
        }

        await withCheckedContinuation { continuation in
            let shouldResumeImmediately = lock.withLock {
                guard pauseRequested else { return true }
                self.continuations.append(continuation)
                return false
            }
            if shouldResumeImmediately {
                continuation.resume()
            }
        }
        return true
    }
}

private final class AutoMeetingRecordingCaptureSource: CaptureSourceProtocol {
    let screenVideoFormat = ScreenVideoFormat(
        width: 1_600,
        height: 900,
        pixelFormat: 0
    )
    var startError: Error?
    var teamsWindows: [TeamsWindowSnapshot] = []
    var pauseStart: Bool {
        get { startPauseGate.isPauseRequested }
        set { startPauseGate.setPauseRequested(newValue) }
    }
    var pauseRefresh: Bool {
        get { refreshPauseGate.isPauseRequested }
        set { refreshPauseGate.setPauseRequested(newValue) }
    }
    var pauseTeamsRefresh: Bool {
        get { teamsRefreshPauseGate.isPauseRequested }
        set { teamsRefreshPauseGate.setPauseRequested(newValue) }
    }
    var resumeTeamsRefreshOnCancellation: Bool {
        get { teamsRefreshConfigurationLock.withLock { resumeTeamsRefreshOnCancellationStorage } }
        set { teamsRefreshConfigurationLock.withLock { resumeTeamsRefreshOnCancellationStorage = newValue } }
    }
    var pauseStop: Bool {
        get { stopPauseGate.isPauseRequested }
        set { stopPauseGate.setPauseRequested(newValue) }
    }
    var startCount: Int { startLock.withLock { startCountStorage } }
    var hasPausedStart: Bool { startPauseGate.hasPaused }
    var hasPausedRefresh: Bool { refreshPauseGate.hasPaused }
    var hasPausedTeamsRefresh: Bool { teamsRefreshPauseGate.hasPaused }
    var stopCount: Int { stopLock.withLock { stopCountStorage } }
    var hasPausedStop: Bool { stopPauseGate.hasPaused }
    var teamsRefreshCount: Int { teamsRefreshCountLock.withLock { teamsRefreshCountStorage } }
    var startPauseInstallationBarrier: AutoMeetingPauseInstallationBarrier? {
        get { startPauseGate.currentInstallationBarrier }
        set { startPauseGate.setInstallationBarrier(newValue) }
    }
    var refreshPauseInstallationBarrier: AutoMeetingPauseInstallationBarrier? {
        get { refreshPauseGate.currentInstallationBarrier }
        set { refreshPauseGate.setInstallationBarrier(newValue) }
    }
    var teamsRefreshPauseInstallationBarrier: AutoMeetingPauseInstallationBarrier? {
        get { teamsRefreshPauseGate.currentInstallationBarrier }
        set { teamsRefreshPauseGate.setInstallationBarrier(newValue) }
    }
    var stopPauseInstallationBarrier: AutoMeetingPauseInstallationBarrier? {
        get { stopPauseGate.currentInstallationBarrier }
        set { stopPauseGate.setInstallationBarrier(newValue) }
    }
    private var onAudio: ((AudioFrameBlock) -> Void)?
    private var onEvent: ((CaptureEvent) -> Void)?
    private let startPauseGate = AutoMeetingPauseGate()
    private let refreshPauseGate = AutoMeetingPauseGate()
    private let teamsRefreshPauseGate = AutoMeetingPauseGate()
    private let stopPauseGate = AutoMeetingPauseGate()
    private let startLock = NSLock()
    private var startCountStorage = 0
    private let teamsRefreshCountLock = NSLock()
    private var teamsRefreshCountStorage = 0
    private let teamsRefreshConfigurationLock = NSLock()
    private var resumeTeamsRefreshOnCancellationStorage = false
    private let stopLock = NSLock()
    private var stopCountStorage = 0

    var discoverableApplications: [CaptureApplication] = []
    func refreshContent() async throws -> [CaptureApplication] {
        _ = await refreshPauseGate.waitIfRequested()
        return discoverableApplications
    }

    var processAudio = TeamsProcessAudioActivity.duplex
    func teamsAudioActivity(processID: pid_t) async -> TeamsProcessAudioActivity { processAudio }

    func refreshTeamsWindows() async throws -> [TeamsWindowSnapshot] {
        teamsRefreshCountLock.withLock { teamsRefreshCountStorage += 1 }
        if teamsRefreshPauseGate.isPauseRequested {
            await withTaskCancellationHandler {
                _ = await teamsRefreshPauseGate.waitIfRequested()
            } onCancel: {
                guard self.resumeTeamsRefreshOnCancellation else { return }
                self.resumeTeamsRefresh()
            }
        }
        return teamsWindows
    }

    func reconnect(selection _: ResolvedCaptureSelection) async throws {}

    func updateVideoTarget(
        _ target: TeamsWindowIdentity?
    ) async throws -> CaptureFilterRevision {
        .init(sessionGeneration: 0, revision: 0)
    }

    func start(
        selection _: ResolvedCaptureSelection,
        microphoneUID _: String?,
        onAudio: @escaping (AudioFrameBlock) -> Void,
        onVideo _: @escaping (ScreenVideoFrame) -> Void,
        onEvent: @escaping (CaptureEvent) -> Void
    ) async throws {
        self.onAudio = onAudio
        self.onEvent = onEvent
        startLock.withLock { startCountStorage += 1 }
        _ = await startPauseGate.waitIfRequested()
        if let startError { throw startError }
    }

    func stop() async {
        stopLock.withLock { stopCountStorage += 1 }
        _ = await stopPauseGate.waitIfRequested()
    }

    func resumeStart() {
        pauseStart = false
    }

    func resumeRefresh() {
        pauseRefresh = false
    }

    func resumeTeamsRefresh() {
        pauseTeamsRefresh = false
    }

    func resumeStop() {
        pauseStop = false
    }

    func emit(_ event: CaptureEvent) {
        onEvent?(event)
    }

    func emitAudio(_ block: AudioFrameBlock) {
        onAudio?(block)
    }
}

private extension NSLock {
    func withLock<T>(_ body: () -> T) -> T {
        lock()
        defer { unlock() }
        return body()
    }
}

private final class AutoMeetingRecordingWriter: MixedAudioWriting {
    private(set) var closeCount = 0

    func write(_: MixedAudioBlock) throws {}

    func close() throws {
        closeCount += 1
    }
}

private final class AutoMeetingStorageProvider:
    VolumeCapacityProviding,
    @unchecked Sendable
{
    enum Result {
        case value(Int64)
        case blocked(Int64)
    }

    private let lock = NSLock()
    private var results: [Result]
    private var blockedSemaphore: DispatchSemaphore?
    private let blockedRequestSemaphore = DispatchSemaphore(value: 0)

    init(results: [Result]) {
        self.results = results
    }

    static var normal: AutoMeetingStorageProvider {
        AutoMeetingStorageProvider(
            results: Array(
                repeating: .value(Int64(6) * 1_024 * 1_024 * 1_024),
                count: 20
            )
        )
    }

    func availableBytes(onVolumeContaining _: URL) throws -> Int64 {
        lock.lock()
        let result = results.removeFirst()
        guard case .blocked(let value) = result else {
            lock.unlock()
            if case .value(let value) = result { return value }
            fatalError("Unreachable storage result")
        }
        let semaphore = DispatchSemaphore(value: 0)
        blockedSemaphore = semaphore
        lock.unlock()
        blockedRequestSemaphore.signal()
        semaphore.wait()
        return value
    }

    func waitForBlockedRequest() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                self.blockedRequestSemaphore.wait()
                continuation.resume()
            }
        }
    }

    func resumeBlockedRequest() {
        lock.lock()
        let semaphore = blockedSemaphore
        blockedSemaphore = nil
        lock.unlock()
        semaphore?.signal()
    }
}

actor TeamsTestTicker {
    private var continuations: [CheckedContinuation<Void, Never>] = []
    private var pendingTicks = 0
    private var acknowledgedTicks = 0

    func waitForTick() async {
        if pendingTicks > 0 {
            pendingTicks -= 1
        } else {
            await withCheckedContinuation { continuations.append($0) }
        }
        acknowledgedTicks += 1
    }

    func fireAndWaitForAcknowledgement(timeout: Duration = .seconds(1)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while continuations.isEmpty {
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(1))
        }
        let expected = acknowledgedTicks + 1
        fire()
        while acknowledgedTicks < expected {
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(1))
        }
        return true
    }

    func fire() {
        if continuations.isEmpty {
            pendingTicks += 1
        } else {
            continuations.removeFirst().resume()
        }
    }

    func acknowledgedTickCount() -> Int {
        acknowledgedTicks
    }
}
