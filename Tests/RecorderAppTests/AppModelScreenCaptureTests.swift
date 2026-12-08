import Foundation
import Combine
import XCTest
@testable import RecorderApp

@MainActor
final class AppModelScreenCaptureTests: XCTestCase {
    private var defaultsSuiteNames: [String] = []

    override func tearDown() {
        for suiteName in defaultsSuiteNames {
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
        }
        defaultsSuiteNames.removeAll()
        super.tearDown()
    }

    func testControlsAppearOnlyForSelectedTeamsApplication() async throws {
        let fixture = makeFixture(provider: .normal)
        XCTAssertFalse(fixture.model.showsTeamsScreenCaptureControls)

        fixture.source.applications = [nonTeamsApplication]
        fixture.model.captureSelection = .init(mode: .selectedApplication, selectedBundleIdentifier: nonTeamsApplication.bundleIdentifier)
        fixture.model.resolvedCaptureSelection = .application(nonTeamsApplication)
        XCTAssertFalse(fixture.model.showsTeamsScreenCaptureControls)

        fixture.source.applications = [teamsApplication]
        fixture.model.captureSelection = .init(mode: .selectedApplication, selectedBundleIdentifier: teamsApplication.bundleIdentifier)
        fixture.model.resolvedCaptureSelection = .application(teamsApplication)

        XCTAssertTrue(fixture.model.showsTeamsScreenCaptureControls)
        XCTAssertTrue(fixture.model.isTeamsScreenCaptureToggleDisabled)
    }

    func testEveryRecordingStartsWithScreenOff() async throws {
        let fixture = makeFixture(provider: .normal, windows: [teamsWindow(id: 1)])
        await selectTeams(in: fixture)
        await setMeetingActive(in: fixture)
        XCTAssertEqual(fixture.model.teamsScreenStatusText, TeamsScreenStatusText.ready)
        fixture.model.startOrStop()
        await waitUntil { fixture.engine.isRecording }
        await waitUntil { !fixture.model.isCaptureLifecycleWorking }

        XCTAssertFalse(fixture.model.isTeamsScreenCaptureRequested)
        XCTAssertEqual(fixture.model.teamsScreenStatusText, TeamsScreenStatusText.off)
        XCTAssertEqual(fixture.source.videoTargets.last ?? nil, nil)
        XCTAssertEqual(fixture.source.startCount, 1)

        fixture.model.startOrStop()
        await waitUntil { !fixture.engine.isRecording }
        fixture.model.startOrStop()
        await waitUntil { fixture.engine.isRecording }
        await waitUntil { !fixture.model.isCaptureLifecycleWorking }

        XCTAssertFalse(fixture.model.isTeamsScreenCaptureRequested)
        XCTAssertEqual(fixture.model.teamsScreenStatusText, TeamsScreenStatusText.off)
        XCTAssertEqual(fixture.source.videoTargets.last ?? nil, nil)
        XCTAssertEqual(fixture.source.startCount, 2)
        fixture.model.startOrStop()
        await waitUntil { !fixture.engine.isRecording }
        await waitUntil { !fixture.model.isCaptureLifecycleWorking }

        fixture.model.runTestRecording()
        await waitUntil { fixture.engine.isRecording }
        await waitUntil { !fixture.model.isCaptureLifecycleWorking }

        XCTAssertFalse(fixture.model.isTeamsScreenCaptureRequested)
        XCTAssertEqual(fixture.model.teamsScreenStatusText, TeamsScreenStatusText.off)
        XCTAssertTrue(fixture.source.videoTargets.compactMap { $0 }.isEmpty)
        XCTAssertEqual(fixture.source.startCount, 3)
        fixture.model.startOrStop()
        await waitUntil { !fixture.engine.isRecording }
    }

    func testResolverRefreshesEverySecondWhileRecordingOrRequested() async throws {
        let ticker = TeamsScreenTestTicker()
        let fixture = makeFixture(provider: .normal, teamsTicker: ticker, windows: [teamsWindow(id: 2)])
        await selectTeams(in: fixture)
        await waitUntil { fixture.source.teamsRefreshCount >= 1 }
        fixture.model.startOrStop()
        await waitUntil { fixture.engine.isRecording }
        await waitUntil { !fixture.model.isCaptureLifecycleWorking }
        let baseline = fixture.source.teamsRefreshCount
        await ticker.fire()
        await waitUntil { fixture.source.teamsRefreshCount == baseline + 1 }
        fixture.model.startOrStop()
        await waitUntil { !fixture.engine.isRecording }
        let stoppedAt = fixture.source.teamsRefreshCount
        await ticker.fire()
        await Task.yield()
        XCTAssertEqual(fixture.source.teamsRefreshCount, stoppedAt)
    }

    func testPersistedAutoModeStartsWindowPollingWhenTeamsSelectionResolves() async {
        let ticker = TeamsScreenTestTicker()
        let fixture = makeFixture(
            provider: .normal,
            teamsTicker: ticker,
            autoMeetingEnabled: true
        )
        fixture.source.applications = [teamsApplication]
        fixture.model.captureSelection = .init(
            mode: .selectedApplication,
            selectedBundleIdentifier: teamsApplication.bundleIdentifier
        )

        fixture.model.refreshCaptureApplications()
        await waitUntil { fixture.source.teamsRefreshCount >= 1 }
        let baseline = fixture.source.teamsRefreshCount
        await ticker.fire()
        await waitUntil {
            fixture.source.teamsRefreshCount == baseline + 1
        }

        XCTAssertTrue(fixture.model.teamsAutoMeetingEnabled)
    }

    func testAutoModeRestartsWindowPollingAfterRecordingStops() async {
        let ticker = TeamsScreenTestTicker()
        let fixture = makeFixture(
            provider: .normal,
            teamsTicker: ticker,
            autoMeetingEnabled: true
        )
        await selectTeams(in: fixture)
        fixture.model.startOrStop()
        await waitUntil { fixture.engine.isRecording }

        fixture.model.startOrStop()
        await waitUntil {
            !fixture.engine.isRecording
                && !fixture.model.isCaptureLifecycleWorking
        }
        let baseline = fixture.source.teamsRefreshCount

        await ticker.fire()
        await ticker.fire()
        await waitUntil {
            fixture.source.teamsRefreshCount > baseline
        }
    }

    func testSelectedTeamsProcessTerminationConfirmsMeetingEnd() async {
        let fixture = makeFixture(
            provider: .normal,
            windows: [teamsWindow(id: 72)],
            autoMeetingEnabled: true
        )
        fixture.source.processAudio = .duplex
        await selectTeams(in: fixture)
        for _ in 0..<2 {
            await fixture.model.refreshTeamsScreenCaptureNow()
        }
        fixture.model.cancelTeamsAutoMeetingCountdown()
        XCTAssertEqual(
            fixture.model.teamsAutoMeetingState,
            .suppressedUntilMeetingEnd
        )

        fixture.source.applications = []
        fixture.model.handleTeamsApplicationLifecycleChange(
            processID: teamsApplication.processID,
            isTerminated: true
        )

        XCTAssertEqual(
            fixture.model.teamsAutoMeetingState,
            .waitingForMeeting
        )
    }

    func testAmbiguityShowsWaitingAndDoesNotCaptureEitherWindow() async throws {
        let first = teamsWindow(id: 3)
        let second = TeamsWindowSnapshot(identity: .init(processID: teamsApplication.processID, windowID: 4), title: "Other call", frame: first.frame, isOnScreen: true, layer: 0)
        let fixture = makeFixture(provider: .normal, windows: [first, second])
        await selectTeams(in: fixture)
        await setMeetingActive(in: fixture)
        fixture.model.startOrStop()
        await waitUntil { fixture.engine.isRecording }
        await waitUntil { !fixture.model.isCaptureLifecycleWorking }
        await fixture.model.setTeamsScreenCaptureRequested(true)

        XCTAssertEqual(fixture.model.teamsScreenStatusText, TeamsScreenStatusText.waiting)
        XCTAssertFalse(fixture.source.videoTargets.isEmpty)
        XCTAssertNil(fixture.source.videoTargets.last ?? nil)
        fixture.model.startOrStop()
        await waitUntil { !fixture.engine.isRecording }
    }

    func testManualSelectionEnablesRequestedCapture() async throws {
        let fixture = makeFixture(provider: .normal, windows: [teamsWindow(id: 5)])
        await selectTeams(in: fixture)
        await setMeetingActive(in: fixture)
        fixture.model.startOrStop()
        await waitUntil { fixture.engine.isRecording }
        await waitUntil { !fixture.model.isCaptureLifecycleWorking }
        let candidate = try XCTUnwrap(fixture.model.teamsScreenCaptureCandidates.first)
        await fixture.model.selectTeamsScreenCaptureWindow(candidate.identity)
        await fixture.model.setTeamsScreenCaptureRequested(true)

        XCTAssertEqual(fixture.model.teamsManualWindowIdentity, candidate.identity)
        XCTAssertEqual(fixture.model.teamsScreenStatusText, TeamsScreenStatusText.awaitingFrames)
        fixture.model.startOrStop()
        await waitUntil { !fixture.engine.isRecording }
    }

    func testMeetingJoinWindowCanBeSelectedForManualAudioAndScreenRecording() async throws {
        let event = teamsWindow(id: 68, title: "Meeting join | Microsoft Teams meeting")
        let chat = teamsWindow(id: 69, title: "Chat | Microsoft Teams")
        let fixture = makeFixture(
            provider: .normal,
            windows: [event, chat],
            autoMeetingEnabled: true
        )
        await selectTeams(in: fixture)
        XCTAssertEqual(fixture.model.teamsScreenCaptureCandidates.map(\.identity), [event.identity])
        XCTAssertEqual(fixture.model.teamsScreenStatusText, TeamsScreenStatusText.waiting)

        let candidate = try XCTUnwrap(fixture.model.teamsScreenCaptureCandidates.first)
        await fixture.model.selectTeamsScreenCaptureWindow(candidate.identity)
        for _ in 0..<3 {
            await fixture.model.refreshTeamsScreenCaptureNow()
        }
        XCTAssertEqual(fixture.model.teamsAutoMeetingState, .waitingForMeeting)
        XCTAssertEqual(fixture.model.teamsScreenStatusText, TeamsScreenStatusText.ready)

        await startManualRecording(in: fixture)
        await waitUntil { !fixture.model.isCaptureLifecycleWorking }
        await fixture.model.setTeamsScreenCaptureRequested(true)

        XCTAssertEqual(fixture.source.videoTargets.compactMap { $0 }.last, event.identity)
        XCTAssertEqual(fixture.model.teamsScreenStatusText, TeamsScreenStatusText.awaitingFrames)
        XCTAssertTrue(fixture.engine.isSystemCaptureConnected)
        fixture.source.emit(try AudioFrameBlock.stereo(
            source: .system,
            startFrame: 0,
            left: [0.2, 0.2, 0.2, 0.2],
            right: [0.2, 0.2, 0.2, 0.2]
        ))
        await waitUntil { !fixture.engine.systemLevel.isSilent }
        XCTAssertEqual(fixture.source.startCount, 1)
        fixture.model.startOrStop()
        await waitUntil { !fixture.engine.isRecording }
    }

    func testManualSelectionFollowsRecreatedWindowOnNextRefresh() async throws {
        let title = "Shared content | Customer presentation"
        let original = teamsWindow(id: 6, title: title)
        let replacement = teamsWindow(id: 27, title: title)
        let fixture = makeFixture(provider: .normal, windows: [original])
        await selectTeams(in: fixture)
        await setMeetingActive(in: fixture)
        fixture.model.startOrStop()
        await waitUntil { fixture.engine.isRecording }
        await waitUntil { !fixture.model.isCaptureLifecycleWorking }
        await fixture.model.selectTeamsScreenCaptureWindow(original.identity)
        await fixture.model.setTeamsScreenCaptureRequested(true)

        fixture.source.windows = [replacement]
        await fixture.model.refreshTeamsScreenCaptureNow()

        XCTAssertEqual(fixture.source.startCount, 1)
        XCTAssertEqual(
            fixture.source.videoTargets.compactMap { $0 }.last,
            replacement.identity
        )
        XCTAssertEqual(fixture.model.teamsManualWindowIdentity, replacement.identity)
        fixture.model.startOrStop()
        await waitUntil { !fixture.engine.isRecording }
    }

    func testManualSelectionKeepsReplacementIdentityAcrossFilterFailures() async throws {
        let title = "Shared content | Customer presentation"
        let original = teamsWindow(id: 32, title: title)
        let replacement = teamsWindow(id: 33, title: title)
        let fixture = makeFixture(provider: .normal, windows: [original])
        await selectTeams(in: fixture)
        await setMeetingActive(in: fixture)
        fixture.model.startOrStop()
        await waitUntil { fixture.engine.isRecording }
        await waitUntil { !fixture.model.isCaptureLifecycleWorking }
        await fixture.model.selectTeamsScreenCaptureWindow(original.identity)
        await fixture.model.setTeamsScreenCaptureRequested(true)
        fixture.source.videoTargetErrors[2] = StorageTestError.unavailable
        fixture.source.videoTargetErrors[3] = StorageTestError.unavailable

        fixture.source.windows = [replacement]
        await fixture.model.refreshTeamsScreenCaptureNow()

        XCTAssertEqual(fixture.model.teamsManualWindowIdentity, replacement.identity)
        XCTAssertEqual(fixture.model.teamsScreenStatusText, TeamsScreenStatusText.unavailable)

        await fixture.model.refreshTeamsScreenCaptureNow()

        XCTAssertEqual(fixture.source.videoTargets.compactMap { $0 }.last, replacement.identity)
        XCTAssertEqual(fixture.model.teamsManualWindowIdentity, replacement.identity)
        XCTAssertEqual(fixture.model.teamsScreenStatusText, TeamsScreenStatusText.unavailable)
        fixture.model.startOrStop()
        await waitUntil { !fixture.engine.isRecording }
    }

    func testUnresolvedManualSelectionCannotRevertToPriorResolvedIdentity() async throws {
        let original = teamsWindow(id: 34, title: "Shared content | Presentation A")
        let requested = teamsWindow(id: 35, title: "Shared content | Presentation B")
        let fixture = makeFixture(provider: .normal, windows: [original])
        await selectTeams(in: fixture)
        fixture.model.startOrStop()
        await waitUntil { fixture.engine.isRecording }
        await waitUntil { !fixture.model.isCaptureLifecycleWorking }
        await fixture.model.selectTeamsScreenCaptureWindow(original.identity)
        await fixture.model.setTeamsScreenCaptureRequested(true)
        XCTAssertEqual(fixture.model.teamsManualWindowIdentity, original.identity)

        fixture.source.windows = [requested]
        await fixture.model.refreshTeamsScreenCaptureNow()
        XCTAssertTrue(fixture.model.teamsScreenCaptureCandidates.contains {
            $0.identity == requested.identity
        })
        fixture.source.windows = []
        await fixture.model.selectTeamsScreenCaptureWindow(requested.identity)

        XCTAssertEqual(fixture.model.teamsManualWindowIdentity, requested.identity)
        XCTAssertEqual(fixture.model.teamsScreenStatusText, TeamsScreenStatusText.reconnecting)

        fixture.source.windows = [original]
        await fixture.model.refreshTeamsScreenCaptureNow()

        XCTAssertEqual(fixture.model.teamsManualWindowIdentity, requested.identity)
        XCTAssertNil(fixture.source.videoTargets.last ?? nil)
        fixture.model.startOrStop()
        await waitUntil { !fixture.engine.isRecording }
    }

    func testManualSelectionDoesNotRequireTeamsMeetingAPIState() async throws {
        let window = teamsWindow(id: 31, title: "Shared content | Customer presentation")
        let fixture = makeFixture(provider: .normal, windows: [window])
        await selectTeams(in: fixture)
        fixture.model.startOrStop()
        await waitUntil { fixture.engine.isRecording }
        await waitUntil { !fixture.model.isCaptureLifecycleWorking }

        await fixture.model.selectTeamsScreenCaptureWindow(window.identity)
        await fixture.model.setTeamsScreenCaptureRequested(true)

        XCTAssertEqual(fixture.source.videoTargets.compactMap { $0 }.last, window.identity)
        XCTAssertEqual(fixture.model.teamsScreenStatusText, "Waiting for Teams screen frames")
        fixture.model.startOrStop()
        await waitUntil { !fixture.engine.isRecording }
    }

    func testUnavailableSelectedWindowShowsFramesUnavailableInsteadOfMissingWindow() async throws {
        let window = teamsWindow(id: 28, title: "Shared content | Customer presentation")
        let fixture = makeFixture(provider: .normal, windows: [window])
        await selectTeams(in: fixture)
        await setMeetingActive(in: fixture)
        fixture.model.startOrStop()
        await waitUntil { fixture.engine.isRecording }
        await waitUntil { !fixture.model.isCaptureLifecycleWorking }
        await fixture.model.selectTeamsScreenCaptureWindow(window.identity)
        await fixture.model.setTeamsScreenCaptureRequested(true)
        let revision = try XCTUnwrap(fixture.source.lastVideoRevision)

        fixture.source.emit(.screenFrameUnavailable(revision))
        await Task.yield()
        await Task.yield()

        XCTAssertEqual(
            fixture.model.teamsScreenStatusText,
            "Teams window found - frames unavailable"
        )
        XCTAssertTrue(fixture.engine.isSystemCaptureConnected)
        fixture.model.startOrStop()
        await waitUntil { !fixture.engine.isRecording }
    }

    func testRequestedUnavailableScreenCaptureCanBeTurnedOff() async throws {
        let window = teamsWindow(id: 36, title: "Shared content | Customer presentation")
        let fixture = makeFixture(provider: .normal, windows: [window])
        await selectTeams(in: fixture)
        await setMeetingActive(in: fixture)
        fixture.model.startOrStop()
        await waitUntil { fixture.engine.isRecording }
        await waitUntil { !fixture.model.isCaptureLifecycleWorking }
        await fixture.model.selectTeamsScreenCaptureWindow(window.identity)
        await fixture.model.setTeamsScreenCaptureRequested(true)
        XCTAssertTrue(fixture.model.isTeamsScreenCaptureRequested)

        let failingUpdate = fixture.source.videoTargets.count + 1
        fixture.source.videoTargetErrors[failingUpdate] = StorageTestError.unavailable
        await fixture.model.refreshTeamsScreenCaptureNow()

        XCTAssertEqual(
            fixture.model.teamsScreenStatusText,
            TeamsScreenStatusText.unavailable
        )
        XCTAssertFalse(fixture.model.isTeamsScreenCaptureToggleDisabled)

        await fixture.model.setTeamsScreenCaptureRequested(false)

        XCTAssertFalse(fixture.model.isTeamsScreenCaptureRequested)
        XCTAssertNil(fixture.source.videoTargets.last ?? nil)
        XCTAssertEqual(
            fixture.model.teamsScreenStatusText,
            TeamsScreenStatusText.off
        )
        fixture.model.startOrStop()
        await waitUntil { !fixture.engine.isRecording }
    }

    func testTeamsApplicationDisconnectResetsRequestedScreenCaptureWithoutStoppingAudio() async throws {
        let window = teamsWindow(
            id: 40,
            title: "Shared content | Customer presentation"
        )
        let fixture = makeFixture(provider: .normal, windows: [window])
        await selectTeams(in: fixture)
        await setMeetingActive(in: fixture)
        fixture.model.startOrStop()
        await waitUntil { fixture.engine.isRecording }
        await waitUntil { !fixture.model.isCaptureLifecycleWorking }
        await fixture.model.setTeamsScreenCaptureRequested(true)
        XCTAssertTrue(fixture.model.isTeamsScreenCaptureRequested)
        XCTAssertEqual(
            fixture.source.videoTargets.compactMap { $0 }.last,
            window.identity
        )

        fixture.source.emit(
            .applicationDisconnected(teamsApplication.bundleIdentifier)
        )
        await waitUntil {
            !fixture.model.isTeamsScreenCaptureRequested
                && (fixture.source.videoTargets.last ?? window.identity) == nil
        }

        XCTAssertFalse(fixture.model.showsTeamsScreenCaptureControls)
        XCTAssertTrue(fixture.engine.isRecording)
        XCTAssertEqual(fixture.source.stopCount, 0)
        XCTAssertEqual(
            fixture.model.teamsScreenStatusText,
            TeamsScreenStatusText.off
        )

        fixture.model.startOrStop()
        await waitUntil { !fixture.engine.isRecording }
    }

    func testRejectedOnAfterDisconnectCannotCancelPendingEngineOffCleanup() async throws {
        let cleanupScheduler = ControlledScreenDisconnectCleanupScheduler()
        let window = teamsWindow(
            id: 41,
            title: "Shared content | Customer presentation"
        )
        let fixture = makeFixture(
            provider: .normal,
            windows: [window],
            disconnectCleanupScheduler: cleanupScheduler.schedule
        )
        await selectTeams(in: fixture)
        await setMeetingActive(in: fixture)
        fixture.model.startOrStop()
        await waitUntil { fixture.engine.isRecording }
        await waitUntil { !fixture.model.isCaptureLifecycleWorking }
        await fixture.model.setTeamsScreenCaptureRequested(true)
        XCTAssertTrue(fixture.model.isTeamsScreenCaptureRequested)
        XCTAssertEqual(
            fixture.source.videoTargets.compactMap { $0 }.last,
            window.identity
        )

        fixture.source.emit(
            .applicationDisconnected(teamsApplication.bundleIdentifier)
        )
        await waitUntil {
            !fixture.model.isTeamsScreenCaptureRequested
                && cleanupScheduler.pendingCount == 1
        }
        XCTAssertEqual(
            fixture.source.videoTargets.compactMap { $0 }.last,
            window.identity
        )

        await fixture.model.setTeamsScreenCaptureRequested(true)
        XCTAssertFalse(fixture.model.isTeamsScreenCaptureRequested)
        await cleanupScheduler.runNext()

        XCTAssertNil(fixture.source.videoTargets.last ?? nil)
        XCTAssertTrue(fixture.engine.isRecording)
        XCTAssertEqual(fixture.source.stopCount, 0)
        XCTAssertFalse(fixture.model.isTeamsScreenCaptureRequested)

        fixture.model.startOrStop()
        await waitUntil { !fixture.engine.isRecording }
    }

    func testDisconnectCleanupDoesNotReenterCaptureSourceDuringStopFinalization() async throws {
        let cleanupScheduler = ControlledScreenDisconnectCleanupScheduler()
        let window = teamsWindow(
            id: 42,
            title: "Shared content | Customer presentation"
        )
        let fixture = makeFixture(
            provider: .normal,
            windows: [window],
            disconnectCleanupScheduler: cleanupScheduler.schedule
        )
        await selectTeams(in: fixture)
        await setMeetingActive(in: fixture)
        fixture.model.startOrStop()
        await waitUntil { fixture.engine.isRecording }
        await waitUntil { !fixture.model.isCaptureLifecycleWorking }
        await fixture.model.setTeamsScreenCaptureRequested(true)

        fixture.source.emit(
            .applicationDisconnected(teamsApplication.bundleIdentifier)
        )
        await waitUntil {
            !fixture.model.isTeamsScreenCaptureRequested
                && cleanupScheduler.pendingCount == 1
        }
        let videoTargetCount = fixture.source.videoTargets.count
        fixture.source.videoTargetErrors[videoTargetCount + 1] =
            StorageTestError.unavailable
        fixture.source.pauseStop = true

        fixture.model.startOrStop()
        await waitUntil { fixture.source.stopCount == 1 }
        XCTAssertTrue(fixture.model.isFinalizingRecording)
        XCTAssertTrue(fixture.model.isCaptureLifecycleWorking)

        await cleanupScheduler.runNext()

        XCTAssertEqual(fixture.source.videoTargets.count, videoTargetCount)
        if case .failed(let message) =
            fixture.engine.meetingScreenCaptureState {
            XCTFail("Disconnect cleanup re-entered capture source: \(message)")
        }
        XCTAssertTrue(fixture.model.isFinalizingRecording)
        XCTAssertTrue(fixture.model.isCaptureLifecycleWorking)
        XCTAssertTrue(fixture.engine.isRecording)
        XCTAssertEqual(fixture.source.stopCount, 1)

        fixture.source.resumeStop()
        await waitUntil {
            !fixture.engine.isRecording
                && !fixture.model.isCaptureLifecycleWorking
        }
        XCTAssertEqual(fixture.source.stopCount, 1)
    }

    func testStaleOnCannotReenableCaptureAfterNewerOff() async throws {
        let window = teamsWindow(
            id: 37,
            title: "Shared content | Customer presentation"
        )
        let fixture = makeFixture(provider: .normal, windows: [window])
        await selectTeams(in: fixture)
        await setMeetingActive(in: fixture)
        fixture.model.startOrStop()
        await waitUntil { fixture.engine.isRecording }
        await waitUntil { !fixture.model.isCaptureLifecycleWorking }
        fixture.source.pauseNextTeamsRefresh = true

        let staleOn = Task {
            await fixture.model.setTeamsScreenCaptureRequested(true)
        }
        await fixture.source.waitForPausedTeamsRefresh()
        await fixture.model.setTeamsScreenCaptureRequested(false)
        fixture.source.resumeTeamsRefresh()
        await staleOn.value

        XCTAssertFalse(fixture.model.isTeamsScreenCaptureRequested)
        XCTAssertNil(fixture.source.videoTargets.last ?? nil)
        XCTAssertTrue(fixture.source.videoTargets.compactMap { $0 }.isEmpty)
        fixture.model.startOrStop()
        await waitUntil { !fixture.engine.isRecording }
    }

    func testNewerOffCancelsBlockedEngineOnWhileReconnectLifecycleIsBusy() async throws {
        let window = teamsWindow(
            id: 39,
            title: "Shared content | Customer presentation"
        )
        let fixture = makeFixture(provider: .normal, windows: [window])
        await selectTeams(in: fixture)
        await setMeetingActive(in: fixture)
        fixture.model.startOrStop()
        await waitUntil { fixture.engine.isRecording }
        await waitUntil { !fixture.model.isCaptureLifecycleWorking }
        fixture.source.pauseNextVideoTargetUpdate = true

        let staleOn = Task {
            await fixture.model.setTeamsScreenCaptureRequested(true)
        }
        await fixture.source.waitForPausedVideoTargetUpdate()

        fixture.source.emit(
            .applicationDisconnected(teamsApplication.bundleIdentifier)
        )
        await waitUntil { fixture.model.canReconnect }
        fixture.source.pauseReconnect = true
        fixture.model.reconnectSelectedApplication()
        await fixture.source.waitForReconnect()
        XCTAssertTrue(fixture.model.isCaptureLifecycleWorking)

        await fixture.model.setTeamsScreenCaptureRequested(false)
        fixture.source.resumeVideoTargetUpdate()
        await staleOn.value

        XCTAssertFalse(fixture.model.isTeamsScreenCaptureRequested)
        XCTAssertNil(fixture.source.videoTargets.last ?? nil)
        XCTAssertTrue(fixture.engine.isRecording)

        fixture.source.resumeReconnect()
        await waitUntil { !fixture.model.isCaptureLifecycleWorking }
        fixture.model.startOrStop()
        await waitUntil { !fixture.engine.isRecording }
    }

    func testOnRejectsActionTimeUnavailableAndFailedStates() async throws {
        let fixture = makeFixture(
            provider: .normal,
            windows: [teamsWindow(id: 38)]
        )
        await selectTeams(in: fixture)

        await fixture.model.setTeamsScreenCaptureRequested(true)

        XCTAssertFalse(fixture.model.isTeamsScreenCaptureRequested)
        XCTAssertTrue(fixture.source.videoTargets.isEmpty)

        fixture.model.startOrStop()
        await waitUntil { fixture.engine.isRecording }
        await waitUntil { !fixture.model.isCaptureLifecycleWorking }
        fixture.source.emit(.screenCaptureFailed)
        await waitUntil {
            if case .failed = fixture.engine.meetingScreenCaptureState {
                return true
            }
            return false
        }
        let targetCount = fixture.source.videoTargets.count

        await fixture.model.setTeamsScreenCaptureRequested(true)

        XCTAssertFalse(fixture.model.isTeamsScreenCaptureRequested)
        XCTAssertEqual(fixture.source.videoTargets.count, targetCount)
        fixture.model.startOrStop()
        await waitUntil { !fixture.engine.isRecording }
    }

    func testLostSelectedWindowShowsReconnectingInsteadOfMissingWindow() async throws {
        let window = teamsWindow(id: 29, title: "Shared content | Customer presentation")
        let fixture = makeFixture(provider: .normal, windows: [window])
        await selectTeams(in: fixture)
        await setMeetingActive(in: fixture)
        fixture.model.startOrStop()
        await waitUntil { fixture.engine.isRecording }
        await waitUntil { !fixture.model.isCaptureLifecycleWorking }
        await fixture.model.selectTeamsScreenCaptureWindow(window.identity)
        await fixture.model.setTeamsScreenCaptureRequested(true)
        let revision = try XCTUnwrap(fixture.source.lastVideoRevision)

        fixture.source.emit(.screenTargetLost(revision))
        await Task.yield()
        await Task.yield()

        XCTAssertEqual(
            fixture.model.teamsScreenStatusText,
            "Teams screen changed - reconnecting"
        )
        XCTAssertTrue(fixture.engine.isSystemCaptureConnected)
        fixture.model.startOrStop()
        await waitUntil { !fixture.engine.isRecording }
    }

    func testLostManualWindowKeepsReconnectingStatusAcrossRefresh() async throws {
        let window = teamsWindow(id: 30, title: "Shared content | Customer presentation")
        let fixture = makeFixture(provider: .normal, windows: [window])
        await selectTeams(in: fixture)
        await setMeetingActive(in: fixture)
        fixture.model.startOrStop()
        await waitUntil { fixture.engine.isRecording }
        await waitUntil { !fixture.model.isCaptureLifecycleWorking }
        await fixture.model.selectTeamsScreenCaptureWindow(window.identity)
        await fixture.model.setTeamsScreenCaptureRequested(true)
        let revision = try XCTUnwrap(fixture.source.lastVideoRevision)

        fixture.source.emit(.screenTargetLost(revision))
        await Task.yield()
        await Task.yield()
        fixture.source.windows = []
        await fixture.model.refreshTeamsScreenCaptureNow()

        XCTAssertEqual(
            fixture.model.teamsScreenStatusText,
            "Teams screen changed - reconnecting"
        )
        XCTAssertTrue(fixture.engine.isSystemCaptureConnected)
        fixture.model.startOrStop()
        await waitUntil { !fixture.engine.isRecording }
    }

    func testReplacementWindowUpdatesWithoutWriterRestart() async throws {
        let fixture = makeFixture(provider: .normal, windows: [teamsWindow(id: 6)])
        await selectTeams(in: fixture)
        await setMeetingActive(in: fixture)
        fixture.model.startOrStop()
        await waitUntil { fixture.engine.isRecording }
        await waitUntil { !fixture.model.isCaptureLifecycleWorking }
        await fixture.model.setTeamsScreenCaptureRequested(true)
        fixture.source.windows = [teamsWindow(id: 7)]
        await fixture.model.refreshTeamsScreenCaptureNow()

        XCTAssertEqual(fixture.source.startCount, 1)
        XCTAssertEqual(fixture.source.videoTargets.last ?? nil, teamsWindow(id: 7).identity)
        fixture.model.startOrStop()
        await waitUntil { !fixture.engine.isRecording }
    }

    func testScreenRequestUsesLocallyResolvedTeamsWindow() async throws {
        let fixture = makeFixture(provider: .normal, windows: [teamsWindow(id: 10)])
        await selectTeams(in: fixture)
        fixture.model.startOrStop()
        await waitUntil { fixture.engine.isRecording }
        await waitUntil { !fixture.model.isCaptureLifecycleWorking }

        await fixture.model.setTeamsScreenCaptureRequested(true)

        XCTAssertTrue(fixture.model.isTeamsScreenCaptureRequested)
        XCTAssertEqual(
            fixture.model.teamsScreenStatusText,
            TeamsScreenStatusText.awaitingFrames
        )
        XCTAssertFalse(fixture.source.videoTargets.isEmpty)
        XCTAssertEqual(
            fixture.source.videoTargets.compactMap { $0 }.last,
            teamsWindow(id: 10).identity
        )
        fixture.model.startOrStop()
        await waitUntil { !fixture.engine.isRecording }
    }

    func testSourceChangeBeforeRecordingClearsManualOverride() async throws {
        let fixture = makeFixture(provider: .normal, windows: [teamsWindow(id: 8)])
        await selectTeams(in: fixture)
        let candidate = try XCTUnwrap(fixture.model.teamsScreenCaptureCandidates.first)
        await fixture.model.selectTeamsScreenCaptureWindow(candidate.identity)
        fixture.model.selectCaptureMode(.allSystemAudio)

        XCTAssertNil(fixture.model.teamsManualWindowIdentity)
        XCTAssertFalse(fixture.model.showsTeamsScreenCaptureControls)
    }

    func testLowStorageDisablesToggleButKeepsAudioStartEnabled() async throws {
        let fixture = makeFixture(provider: StorageCapacityTestProvider(results: [.success(512 * mebibyte)]))
        await selectTeams(in: fixture)
        fixture.model.startOrStop()
        await waitUntil { fixture.engine.isRecording }

        XCTAssertTrue(fixture.model.isTeamsScreenCaptureToggleDisabled)
        XCTAssertTrue(fixture.engine.isRecording)
        fixture.model.startOrStop()
        await waitUntil { !fixture.engine.isRecording }
    }

    func testWrongProcessManualIdentityIsRejectedAndSourceChangeCannotRestoreCandidates() async throws {
        let ticker = TeamsScreenTestTicker()
        let fixture = makeFixture(provider: .normal, teamsTicker: ticker, windows: [teamsWindow(id: 9)])
        await selectTeams(in: fixture)
        await waitUntil { fixture.model.teamsScreenCaptureCandidates.count == 1 }
        let wrongProcess = TeamsWindowIdentity(processID: 99, windowID: 9)
        await fixture.model.selectTeamsScreenCaptureWindow(wrongProcess)
        XCTAssertNil(fixture.model.teamsManualWindowIdentity)

        fixture.model.selectCaptureMode(.allSystemAudio)
        await ticker.fire()
        await Task.yield()
        XCTAssertFalse(fixture.model.showsTeamsScreenCaptureControls)
        XCTAssertTrue(fixture.model.teamsScreenCaptureCandidates.isEmpty)
    }

    func testTeamsProcessChangeUsesFreshLocalWindowBeforeCapture() async throws {
        let fixture = makeFixture(provider: .normal, windows: [teamsWindow(id: 11)])
        await selectTeams(in: fixture)
        await setMeetingActive(in: fixture)
        XCTAssertEqual(fixture.model.teamsScreenStatusText, TeamsScreenStatusText.ready)

        let restartedTeams = CaptureApplication(
            processID: 84,
            bundleIdentifier: teamsApplication.bundleIdentifier,
            name: teamsApplication.name
        )
        fixture.source.applications = [restartedTeams]
        fixture.source.windows = [teamsWindow(id: 12, processID: restartedTeams.processID)]
        fixture.model.availableCaptureApplications = [restartedTeams]
        fixture.model.selectCaptureApplication(bundleIdentifier: restartedTeams.bundleIdentifier)
        await waitUntil {
            fixture.model.resolvedCaptureSelection == .application(restartedTeams) &&
                !fixture.model.isCaptureLifecycleWorking
        }

        XCTAssertEqual(fixture.model.teamsScreenStatusText, TeamsScreenStatusText.ready)
        fixture.model.startOrStop()
        await waitUntil { fixture.engine.isRecording }
        await waitUntil { !fixture.model.isCaptureLifecycleWorking }
        await fixture.model.setTeamsScreenCaptureRequested(true)

        XCTAssertEqual(
            fixture.model.teamsScreenStatusText,
            TeamsScreenStatusText.awaitingFrames
        )

        XCTAssertEqual(
            fixture.source.videoTargets.compactMap { $0 }.last?.processID,
            restartedTeams.processID
        )
        fixture.model.startOrStop()
        await waitUntil { !fixture.engine.isRecording }
    }

    func testAutomaticSelectionScopesWindowsToSelectedTeamsProcess() async throws {
        let selectedWindow = teamsWindow(id: 13)
        let otherProcessWindow = TeamsWindowSnapshot(
            identity: .init(processID: 84, windowID: 14),
            title: "Old Teams process",
            frame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            isOnScreen: true,
            layer: 0
        )
        let fixture = makeFixture(
            provider: .normal,
            windows: [otherProcessWindow, selectedWindow]
        )
        await selectTeams(in: fixture)
        let refreshBaseline = fixture.source.teamsRefreshCount
        await fixture.model.refreshTeamsScreenCaptureNow()
        await waitUntil {
            fixture.source.teamsRefreshCount > refreshBaseline &&
                fixture.model.teamsScreenStatusText == TeamsScreenStatusText.ready
        }

        fixture.model.startOrStop()
        await waitUntil { fixture.engine.isRecording }
        await waitUntil { !fixture.model.isCaptureLifecycleWorking }
        await fixture.model.setTeamsScreenCaptureRequested(true)

        XCTAssertEqual(
            fixture.model.teamsScreenCaptureCandidates.map(\.identity),
            [selectedWindow.identity]
        )
        XCTAssertEqual(
            fixture.source.videoTargets.compactMap { $0 }.last,
            selectedWindow.identity
        )
        fixture.model.startOrStop()
        await waitUntil { !fixture.engine.isRecording }
    }

    func testPreflightQueriesPendingRecordingRootBeforeStarting() async throws {
        let provider = StorageCapacityTestProvider(results: [.success(6 * gibibyte)])
        let fixture = makeFixture(provider: provider)
        let selectedFolder = temporaryFolder().appendingPathComponent("External", isDirectory: true)
        fixture.model.setOutputFolder(selectedFolder)

        await startManualRecording(in: fixture)
        await waitUntil { fixture.engine.isRecording }

        XCTAssertEqual(provider.queriedURLs, [fixture.pendingRoot, fixture.pendingRoot])
        fixture.model.startOrStop()
        await waitUntil { !fixture.engine.isRecording }
    }

    func testPreflightBelowOneGiBStartsAudioButDisablesScreenCapture() async throws {
        let provider = StorageCapacityTestProvider(results: [.success(512 * mebibyte)])
        let fixture = makeFixture(provider: provider)

        await startManualRecording(in: fixture)
        await waitUntil { fixture.engine.isRecording }

        XCTAssertFalse(fixture.model.isScreenCaptureAllowedByStorage)
        XCTAssertEqual(
            fixture.model.screenCaptureStorageRestrictionReason,
            "Screen capture disabled: less than 1 GB available. Audio recording can continue."
        )
        XCTAssertEqual(fixture.engine.meetingScreenCaptureState, .off)

        fixture.model.startOrStop()
        await waitUntil { !fixture.engine.isRecording }
    }

    func testPreflightBelowAudioSafetyThresholdRefusesNewRecording() async throws {
        let provider = StorageCapacityTestProvider(results: [.success((256 * mebibyte) - 1)])
        let fixture = makeFixture(provider: provider)

        fixture.model.startOrStop()
        await waitUntil {
            fixture.model.statusMessage == "Recording cannot start: less than 256 MB available."
        }

        XCTAssertFalse(fixture.engine.isRecording)
        XCTAssertEqual(fixture.source.startCount, 0)
        XCTAssertEqual(
            fixture.model.statusMessage,
            "Recording cannot start: less than 256 MB available."
        )
    }

    func testManualPreflightReadyStartsExistingPipeline() async throws {
        let fixture = makeFixture(provider: .normal, emitSignalOnStart: true)
        try await fixture.engine.startMonitoring(
            selection: .allSystemAudio,
            microphoneUID: "test-microphone"
        )
        await waitUntil {
            !fixture.engine.systemLevel.isSilent && !fixture.engine.micLevel.isSilent
        }

        await startManualRecording(in: fixture)
        await waitUntil { fixture.engine.isRecording }

        XCTAssertEqual(fixture.source.startCount, 1)
        fixture.model.startOrStop()
        await waitUntil { !fixture.engine.isRecording }
    }

    func testManualPreflightWarningRequiresMatchingStartAnyway() async throws {
        let fixture = makeFixture(
            provider: .normal,
            automaticallyConfirmPreflightWarnings: false
        )

        fixture.model.startOrStop()
        await waitUntil {
            if case .warning = fixture.model.recordingPreflightState { return true }
            return false
        }
        XCTAssertEqual(fixture.source.startCount, 0)

        guard case let .warning(request, _) = fixture.model.recordingPreflightState else {
            return XCTFail("Expected warning")
        }
        fixture.model.confirmRecordingPreflight(requestID: request.id)
        await waitUntil { fixture.engine.isRecording }
        XCTAssertEqual(fixture.source.startCount, 1)

        fixture.model.startOrStop()
        await waitUntil { !fixture.engine.isRecording }
    }

    func testManualPreflightCancelStartsNothing() async throws {
        let fixture = makeFixture(
            provider: .normal,
            automaticallyConfirmPreflightWarnings: false
        )

        fixture.model.startOrStop()
        await waitUntil {
            if case .warning = fixture.model.recordingPreflightState { return true }
            return false
        }
        guard let requestID = fixture.model.recordingPreflightState.requestID else {
            return XCTFail("Expected a preflight request")
        }

        fixture.model.cancelRecordingPreflight(requestID: requestID)
        await waitUntil { fixture.model.recordingPreflightState == .idle }
        XCTAssertFalse(fixture.engine.isRecording)
        XCTAssertEqual(fixture.source.startCount, 0)
    }

    func testManualPreflightStaleWarningCannotStartAfterConfigurationChange() async throws {
        let fixture = makeFixture(
            provider: .normal,
            automaticallyConfirmPreflightWarnings: false
        )

        fixture.model.startOrStop()
        await waitUntil {
            if case .warning = fixture.model.recordingPreflightState { return true }
            return false
        }
        guard case let .warning(request, _) = fixture.model.recordingPreflightState else {
            return XCTFail("Expected warning")
        }

        fixture.model.setOutputFolder(temporaryFolder())
        XCTAssertEqual(fixture.model.recordingPreflightState, .idle)
        fixture.model.confirmRecordingPreflight(requestID: request.id)
        await Task.yield()

        XCTAssertFalse(fixture.engine.isRecording)
        XCTAssertEqual(fixture.source.startCount, 0)
    }

    func testManualPreflightStaleWarningCannotStartAfterReconnect() async throws {
        let fixture = makeFixture(
            provider: .normal,
            automaticallyConfirmPreflightWarnings: false
        )
        fixture.model.captureSelection = .init(
            mode: .selectedApplication,
            selectedBundleIdentifier: teamsApplication.bundleIdentifier
        )
        fixture.model.availableCaptureApplications = [teamsApplication]
        fixture.model.resolvedCaptureSelection = .application(teamsApplication)
        fixture.model.refreshCaptureApplications()
        await waitUntil {
            fixture.engine.isMonitoring && !fixture.model.isCaptureLifecycleWorking
        }

        fixture.source.emit(
            .applicationDisconnected(teamsApplication.bundleIdentifier)
        )
        await waitUntil { fixture.model.canReconnect }
        // Keep the preflight snapshot warning-only while reconnect owns the
        // already-disconnected capture lifecycle.
        fixture.model.resolvedCaptureSelection = .application(teamsApplication)

        fixture.model.startOrStop()
        await waitUntil {
            if case .warning = fixture.model.recordingPreflightState { return true }
            return false
        }
        guard case let .warning(request, _) = fixture.model.recordingPreflightState else {
            return XCTFail("Expected warning")
        }
        let startCountBeforeReconnect = fixture.source.startCount

        fixture.source.pauseReconnect = true
        fixture.model.reconnectSelectedApplication()
        await fixture.source.waitForReconnect()

        XCTAssertEqual(fixture.model.recordingPreflightState, .idle)
        fixture.model.confirmRecordingPreflight(requestID: request.id)
        await Task.yield()
        XCTAssertFalse(fixture.engine.isRecording)
        XCTAssertTrue(fixture.model.activeRecordingReadinessWarnings.isEmpty)
        XCTAssertEqual(fixture.source.startCount, startCountBeforeReconnect)

        fixture.source.resumeReconnect()
        await waitUntil {
            !fixture.model.isCaptureLifecycleWorking &&
                fixture.model.captureConnectionState == .connected
        }

        fixture.model.confirmRecordingPreflight(requestID: request.id)
        await Task.yield()

        XCTAssertFalse(fixture.engine.isRecording)
        XCTAssertEqual(fixture.source.startCount, startCountBeforeReconnect)
    }

    func testMutedMicrophoneClearsOnlyItsStartupWarning() async throws {
        let ticker = RecordingHealthTestTicker()
        let fixture = makeFixture(provider: .normal, healthTicker: ticker)
        fixture.model.startOrStop()
        await waitUntil { fixture.engine.isRecording }
        await ticker.waitUntilWaiting(for: 1)
        fixture.model.setRecorderMicMuted(true)
        await ticker.fire()
        await ticker.waitUntilWaiting(for: 2)
        XCTAssertFalse(fixture.model.activeRecordingReadinessWarnings.contains {
            [.microphoneSignalUnavailable, .microphoneSilent].contains($0.code)
        })
        XCTAssertTrue(fixture.model.activeRecordingReadinessWarnings.contains { $0.code == .systemAudioSignalUnavailable })
        fixture.model.startOrStop()
        await waitUntil { !fixture.engine.isRecording }
    }

    func testStartupSignalWarningsClearWhenLiveSignalsRecover() async throws {
        let ticker = RecordingHealthTestTicker()
        let fixture = makeFixture(provider: .normal, healthTicker: ticker)
        fixture.model.startOrStop()
        await waitUntil { fixture.engine.isRecording }
        await ticker.waitUntilWaiting(for: 1)
        XCTAssertTrue(fixture.model.activeRecordingReadinessWarnings.contains { $0.code == .systemAudioSignalUnavailable })
        for source in [AudioSourceKind.system, .microphone] {
            fixture.source.emit(try AudioFrameBlock.stereo(source: source, startFrame: 0,
                left: [0.2, 0.2, 0.2, 0.2], right: [0.2, 0.2, 0.2, 0.2]))
        }
        await waitUntil { !fixture.engine.systemLevel.isSilent && !fixture.engine.micLevel.isSilent }
        await ticker.fire()
        await ticker.waitUntilWaiting(for: 2)
        XCTAssertFalse(fixture.model.activeRecordingReadinessWarnings.contains {
            [.microphoneSignalUnavailable, .microphoneSilent, .systemAudioSignalUnavailable, .systemAudioSilent].contains($0.code)
        })
        fixture.model.startOrStop()
        await waitUntil { !fixture.engine.isRecording }
    }

    func testManualPreflightWarningsClearAfterStopCompletes() async throws {
        let fixture = makeFixture(
            provider: .normal,
            automaticallyConfirmPreflightWarnings: false
        )

        fixture.model.startOrStop()
        await waitUntil {
            if case .warning = fixture.model.recordingPreflightState { return true }
            return false
        }
        guard case let .warning(request, _) = fixture.model.recordingPreflightState else {
            return XCTFail("Expected warning")
        }
        fixture.model.confirmRecordingPreflight(requestID: request.id)
        await waitUntil { fixture.engine.isRecording }
        XCTAssertFalse(fixture.model.activeRecordingReadinessWarnings.isEmpty)

        fixture.source.pauseStop = true
        fixture.model.startOrStop()
        await waitUntil { fixture.source.stopCount == 1 }

        XCTAssertTrue(fixture.engine.isRecording)
        XCTAssertFalse(fixture.model.activeRecordingReadinessWarnings.isEmpty)

        fixture.source.resumeStop()
        await waitUntil {
            !fixture.engine.isRecording && !fixture.model.isCaptureLifecycleWorking
        }
        XCTAssertTrue(fixture.model.activeRecordingReadinessWarnings.isEmpty)
    }

    func testSilenceReminderOptInUsesNormalStopOnlyAfterVisibleGrace() async throws {
        let clock = SilenceTestClock()
        let ticker = RecordingHealthTestTicker()
        let fixture = makeFixture(provider: .normal, healthTicker: ticker, silenceClock: { clock.now() })
        let model = fixture.model
        XCTAssertFalse(model.silenceReminderEnabled)
        XCTAssertFalse(model.silenceAutoStopEnabled)
        XCTAssertEqual(model.silenceReminderMinutes, 5)
        model.silenceReminderEnabled = true
        model.silenceAutoStopEnabled = true
        XCTAssertTrue(fixture.defaults.bool(forKey: "silenceReminderEnabled"))
        XCTAssertTrue(fixture.defaults.bool(forKey: "silenceAutoStopEnabled"))
        model.startOrStop()
        await waitUntil { fixture.engine.isRecording && !model.isCaptureLifecycleWorking }
        await ticker.waitUntilWaiting(for: 1)
        func feed(_ t: Int) throws {
            clock.set(t)
            for source in [AudioSourceKind.system, .microphone] {
                fixture.source.emit(try .stereo(source: source, startFrame: Int64(t * 4),
                                                left: [0, 0, 0, 0], right: [0, 0, 0, 0]))
            }
        }
        for t in 0...300 { try feed(t) }
        await ticker.fire()
        await ticker.waitUntilWaiting(for: 2)
        let first = try XCTUnwrap(model.silenceReminder)
        XCTAssertEqual(first.secondsLeft, 60)

        // No panel acknowledged visibility. The recording must continue.
        for t in 301...365 { try feed(t) }
        await ticker.fire()
        await ticker.waitUntilWaiting(for: 3)
        XCTAssertTrue(fixture.engine.isRecording)
        XCTAssertEqual(model.silenceReminder?.secondsLeft, 60)

        model.isSilenceReminderVisible = { _ in true }
        for t in 366...425 {
            try feed(t)
            await ticker.fire()
            await ticker.waitUntilWaiting(for: t - 362)
        }
        XCTAssertEqual(model.silenceReminder?.secondsLeft, 1)
        try feed(426)
        await ticker.fire()
        await waitUntil { !fixture.engine.isRecording && !model.isCaptureLifecycleWorking }
        XCTAssertNil(model.silenceReminder)
        XCTAssertEqual(fixture.source.stopCount, 1)
    }

    func testStoppingRecordingClearsLiveWarningsBeforeLateHealthTickCanWrite() async throws {
        let healthTicker = RecordingHealthTestTicker()
        let fixture = makeFixture(
            provider: .normal,
            healthTicker: healthTicker
        )

        fixture.model.startOrStop()
        await waitUntil { fixture.engine.isRecording }
        await healthTicker.waitUntilWaiting(for: 1)

        for frame in [Int64(0), 4, 8] {
            fixture.source.emit(
                try AudioFrameBlock.stereo(
                    source: .microphone,
                    startFrame: frame,
                    left: [1, 1, 1, 1],
                    right: [1, 1, 1, 1]
                )
            )
        }
        await waitUntil { fixture.engine.clippingEventCount == 3 }

        await healthTicker.fire()
        await waitUntil { !fixture.model.liveRecordingWarnings.isEmpty }
        await healthTicker.waitUntilWaiting(for: 2)

        fixture.source.pauseStop = true
        fixture.model.startOrStop()
        await waitUntil { fixture.source.stopCount == 1 }

        XCTAssertTrue(fixture.engine.isRecording)
        XCTAssertTrue(fixture.model.liveRecordingWarnings.isEmpty)

        await healthTicker.fire()
        await Task.yield()
        let requestedTicks = await healthTicker.requestedTickCount()
        XCTAssertEqual(requestedTicks, 2)
        XCTAssertTrue(fixture.model.liveRecordingWarnings.isEmpty)

        fixture.source.resumeStop()
        await waitUntil {
            !fixture.engine.isRecording && !fixture.model.isCaptureLifecycleWorking
        }
    }

    func testManualPreflightDestinationUnavailableCanStartAnyway() async throws {
        let fixture = makeFixture(
            provider: .normal,
            destinationState: .unavailable,
            automaticallyConfirmPreflightWarnings: false
        )

        fixture.model.startOrStop()
        await waitUntil {
            if case .warning = fixture.model.recordingPreflightState { return true }
            return false
        }
        guard case let .warning(request, issues) = fixture.model.recordingPreflightState else {
            return XCTFail("Expected warning")
        }
        XCTAssertTrue(issues.contains { $0.code == .destinationUnavailable })
        XCTAssertEqual(fixture.source.startCount, 0)

        fixture.model.confirmRecordingPreflight(requestID: request.id)
        await waitUntil { fixture.engine.isRecording }
        XCTAssertEqual(fixture.source.startCount, 1)

        fixture.model.startOrStop()
        await waitUntil { !fixture.engine.isRecording }
    }

    func testManualPreflightCriticalStorageBlocksAndCreatesNothing() async throws {
        let provider = StorageCapacityTestProvider(
            results: [.success((256 * mebibyte) - 1)]
        )
        let fixture = makeFixture(provider: provider)

        fixture.model.startOrStop()
        await waitUntil {
            if case .blocked = fixture.model.recordingPreflightState { return true }
            return false
        }

        guard case let .blocked(_, issues) = fixture.model.recordingPreflightState else {
            return XCTFail("Expected blocked preflight")
        }
        XCTAssertEqual(issues.map(\.code), [.localStorageCritical])
        XCTAssertEqual(
            fixture.model.statusMessage,
            "Recording cannot start: less than 256 MB available."
        )
        XCTAssertFalse(fixture.engine.isRecording)
        XCTAssertEqual(fixture.source.startCount, 0)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.pendingRoot.path), [])
        XCTAssertTrue(fixture.model.recoveryCenterSnapshot.items.isEmpty)
    }

    func testManualPreflightCapacityUnavailableBlocksButSignalUnavailableWarns() async throws {
        let unavailableFixture = makeFixture(
            provider: StorageCapacityTestProvider(
                results: [.failure(StorageTestError.unavailable)]
            )
        )
        unavailableFixture.model.startOrStop()
        await waitUntil {
            if case .blocked = unavailableFixture.model.recordingPreflightState { return true }
            return false
        }
        guard case let .blocked(_, blockedIssues) = unavailableFixture.model.recordingPreflightState else {
            return XCTFail("Expected blocked preflight")
        }
        XCTAssertEqual(blockedIssues.map(\.code), [.storageUnavailable])
        XCTAssertEqual(unavailableFixture.source.startCount, 0)

        let signalFixture = makeFixture(
            provider: .normal,
            automaticallyConfirmPreflightWarnings: false
        )
        signalFixture.model.startOrStop()
        await waitUntil {
            if case .warning = signalFixture.model.recordingPreflightState { return true }
            return false
        }
        guard case let .warning(_, warningIssues) = signalFixture.model.recordingPreflightState else {
            return XCTFail("Expected warning preflight")
        }
        XCTAssertTrue(warningIssues.contains { $0.code == .microphoneSignalUnavailable })
        XCTAssertTrue(warningIssues.contains { $0.code == .systemAudioSignalUnavailable })
        XCTAssertEqual(signalFixture.source.startCount, 0)
    }

    func testManualPreflightLifecycleBusyBlocks() async throws {
        let fixture = makeFixture(
            provider: .normal,
            automaticallyConfirmPreflightWarnings: false
        )
        fixture.source.pauseNextStart = true

        fixture.model.startOrStop()
        await waitUntil {
            if case .warning = fixture.model.recordingPreflightState { return true }
            return false
        }
        guard case let .warning(request, _) = fixture.model.recordingPreflightState else {
            return XCTFail("Expected warning")
        }
        fixture.model.confirmRecordingPreflight(requestID: request.id)
        await fixture.source.waitForPausedStart()
        XCTAssertTrue(fixture.model.isCaptureLifecycleWorking)

        fixture.model.startOrStop()
        await waitUntil {
            if case .blocked = fixture.model.recordingPreflightState { return true }
            return false
        }
        guard case let .blocked(_, issues) = fixture.model.recordingPreflightState else {
            return XCTFail("Expected blocked preflight")
        }
        XCTAssertEqual(issues.map(\.code), [.lifecycleBusy])
        XCTAssertEqual(fixture.source.startCount, 1)

        fixture.source.resumeStart()
        await waitUntil { fixture.engine.isRecording }
        fixture.model.startOrStop()
        await waitUntil { !fixture.engine.isRecording }
    }

    func testTestRecordingAlsoPreflightsAndRefusesBelowAudioSafetyThreshold() async throws {
        let provider = StorageCapacityTestProvider(results: [.success((256 * mebibyte) - 1)])
        let fixture = makeFixture(provider: provider)

        fixture.model.runTestRecording()
        await waitUntil {
            fixture.model.statusMessage == "Recording cannot start: less than 256 MB available."
        }

        XCTAssertFalse(fixture.model.isRunningTestRecording)
        XCTAssertEqual(fixture.source.startCount, 0)
    }

    func testProviderErrorBlocksNewRecordingWithoutStartingSource() async throws {
        let provider = StorageCapacityTestProvider(results: [.failure(StorageTestError.unavailable)])
        let fixture = makeFixture(provider: provider)

        fixture.model.startOrStop()
        await waitUntil {
            if case .blocked = fixture.model.recordingPreflightState { return true }
            return false
        }

        XCTAssertFalse(fixture.engine.isRecording)
        XCTAssertEqual(fixture.source.startCount, 0)
    }

    func testRuntimeAudioOnlyDisablesScreenButKeepsAudioRecording() async throws {
        let ticker = StorageTestTicker()
        let provider = StorageCapacityTestProvider(results: [
            .success(6 * gibibyte),
            .success(512 * mebibyte)
        ])
        let fixture = makeFixture(provider: provider, ticker: ticker)

        await startManualRecording(in: fixture)
        await waitUntil { fixture.engine.isRecording }
        await ticker.fire()
        await waitUntil { !fixture.model.isScreenCaptureAllowedByStorage }

        XCTAssertTrue(fixture.engine.isRecording)
        XCTAssertEqual(fixture.engine.meetingScreenCaptureState, .off)

        fixture.model.startOrStop()
        await waitUntil { !fixture.engine.isRecording }
    }

    func testRuntimeBelowAudioSafetyThresholdUsesNormalStopLifecycle() async throws {
        let ticker = StorageTestTicker()
        let provider = StorageCapacityTestProvider(results: [
            .success(6 * gibibyte),
            .success(6 * gibibyte),
            .success((256 * mebibyte) - 1)
        ])
        let fixture = makeFixture(provider: provider, ticker: ticker)

        await startManualRecording(in: fixture)
        await waitUntil { fixture.engine.isRecording }
        await ticker.fire()
        await waitUntil { !fixture.engine.isRecording }

        XCTAssertEqual(fixture.source.stopCount, 1)
        XCTAssertEqual(fixture.model.statusMessage, "Saved locally")
    }

    func testRuntimeProviderErrorWarnsAndKeepsRecording() async throws {
        let ticker = StorageTestTicker()
        let provider = StorageCapacityTestProvider(results: [
            .success(6 * gibibyte),
            .failure(StorageTestError.unavailable)
        ])
        let fixture = makeFixture(provider: provider, ticker: ticker)

        await startManualRecording(in: fixture)
        await waitUntil { fixture.engine.isRecording }
        await ticker.fire()
        await waitUntil {
            fixture.model.storageWarningMessage == "Storage check unavailable: unavailable. Recording can continue."
        }

        XCTAssertTrue(fixture.engine.isRecording)

        fixture.model.startOrStop()
        await waitUntil { !fixture.engine.isRecording }
    }

    func testChangingOutputFolderInvalidatesStalePreflightAndRechecksPendingVolume() async throws {
        let provider = StorageCapacityTestProvider(results: [
            .blocked(.success(6 * gibibyte)),
            .success(6 * gibibyte),
            .success(6 * gibibyte)
        ])
        let fixture = makeFixture(provider: provider)
        let originalFolder = temporaryFolder().appendingPathComponent("Original", isDirectory: true)
        let replacementFolder = temporaryFolder().appendingPathComponent("Replacement", isDirectory: true)
        fixture.model.setOutputFolder(originalFolder)
        fixture.model.startOrStop()
        await provider.waitForBlockedRequest()
        // Changing workspace intentionally invalidates the old preflight. Its
        // late capacity result must not start a recording with stale intent.
        fixture.model.setOutputFolder(replacementFolder)
        provider.resumeBlockedRequest()
        await Task.yield()
        XCTAssertFalse(fixture.engine.isRecording)
        XCTAssertEqual(fixture.source.startCount, 0)
        XCTAssertEqual(fixture.model.recordingPreflightState, .idle)
        await startManualRecording(in: fixture)
        XCTAssertTrue(fixture.engine.isRecording)
        XCTAssertEqual(fixture.source.startCount, 1)
        XCTAssertEqual(provider.queriedURLs, Array(repeating: fixture.pendingRoot, count: 3))
        XCTAssertEqual(fixture.model.outputFolder, replacementFolder)
        fixture.model.startOrStop()
        await waitUntil { !fixture.engine.isRecording }
    }

    func testLateOldStorageResultCannotStopNewRecordingOrReplaceItsStatus() async throws {
        let ticker = StorageTestTicker()
        let provider = StorageCapacityTestProvider(results: [
            .success(6 * gibibyte), // Preflight.
            .success(6 * gibibyte), // Admission; blocked result belongs to the runtime monitor.
            .blocked(.success((256 * mebibyte) - 1)),
            .success(6 * gibibyte)
        ])
        let fixture = makeFixture(provider: provider, ticker: ticker)

        fixture.model.startOrStop()
        await waitUntil { fixture.engine.isRecording }
        await ticker.fire()
        await provider.waitForBlockedRequest()

        fixture.model.startOrStop()
        await waitUntil { !fixture.engine.isRecording }
        await waitUntil { !fixture.model.isCaptureLifecycleWorking }
        fixture.model.startOrStop()
        await waitUntil { fixture.engine.isRecording }
        await waitUntil { fixture.model.statusMessage == "Recording" }
        XCTAssertEqual(fixture.model.statusMessage, "Recording")

        provider.resumeBlockedRequest()
        await Task.yield()
        await Task.yield()

        XCTAssertTrue(fixture.engine.isRecording)
        XCTAssertEqual(fixture.model.statusMessage, "Recording")

        fixture.model.startOrStop()
        await waitUntil { !fixture.engine.isRecording }
    }

    func testNewRecordingResetsStorageScreenAllowanceAfterPriorAudioOnlyRecording() async throws {
        let provider = StorageCapacityTestProvider(results: [
            .success(512 * mebibyte), // Preflight.
            .success(512 * mebibyte), // Admission for the same audio-only session.
            .success(6 * gibibyte)
        ])
        let fixture = makeFixture(provider: provider)

        fixture.model.startOrStop()
        await waitUntil { fixture.engine.isRecording }
        XCTAssertFalse(fixture.model.isScreenCaptureAllowedByStorage)
        fixture.model.startOrStop()
        await waitUntil { !fixture.engine.isRecording }

        fixture.model.startOrStop()
        await waitUntil { fixture.engine.isRecording }

        XCTAssertTrue(fixture.model.isScreenCaptureAllowedByStorage)
        XCTAssertNil(fixture.model.screenCaptureStorageRestrictionReason)

        fixture.model.startOrStop()
        await waitUntil { !fixture.engine.isRecording }
    }

    func testRefreshDevicesDuringRecordingUpdatesDevicesWithoutChangingActiveMicrophone() async throws {
        let initialMicrophone = AudioDevice(
            id: 1,
            uid: "test-microphone",
            name: "Test Microphone",
            manufacturer: "Tests",
            channelCount: 1
        )
        let refreshedMicrophone = AudioDevice(
            id: 2,
            uid: "refreshed-microphone",
            name: "Refreshed Microphone",
            manufacturer: "Tests",
            channelCount: 2
        )
        var inputDevices = [initialMicrophone]
        let fixture = makeFixture(
            provider: .normal,
            inputDevices: { inputDevices }
        )

        fixture.model.startOrStop()
        await waitUntil { fixture.engine.isRecording }
        let activeMicrophoneUID = fixture.engine.continuitySnapshot.microphoneUID

        inputDevices = [refreshedMicrophone]
        fixture.model.refreshDevices()

        XCTAssertEqual(fixture.model.devices, [refreshedMicrophone])
        XCTAssertEqual(
            fixture.engine.continuitySnapshot.microphoneUID,
            activeMicrophoneUID
        )
        XCTAssertTrue(fixture.engine.isRecording)

        fixture.model.startOrStop()
        await waitUntil { !fixture.engine.isRecording }
    }

    func testLiveMicrophoneSwitchPersistsOnlyAfterSuccess() async {
        let old = microphone(id: 1, uid: "mic-a")
        let replacement = microphone(id: 2, uid: "mic-b")
        let fixture = makeFixture(
            provider: .normal,
            inputDevices: { [old, replacement] },
            persistedMicrophoneUID: old.uid
        )
        fixture.source.supportsLiveMicrophoneSwitch = true
        fixture.source.pauseMicrophoneSwitches = true
        fixture.model.startOrStop()
        await waitUntil { fixture.engine.isRecording && !fixture.model.isCaptureLifecycleWorking }

        fixture.model.selectMicrophone(replacement)
        await waitUntil {
            fixture.source.microphoneSwitchRequests == [replacement.uid]
                && fixture.model.isMicrophoneSwitchPending
        }
        XCTAssertEqual(fixture.model.selectedMicrophoneUID, old.uid)
        XCTAssertEqual(
            fixture.defaults.string(forKey: CaptureSelectionPersistence.microphoneUIDKey),
            old.uid
        )
        fixture.source.resumeNextMicrophoneSwitch(
            with: .switched(previousUID: old.uid, currentUID: replacement.uid)
        )
        await waitUntil { fixture.model.selectedMicrophoneUID == replacement.uid }

        XCTAssertEqual(fixture.source.microphoneSwitchRequests, [replacement.uid])
        XCTAssertEqual(fixture.model.selectedMicDevice, replacement)
        XCTAssertEqual(
            fixture.defaults.string(forKey: CaptureSelectionPersistence.microphoneUIDKey),
            replacement.uid
        )
        XCTAssertTrue(fixture.engine.isRecording)
        fixture.model.startOrStop()
        await waitUntil { !fixture.engine.isRecording }
    }

    func testEngineInitiatedStopAlsoProtectsQuitWhileFinalizing() async {
        let fixture = makeFixture(provider: .normal)
        await startManualRecording(in: fixture)
        await waitUntil { !fixture.model.isCaptureLifecycleWorking }
        fixture.source.pauseStop = true
        let stop = Task { await fixture.engine.stop() }
        await waitUntil { fixture.engine.isStopping }
        XCTAssertTrue(fixture.model.isFinalizingRecording)
        XCTAssertEqual(fixture.model.terminationState, .finalizing)
        fixture.source.resumeStop()
        _ = await stop.value
        XCTAssertFalse(fixture.model.isFinalizingRecording)
    }

    func testUncertainMicrophoneShowsWarningWithoutStoppingAndClearsItAfterStop() async {
        let old = microphone(id: 1, uid: "mic-a")
        let replacement = microphone(id: 2, uid: "mic-b")
        let fixture = makeFixture(provider: .normal, inputDevices: { [old, replacement] }, persistedMicrophoneUID: old.uid)
        fixture.source.supportsLiveMicrophoneSwitch = true
        fixture.source.microphoneSwitchOutcomes = [.configurationUncertain(requestedUID: replacement.uid)]
        await startManualRecording(in: fixture)
        await waitUntil { !fixture.model.isCaptureLifecycleWorking }
        fixture.model.selectMicrophone(replacement)
        await waitUntil { fixture.model.microphoneSwitchMessage != nil }
        XCTAssertNil(fixture.model.selectedMicDevice)
        XCTAssertNil(fixture.model.selectedMicrophoneUID)
        XCTAssertTrue(fixture.engine.isRecording)
        XCTAssertTrue(fixture.model.microphoneSwitchMessage?.contains("could not be restored") == true)
        fixture.model.startOrStop()
        await waitUntil { !fixture.engine.isRecording }
        XCTAssertNil(fixture.model.microphoneSwitchMessage)
    }

    func testUnavailableLiveMicrophoneKeepsOldSelectionAndRecording() async {
        let old = microphone(id: 1, uid: "mic-a")
        let unavailable = microphone(id: 2, uid: "mic-missing")
        let fixture = makeFixture(
            provider: .normal,
            inputDevices: { [old, unavailable] },
            persistedMicrophoneUID: old.uid
        )
        fixture.source.supportsLiveMicrophoneSwitch = true
        fixture.source.microphoneSwitchOutcomes = [
            .unavailable(requestedUID: unavailable.uid, reason: .deviceMissing)
        ]
        fixture.model.startOrStop()
        await waitUntil { fixture.engine.isRecording && !fixture.model.isCaptureLifecycleWorking }

        fixture.model.selectMicrophone(unavailable)
        await waitUntil { fixture.source.microphoneSwitchRequests.count == 1 && !fixture.model.isMicrophoneSwitchPending }

        XCTAssertEqual(fixture.model.selectedMicDevice, old)
        XCTAssertEqual(fixture.model.selectedMicrophoneUID, old.uid)
        XCTAssertEqual(
            fixture.defaults.string(forKey: CaptureSelectionPersistence.microphoneUIDKey),
            old.uid
        )
        XCTAssertEqual(fixture.model.statusMessage, "Selected microphone is unavailable")
        XCTAssertTrue(fixture.engine.isRecording)
        fixture.model.startOrStop()
        await waitUntil { !fixture.engine.isRecording }
    }

    func testUnsupportedLiveMicrophoneSwitchDoesNotRequestOrPersist() async {
        let old = microphone(id: 1, uid: "mic-a")
        let replacement = microphone(id: 2, uid: "mic-b")
        let fixture = makeFixture(
            provider: .normal,
            inputDevices: { [old, replacement] },
            persistedMicrophoneUID: old.uid
        )
        fixture.model.startOrStop()
        await waitUntil { fixture.engine.isRecording && !fixture.model.isCaptureLifecycleWorking }

        fixture.model.selectMicrophone(replacement)
        await Task.yield()

        XCTAssertTrue(fixture.source.microphoneSwitchRequests.isEmpty)
        XCTAssertEqual(fixture.model.selectedMicrophoneUID, old.uid)
        XCTAssertEqual(
            fixture.defaults.string(forKey: CaptureSelectionPersistence.microphoneUIDKey),
            old.uid
        )
        XCTAssertTrue(fixture.engine.isRecording)
        fixture.model.startOrStop()
        await waitUntil { !fixture.engine.isRecording }
    }

    func testSupersededAndStoppedSwitchCompletionsCannotPersistOrClearCurrentState() async {
        let old = microphone(id: 1, uid: "mic-a")
        let second = microphone(id: 2, uid: "mic-b")
        let latest = microphone(id: 3, uid: "mic-c")
        let stopped = microphone(id: 4, uid: "mic-d")
        let fixture = makeFixture(
            provider: .normal,
            inputDevices: { [old, second, latest, stopped] },
            persistedMicrophoneUID: old.uid
        )
        fixture.source.supportsLiveMicrophoneSwitch = true
        fixture.source.pauseMicrophoneSwitches = true
        fixture.model.startOrStop()
        await waitUntil { fixture.engine.isRecording && !fixture.model.isCaptureLifecycleWorking }

        fixture.model.selectMicrophone(second)
        await waitUntil { fixture.source.microphoneSwitchRequests == [second.uid] }
        fixture.model.selectMicrophone(latest)
        fixture.source.resumeNextMicrophoneSwitch(
            with: .switched(previousUID: old.uid, currentUID: second.uid)
        )
        await waitUntil { fixture.source.microphoneSwitchRequests == [second.uid, latest.uid] }

        XCTAssertTrue(fixture.model.isMicrophoneSwitchPending)
        XCTAssertEqual(fixture.model.selectedMicrophoneUID, old.uid)
        XCTAssertEqual(
            fixture.defaults.string(forKey: CaptureSelectionPersistence.microphoneUIDKey),
            old.uid
        )

        fixture.source.resumeNextMicrophoneSwitch(
            with: .switched(previousUID: old.uid, currentUID: latest.uid)
        )
        await waitUntil { fixture.model.selectedMicrophoneUID == latest.uid }
        XCTAssertFalse(fixture.model.isMicrophoneSwitchPending)

        fixture.model.selectMicrophone(stopped)
        await waitUntil { fixture.source.microphoneSwitchRequests.last == stopped.uid }
        fixture.model.startOrStop()
        await waitUntil { !fixture.engine.isRecording && !fixture.model.isMicrophoneSwitchPending }
        fixture.source.resumeNextMicrophoneSwitch(
            with: .switched(previousUID: latest.uid, currentUID: stopped.uid)
        )
        await Task.yield()

        XCTAssertEqual(fixture.model.selectedMicrophoneUID, latest.uid)
        XCTAssertEqual(
            fixture.defaults.string(forKey: CaptureSelectionPersistence.microphoneUIDKey),
            latest.uid
        )
    }

    private func makeFixture(
        provider: StorageCapacityTestProvider,
        ticker: StorageTestTicker = StorageTestTicker(),
        teamsTicker: TeamsScreenTestTicker = TeamsScreenTestTicker(),
        windows: [TeamsWindowSnapshot] = [],
        autoMeetingEnabled: Bool = false,
        inputDevices: (() -> [AudioDevice])? = nil,
        persistedMicrophoneUID: String? = nil,
        destinationState: RecordingDestinationState = .ready,
        emitSignalOnStart: Bool = false,
        healthTicker: RecordingHealthTestTicker? = nil,
        silenceClock: @escaping @Sendable () -> TimeInterval = { RecordingSilenceClock.now },
        automaticallyConfirmPreflightWarnings: Bool = true,
        disconnectCleanupScheduler: @escaping (
            @escaping @MainActor @Sendable () async -> Void
        ) -> Void = { operation in
            Task { @MainActor in await operation() }
        }
    ) -> StorageFixture {
        let storageRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: storageRoot, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: storageRoot) }
        let appPaths = AppPaths(homeDirectory: storageRoot, applicationSupportRoot: storageRoot)
        try? FileManager.default.createDirectory(
            at: appPaths.pendingRecordingsDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let destinationStore = ScreenCaptureDestinationStore(
            url: storageRoot.appendingPathComponent("Destination", isDirectory: true),
            state: destinationState
        )
        let publication = ScreenCapturePublicationCoordinator()
        let source = StorageTestCaptureSource()
        source.emitSignalOnStart = emitSignalOnStart
        source.windows = windows
        source.applications = [teamsApplication]
        let engine = RecordingEngine(
            captureSource: source,
            writerFactory: { _ in StorageTestWriter() },
            mixerBlockFrames: 4, silenceClock: silenceClock
        )
        let suiteName = "AppModelScreenCaptureTests.\(UUID().uuidString)"
        defaultsSuiteNames.append(suiteName)
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        defaults.set(
            persistedMicrophoneUID,
            forKey: CaptureSelectionPersistence.microphoneUIDKey
        )
        defaults.set(
            autoMeetingEnabled,
            forKey: "teamsAutoMeetingEnabled"
        )
        let microphone = AudioDevice(
            id: 1,
            uid: "test-microphone",
            name: "Test Microphone",
            manufacturer: "Tests",
            channelCount: 1
        )
        let recordingHealthTick: @Sendable () async -> Void
        if let healthTicker {
            recordingHealthTick = { await healthTicker.waitForTick() }
        } else {
            recordingHealthTick = {
                try? await Task.sleep(for: .seconds(1))
            }
        }
        let model = AppModel(
            defaults: defaults,
            appPaths: appPaths,
            recorder: engine,
            recordingDestinationStore: destinationStore,
            recordingPublicationCoordinator: publication,
            inputDevices: inputDevices ?? { [microphone] },
            defaultInputDeviceID: { microphone.id },
            performStartupWork: false,
            permissionRequestHandler: { _, _ in },
            volumeCapacityProvider: provider,
            storagePolicy: RecordingStoragePolicy(),
            storageMonitorTick: { await ticker.waitForTick() },
            recordingHealthTick: recordingHealthTick,
            teamsScreenRefreshTick: { await teamsTicker.waitForTick() },
            teamsScreenDisconnectCleanupScheduler:
                disconnectCleanupScheduler
        )
        model.systemAudioPermission = .granted
        model.microphonePermission = .granted
        let warningAutoConfirmation: AnyCancellable?
        if automaticallyConfirmPreflightWarnings {
            warningAutoConfirmation = model.$recordingPreflightState.sink { [weak model] state in
                guard case let .warning(request, _) = state else { return }
                Task { @MainActor [weak model] in
                    model?.confirmRecordingPreflight(requestID: request.id)
                }
            }
        } else {
            warningAutoConfirmation = nil
        }
        return StorageFixture(
            model: model,
            engine: engine,
            source: source,
            defaults: defaults,
            pendingRoot: appPaths.pendingRecordingsDirectory,
            healthTicker: healthTicker,
            warningAutoConfirmation: warningAutoConfirmation
        )
    }

    private var teamsApplication: CaptureApplication {
        CaptureApplication(processID: 42, bundleIdentifier: "com.microsoft.teams2", name: "Microsoft Teams")
    }

    private func microphone(id: UInt32, uid: String) -> AudioDevice {
        AudioDevice(
            id: id,
            uid: uid,
            name: uid,
            manufacturer: "Tests",
            channelCount: 1
        )
    }

    private var nonTeamsApplication: CaptureApplication {
        CaptureApplication(processID: 43, bundleIdentifier: "com.example.other", name: "Other")
    }

    private func teamsWindow(
        id: CGWindowID,
        processID: pid_t = 42,
        title: String? = nil
    ) -> TeamsWindowSnapshot {
        TeamsWindowSnapshot(
            identity: .init(processID: processID, windowID: id),
            title: title ?? "Teams call \(id)",
            frame: CGRect(x: 0, y: 0, width: 1280, height: 720),
            isOnScreen: true,
            layer: 0
        )
    }

    private func selectTeams(in fixture: StorageFixture) async {
        fixture.source.applications = [teamsApplication]
        fixture.model.availableCaptureApplications = [teamsApplication]
        fixture.model.captureSelection = .init(
            mode: .selectedApplication,
            selectedBundleIdentifier: teamsApplication.bundleIdentifier
        )
        fixture.model.resolvedCaptureSelection = .application(teamsApplication)
        await fixture.model.refreshTeamsScreenCaptureNow()
    }

    private func setMeetingActive(in fixture: StorageFixture) async {
        let refreshBaseline = fixture.source.teamsRefreshCount
        await fixture.model.refreshTeamsScreenCaptureNow()
        await waitUntil {
            guard fixture.source.teamsRefreshCount > refreshBaseline else { return false }
            switch fixture.engine.meetingScreenCaptureState {
            case .ready:
                return fixture.source.windows.count == 1
            case .waiting(let descriptors):
                return descriptors.count == fixture.source.windows.count
            default:
                return false
            }
        }
    }

    private func temporaryFolder() -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    private func waitUntil(
        _ condition: @MainActor () -> Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(2))
        while clock.now < deadline {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(1))
        }
        if condition() { return }
        XCTFail("Condition was not reached", file: file, line: line)
    }

    private func startManualRecording(
        in fixture: StorageFixture,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        fixture.model.startOrStop()
        await waitUntil({
            if case let .warning(request, _) = fixture.model.recordingPreflightState {
                fixture.model.confirmRecordingPreflight(requestID: request.id)
            }
            return fixture.engine.isRecording
        }, file: file, line: line)
    }

    private let gibibyte: Int64 = 1_024 * 1_024 * 1_024
    private let mebibyte: Int64 = 1_024 * 1_024
}

private final class ControlledScreenDisconnectCleanupScheduler:
    @unchecked Sendable
{
    typealias Operation = @MainActor @Sendable () async -> Void

    private let lock = NSLock()
    private var operations: [Operation] = []

    var pendingCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return operations.count
    }

    func schedule(_ operation: @escaping Operation) {
        lock.lock()
        operations.append(operation)
        lock.unlock()
    }

    @MainActor
    func runNext() async {
        await takeNext()?()
    }

    private func takeNext() -> Operation? {
        lock.lock()
        defer { lock.unlock() }
        return operations.isEmpty ? nil : operations.removeFirst()
    }
}

private struct StorageFixture {
    let model: AppModel
    let engine: RecordingEngine
    let source: StorageTestCaptureSource
    let defaults: UserDefaults
    let pendingRoot: URL
    let healthTicker: RecordingHealthTestTicker?
    let warningAutoConfirmation: AnyCancellable?
}

@MainActor
private final class ScreenCapturePublicationCoordinator: RecordingPublicationCoordinating {
    func recordCaptureStart(_ request: RecordingPublicationRequest) throws {}
    func recoverStoppedCapture(_ id: UUID) {}

    var presentation = RecordingPublicationPresentation(stateText: "Up to date", pendingCount: 0, waitingCount: 0, needsAttentionCount: 0)
    var onPresentationChange: ((RecordingPublicationPresentation) -> Void)?
    var recoveryCenterSnapshot = RecoveryCenterSnapshot(
        presentation: .init(stateText: "Up to date", pendingCount: 0, waitingCount: 0, needsAttentionCount: 0),
        items: []
    )
    var onRecoveryCenterSnapshotChange: ((RecoveryCenterSnapshot) -> Void)?
    var onCompleted: ((RecordingPublicationCompleted) throws -> Void)?
    func enqueue(_: RecordingPublicationRequest) {}
    func resume() {}
    func retryNow() {}
    func shutdown() {}
}

private final class ScreenCaptureDestinationStore: RecordingDestinationStoring {
    let identity = RecordingDestinationIdentity(id: UUID())
    let url: URL
    let state: RecordingDestinationState
    init(url: URL, state: RecordingDestinationState = .ready) {
        self.url = url
        self.state = state
    }
    var currentIdentity: RecordingDestinationIdentity? { identity }
    func restore(defaultURL _: URL) -> RecordingDestinationSelection { .init(identity: identity, url: url, state: state) }
    func save(_: URL) throws {}
    func access(identity _: RecordingDestinationIdentity) throws -> RecordingDestinationAccess { .init(url: url, close: {}) }
    func prune(keeping _: Set<RecordingDestinationIdentity>) {}
}

private enum StorageTestError: LocalizedError {
    case unavailable

    var errorDescription: String? { "unavailable" }
}

private final class StorageCapacityTestProvider: VolumeCapacityProviding, @unchecked Sendable {
    enum Result {
        case success(Int64)
        case failure(Error)
        case blocked(Swift.Result<Int64, Error>)
    }

    private let lock = NSLock()
    private var results: [Result]
    private var fallbackResult: Result = .success(6 * 1_024 * 1_024 * 1_024)
    private var blockedSemaphore: DispatchSemaphore?
    private let blockedRequestSemaphore = DispatchSemaphore(value: 0)
    private(set) var queriedURLs: [URL] = []

    init(results: [Result]) {
        self.results = results
        if let last = results.last {
            fallbackResult = last
        }
    }

    static var normal: StorageCapacityTestProvider {
        StorageCapacityTestProvider(results: Array(repeating: .success(6 * 1_024 * 1_024 * 1_024), count: 20))
    }

    func availableBytes(onVolumeContaining url: URL) throws -> Int64 {
        lock.lock()
        queriedURLs.append(url)
        let result: Result
        if results.isEmpty {
            result = fallbackResult
        } else {
            result = results.removeFirst()
            fallbackResult = result
        }
        if case .blocked = result {
            let semaphore = DispatchSemaphore(value: 0)
            blockedSemaphore = semaphore
            lock.unlock()
            blockedRequestSemaphore.signal()
            semaphore.wait()
        } else {
            lock.unlock()
        }

        switch result {
        case .success(let bytes): return bytes
        case .failure(let error): throw error
        case .blocked(let result): return try result.get()
        }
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

private actor StorageTestTicker {
    private var continuations: [CheckedContinuation<Void, Never>] = []
    private var pendingTicks = 0

    func waitForTick() async {
        if pendingTicks > 0 {
            pendingTicks -= 1
            return
        }
        await withCheckedContinuation { continuations.append($0) }
    }

    func fire() {
        if continuations.isEmpty {
            pendingTicks += 1
        } else {
            continuations.removeFirst().resume()
        }
    }
}

private final class SilenceTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var time: TimeInterval = 0
    func now() -> TimeInterval { lock.withLock { time } }
    func set(_ value: Int) { lock.withLock { time = Double(value) } }
}

private actor RecordingHealthTestTicker {
    private var continuations: [CheckedContinuation<Void, Never>] = []
    private var requestedTicks = 0

    func waitForTick() async {
        requestedTicks += 1
        await withCheckedContinuation { continuations.append($0) }
    }

    func waitUntilWaiting(for count: Int) async {
        while requestedTicks < count {
            await Task.yield()
        }
    }

    func fire() {
        guard !continuations.isEmpty else { return }
        continuations.removeFirst().resume()
    }

    func requestedTickCount() -> Int {
        requestedTicks
    }
}

private actor TeamsScreenTestTicker {
    private var continuations: [CheckedContinuation<Void, Never>] = []
    private var pendingTicks = 0

    func waitForTick() async {
        if pendingTicks > 0 {
            pendingTicks -= 1
            return
        }
        await withCheckedContinuation { continuations.append($0) }
    }

    func fire() {
        if continuations.isEmpty {
            pendingTicks += 1
        } else {
            continuations.removeFirst().resume()
        }
    }
}

private final class StorageTestCaptureSource: CaptureSourceProtocol {
    let screenVideoFormat = ScreenVideoFormat(width: 1_600, height: 900, pixelFormat: 0)
    var supportsLiveMicrophoneSwitch = false
    var emitSignalOnStart = false
    var pauseNextStart = false
    var pauseMicrophoneSwitches = false
    var microphoneSwitchOutcomes: [MicrophoneSwitchOutcome] = []
    private(set) var microphoneSwitchRequests: [String?] = []
    private(set) var startCount = 0
    private(set) var stopCount = 0
    private(set) var teamsRefreshCount = 0
    var windows: [TeamsWindowSnapshot] = []
    var applications: [CaptureApplication] = []
    var videoTargetErrors: [Int: Error] = [:]
    var pauseNextTeamsRefresh = false
    var pauseNextVideoTargetUpdate = false
    var pauseReconnect = false
    var pauseStop = false
    private(set) var videoTargets: [TeamsWindowIdentity?] = []
    private var onAudio: ((AudioFrameBlock) -> Void)?
    private var onEvent: ((CaptureEvent) -> Void)?
    private var teamsRefreshContinuation: CheckedContinuation<Void, Never>?
    private var teamsRefreshWaiters: [CheckedContinuation<Void, Never>] = []
    private var videoTargetContinuation: CheckedContinuation<Void, Never>?
    private var videoTargetWaiters: [CheckedContinuation<Void, Never>] = []
    private var reconnectContinuation: CheckedContinuation<Void, Never>?
    private var reconnectWaiters: [CheckedContinuation<Void, Never>] = []
    private var stopContinuation: CheckedContinuation<Void, Never>?
    private var startContinuation: CheckedContinuation<Void, Never>?
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var microphoneSwitchContinuations: [
        CheckedContinuation<MicrophoneSwitchOutcome, Never>
    ] = []

    var lastVideoRevision: CaptureFilterRevision? {
        guard !videoTargets.isEmpty else { return nil }
        return .init(sessionGeneration: 0, revision: UInt64(videoTargets.count))
    }

    func refreshContent() async throws -> [CaptureApplication] { applications }
    var processAudio = TeamsProcessAudioActivity.unknown
    func teamsAudioActivity(processID: pid_t) async -> TeamsProcessAudioActivity { processAudio }
    func refreshTeamsWindows() async throws -> [TeamsWindowSnapshot] {
        teamsRefreshCount += 1
        if pauseNextTeamsRefresh {
            teamsRefreshWaiters.forEach { $0.resume() }
            teamsRefreshWaiters.removeAll()
            await withCheckedContinuation { teamsRefreshContinuation = $0 }
        }
        return windows
    }
    func reconnect(selection _: ResolvedCaptureSelection) async throws {
        if pauseReconnect {
            await withCheckedContinuation { continuation in
                reconnectContinuation = continuation
                reconnectWaiters.forEach { $0.resume() }
                reconnectWaiters.removeAll()
            }
        }
    }
    func updateVideoTarget(_ target: TeamsWindowIdentity?) async throws -> CaptureFilterRevision {
        videoTargets.append(target)
        if pauseNextVideoTargetUpdate {
            pauseNextVideoTargetUpdate = false
            videoTargetWaiters.forEach { $0.resume() }
            videoTargetWaiters.removeAll()
            await withCheckedContinuation { videoTargetContinuation = $0 }
        }
        if let error = videoTargetErrors[videoTargets.count] {
            throw error
        }
        return .init(sessionGeneration: 0, revision: UInt64(videoTargets.count))
    }
    func switchMicrophone(
        to microphoneUID: String?,
        lifecycle _: MicrophoneSwitchLifecycleToken
    ) async -> MicrophoneSwitchOutcome {
        microphoneSwitchRequests.append(microphoneUID)
        if pauseMicrophoneSwitches {
            return await withCheckedContinuation {
                microphoneSwitchContinuations.append($0)
            }
        }
        guard !microphoneSwitchOutcomes.isEmpty else {
            return .failed(requestedUID: microphoneUID, message: "injected")
        }
        return microphoneSwitchOutcomes.removeFirst()
    }
    func start(
        selection _: ResolvedCaptureSelection,
        microphoneUID _: String?,
        onAudio: @escaping (AudioFrameBlock) -> Void,
        onVideo _: @escaping (ScreenVideoFrame) -> Void,
        onEvent: @escaping (CaptureEvent) -> Void
    ) async throws {
        startCount += 1
        self.onAudio = onAudio
        self.onEvent = onEvent
        if emitSignalOnStart {
            let samples = Array(repeating: Float(0.25), count: 16)
            onAudio(try! .stereo(source: .system, startFrame: 0, left: samples, right: samples))
            onAudio(try! .stereo(source: .microphone, startFrame: 0, left: samples, right: samples))
        }
        if pauseNextStart {
            pauseNextStart = false
            startWaiters.forEach { $0.resume() }
            startWaiters.removeAll()
            await withCheckedContinuation { startContinuation = $0 }
        }
    }
    func stop() async {
        stopCount += 1
        if pauseStop {
            await withCheckedContinuation { stopContinuation = $0 }
        }
    }

    func waitForPausedTeamsRefresh() async {
        if teamsRefreshContinuation != nil { return }
        await withCheckedContinuation { teamsRefreshWaiters.append($0) }
    }

    func resumeTeamsRefresh() {
        pauseNextTeamsRefresh = false
        teamsRefreshContinuation?.resume()
        teamsRefreshContinuation = nil
    }

    func waitForPausedVideoTargetUpdate() async {
        if videoTargetContinuation != nil { return }
        await withCheckedContinuation { videoTargetWaiters.append($0) }
    }

    func resumeVideoTargetUpdate() {
        videoTargetContinuation?.resume()
        videoTargetContinuation = nil
    }

    func waitForReconnect() async {
        if reconnectContinuation != nil { return }
        await withCheckedContinuation { reconnectWaiters.append($0) }
    }

    func waitForPausedStart() async {
        if startContinuation != nil { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    func resumeStart() {
        startContinuation?.resume()
        startContinuation = nil
    }

    func resumeReconnect() {
        pauseReconnect = false
        reconnectContinuation?.resume()
        reconnectContinuation = nil
    }

    func resumeStop() {
        pauseStop = false
        stopContinuation?.resume()
        stopContinuation = nil
    }

    func resumeNextMicrophoneSwitch(with outcome: MicrophoneSwitchOutcome) {
        guard !microphoneSwitchContinuations.isEmpty else {
            return
        }
        microphoneSwitchContinuations.removeFirst().resume(returning: outcome)
    }

    func emit(_ event: CaptureEvent) {
        onEvent?(event)
    }

    func emit(_ block: AudioFrameBlock) {
        onAudio?(block)
    }
}

private final class StorageTestWriter: MixedAudioWriting {
    func write(_: MixedAudioBlock) throws {}
    func close() throws {}
}
