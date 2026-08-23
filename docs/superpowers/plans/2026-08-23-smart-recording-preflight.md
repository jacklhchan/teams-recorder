# Smart Recording Preflight Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add one Smart-gated readiness flow for manual and Teams automatic recording, surface actionable readiness/live-health state, and preserve local-first publication and collapsed-panel privacy.

**Architecture:** A pure `RecordingReadinessEvaluator` classifies immutable snapshots. A small `RecordingPreflightCoordinator` owns request identity, timeout, and stale-result rejection; `AppModel` remains the sole side-effect owner and reuses the existing recording lifecycle, storage policy, Teams coordinator, publication coordinator, Recovery, and Health. UI code consumes typed presentations and never reads raw filesystem/device/error details.

**Tech Stack:** Swift 5.9, Swift Concurrency, Combine, SwiftUI/AppKit, ScreenCaptureKit-backed existing capture engine, XCTest, Swift Package Manager.

## Global Constraints

- Manual and Teams automatic recording both use Smart gating.
- The readiness deadline is exactly two seconds.
- Only conditions that prevent a locally finalized recording may block.
- Destination/OneDrive unavailability is a warning while local pending admission remains safe.
- The current ScreenCaptureKit engine still requires Screen & System Audio permission, including face-to-face recordings; this plan does not create a microphone-only engine.
- Preflight pending-root checks are read-only and create no session, temporary probe, media file, or manifest item.
- Preflight request state, signal observations, and issue details remain in memory only.
- No issue contains a filesystem path, device UID, raw error, provider content, or recording metadata.
- Manual warnings require Start Anyway; automatic warnings start without user confirmation.
- A blocked automatic meeting does not loop and can be retried only through a fresh Re-arm Now request.
- Collapsed floating panels continue to expose only `Running`, with no red dot, health detail, title, or warning text.
- Reuse `RecordingStoragePolicy` thresholds; do not introduce new byte thresholds.
- Do not add a cloud API, background notification, AI call, automatic microphone change, new recording format, App Sandbox change, signing change, or updater.
- Run focused tests only; do not run the full suite unless a directly shared compile boundary makes it unavoidable.
- Build and verify a staging candidate, but do not overwrite `/Applications/Local Meeting Recorder Staging.app` or reinstall the CLI without a separate explicit user approval at execution time.

---

## File Structure

### New files

- `Sources/RecorderApp/RecordingPreflight.swift` — immutable readiness inputs, safe issues, pure evaluator, request/state types, and the bounded request coordinator.
- `Sources/RecorderApp/UI/RecordingReadinessPresentation.swift` — pure Record-page copy/tone/action projection.
- `Sources/RecorderApp/RecordingLiveHealth.swift` — current-session silence/clipping tracker with no persistence.
- `Tests/RecorderAppTests/RecordingReadinessEvaluatorTests.swift` — decision table and safe-payload contract.
- `Tests/RecorderAppTests/RecordingPreflightCoordinatorTests.swift` — timeout, cancellation, warning approval, and stale-result fences.
- `Tests/RecorderAppTests/RecordingReadinessPresentationTests.swift` — exact user-facing projection contract.
- `Tests/RecorderAppTests/RecordingLiveHealthTests.swift` — ten-second silence and three-clipping thresholds.

### Modified files

- `Sources/RecorderApp/AppModel.swift` — assemble snapshots, own preflight tasks, route manual/automatic starts, publish safe UI state, run live-health ticks, and retain authoritative existing start checks.
- `Sources/RecorderApp/Capture/CapturePermission.swift` — separate microphone permission from selected-device availability so a missing explicit selection is a warning while denied permission still blocks.
- `Sources/RecorderApp/RecordingEngine.swift` — expose a bounded current-session clipping count only; keep `RecordingHealthReport` ownership unchanged.
- `Sources/RecorderApp/Storage/RecordingPendingStore.swift` — add one read-only prepared-root readiness check; do not create or chmod the root from preflight.
- `Sources/RecorderApp/Teams/TeamsAutoMeetingCoordinator.swift` — allow Re-arm Now from a readiness-blocked active meeting.
- `Sources/RecorderApp/Views/TeamsAutoMeetingCountdownPanel.swift` — expose Re-arm for `startBlocked`, not for arbitrary start failures.
- `Sources/RecorderApp/UI/RecorderActionID.swift` — stable readiness, Start Anyway, Cancel, and live-warning identifiers.
- `Sources/RecorderApp/UI/RecordDashboardView.swift` — inline readiness card and current-session warning presentation.
- `Sources/RecorderApp/Views/RecordingControllerPresentation.swift` — carry one safe expanded-panel health warning.
- `Sources/RecorderApp/Views/RecordingControllerPanel.swift` — render the warning only in expanded content.
- `Tests/RecorderAppTests/AppModelScreenCaptureTests.swift` — manual readiness integration and authoritative storage regression.
- `Tests/RecorderAppTests/AppModelTeamsAutoMeetingTests.swift` — automatic ready/warning/blocked/cancel integration.
- `Tests/RecorderAppTests/TeamsAutoMeetingCoordinatorTests.swift` — blocked Re-arm state machine.
- `Tests/RecorderAppTests/TeamsAutoMeetingPresentationTests.swift` — Re-arm visibility.
- `Tests/RecorderAppTests/RecordDashboardPresentationTests.swift` — readiness-aware control policy.
- `Tests/RecorderAppTests/RecorderWorkspaceRenderTests.swift` — mounted Record-page readiness actions.
- `Tests/RecorderAppTests/RecordingControllerPresentationTests.swift` — expanded warning projection.
- `Tests/RecorderAppTests/RecordingControllerRenderTests.swift` — expanded warning and collapsed privacy.
- `Tests/RecorderAppTests/RecordingEngineStateTests.swift` — clipping counter reset/increment contract.
- `Tests/RecorderAppTests/RecordingPendingStoreTests.swift` — prove the preflight root check is read-only and fails closed for missing/unsafe roots.

---

### Task 1: Pure Recording Readiness Decision

**Files:**
- Create: `Sources/RecorderApp/RecordingPreflight.swift`
- Create: `Tests/RecorderAppTests/RecordingReadinessEvaluatorTests.swift`

**Interfaces:**
- Consumes: `CapturePermissionState`, `RecordingStorageDecision`, and `RecordingDestinationState`.
- Produces: `RecordingPreflightKind`, `RecordingSignalObservation`, `RecordingCaptureObservation`, `RecordingStorageObservation`, `RecordingReadinessSnapshot`, `RecordingReadinessIssue`, `RecordingReadinessDecision`, and `RecordingReadinessEvaluator.evaluate(_:)`.

- [ ] **Step 1: Write the failing evaluator table**

Create `RecordingReadinessEvaluatorTests.swift` with a fixture that defaults to a ready manual snapshot, then cover these exact cases:

```swift
@MainActor
final class RecordingReadinessEvaluatorTests: XCTestCase {
    func testSmartGatingDecisionTable() {
        let cases: [(RecordingReadinessSnapshot, RecordingReadinessDecision)] = [
            (snapshot(), .ready),
            (snapshot(screenPermission: .denied), .blocked([
                .init(code: .screenPermission, severity: .blocked, message: "Screen & System Audio permission is required.", repairAction: .openCaptureSettings)
            ])),
            (snapshot(microphonePermission: .denied), .blocked([
                .init(code: .microphonePermission, severity: .blocked, message: "Microphone permission is required.", repairAction: .openCaptureSettings)
            ])),
            (snapshot(capture: .selectedApplicationDisconnected), .blocked([
                .init(code: .captureUnavailable, severity: .blocked, message: "The selected application is disconnected.", repairAction: .refreshCapture)
            ])),
            (snapshot(lifecycle: .transitionOwned), .blocked([
                .init(code: .lifecycleBusy, severity: .blocked, message: "Another recording transition is in progress.", repairAction: nil)
            ])),
            (snapshot(storage: .localAdmissionUnavailable), .blocked([
                .init(code: .localAdmissionUnavailable, severity: .blocked, message: "The local recording folder is not ready for a safe recording.", repairAction: nil)
            ])),
            (snapshot(storage: .capacityUnavailable), .blocked([
                .init(code: .storageUnavailable, severity: .blocked, message: "Available local storage could not be confirmed safely.", repairAction: nil)
            ])),
            (snapshot(storage: .decision(.stop)), .blocked([
                .init(code: .localStorageCritical, severity: .blocked, message: "Recording cannot start safely because local storage is critically low.", repairAction: nil)
            ])),
            (snapshot(microphoneSelected: false), .warning([
                .init(code: .microphoneNotSelected, severity: .warning, message: "No microphone is selected; the system default may be used.", repairAction: .chooseMicrophone)
            ])),
            (snapshot(systemSignal: .silent), .warning([
                .init(code: .systemAudioSilent, severity: .warning, message: "No system-audio signal is currently detected.", repairAction: .openCaptureSettings)
            ])),
            (snapshot(destination: .needsFolderAccess), .warning([
                .init(code: .destinationUnavailable, severity: .warning, message: "The recording will be kept locally until destination access is restored.", repairAction: .chooseOutputFolder)
            ])),
            (snapshot(storage: .decision(.audioOnly)), .warning([
                .init(code: .storageAudioOnly, severity: .warning, message: "Storage is low; recording can start with screen capture disabled.", repairAction: nil)
            ]))
        ]

        for (input, expected) in cases {
            XCTAssertEqual(RecordingReadinessEvaluator.evaluate(input), expected)
        }
    }
}
```

Add separate assertions that `expectsMicrophone == false` suppresses microphone selection/signal warnings, `expectsSystemAudio == false` suppresses system-signal warnings, `.unavailable` signal telemetry warns rather than blocks, and every issue message excludes injected path/UID/error sentinels.

- [ ] **Step 2: Run the evaluator test to verify RED**

Run:

```bash
swift test --disable-sandbox --filter RecordingReadinessEvaluatorTests
```

Expected: compile failure because the readiness types do not exist.

- [ ] **Step 3: Implement the minimal immutable domain and evaluator**

Create the domain with these exact cases and stored properties:

```swift
enum RecordingPreflightKind: Equatable { case manual, teamsAutomatic }
enum RecordingSignalObservation: Equatable { case detected, silent, unavailable }
enum RecordingCaptureObservation: Equatable { case ready, selectedApplicationDisconnected, unavailable }
enum RecordingLifecycleObservation: Equatable { case idle, transitionOwned }
enum RecordingStorageObservation: Equatable {
    case decision(RecordingStorageDecision)
    case localAdmissionUnavailable
    case capacityUnavailable
}

enum RecordingReadinessSeverity: Equatable { case warning, blocked }

enum RecordingReadinessIssueCode: String, Equatable {
    case screenPermission, microphonePermission, captureUnavailable, lifecycleBusy
    case localAdmissionUnavailable, localStorageCritical, storageWarning, storageAudioOnly, storageUnavailable
    case microphoneNotSelected, microphoneSilent, microphoneSignalUnavailable
    case systemAudioSilent, systemAudioSignalUnavailable, destinationUnavailable
    case readinessTimedOut
}

enum RecordingReadinessRepairAction: Equatable {
    case openCaptureSettings
    case refreshCapture
    case chooseMicrophone
    case chooseOutputFolder
}

struct RecordingReadinessIssue: Equatable {
    let code: RecordingReadinessIssueCode
    let severity: RecordingReadinessSeverity
    let message: String
    let repairAction: RecordingReadinessRepairAction?
}

struct RecordingReadinessSnapshot: Equatable {
    let kind: RecordingPreflightKind
    let screenPermission: CapturePermissionState
    let microphonePermission: CapturePermissionState
    let capture: RecordingCaptureObservation
    let lifecycle: RecordingLifecycleObservation
    let expectsMicrophone: Bool
    let expectsSystemAudio: Bool
    let microphoneSelected: Bool
    let microphoneSignal: RecordingSignalObservation
    let systemSignal: RecordingSignalObservation
    let storage: RecordingStorageObservation
    let destination: RecordingDestinationState
}

enum RecordingReadinessDecision: Equatable {
    case ready
    case warning([RecordingReadinessIssue])
    case blocked([RecordingReadinessIssue])
}
```

Implement `RecordingReadinessEvaluator.evaluate(_:)` in two passes: append permission/capture/lifecycle/local-admission/storage blockers first and return `.blocked` when nonempty; otherwise append selection/signal/destination/storage warnings in the fixed order used by the tests, return `.warning` when nonempty, and `.ready` otherwise. Map `.warn` and `.audioOnly` to warnings; map `.stop`, `.localAdmissionUnavailable`, and `.capacityUnavailable` to blockers because a safe local writer was not established. Every issue must carry the matching `.warning` or `.blocked` severity. Never interpolate an input string.

- [ ] **Step 4: Run the evaluator tests to verify GREEN**

Run the same filter. Expected: all `RecordingReadinessEvaluatorTests` pass.

- [ ] **Step 5: Commit Task 1**

```bash
git add Sources/RecorderApp/RecordingPreflight.swift Tests/RecorderAppTests/RecordingReadinessEvaluatorTests.swift
git commit -m "feat: classify recording readiness"
```

---

### Task 2: Bounded Preflight Request Coordinator

**Files:**
- Modify: `Sources/RecorderApp/RecordingPreflight.swift`
- Create: `Tests/RecorderAppTests/RecordingPreflightCoordinatorTests.swift`

**Interfaces:**
- Consumes: `RecordingReadinessEvaluator.evaluate(_:)` from Task 1.
- Produces: `RecordingPreflightRequest`, `RecordingPreflightState`, `RecordingPreflightResolution`, and `RecordingPreflightCoordinator` with `evaluate(kind:load:)`, `acceptWarning(requestID:)`, `cancel(requestID:)`, and `invalidate()`.

- [ ] **Step 1: Write failing coordinator lifecycle tests**

Cover ready, warning, blocked, timeout, cancel, overlapping requests, and late loader completion. Use controlled continuations; do not sleep for two real seconds. Every timeout/cancel test must release and await its controlled loader before teardown, so no task leaks into another test. The stale test must prove request A cannot replace request B:

```swift
func testLateFirstRequestCannotReplaceSecondWarning() async {
    let loader = ControlledReadinessLoader()
    let coordinator = RecordingPreflightCoordinator(
        deadline: { await loader.waitForDeadline() }
    )

    async let first = coordinator.evaluate(kind: .manual) { request in
        await loader.snapshot(for: request)
    }
    await loader.waitForRequestCount(1)
    async let second = coordinator.evaluate(kind: .manual) { request in
        await loader.snapshot(for: request)
    }
    await loader.waitForRequestCount(2)

    loader.completeRequest(at: 1, with: warningSnapshot())
    guard case let .warning(secondRequest, _) = await second else {
        return XCTFail("Expected second warning")
    }
    loader.completeRequest(at: 0, with: readySnapshot())

    XCTAssertEqual(await first, .stale)
    XCTAssertEqual(coordinator.state.requestID, secondRequest.id)
}
```

Assert `acceptWarning` succeeds exactly once for the matching warning request, fails for a random/stale ID, and `cancel` returns the state to idle only for the matching request.

- [ ] **Step 2: Run the coordinator tests to verify RED**

Run:

```bash
swift test --disable-sandbox --filter RecordingPreflightCoordinatorTests
```

Expected: compile failure because coordinator types are missing.

- [ ] **Step 3: Implement the request/state machine and two-second race**

Add these public-to-module shapes:

```swift
struct RecordingPreflightRequest: Equatable {
    let id: UUID
    let kind: RecordingPreflightKind
}

enum RecordingPreflightState: Equatable {
    case idle
    case checking(RecordingPreflightRequest)
    case ready(RecordingPreflightRequest)
    case warning(RecordingPreflightRequest, [RecordingReadinessIssue])
    case blocked(RecordingPreflightRequest, [RecordingReadinessIssue])

    var requestID: UUID? {
        switch self {
        case .idle: return nil
        case let .checking(request), let .ready(request),
             let .warning(request, _), let .blocked(request, _):
            return request.id
        }
    }
}

enum RecordingPreflightResolution: Equatable {
    case ready(RecordingPreflightRequest)
    case warning(RecordingPreflightRequest, [RecordingReadinessIssue])
    case blocked(RecordingPreflightRequest, [RecordingReadinessIssue])
    case stale
}
```

`RecordingPreflightCoordinator` is `@MainActor` and exposes these exact module-internal signatures:

```swift
private(set) var state: RecordingPreflightState

func evaluate(
    kind: RecordingPreflightKind,
    load: @escaping @MainActor @Sendable (
        RecordingPreflightRequest
    ) async -> RecordingReadinessSnapshot
) async -> RecordingPreflightResolution

func acceptWarning(requestID: UUID) -> RecordingPreflightRequest?
func cancel(requestID: UUID) -> Bool
func invalidate()
```

`acceptWarning` returns and consumes the matching warning request exactly once. `cancel` returns true only when it clears the matching current request. The coordinator's injected deadline has type `@Sendable () async -> Void`; its production default is exactly:

```swift
{ try? await Task.sleep(for: .seconds(2)) }
```

`evaluate(kind:load:)` must invalidate/cancel the previous request, publish `.checking`, and start one loader task plus one deadline task. Resolve an exactly-once continuation through a small lock-protected race gate; cancel the losing task without awaiting it, so a cancellation-ignoring loader cannot hold the MainActor beyond the two-second deadline. Every completion then checks generation/request identity before changing `state`, so a late loader can only finish as `.stale`. Map timeout to one fixed blocker:

```swift
.init(
    code: .readinessTimedOut,
    severity: .blocked,
    message: "Recording readiness could not be confirmed in time.",
    repairAction: nil
)
```

The coordinator never starts recording and never retains the loaded snapshot after producing its safe decision.

- [ ] **Step 4: Run coordinator and evaluator tests to verify GREEN**

Run:

```bash
swift test --disable-sandbox --filter 'RecordingPreflightCoordinatorTests|RecordingReadinessEvaluatorTests'
```

Expected: both suites pass.

- [ ] **Step 5: Commit Task 2**

```bash
git add Sources/RecorderApp/RecordingPreflight.swift Tests/RecorderAppTests/RecordingPreflightCoordinatorTests.swift
git commit -m "feat: fence recording preflight requests"
```

---

### Task 3: Manual Smart-Gated Start

**Files:**
- Modify: `Sources/RecorderApp/AppModel.swift:62-98, 268-312, 1109-1125, 1421-1628, 2643-2665`
- Modify: `Sources/RecorderApp/Capture/CapturePermission.swift:170-196`
- Modify: `Sources/RecorderApp/Storage/RecordingPendingStore.swift:47-119`
- Modify: `Tests/RecorderAppTests/AppModelScreenCaptureTests.swift:819-925`
- Modify: `Tests/RecorderAppTests/RecordingPendingStoreTests.swift`

**Interfaces:**
- Consumes: `RecordingPreflightCoordinator`, decision types, `storageCapacityCheck(for:)`, current meters, `recordingDestinationState`, and the existing `beginRecording` path.
- Produces: `AppModel.recordingPreflightState`, `AppModel.activeRecordingReadinessWarnings`, `confirmRecordingPreflight(requestID:)`, `cancelRecordingPreflight(requestID:)`, and `isRecordingPreflightWorking`.

- [ ] **Step 1: Add failing manual integration tests**

Add exact tests proving:

1. ready manual preflight calls the existing start once;
2. microphone silence produces a warning and zero source starts until Start Anyway;
3. Start Anyway starts exactly once for its matching request;
4. cancel starts nothing;
5. a stale warning request cannot start after microphone/capture/destination configuration changes;
6. destination unavailable warns but permits Start Anyway;
7. `.stop` storage blocks and preserves the existing `less than 256 MB` authoritative regression;
8. storage timeout/unknown blocks in preflight, while optional signal `.unavailable` warns;
9. the read-only preflight creates no pending session or publication item.
10. an already-owned start/stop lifecycle transition blocks without starting another source.

Name the AppModel tests exactly:

```text
testManualPreflightReadyStartsExistingPipeline
testManualPreflightWarningRequiresMatchingStartAnyway
testManualPreflightCancelStartsNothing
testManualPreflightStaleWarningCannotStartAfterConfigurationChange
testManualPreflightDestinationUnavailableCanStartAnyway
testManualPreflightCriticalStorageBlocksAndCreatesNothing
testManualPreflightCapacityUnavailableBlocksButSignalUnavailableWarns
testManualPreflightLifecycleBusyBlocks
```

Name the pending-store tests `testPreflightRootValidationIsReadOnly`, `testPreflightRootValidationRejectsMissingRootWithoutCreatingIt`, and `testPreflightRootValidationRejectsSymlink`.

The warning test should use the real model API:

```swift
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
```

- [ ] **Step 2: Run the exact new manual tests to verify RED**

Run:

```bash
swift test --disable-sandbox --filter 'AppModelScreenCaptureTests/testManualPreflight|RecordingPendingStoreTests/testPreflightRootValidation'
```

Expected: compile failures for missing AppModel preflight and pending-root readiness APIs.

- [ ] **Step 3: Assemble the snapshot without side effects**

Add a private `makeRecordingReadinessSnapshot(kind:storage:)` that maps:

- `resolvedCaptureSelection` to `.ready` or `.selectedApplicationDisconnected`;
- `isCaptureLifecycleWorking` to `.transitionOwned` or `.idle`;
- `recorder.systemLevel` / `micLevel` to `.detected` when not silent and `.silent` otherwise;
- missing current telemetry to `.unavailable` only when monitoring is not established;
- `selectedMicDevice != nil` to selection state;
- current permission, destination, and storage state directly.

Add `RecordingPendingStore.validatePreparedRootForPreflight()`. It must open the already-existing root with `O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC`, use `fstat` on that descriptor, and require `S_IFDIR`, `st_uid == geteuid()`, owner read/write/execute bits, and `(st_mode & 0o077) == 0`; always close the descriptor. It must not call `prepareRoot()`, create/chmod a directory, enumerate children, or create a session. Add tests proving a missing root remains missing, a symlink root is rejected, and a valid owner-only root remains byte-for-byte/entry-for-entry unchanged.

The AppModel storage loader first calls that read-only method, then calls the existing detached capacity provider and `RecordingStoragePolicy`; it does not call `RecordingPendingStore.createSession`, write a probe, or mutate publication state. Map root validation failure to `.localAdmissionUnavailable` and capacity lookup failure to `.capacityUnavailable`.

- [ ] **Step 4: Route manual Start through preflight**

Keep Stop and takeover behavior first in `startOrStop()`. For a new manual start:

```swift
func startOrStop() {
    if recorder.isRecording {
        stopCaptureLifecycle(playAfterStop: false)
        return
    }
    if takeOverPendingAutomaticRecordingStart() { return }
    beginManualRecordingPreflight()
}
```

`beginManualRecordingPreflight()` launches one MainActor task, performs the existing permission request because Start is an explicit user action, then calls the coordinator. `.ready` calls a private `startPreflightApprovedRecording(ownership: .manual, warnings: [])`; `.warning` and `.blocked` only publish state/status. Start Anyway validates `requestID` through `acceptWarning`, copies that request's safe issues into `activeRecordingReadinessWarnings`, then calls the same approved-start method. Cancel validates the request and starts nothing. A fresh request clears the prior current-session warnings; stop/shutdown clear them after the session ends.

The approved-start method is the only new path that calls:

```swift
teamsAutoMeetingCoordinator.manualRecordingStarted()
beginRecording(ownership: .manual, requestPermissions: false)
```

Do not remove `prepareStorageForNewRecording`; it remains the authoritative second check immediately before `recorder.start`.

- [ ] **Step 5: Preserve microphone permission while downgrading missing selection**

Change `CaptureReadiness.evaluate` to receive `microphonePermissionGranted` instead of `microphoneAvailable`. It still blocks denied/not-determined microphone permission, but it no longer blocks solely because `selectedMicDevice` is nil. AppModel passes `microphonePermission == .granted`; the pure preflight evaluator owns the missing-selection warning.

Update the focused `CaptureReadiness` tests rather than deleting them.

- [ ] **Step 6: Invalidate warning identity on relevant configuration changes**

Call one private `invalidateRecordingPreflight()` from existing microphone selection, capture selection/mode, destination selection, permission refresh, shutdown, and stop paths. Do not invalidate for meter changes; changing silence into signal must not create request churn.

- [ ] **Step 7: Run focused manual tests**

Run:

```bash
swift test --disable-sandbox --filter 'RecordingReadiness|AppModelScreenCaptureTests/testManualPreflight|AppModelScreenCaptureTests/testPreflight|AppModelScreenCaptureTests/testProviderErrorWarnsButAllowsRecording'
```

Expected: new tests plus the directly affected existing storage tests pass.

- [ ] **Step 8: Commit Task 3**

```bash
git add Sources/RecorderApp/AppModel.swift Sources/RecorderApp/Capture/CapturePermission.swift Sources/RecorderApp/Storage/RecordingPendingStore.swift Tests/RecorderAppTests/AppModelScreenCaptureTests.swift Tests/RecorderAppTests/RecordingPendingStoreTests.swift
git commit -m "feat: smart gate manual recording starts"
```

---

### Task 4: Automatic Preflight and Blocked Re-arm

**Files:**
- Modify: `Sources/RecorderApp/AppModel.swift:690-717, 1462-1628, 2155-2175`
- Modify: `Sources/RecorderApp/Teams/TeamsAutoMeetingCoordinator.swift:125-180`
- Modify: `Sources/RecorderApp/Views/TeamsAutoMeetingCountdownPanel.swift:76-104`
- Modify: `Tests/RecorderAppTests/AppModelTeamsAutoMeetingTests.swift:171-205, 350-410`
- Modify: `Tests/RecorderAppTests/TeamsAutoMeetingCoordinatorTests.swift:57-115, 415-450`
- Modify: `Tests/RecorderAppTests/TeamsAutoMeetingPresentationTests.swift:110-140`

**Interfaces:**
- Consumes: Task 3 AppModel preflight assembly and existing `.startRecording` command.
- Produces: automatic warning-through-start, blocked/no-loop behavior, and Re-arm from `.startBlocked` only.

- [ ] **Step 1: Write failing automatic integration and coordinator tests**

Add tests proving:

- automatic ready starts once;
- automatic signal/destination warnings start once without Start Anyway and remain available as current-session warnings;
- local storage critical blocks with source start count zero;
- repeated in-meeting `true` does not retry a blocked start;
- meeting end cancels an in-flight automatic preflight and late completion cannot start;
- `rearmCurrentMeeting()` accepts `.startBlocked` while enabled/in-meeting and creates exactly one fresh countdown;
- Re-arm remains false for `.startFailed`, `.automaticRecording`, disabled, or meeting-ended states.

Name the integration tests exactly:

```text
testAutomaticPreflightReadyStartsOnce
testAutomaticPreflightWarningStartsWithoutConfirmation
testAutomaticPreflightCriticalStorageBlocksWithoutRetryLoop
testAutomaticPreflightMeetingEndCancelsLateCompletion
```

Name the coordinator tests `testRearmCurrentMeetingAcceptsStartBlockedOnce` and `testRearmCurrentMeetingRejectsStartFailedRecordingDisabledAndEndedStates`; name the presentation test `testStartBlockedShowsRearmButStartFailedDoesNot`.

- [ ] **Step 2: Run the exact new automatic tests to verify RED**

Run:

```bash
swift test --disable-sandbox --filter 'AppModelTeamsAutoMeetingTests/testAutomaticPreflight|TeamsAutoMeetingCoordinatorTests/testRearmCurrentMeeting|TeamsAutoMeetingPresentationTests/testStartBlockedShowsRearmButStartFailedDoesNot'
```

Expected: compile failures for missing shared preflight integration and failures because blocked Re-arm currently returns false.

- [ ] **Step 3: Route the automatic command through the shared evaluator**

Replace only the `.startRecording` command branch:

```swift
case .startRecording:
    self.beginAutomaticRecordingPreflight()
```

Automatic preflight does not request permissions. On `.ready`, begin the existing automatic recording with an empty warning list. On `.warning`, copy only the safe issues into `activeRecordingReadinessWarnings` and begin the same automatic recording. On `.blocked`, call `automaticStartBlocked` with the first safe message and start nothing. `.cancelAutomaticStart` invalidates both a pending preflight and an existing recording attempt.

- [ ] **Step 4: Extend blocked Re-arm without broadening failures**

Update `rearmCurrentMeeting()` so its allowed state predicate is:

```swift
let canRearm: Bool
switch state {
case .suppressedUntilMeetingEnd, .startBlocked:
    canRearm = true
default:
    canRearm = false
}
guard enabled, meetingPresent, canRearm else { return false }
```

On acceptance, call the existing `beginTimer(.start, seconds:)`. Do not accept `.startFailed`; arbitrary writer/capture failures need a new meeting or explicit future recovery design.

Update `TeamsAutoMeetingPresentation.make` so `.startBlocked` has `showsRearmNow == true` and `.startFailed` remains false.

- [ ] **Step 5: Run focused automatic tests**

Run:

```bash
swift test --disable-sandbox --filter 'TeamsAutoMeetingCoordinatorTests|TeamsAutoMeetingPresentationTests|AppModelTeamsAutoMeetingTests/testAutomaticPreflight|AppModelTeamsAutoMeetingTests/testFalseDuringBlockedStoragePreflightCannotLeaveLateRecording'
```

Expected: all directly affected automatic tests pass.

- [ ] **Step 6: Commit Task 4**

```bash
git add Sources/RecorderApp/AppModel.swift Sources/RecorderApp/Teams/TeamsAutoMeetingCoordinator.swift Sources/RecorderApp/Views/TeamsAutoMeetingCountdownPanel.swift Tests/RecorderAppTests/AppModelTeamsAutoMeetingTests.swift Tests/RecorderAppTests/TeamsAutoMeetingCoordinatorTests.swift Tests/RecorderAppTests/TeamsAutoMeetingPresentationTests.swift
git commit -m "feat: preflight automatic meeting recording"
```

---

### Task 5: Inline Record-page Readiness UI

**Files:**
- Create: `Sources/RecorderApp/UI/RecordingReadinessPresentation.swift`
- Create: `Tests/RecorderAppTests/RecordingReadinessPresentationTests.swift`
- Modify: `Sources/RecorderApp/UI/RecorderActionID.swift:1-80, all`
- Modify: `Sources/RecorderApp/UI/RecordDashboardPresentation.swift:3-35`
- Modify: `Sources/RecorderApp/UI/RecordDashboardView.swift:1-150, 320-365`
- Modify: `Tests/RecorderAppTests/RecordDashboardPresentationTests.swift`
- Modify: `Tests/RecorderAppTests/RecorderWorkspaceRenderTests.swift`

**Interfaces:**
- Consumes: `AppModel.recordingPreflightState`, `activeRecordingReadinessWarnings`, confirm/cancel methods, existing capture settings/output-folder actions.
- Produces: `RecordingReadinessPresentation.make(state:)` and stable AX IDs.

- [ ] **Step 1: Write failing pure presentation tests**

Define expected exact projections:

```swift
XCTAssertEqual(
    RecordingReadinessPresentation.make(state: .idle),
    .init(title: "Ready to record", tone: .ready, issues: [], requestID: nil,
          showsStartAnyway: false, showsCancel: false)
)
XCTAssertEqual(
    RecordingReadinessPresentation.make(state: .checking(request)),
    .init(title: "Checking recording readiness…", tone: .checking, issues: [],
          requestID: request.id, showsStartAnyway: false, showsCancel: true)
)
```

Define `RecordingReadinessIssuePresentation` with `message: String` and `repairAction: RecordingReadinessRepairAction?`. Warning must project `Ready with warnings`, both Start Anyway and Cancel, and every safe issue in source order. Blocked must project `Cannot record safely`, no Start Anyway, Cancel/dismiss available, and every safe issue in source order. This preserves at most one corrective action per issue rather than collapsing several issues behind one unrelated action.

- [ ] **Step 2: Run pure presentation tests to verify RED**

Run:

```bash
swift test --disable-sandbox --filter RecordingReadinessPresentationTests
```

Expected: compile failure for missing presentation.

- [ ] **Step 3: Implement the pure presentation and identifiers**

Add identifiers:

```swift
static let recordingReadiness = "recorder.recording-readiness"
static let recordingPreflightStartAnyway = "recorder.action.preflight-start-anyway"
static let recordingPreflightCancel = "recorder.action.preflight-cancel"
static let recordingLiveWarning = "recorder.recording-live-warning"
```

Append all four exactly once to `RecorderActionID.all`. Implement the pure presentation with `Tone.ready/checking/warning/blocked` and no model reference.

- [ ] **Step 4: Write failing mounted Record-page tests**

Add focused tests that mount the real Record page and verify:

- idle title and readiness root ID;
- checking disables the main Start control;
- warning renders safe messages and exact Start Anyway/Cancel IDs;
- clicking Start Anyway passes the captured request ID once;
- cancel starts nothing and restores idle;
- blocked renders no Start Anyway and exposes each issue's correct existing repair action;
- no path/UID/raw-error sentinel appears in rendered text.
- after Start Anyway or automatic warning-through-start, the Record page continues to show the safe current-session warning while recording.

- [ ] **Step 5: Implement the inline readiness card**

Place `RecordDashboardReadiness` after `RecordDashboardHeader` and before capture/publication banners. Healthy state is one compact label. Checking uses the existing indeterminate visual style. Warning/blocked states render each issue with at most its own one repair button, mapped to the existing Settings, Refresh Capture, microphone picker, or output-folder action. Start Anyway and Cancel capture `presentation.requestID`; they must not query a later request ID at action time.

Update `RecordDashboardPresentation.make` so `startStopDisabled` is true while preflight is checking or waiting for warning confirmation, but Stop remains available when recording.

- [ ] **Step 6: Run UI-focused tests**

Run:

```bash
swift test --disable-sandbox --filter 'RecordingReadinessPresentationTests|RecordDashboardPresentationTests|RecorderWorkspaceRenderTests/testRecordingReadiness'
```

Expected: pure and mounted tests pass.

- [ ] **Step 7: Commit Task 5**

```bash
git add Sources/RecorderApp/UI/RecordingReadinessPresentation.swift Sources/RecorderApp/UI/RecorderActionID.swift Sources/RecorderApp/UI/RecordDashboardPresentation.swift Sources/RecorderApp/UI/RecordDashboardView.swift Tests/RecorderAppTests/RecordingReadinessPresentationTests.swift Tests/RecorderAppTests/RecordDashboardPresentationTests.swift Tests/RecorderAppTests/RecorderWorkspaceRenderTests.swift
git commit -m "feat: show recording readiness inline"
```

---

### Task 6: Sustained Live-health Warnings and Collapsed Privacy

**Files:**
- Create: `Sources/RecorderApp/RecordingLiveHealth.swift`
- Create: `Tests/RecorderAppTests/RecordingLiveHealthTests.swift`
- Modify: `Sources/RecorderApp/RecordingEngine.swift:112-152, 556-575, 1102-1115`
- Modify: `Sources/RecorderApp/AppModel.swift:84-100, 205-255, 306-315, 1590-1620, 2517-2555, 2667-2735`
- Modify: `Sources/RecorderApp/Views/RecordingControllerPresentation.swift`
- Modify: `Sources/RecorderApp/Views/RecordingControllerPanel.swift:1-45, 285-455`
- Modify: `Tests/RecorderAppTests/RecordingEngineStateTests.swift`
- Modify: `Tests/RecorderAppTests/RecordingControllerPresentationTests.swift`
- Modify: `Tests/RecorderAppTests/RecordingControllerRenderTests.swift`

**Interfaces:**
- Consumes: engine levels, connection/mute state, recording epoch, and clipping count.
- Produces: `RecordingLiveHealthTracker.update(_:)`, `AppModel.liveRecordingWarnings`, and one safe expanded-panel warning string.

- [ ] **Step 1: Write failing pure live-health tests**

Use an explicit clock and no sleeps. Cover:

- silence at 9.999 seconds: no warning;
- silence at exactly 10 seconds: the expected input warning;
- detected signal resets the continuous-silence interval;
- muted microphone suppresses mic silence;
- a mode not expecting an input suppresses that warning;
- clipping counts 0–2: no clipping warning;
- clipping count 3: `Input may be too loud`;
- recording epoch change resets all intervals and clipping presentation.

The tracker input is:

```swift
struct RecordingLiveHealthInput: Equatable {
    let recordingEpoch: UInt64?
    let now: Date
    let expectsSystemAudio: Bool
    let expectsMicrophone: Bool
    let systemLevel: LevelSnapshot
    let microphoneLevel: LevelSnapshot
    let microphoneMuted: Bool
    let clippingEvents: Int
}
```

The output types are exact and contain no dynamic payload:

```swift
enum RecordingLiveHealthWarningCode: Equatable {
    case systemAudioSilent
    case microphoneSilent
    case clipping
}

struct RecordingLiveHealthWarning: Equatable {
    let code: RecordingLiveHealthWarningCode
    let message: String
}
```

Use fixed messages `No system-audio signal has been detected for 10 seconds.`, `No microphone signal has been detected for 10 seconds.`, and `Input may be too loud`.

- [ ] **Step 2: Run live-health tests to verify RED**

Run:

```bash
swift test --disable-sandbox --filter RecordingLiveHealthTests
```

Expected: compile failure for missing tracker.

- [ ] **Step 3: Implement the in-memory tracker**

`RecordingLiveHealthTracker` stores only epoch plus `Date?` silent-since values. It returns a fixed array of `RecordingLiveHealthWarning` codes/messages; no paths/errors are accepted. Reset when epoch is nil/different. Use `>= 10` seconds and `clippingEvents >= 3` exactly.

- [ ] **Step 4: Expose only the engine clipping count needed by the tracker**

Add:

```swift
@Published private(set) var clippingEventCount = 0
var currentRecordingEpoch: UInt64? { recordingEpoch }
```

Reset the clipping count when `currentHealth` resets at recording start. In `updateHealth`, after incrementing `currentHealth.clippingEvents`, assign the current count. `currentRecordingEpoch` is a read-only scalar identity for in-memory warning resets. Do not expose or make mutable the full private health report.

Add a focused engine regression proving reset on the next recording and increment only from clipping snapshots.

- [ ] **Step 5: Run a one-second AppModel tracker task per recording epoch**

Inject `recordingHealthTick: @Sendable () async -> Void`, defaulting to `{ try? await Task.sleep(for: .seconds(1)) }`. Start one task only after authoritative recording start succeeds. Each tick updates the tracker and publishes `[RecordingLiveHealthWarning]`. Stop/shutdown/epoch replacement cancels the task and clears warnings. Do not reuse the 15-second storage ticker.

- [ ] **Step 6: Project one warning into expanded floating content**

Add `healthWarningText: String?` to `RecordingControllerSnapshot` and `RecordingControllerPresentation`. Populate it from `model.liveRecordingWarnings.first?.message`. Render it in expanded content with `RecorderActionID.recordingLiveWarning`.

Do not reference `healthWarningText` anywhere in the collapsed branch. Keep its exact `Running` text, size, IDs, absence of red indicator, and existing toggle behavior unchanged.

- [ ] **Step 7: Run focused health/panel tests**

Run:

```bash
swift test --disable-sandbox --filter 'RecordingLiveHealthTests|RecordingEngineStateTests/testClippingEventCount|RecordingControllerPresentationTests|RecordingControllerRenderTests'
```

Expected: tracker, engine, expanded warning, and collapsed privacy tests pass.

- [ ] **Step 8: Commit Task 6**

```bash
git add Sources/RecorderApp/RecordingLiveHealth.swift Sources/RecorderApp/RecordingEngine.swift Sources/RecorderApp/AppModel.swift Sources/RecorderApp/Views/RecordingControllerPresentation.swift Sources/RecorderApp/Views/RecordingControllerPanel.swift Tests/RecorderAppTests/RecordingLiveHealthTests.swift Tests/RecorderAppTests/RecordingEngineStateTests.swift Tests/RecorderAppTests/RecordingControllerPresentationTests.swift Tests/RecorderAppTests/RecordingControllerRenderTests.swift
git commit -m "feat: warn about sustained recording health issues"
```

---

### Task 7: Plain-language Final State, Focused Integration, and UAT

**Files:**
- Modify: `Sources/RecorderApp/AppModel.swift:2280-2400`
- Modify: `Sources/RecorderApp/UI/RecordDashboardView.swift:145-195, 400-455`
- Modify: `Tests/RecorderAppTests/AppModelRecordingPublicationTests.swift`
- Modify: `Tests/RecorderAppTests/RecorderWorkspaceRenderTests.swift`
- Create: `docs/testing/2026-08-23-smart-recording-preflight-uat.md`

**Interfaces:**
- Consumes: existing `RecordingPublicationPresentation`, publication completion, Recovery actions, Health report, and all prior tasks.
- Produces: exact locally-saved/publishing/published/waiting/attention copy and release evidence.

- [ ] **Step 1: Write failing final-state projection tests**

Assert these exact states without raw health/error/path interpolation:

```swift
local finalization completed -> "Saved locally"
active publication            -> "Publishing to \(safeDestinationLabel)"
successful completion         -> "Published"
waitingCount > 0              -> "Saved locally — waiting for destination"
needsAttentionCount > 0       -> "Saved locally — needs attention"
```

Retain detailed `RecordingHealthReport` on the Health page rather than appending its summary to `Published`.

Name the tests exactly:

```text
testPlainLanguageStatusShowsSavedLocallyAfterFinalization
testPlainLanguageStatusShowsSafeDestinationLabelWhilePublishing
testPlainLanguageStatusShowsPublishedAfterVerifiedCompletion
testPlainLanguageStatusDistinguishesWaitingAndNeedsAttention
testPlainLanguageStatusExcludesHealthRawErrorAndPathSentinels
```

- [ ] **Step 2: Run exact final-state tests to verify RED**

Run:

```bash
swift test --disable-sandbox --filter 'AppModelRecordingPublicationTests/testPlainLanguageStatus'
```

Expected: the tests execute and fail because the current strings differ.

- [ ] **Step 3: Implement the minimal copy mapping**

Update `projectRecordingPublicationStatus` and successful completion status only. Do not change coordinator states, retry rules, cleanup, manifests, destination labels, or Health data.

- [ ] **Step 4: Run the bounded affected gate once**

Run one combined focused filter:

```bash
swift test --disable-sandbox --filter 'RecordingReadiness|RecordingPreflight|RecordingLiveHealth|RecordDashboardPresentationTests|TeamsAutoMeetingCoordinatorTests|TeamsAutoMeetingPresentationTests|AppModelScreenCaptureTests/testManualPreflight|AppModelScreenCaptureTests/testPreflight|AppModelTeamsAutoMeetingTests/testAutomaticPreflight|RecordingControllerPresentationTests|RecordingControllerRenderTests|AppModelRecordingPublicationTests/testPlainLanguage|RecorderWorkspaceRenderTests/testRecordingReadiness'
```

Expected: all selected tests pass. Record the exact executed count; do not claim unselected suites.

- [ ] **Step 5: Build one staging candidate**

Read and validate the installed staging build number, derive the next integer, and run exactly one release build. If the installed app or numeric build value is missing, stop and report the blocker rather than guessing:

```bash
LMR_STAGING_PLIST="/Applications/Local Meeting Recorder Staging.app/Contents/Info.plist"
test -f "$LMR_STAGING_PLIST"
LMR_CURRENT_BUILD=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$LMR_STAGING_PLIST")
case "$LMR_CURRENT_BUILD" in
  ''|*[!0-9]*) echo "Invalid installed staging build: $LMR_CURRENT_BUILD" >&2; exit 1 ;;
esac
LMR_PREFLIGHT_BUILD=$((LMR_CURRENT_BUILD + 1))

CLANG_MODULE_CACHE_PATH=/tmp/recorder-preflight-clang-cache \
SWIFTPM_MODULECACHE_OVERRIDE=/tmp/recorder-preflight-swiftpm-cache \
scripts/build-app.sh \
  --configuration release \
  --version 0.2.0 \
  --build-number "$LMR_PREFLIGHT_BUILD" \
  --bundle-id local.meeting.recorder.staging \
  --bundle-name "Local Meeting Recorder Staging" \
  --sign ad-hoc

scripts/verify-app-bundle.sh \
  "build/Local Meeting Recorder Staging.app" \
  local.meeting.recorder.staging 0.2.0 "$LMR_PREFLIGHT_BUILD" ad-hoc

codesign --verify --deep --strict \
  "build/Local Meeting Recorder Staging.app"
```

Record `LMR_PREFLIGHT_BUILD` as a concrete integer in the UAT document. Leave the verified bundle in `build/`; do not install it over the current staging app in this task without separate explicit approval.

- [ ] **Step 6: Perform bounded GUI UAT without destructive recovery actions**

Record PASS/FAIL for:

1. healthy manual Start reaches recording after one action;
2. manual audio warning waits for Start Anyway;
3. Cancel starts nothing;
4. destination unavailable warns while local recording remains possible;
5. the automated critical-local-storage fixture evidence shows a block and zero session creation; do not manipulate the live startup volume to reproduce disk exhaustion;
6. automatic warning starts, automatic blocker stays blocked, and Re-arm uses a fresh countdown;
7. expanded panel shows a sustained warning;
8. collapsed panel shows only `Running` and no red dot/detail;
9. Stop shows the locally-saved/publication state sequence;
10. Recovery actions remain visible, but do not invoke Retry/delete/move during this UAT.

Write exact build, macOS version, bundle ID, permission state, selected microphone, output destination label, and any blocked manual steps to the UAT file. Never infer signal health from a playable file alone.

- [ ] **Step 7: Commit Task 7**

```bash
git add Sources/RecorderApp/AppModel.swift Sources/RecorderApp/UI/RecordDashboardView.swift Tests/RecorderAppTests/AppModelRecordingPublicationTests.swift Tests/RecorderAppTests/RecorderWorkspaceRenderTests.swift docs/testing/2026-08-23-smart-recording-preflight-uat.md
git commit -m "feat: complete smart recording preflight"
```

- [ ] **Step 8: Final scope and whitespace review**

Run:

```bash
git diff --check 0a847b2..HEAD
git status --short
```

Confirm every tracked change belongs to Tasks 1–7, no user-owned dirty/untracked file was staged, no provider/transport/storage-security implementation changed, and no full-suite claim appears in the handoff.
