# Smart Recording Preflight Design

## Status

Approved direction on 2026-08-23. The user selected Smart gating for both
manual and automatic recording.

## Context

Local Meeting Recorder already finalizes recordings under an owner-only local
pending root, publishes verified sessions to the selected destination, exposes
recording health, and retains failed publication work in Recovery. The missing
piece is a single user-facing readiness decision before capture starts and a
plain-language explanation when capture or publication needs attention.

Today, permission, microphone, signal, storage, and destination information is
available in different parts of the application. A user can therefore start a
recording without knowing whether the selected microphone is usable, or
mistake an unavailable OneDrive destination for an inability to record safely.
The design must improve confidence without making temporary silence or cloud
availability a reason to miss a meeting.

## Goals

1. Evaluate whether a manual or automatic recording can start safely.
2. Block only conditions that prevent capture from being finalized locally.
3. Treat audio-signal and destination problems as actionable warnings when a
   locally safe recording remains possible.
4. Reuse the existing capture, health, storage-policy, publication, Recovery,
   and Re-arm boundaries rather than creating a second recording pipeline.
5. Explain recording and publication state in plain language.
6. Preserve the privacy behavior of collapsed floating panels.

## Non-goals

- Adding a new recording format, capture engine, audio meter, or cloud API.
- Automatically changing the selected microphone.
- Uploading data, contacting an AI provider, or changing Privacy Mode.
- Adding background notifications that can reveal recording while the user is
  sharing the screen.
- Changing publication identity, retention, manifest, or Recovery security
  rules.
- Adding Developer ID signing, notarization, App Sandbox, or update delivery.

## Considered Approaches

### 1. Inline Smart Preflight — selected

Keep a compact readiness summary on the Record page. A manual Start evaluates
readiness for up to two seconds. Ready starts immediately; warnings require an
explicit Start Anyway; blockers prevent the start and show one corrective
action. Automatic recording uses the same evaluator, starts through warnings,
and uses the existing Re-arm flow for blockers.

This keeps decisions visible, avoids a modal on every recording, and does not
make OneDrive availability part of capture safety.

### 2. Modal confirmation before every recording

A modal is highly visible but adds friction even when the application is
healthy. It also does not fit automatic recording, which has no user waiting to
confirm the dialog.

### 3. Background checks with warning-only UI

This has the least friction but cannot stop a start when the local pending root
is unwritable or the capture engine cannot create a safe session. It would
continue producing avoidable failed or empty attempts.

## Architecture

### Readiness snapshot

`RecordingReadinessEvaluator` is a pure decision boundary. It receives a
snapshot of existing application state and returns a typed result; it performs
no UI, capture, filesystem mutation, publication, or permission request.

Inputs are limited to:

- requested start kind: manual or automatic;
- capture mode and whether microphone/system audio are expected;
- current screen/system-audio and microphone permission states;
- selected microphone and the latest available input-monitor observation;
- capture-source availability and current recording lifecycle state;
- a read-only local pending-root readiness result and the existing
  storage-policy result;
- selected publication destination state;
- generation and request identity used to reject stale results.

The result is one of:

- `ready`;
- `warning([RecordingReadinessIssue])`;
- `blocked([RecordingReadinessIssue])`.

Each issue has a fixed, non-sensitive code, severity, plain-language message,
and optional existing action identifier. It never contains a filesystem path,
device UID, raw error, provider content, or recording metadata.

### Preflight coordinator

`RecordingPreflightCoordinator` takes one current snapshot, evaluates bounded
checks, and owns a monotonically increasing generation. A new request, cancel,
capture start, stop, or relevant configuration change invalidates older
results. UI actions carry the request identity so Start Anyway cannot apply to
a newer microphone, capture mode, or destination state.

The coordinator has a two-second overall deadline:

- inability to establish local pending-root or capture admission before the
  deadline is blocked;
- unavailable nonessential signal telemetry becomes a warning;
- destination access remains a warning because publication follows local
  finalization.

Immediately before capture starts, the existing recording-start path still
performs its authoritative permission, lifecycle, local session creation, and
storage checks. Preflight is an explanation and early gate, not a replacement
for those safety checks.

The pending-root readiness check opens and validates the existing trusted root
and queries free space. It does not create a session, temporary probe, media
file, or manifest entry. Only the authoritative start path may admit a new
session.

### Persistence and privacy

The current request, generation, signal observations, and issues are held in
memory only. Preflight introduces no new defaults key, log, metadata field, or
diagnostic payload. Post-session Health continues to use its existing typed
report; preflight does not copy a path, device UID, raw error, or signal sample
into durable state.

### Existing boundaries remain authoritative

- `RecordingEngine` continues to own start, stop, capture source, writers, and
  local finalization.
- `RecordingStoragePolicy` continues to own low-space warning, video-disable,
  and safe-stop thresholds. Preflight projects that result instead of defining
  new byte thresholds.
- Existing microphone and system-audio meters supply observations; preflight
  does not open a second audio stream.
- `RecordingPublicationCoordinator` continues to publish only finalized local
  sessions and retain failures.
- Recovery remains the only owner of retry/open-local/restore-folder actions.
- Recording Health remains the detailed post-session evidence source.

## Decision Rules

### Blocking issues

A start is blocked only when a locally finalized recording cannot be safely
attempted:

- a permission required by the selected capture mode is denied or restricted;
- the capture source is unavailable or another lifecycle transition already
  owns start/stop;
- the local pending root cannot admit a new direct session;
- the existing storage policy reports critically low space or cannot establish
  a safe local writer;
- the authoritative recording-start path rejects the request.

The selected OneDrive/destination folder being offline, stale, or unavailable
is never a capture blocker while local pending admission remains safe.

### Warning issues

Warnings allow a locally safe recording:

- no microphone is selected when microphone audio is expected;
- the selected microphone has no observable signal;
- system audio is disconnected or has no observable signal when expected;
- destination access is unavailable and publication will wait;
- storage policy reports a noncritical warning;
- optional signal telemetry did not become available within the deadline.

Silence alone is not proof of failure. The message says that no signal was
observed, not that the device is broken.

### Capture-mode interpretation

- A face-to-face/manual microphone recording may proceed when no system-audio
  signal is observed. The current capture engine still requires Screen &
  System Audio permission to establish its ScreenCaptureKit session; changing
  that engine boundary is outside this design.
- A meeting capture that expects system audio warns when it is disconnected or
  silent, but may still proceed.
- A mode that does not request microphone audio does not warn about microphone
  selection or silence.

## User Experience

### Record page

A compact inline readiness area displays one of:

- `Ready to record`;
- `Ready with warnings`;
- `Cannot record safely`;
- `Checking recording readiness…`.

Healthy state stays compact. Warning and blocked states expand only enough to
show the issues and one primary corrective action per issue. Existing Settings,
Refresh Capture, choose-microphone, choose-folder, Retry Now, and Open Local
Copies actions are reused where applicable.

### Manual start

1. Start transitions the readiness area to Checking.
2. `ready` continues directly into the existing start path.
3. `warning` shows the warning list with Start Anyway and Cancel.
4. Start Anyway is accepted only for the same current request identity and
   immediately re-enters the authoritative start path.
5. `blocked` leaves recording stopped and shows the most direct repair action.

There is no modal dialog and no automatic permission click.

### Automatic start

Automatic meeting start invokes the same evaluator:

- `ready` starts normally;
- `warning` starts automatically and records the warnings for current-session
  presentation;
- `blocked` does not start or repeatedly retry during the same meeting.

The automatic coordinator remains armed for future meetings. The current
meeting enters the existing suppressed/blocked presentation and exposes Re-arm
Now after the user fixes the cause. Re-arm creates a fresh readiness request;
it never reuses a stale result.

### During recording

The application projects existing live levels and recording-health counters:

- no expected microphone or system-audio signal for ten continuous seconds
  produces a nonblocking warning;
- three or more clipping events in the current session are summarized as
  `Input may be too loud` without changing microphone gain;
- existing storage-policy escalation may disable video or safely stop capture;
- a safe stop retains the finalized local session for publication or Recovery.

These warnings do not create OS notifications. Expanded recording panels may
show them. A collapsed floating panel remains the existing privacy-preserving
`Running` presentation with no red dot, health text, recording title, or new
warning detail.

### After recording

The Record page uses a plain-language state sequence:

- `Saved locally`;
- `Publishing to <destination label>`;
- `Published`;
- `Saved locally — waiting for destination`;
- `Saved locally — needs attention`.

Failure presentations use the coordinator's safe category and point to an
existing action. They do not expose raw errors or paths. Recovery continues to
show retained counts and owns Retry Now, Open Local Copies, and Restore Folder
Access. Health translates current-session evidence into short findings such as
no microphone signal, no system audio, clipping, or late frames; it does not
claim that a playable file is healthy when evidence says otherwise.

## Error Handling

- Stale preflight completions are ignored by generation and request identity.
- Cancellation returns the UI to the latest idle readiness projection.
- A preflight internal error fails closed only for local admission/capture
  safety; optional telemetry errors become warnings.
- If preflight says ready but authoritative start fails, the start failure wins
  and is shown as blocked without creating a second retry loop.
- Publication errors never rewrite capture health and never delete the retained
  local source before existing verification succeeds.

## Testing

Focused automated coverage will include:

1. A pure decision table for blocking, warning, ready, and capture-mode cases.
2. Manual ready, warning/Start Anyway, cancel, blocked, timeout, and stale
   request identity paths.
3. Automatic ready, warning-start, blocked/suppressed, and Re-arm paths.
4. Proof that destination unavailability warns but local admission failure
   blocks.
5. Proof that preflight does not create a session, start capture, request an OS
   permission, change a microphone, or contact a provider.
6. Render/accessibility coverage for the compact states and corrective actions.
7. During-recording sustained-signal warning projection and collapsed-panel
   privacy regression coverage.
8. Post-recording mapping to existing publication, Recovery, and Health states.

Testing remains bounded to the evaluator, affected coordinators, AppModel
projection, Record page, and floating-panel privacy contract. It does not rerun
unrelated transcription, meeting-intelligence, virtual-microphone, or full UI
suites unless compilation or a directly shared boundary requires it.

## Acceptance Criteria

- A healthy manual start reaches recording after one Start action.
- A warning manual start never begins until the user chooses Start Anyway.
- Automatic recording starts through warnings but not through blockers.
- An offline destination never prevents a locally safe recording.
- An unwritable/critically full pending root never starts capture.
- A blocked automatic meeting does not loop and can be retried through Re-arm
  Now after the condition is fixed.
- Expanded UI explains current issues; collapsed panels reveal only `Running`.
- Final state clearly distinguishes locally retained, publishing, published,
  and needs-attention recordings.
