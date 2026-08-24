# Configurable Live Transcript Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add an opt-in live transcript during recording with configurable Local, Hybrid, and Cloud modes, anonymous speaker labels with manual rename, one translated language, local confirmed-segment recovery, and final full-file transcription remaining canonical.

**Architecture:** `RecordingEngine` exposes a bounded, non-blocking audio tap to a dedicated `LiveTranscriptCoordinator`. The coordinator owns one recording epoch, provider sessions, tentative/confirmed segment reduction, privacy cancellation, and descriptor-bound draft persistence. `AppModel` remains the sole lifecycle/UI owner, resolves Settings defaults plus one-session Preflight overrides, and presents a separate resizable transcript window. The Local adapter talks directly to the documented WhisperLiveKit v0.2.23+ native `/asr` WebSocket protocol; provider adapters otherwise depend on typed app-owned protocols. No provider SDK, Python runtime, model, FFmpeg binary, Teams roster, or Teams Accessibility integration is bundled.

**Tech Stack:** Swift 5.9, Swift Concurrency, Combine, SwiftUI/AppKit, URLSession WebSocket, existing Keychain-backed `SecureValueStoring`, descriptor-relative POSIX storage, XCTest, Swift Package Manager.

## Global Constraints

- Do not start implementation in the current shared worktree while Smart Recording Preflight changes remain uncommitted in `AppModel.swift` or its tests. Finish that owner task first or execute this plan in an isolated Git worktree.
- The feature defaults to disabled. A live-transcript failure, timeout, disconnect, provider error, or persistence error never blocks, stops, delays, or changes the recording media path.
- Settings define defaults; the recording Preflight may override enabled state, mode, source language, and target language for that recording only.
- Supported source choices are exactly Auto, Cantonese, English, and Mandarin. One target translation may be selected from Traditional Chinese, English, or Simplified Chinese; source text always remains visible.
- Modes are exact: Local performs recognition, diarization, and translation through a user-configured loopback WhisperLiveKit v0.2.23+ service; Hybrid sends audio only to that loopback service and sends confirmed text only to a separately configured cloud translator; Cloud sends audio to a separately configured `wss` WhisperLiveKit-compatible streaming provider.
- Local mode accepts loopback hosts only. Hybrid never sends audio, sample timing, speaker tokens, device metadata, meeting metadata, or recording identifiers to the translation provider.
- Privacy Mode immediately cancels and generation-fences Hybrid's third-party translation and Cloud streaming, leaves Local processing and Hybrid's loopback original-text stream eligible, and never resumes cancelled third-party work merely because Privacy Mode is later disabled.
- Speaker labels begin as `You`, `Speaker 2`, `Speaker 3`, and so on. Manual names are stored locally and are never sourced from Teams, Microsoft Graph, window titles, Accessibility, chat, or participant rosters.
- Tentative segments are memory-only. Confirmed segments and speaker-name mappings are persisted owner-only under the retained local pending-session descriptor. No path, bookmark, token, provider raw payload, or raw error is persisted.
- Do not log transcript/translation text, speaker tokens/names, audio, endpoints, credentials, paths, meeting/session identifiers, or provider payloads. Any new diagnostic is a fixed enum plus bounded counts/durations only.
- Closing or hiding the transcript window does not stop transcription. The window does not claim to be hidden from third-party whole-screen sharing.
- Final full-file transcription remains canonical. Live output is a recoverable draft and supplies only safe speaker/timing companion metadata after final transcription succeeds.
- Do not change the Windows branch, Windows source, release signing, entitlements, App Sandbox posture, virtual microphone, Teams automation, recording format, or publication protocol.
- Use focused tests only. Do not run the full Swift suite. Run one bounded affected-suite gate and one release build after all tasks are green.
- Do not overwrite the staging app, reinstall the CLI, push GitHub, or create a release without separate explicit approval at execution time.

---

## File Structure

### New files

- `Sources/RecorderApp/LiveTranscript/LiveTranscriptPolicy.swift` — modes, languages, persisted defaults, one-session configuration, and safe availability.
- `Sources/RecorderApp/LiveTranscript/LiveTranscriptSegment.swift` — typed segment, speaker, revision, event, and presentation data.
- `Sources/RecorderApp/LiveTranscript/LiveTranscriptReducer.swift` — deterministic tentative/confirmed reducer, local-microphone speaker attribution, and bounded speaker-name map.
- `Sources/RecorderApp/LiveTranscript/LiveTranscriptProviderContracts.swift` — provider profiles, capabilities, endpoint admission, credentials snapshot, and narrow service protocols.
- `Sources/RecorderApp/LiveTranscript/LiveTranscriptProviderRepository.swift` — non-secret profile persistence and Keychain secret ownership.
- `Sources/RecorderApp/Storage/LiveTranscriptDraftStore.swift` — descriptor-bound, owner-only confirmed draft persistence.
- `Sources/RecorderApp/LiveTranscript/LiveTranscriptAudioIngress.swift` — bounded non-blocking audio ingress.
- `Sources/RecorderApp/LiveTranscript/LiveTranscriptCoordinator.swift` — one-epoch state machine, provider routing, persistence, and generation fences.
- `Sources/RecorderApp/LiveTranscript/WhisperLiveKitProtocol.swift` — pinned v0.2.23+ native WebSocket snapshot/diff wire types and validation limits.
- `Sources/RecorderApp/LiveTranscript/WhisperLiveKitLoopbackAdapter.swift` — direct loopback WhisperLiveKit native WebSocket adapter.
- `Sources/RecorderApp/LiveTranscript/HybridLiveTranscriptService.swift` — local audio plus confirmed-text-only translation composition.
- `Sources/RecorderApp/LiveTranscript/CloudTextTranslationAdapter.swift` — dedicated OpenAI-compatible confirmed-text translation adapter.
- `Sources/RecorderApp/LiveTranscript/CloudLiveTranscriptAdapter.swift` — separately configured cloud streaming adapter.
- `Sources/RecorderApp/LiveTranscript/LiveTranscriptFeature.swift` — AppModel-facing composition and privacy admission boundary.
- `Sources/RecorderApp/LiveTranscript/LiveTranscriptReconciler.swift` — safe final speaker/timing companion artifact.
- `Sources/RecorderApp/UI/LiveTranscriptSettingsView.swift` — defaults and provider configuration UI.
- `Sources/RecorderApp/UI/LiveTranscriptPreflightView.swift` — one-session override UI.
- `Sources/RecorderApp/UI/LiveTranscriptWindow.swift` — separate resizable AppKit window presenter.
- `Sources/RecorderApp/UI/LiveTranscriptView.swift` — transcript rows, status, pause/resume, and rename UI.
- `Tests/RecorderAppTests/LiveTranscriptPolicyTests.swift`
- `Tests/RecorderAppTests/LiveTranscriptReducerTests.swift`
- `Tests/RecorderAppTests/LiveTranscriptProviderRepositoryTests.swift`
- `Tests/RecorderAppTests/LiveTranscriptDraftStoreTests.swift`
- `Tests/RecorderAppTests/LiveTranscriptAudioIngressTests.swift`
- `Tests/RecorderAppTests/LiveTranscriptCoordinatorTests.swift`
- `Tests/RecorderAppTests/WhisperLiveKitLoopbackAdapterTests.swift`
- `Tests/RecorderAppTests/HybridLiveTranscriptServiceTests.swift`
- `Tests/RecorderAppTests/CloudTextTranslationAdapterTests.swift`
- `Tests/RecorderAppTests/CloudLiveTranscriptAdapterTests.swift`
- `Tests/RecorderAppTests/AppModelLiveTranscriptTests.swift`
- `Tests/RecorderAppTests/LiveTranscriptPresentationTests.swift`
- `Tests/RecorderAppTests/LiveTranscriptWindowRenderTests.swift`
- `Tests/RecorderAppTests/LiveTranscriptReconcilerTests.swift`
- `docs/testing/2026-08-24-live-transcript-uat.md` — bounded runtime acceptance checklist.

### Modified files

- `Sources/RecorderApp/Audio/AudioFrameBlock.swift` — mark immutable mixed-audio values Sendable for the bounded observer without changing their format.
- `Sources/RecorderApp/RecordingEngine.swift` — offer accepted epoch-fenced audio blocks to an injected non-blocking observer.
- `Sources/RecorderApp/AppModel.swift` — compose the feature, resolve session configuration, route recording start/stop/privacy, and own UI projection.
- `Sources/RecorderApp/UI/RecorderSettingsView.swift` — embed Live Transcript defaults/provider controls under Transcription.
- `Sources/RecorderApp/UI/RecordDashboardView.swift` — embed Preflight override and open-window action.
- `Sources/RecorderApp/UI/RecorderActionID.swift` — stable settings, preflight, status, window, pause, resume, and rename identifiers.
- `Sources/RecorderApp/Transcription/TranscriptionFeatureModel.swift` — notify the reconciler after canonical transcription success without changing the canonical artifact.
- `Sources/RecorderApp/Transcription/TranscriptionJobCoordinator.swift` — emit a distinct canonical-commit hook without replacing the existing PRB publication observer.
- `Sources/RecorderApp/LocalMeetingRecorderApp.swift` — install one retained transcript-window presenter.
- `Tests/RecorderAppTests/RecordingEngineStateTests.swift` — audio-tap non-blocking and epoch-fence regressions.
- `Tests/RecorderAppTests/RecorderWorkspaceRenderTests.swift` — Settings and Preflight render/action contract.
- `Tests/RecorderAppTests/AppModelTranscriptionTests.swift` — canonical reconciliation boundary.
- `Tests/RecorderAppTests/TranscriptionJobCoordinatorTests.swift` — canonical and PRB publication callbacks remain independent.
- `Tests/RecorderAppTests/RecordingSessionPublisherTests.swift` — live draft publication/digest regression.
- `README.md` — operator setup, privacy, and mode limitations.

---

### Task 1: Persisted Defaults and Per-Recording Configuration

**Files:**
- Create: `Sources/RecorderApp/LiveTranscript/LiveTranscriptPolicy.swift`
- Create: `Tests/RecorderAppTests/LiveTranscriptPolicyTests.swift`

**Interfaces:**

```swift
enum LiveTranscriptMode: String, Codable, CaseIterable, Sendable {
    case local, hybrid, cloud
}

enum LiveTranscriptSourceLanguage: String, Codable, CaseIterable, Sendable {
    case auto, cantonese, english, mandarin
}

enum LiveTranscriptTargetLanguage: String, Codable, CaseIterable, Sendable {
    case traditionalChinese, english, simplifiedChinese
}

struct LiveTranscriptDefaults: Codable, Equatable, Sendable {
    let schemaVersion: Int
    var isEnabled: Bool
    var mode: LiveTranscriptMode
    var sourceLanguage: LiveTranscriptSourceLanguage
    var targetLanguage: LiveTranscriptTargetLanguage
    var loopbackProfileID: UUID?
    var cloudStreamingProfileID: UUID?
    var cloudTranslationProfileID: UUID?
}

struct LiveTranscriptSessionConfiguration: Equatable, Sendable {
    let isEnabled: Bool
    let mode: LiveTranscriptMode
    let sourceLanguage: LiveTranscriptSourceLanguage
    let targetLanguage: LiveTranscriptTargetLanguage
    let loopbackProfileID: UUID?
    let cloudStreamingProfileID: UUID?
    let cloudTranslationProfileID: UUID?
    let providerRepositoryIdentity: ObjectIdentifier
    let providerRevision: UInt64
    let diarizationEnabled: Bool
    let privacyAdmissionIdentity: ObjectIdentifier
    let privacyRevision: UInt64
}

enum LiveTranscriptSafeFailure: String, Codable, Equatable, Error, Sendable {
    case configurationUnavailable
    case connectionUnavailable
    case providerUnavailable
    case privacyModeLocalOnly
    case invalidProviderResponse
    case persistenceUnavailable
}

enum LiveTranscriptAvailability: Equatable, Sendable {
    case ready
    case unavailable(LiveTranscriptSafeFailure)
}

@MainActor
protocol LiveTranscriptPolicyStoring: AnyObject {
    func load() -> LiveTranscriptDefaults
    @discardableResult func save(_ defaults: LiveTranscriptDefaults) -> Bool
}
```

- [ ] **Step 1: Write the failing policy tests**

Cover exact default values, all enum display names, valid round-trip, corrupt/unknown-schema fail-safe load, invalid schema rejection without mutating stored data, and `LiveTranscriptSessionConfiguration` overriding a copied default without persisting it. Verify the immutable session snapshot captures selected profile IDs, exact provider-repository identity/revision, `diarizationEnabled == true`, and the exact Privacy Mode identity/revision supplied by composition.

```swift
func testMissingOrCorruptPolicyLoadsDisabledSafeDefault() {
    XCTAssertEqual(store.load(), .safeDefault)
    XCTAssertFalse(store.load().isEnabled)
    XCTAssertEqual(store.load().mode, .local)
    XCTAssertEqual(store.load().sourceLanguage, .auto)
    XCTAssertEqual(store.load().targetLanguage, .traditionalChinese)
}
```

- [ ] **Step 2: Run RED**

```bash
swift test --disable-sandbox --filter LiveTranscriptPolicyTests
```

Expected: compile failure because the policy types do not exist.

- [ ] **Step 3: Implement the minimal store**

Use one versioned JSON value in an injected `UserDefaults`. `safeDefault` is schema `1`, disabled, Local, Auto, Traditional Chinese, with all three selected-profile IDs nil. Reject any save whose schema is not `1`. Use fixed mode display names `Local`, `Hybrid`, and `Cloud`; source display names `Auto`, `Cantonese`, `English`, and `Mandarin`; and target display names `Traditional Chinese`, `English`, and `Mandarin`. The internal target cases remain `traditionalChinese` (`zh-Hant`) and `simplifiedChinese` (`zh-Hans`); the WhisperLiveKit adapter maps them to that provider's documented `zh-TW` and `zh-CN` values.

- [ ] **Step 4: Run GREEN and commit**

Run the same filter; expect all policy tests to pass.

```bash
git add Sources/RecorderApp/LiveTranscript/LiveTranscriptPolicy.swift Tests/RecorderAppTests/LiveTranscriptPolicyTests.swift
git commit -m "feat: define live transcript policy"
```

---

### Task 2: Typed Segments and Deterministic Reduction

**Files:**
- Create: `Sources/RecorderApp/LiveTranscript/LiveTranscriptSegment.swift`
- Create: `Sources/RecorderApp/LiveTranscript/LiveTranscriptReducer.swift`
- Create: `Tests/RecorderAppTests/LiveTranscriptReducerTests.swift`

**Interfaces:**

```swift
struct LiveTranscriptSegmentID: Hashable, Codable, Sendable { let rawValue: UUID }
struct LiveTranscriptSpeakerID: Hashable, Codable, Sendable { let rawValue: UInt16 }

enum LiveTranscriptSegmentState: String, Codable, Sendable {
    case tentative, confirmed
}

enum LiveTranscriptSourceClass: String, Codable, Sendable {
    case localMicrophone, remoteOrMixed, unknown
}

struct LiveTranscriptSegment: Identifiable, Equatable, Codable, Sendable {
    let id: LiveTranscriptSegmentID
    let epoch: UInt64
    let startMilliseconds: UInt64
    let endMilliseconds: UInt64
    let speakerID: LiveTranscriptSpeakerID
    let sourceClass: LiveTranscriptSourceClass
    let sourceLanguage: LiveTranscriptSourceLanguage
    let originalText: String
    let translatedText: String?
    let state: LiveTranscriptSegmentState
    let revision: UInt16
}

enum LiveTranscriptEvent: Equatable, Sendable {
    case tentative(LiveTranscriptSegment)
    case confirmed(LiveTranscriptSegment)
    case translation(segmentID: LiveTranscriptSegmentID, revision: UInt16, text: String)
    case withdrawTentative(LiveTranscriptSegmentID)
    case speakerName(speakerID: LiveTranscriptSpeakerID, name: String?)
}

struct LiveTranscriptMicrophoneActivity: Equatable, Sendable {
    let epoch: UInt64
    let startFrame: Int64
    let endFrame: Int64
    let sampleRate: Int
    let isActive: Bool
}
```

- [ ] **Step 1: Write RED reducer tests**

Test tentative replacement by ID/revision, tentative withdrawal, confirmed append exactly once, late lower revision rejection, translation only for an existing confirmed segment, epoch mismatch rejection, manual rename/clear, name trim and 80-character cap, text trim and 16 KiB UTF-8 cap, invalid time range rejection, and the 10,000-confirmed-segment cap.

Also test `LiveTranscriptSpeakerAttributor`: a provider speaker token whose first confirmed segment overlaps locally retained active-microphone windows for at least 60% of the segment maps to speaker ID `1`/`You` and source class `.localMicrophone`; every other stable provider token receives IDs beginning at `2`/`Speaker 2` and source class `.remoteOrMixed`; token mappings never change within an epoch; muted/inactive/old-epoch windows cannot claim `You`; overlapping remote/local speech without the 60% threshold remains anonymous rather than guessing. With no provider token, sufficient local overlap may use `You`; otherwise use one stable `Speaker` fallback with source class `.unknown`. Microphone activity is a local Boolean timeline and is never persisted or sent to a provider.

- [ ] **Step 2: Run RED**

```bash
swift test --disable-sandbox --filter LiveTranscriptReducerTests
```

Expected: compile failure for missing segment/reducer APIs.

- [ ] **Step 3: Implement the pure reducer**

Use value semantics. Keep confirmed segments ordered by `(startMilliseconds, id.rawValue.uuidString)`. Keep tentative segments in a separate dictionary and expose them after confirmed rows. Never overwrite a confirmed original text. A translation may replace only the translation field at an equal-or-higher revision. The reducer returns `false` for every rejected event and never stores raw provider data. `LiveTranscriptSpeakerAttributor` stores only bounded provider-token hashes in memory, not the provider strings themselves.

- [ ] **Step 4: Run GREEN and commit**

```bash
git add Sources/RecorderApp/LiveTranscript/LiveTranscriptSegment.swift Sources/RecorderApp/LiveTranscript/LiveTranscriptReducer.swift Tests/RecorderAppTests/LiveTranscriptReducerTests.swift
git commit -m "feat: reduce live transcript segments"
```

---

### Task 3: Provider Profiles, Credentials, and Endpoint Admission

**Files:**
- Create: `Sources/RecorderApp/LiveTranscript/LiveTranscriptProviderContracts.swift`
- Create: `Sources/RecorderApp/LiveTranscript/LiveTranscriptProviderRepository.swift`
- Create: `Tests/RecorderAppTests/LiveTranscriptProviderRepositoryTests.swift`

**Interfaces:**

```swift
enum LiveTranscriptProviderKind: String, Codable, Sendable {
    case whisperLiveKitLoopback, cloudStreaming, cloudTranslation
}

enum LiveTranscriptProviderCapability: String, Codable, Hashable, Sendable {
    case recognition, diarization, translation
}

struct LiveTranscriptProviderProfile: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    var displayName: String
    var kind: LiveTranscriptProviderKind
    var endpoint: URL
    var capabilities: Set<LiveTranscriptProviderCapability>
    var model: String?
}

struct LiveTranscriptProviderRuntime: Sendable {
    let profile: LiveTranscriptProviderProfile
    let bearerToken: String?
}

@MainActor
protocol LiveTranscriptProviderRepositoryProtocol: AnyObject {
    var identity: ObjectIdentifier { get }
    var revision: UInt64 { get }
    func profiles() -> [LiveTranscriptProviderProfile]
    func runtime(for id: UUID) -> Result<LiveTranscriptProviderRuntime, LiveTranscriptSafeFailure>
    @discardableResult func saveProfile(_ profile: LiveTranscriptProviderProfile, bearerToken: String?) -> Bool
    @discardableResult func removeProfile(id: UUID) -> Bool
}

struct LiveTranscriptAudioFrame: Sendable {
    let epoch: UInt64
    let startFrame: Int64
    let sampleRate: Int
    let monoSamples: [Float]
}

struct LiveSpeechEvent: Equatable, Sendable {
    let segmentID: LiveTranscriptSegmentID
    let startMilliseconds: UInt64
    let endMilliseconds: UInt64
    let text: String
    let translatedText: String?
    let providerSpeakerToken: String?
    let revision: UInt16
    let isConfirmed: Bool
}

protocol LiveSpeechRecognitionSession: Sendable {
    var events: AsyncThrowingStream<LiveSpeechEvent, Error> { get }
    func send(_ frame: LiveTranscriptAudioFrame) async throws
    func finish() async throws
    func cancel() async
}

protocol LiveSpeechRecognizing: Sendable {
    func start(configuration: LiveTranscriptSessionConfiguration) async throws -> any LiveSpeechRecognitionSession
}

protocol LiveSpeakerDiarizing: Sendable {
    func speakerToken(for event: LiveSpeechEvent) async throws -> String
}

protocol LiveTranslating: Sendable {
    func translate(_ text: String, source: LiveTranscriptSourceLanguage, target: LiveTranscriptTargetLanguage) async throws -> String
}
```

- [ ] **Step 1: Write RED repository/admission tests**

Cover non-secret profile round-trip, stable repository identity, monotonically increasing persisted revision, Keychain token save/load/delete through injected `SecureValueStoring`, fixed Keychain service `local.meeting.recorder.live-transcript` plus profile UUID account, no token/service/account in encoded profile JSON, display-name trim and 80-character cap, model trim and 128-character cap, loopback acceptance for `localhost`, `127.0.0.0/8`, and `::1`, and rejection of non-loopback hosts, user-info, fragments, missing explicit ports, file URLs, and unsupported schemes. Loopback accepts only `ws`/`wss` origin URLs; cloud streaming accepts only a `wss` origin; cloud translation accepts only a full `https` URL. Origin profiles require an empty or `/` path and no query. Reject capability sets that do not match provider kind. Loopback/cloud-streaming profiles require `model == nil`; cloud-translation profiles require a nonempty model.

- [ ] **Step 2: Run RED**

```bash
swift test --disable-sandbox --filter LiveTranscriptProviderRepositoryTests
```

Expected: compile failure for missing provider APIs.

- [ ] **Step 3: Implement finite profile persistence and admission**

Store profiles and a saturating `UInt64` repository revision as versioned JSON in injected `UserDefaults`; store bearer tokens only through `SecureValueStoring`. Increment revision after each successfully persisted profile/token mutation. Loopback permits `ws` or `wss` only with an explicit port and a loopback host. Cloud streaming requires `wss`; cloud translation requires `https`. Reject user-info and fragments everywhere; reject all query items on origin profiles; reject translation query items named `token`, `key`, `api_key`, `authorization`, or `secret` case-insensitively. Return fixed `LiveTranscriptSafeFailure` cases rather than raw errors. Enforce exact capability shapes: loopback has recognition+diarization with optional translation; cloud streaming has recognition+diarization+translation; cloud translation has translation only.

- [ ] **Step 4: Run GREEN and commit**

```bash
git add Sources/RecorderApp/LiveTranscript/LiveTranscriptProviderContracts.swift Sources/RecorderApp/LiveTranscript/LiveTranscriptProviderRepository.swift Tests/RecorderAppTests/LiveTranscriptProviderRepositoryTests.swift
git commit -m "feat: store live transcript providers safely"
```

---

### Task 4: Descriptor-Bound Confirmed Draft Storage

**Files:**
- Create: `Sources/RecorderApp/Storage/LiveTranscriptDraftStore.swift`
- Create: `Tests/RecorderAppTests/LiveTranscriptDraftStoreTests.swift`

**Interfaces:**

```swift
struct LiveTranscriptDraft: Codable, Equatable, Sendable {
    let schemaVersion: Int
    let epoch: UInt64
    let configuration: LiveTranscriptDraftConfiguration
    let confirmedSegments: [LiveTranscriptSegment]
    let speakerNames: [LiveTranscriptSpeakerID: String]
}

struct LiveTranscriptDraftConfiguration: Codable, Equatable, Sendable {
    let mode: LiveTranscriptMode
    let sourceLanguage: LiveTranscriptSourceLanguage
    let targetLanguage: LiveTranscriptTargetLanguage
}

protocol LiveTranscriptDraftStoring: Sendable {
    func load(from session: RecordingPendingSession) throws -> LiveTranscriptDraft?
    func save(_ draft: LiveTranscriptDraft, to session: RecordingPendingSession) throws
    func remove(from session: RecordingPendingSession) throws
    func loadPublished(from session: RecordingSession, mutationGate: RecordingSessionMutationGate) throws -> LiveTranscriptDraft?
    func savePublished(_ draft: LiveTranscriptDraft, to session: RecordingSession, mutationGate: RecordingSessionMutationGate) throws
    func removePublished(from session: RecordingSession, mutationGate: RecordingSessionMutationGate) throws
}
```

- [ ] **Step 1: Write RED storage tests**

Test pending and published missing files, valid round-trip, mode `0600`, target regular file with `nlink == 1`, retained pending root/session identity replacement rejection, published session symlink/directory replacement rejection, shared mutation-gate use, symlink/hard-link target rejection, oversized file rejection at 4 MiB, more than 10,000 segments rejection, corrupt/unknown schema rejection, atomic replacement cleanup, and filename fixed to `live-transcript-draft-v1.json`.

- [ ] **Step 2: Run RED**

```bash
swift test --disable-sandbox --filter LiveTranscriptDraftStoreTests
```

Expected: compile failure because the store does not exist.

- [ ] **Step 3: Implement descriptor-relative persistence**

For pending storage, duplicate and validate the retained session. For published storage, enter the supplied shared `RecordingSessionMutationGate`, open the normalized session folder with `O_DIRECTORY | O_NOFOLLOW`, verify the opened descriptor matches the observed directory, and keep all child operations descriptor-relative. Encode with sorted keys. Use `openat` with `O_CREAT | O_EXCL | O_NOFOLLOW` and mode `0600` for a randomized direct-child temporary file, bounded write loop, `fsync`, `fstatat(sessionFD, fileName, &observation, AT_SYMLINK_NOFOLLOW)` on the target immediately before `renameat`, then `fsync` the session directory. Read through `openat(O_RDONLY | O_NOFOLLOW)`, `fstat`, size cap, and exact schema validation. Persist confirmed segments and names only.

- [ ] **Step 4: Run GREEN and commit**

```bash
git add Sources/RecorderApp/Storage/LiveTranscriptDraftStore.swift Tests/RecorderAppTests/LiveTranscriptDraftStoreTests.swift
git commit -m "feat: persist confirmed live transcript safely"
```

---

### Task 5: Bounded Audio Ingress and One-Epoch Coordinator

**Files:**
- Create: `Sources/RecorderApp/LiveTranscript/LiveTranscriptAudioIngress.swift`
- Create: `Sources/RecorderApp/LiveTranscript/LiveTranscriptCoordinator.swift`
- Create: `Tests/RecorderAppTests/LiveTranscriptAudioIngressTests.swift`
- Create: `Tests/RecorderAppTests/LiveTranscriptCoordinatorTests.swift`

**Interfaces:**

```swift
protocol RecordingLiveAudioObserving: Sendable {
    nonisolated func offerMixedAudio(_ block: MixedAudioBlock, epoch: UInt64, sampleRate: Int)
    nonisolated func offerMicrophoneActivity(_ activity: LiveTranscriptMicrophoneActivity)
}

enum LiveTranscriptRuntimeStatus: Equatable, Sendable {
    case idle, connecting, running, paused, unavailable(LiveTranscriptSafeFailure), finishing, stopped
}

enum LiveTranscriptSafeWarning: Equatable, Sendable {
    case catchingUp, transcriptIncomplete, translationUnavailable
    case diarizationFallback, draftPersistenceUnavailable
}

struct LiveTranscriptPresentation: Equatable, Sendable {
    let status: LiveTranscriptRuntimeStatus
    let mode: LiveTranscriptMode?
    let sourceLanguage: LiveTranscriptSourceLanguage?
    let targetLanguage: LiveTranscriptTargetLanguage?
    let confirmedSegments: [LiveTranscriptSegment]
    let tentativeSegments: [LiveTranscriptSegment]
    let speakerNames: [LiveTranscriptSpeakerID: String]
    let droppedFrameCount: UInt32
    let warning: LiveTranscriptSafeWarning?
}

protocol LiveTranscriptCoordinating: Sendable {
    func presentationUpdates() async -> AsyncStream<LiveTranscriptPresentation>
    func start(configuration: LiveTranscriptSessionConfiguration, epoch: UInt64, session: RecordingPendingSession) async
    func pause(epoch: UInt64) async
    func resume(epoch: UInt64) async
    func renameSpeaker(_ speakerID: LiveTranscriptSpeakerID, to name: String?, epoch: UInt64) async
    func stop(epoch: UInt64, deadline: Duration) async -> LiveTranscriptDraft?
    func cancel(epoch: UInt64) async
}
```

- [ ] **Step 1: Write RED ingress tests**

Test both `offerMixedAudio` and `offerMicrophoneActivity` never suspend, mixed-audio capacity is exactly 256 blocks, microphone-activity capacity is exactly 2,048 windows, overflow drops the oldest element and increments a saturating `UInt32` count, drain preserves remaining order, 48 kHz stereo mixed blocks convert off the caller to 16 kHz mono `LiveTranscriptAudioFrame`, stop closes intake, and a new epoch empties both old buffers.

- [ ] **Step 2: Write RED coordinator tests**

Use controlled recognizer/diarizer/translator/store fakes. Cover start once per epoch, duplicate start no-op, accepted tentative and confirmed events, confirmed-only persistence, translation update persistence, translation failure retaining original text with `.translationUnavailable`, diarization failure using local activity for `You` or one stable `Speaker` fallback with `.diarizationFallback`, persistence failure disabling subsequent writes with `.draftPersistenceUnavailable`, frame overflow `.catchingUp` then `.transcriptIncomplete`, pause cancelling provider work without ending recording, resume not replaying dropped frames, provider error changing status to unavailable without throwing to the recorder, stop deadline returning the available confirmed draft, cancellation-ignoring late events being fenced, and epoch replacement clearing old presentation.

- [ ] **Step 3: Run RED**

```bash
swift test --disable-sandbox --filter 'LiveTranscriptAudioIngressTests|LiveTranscriptCoordinatorTests'
```

Expected: compile failure for missing ingress/coordinator APIs.

- [ ] **Step 4: Implement bounded ingress and actor coordinator**

Use `NSLock` only around the two fixed-capacity deques and a lightweight signal continuation; do no network, storage, resampling, or actor wait inside either offer method. Resample/mix only while draining. Implement `LiveTranscriptCoordinator` as an actor with a strictly increasing generation. Provider and translation tasks capture `(epoch, generation)` and must match before every reducer mutation, persistence call, or presentation callback. The coordinator passes confirmed event timing and local microphone-activity windows to `LiveTranscriptSpeakerAttributor`; it sends neither activity windows nor raw source identity to providers. Persist after each accepted confirmed event or name change, coalesced to at most once per 500 ms. A persistence failure disables further writes for that epoch, retains the in-memory transcript, and publishes `.draftPersistenceUnavailable`; it does not stop provider processing or recording. Dropped frames publish `.catchingUp`, then `.transcriptIncomplete` after the queue drains. Pause increments generation before cancelling the provider session, retains confirmed content, and drops incoming live frames; Resume creates a fresh provider session and never replays paused audio. Stop accepts a 750 ms deadline, cancels on expiry, and returns the last in-memory confirmed draft.

- [ ] **Step 5: Run GREEN and commit**

```bash
git add Sources/RecorderApp/LiveTranscript/LiveTranscriptAudioIngress.swift Sources/RecorderApp/LiveTranscript/LiveTranscriptCoordinator.swift Tests/RecorderAppTests/LiveTranscriptAudioIngressTests.swift Tests/RecorderAppTests/LiveTranscriptCoordinatorTests.swift
git commit -m "feat: coordinate bounded live transcription"
```

---

### Task 6: Direct WhisperLiveKit Native WebSocket Adapter

**Files:**
- Create: `Sources/RecorderApp/LiveTranscript/WhisperLiveKitProtocol.swift`
- Create: `Sources/RecorderApp/LiveTranscript/WhisperLiveKitLoopbackAdapter.swift`
- Create: `Tests/RecorderAppTests/WhisperLiveKitLoopbackAdapterTests.swift`

**Pinned wire contract:**

Implement the native `/asr` WebSocket contract documented by WhisperLiveKit release `v0.2.24` (`5874bdeeaddf968ab73e005eb287e1b597b0eb37`) and require server version `0.2.23` or newer because per-session translation target and API-token header support were added in `v0.2.23`. The app connects directly; there is no custom gateway process.

The URL is built from the admitted profile origin plus `/asr` and these exact query items:

```text
language=auto|yue|en|zh
mode=diff
target_language=zh-TW|en|zh-CN       # Local only
```

Hybrid omits `target_language`. Optional API tokens use only `Authorization: Bearer <credential>` and never a URL query. The server first sends:

```json
{"type":"config","useAudioWorklet":true,"mode":"diff"}
```

The client then sends binary little-endian signed 16-bit, 16 kHz, mono PCM. Server state uses an initial snapshot followed by ordered diffs:

```json
{"type":"snapshot","seq":1,"status":"active_transcription","lines":[],"buffer_transcription":"Good","buffer_diarization":"","buffer_translation":"早","remaining_time_transcription":0.4,"remaining_time_diarization":0.1}
{"type":"diff","seq":2,"status":"active_transcription","n_lines":1,"new_lines":[{"speaker":2,"text":"Good morning","start":"0:00:00","end":"0:00:01","translation":"早晨","detected_language":"en"}],"buffer_transcription":"","buffer_diarization":"","buffer_translation":"","remaining_time_transcription":0.0,"remaining_time_diarization":0.0}
{"type":"ready_to_stop"}
```

At stop the client sends one empty binary frame and waits within the coordinator's remaining stop deadline for `ready_to_stop`.

- [ ] **Step 1: Write RED protocol/adapter tests**

Test exact URL mapping for all source/target choices, Hybrid target omission, authorization-header injection, runtime resolver acceptance only when every resolved address is loopback, rejection when `localhost` resolves to any non-loopback address, rejection of `useAudioWorklet == false`, Float-to-PCM clipping/endianness, config-before-audio admission, snapshot then contiguous diff reconstruction, `seq` gap and `n_lines` mismatch fail-closed reconnect, `lines_pruned` removal from server reconstruction without deleting app-confirmed rows, silence speaker `-2` omission, stable client segment IDs assigned from `(connectionGeneration, appendOrdinal)`, one tentative buffer segment replaced/withdrawn on every update, valid confirmed original/translation/speaker decoding, global timestamp offset after reconnect, 256 KiB JSON cap, separate 64 KiB original/translation/buffer caps, malformed time/speaker/sequence/type rejection, fixed safe error mapping, non-loopback redirect rejection, five-second config timeout, empty-binary finish, `ready_to_stop`, and cancellation. Network loss permits exactly two reconnect attempts after 500 ms and 1,500 ms, never replays queued pre-disconnect audio, and settles unavailable after the second failure.

- [ ] **Step 2: Run RED**

```bash
swift test --disable-sandbox --filter WhisperLiveKitLoopbackAdapterTests
```

Expected: compile failure for missing protocol/adapter types.

- [ ] **Step 3: Implement the URLSession WebSocket adapter**

Inject WebSocket transport, host resolver, reconnect clock, and UUID factory behind test seams. Immediately before each loopback task creation, resolve the admitted hostname and require every result to be within IPv4 `127.0.0.0/8` or IPv6 `::1`; resolution failure or any non-loopback result fails closed. In live composition use an ephemeral `URLSession` with caches/cookies disabled and a delegate that rejects every redirect whose normalized origin differs or is not loopback. Require the exact config message within five seconds and `useAudioWorklet == true`; never send encoded audio or launch FFmpeg. Decode only documented fields, bound all arrays/counts/times, ignore server error text, and map it to a finite safe failure. Diff reconstruction maintains a bounded server window while every accepted new committed line becomes an append-only app event. Reconnect at most twice using fixed 500 ms and 1,500 ms delays; clear queued live audio at each disconnect, carry forward the count of audio frames already submitted as the next connection's global timestamp offset, and accept only new frames after the next config.

- [ ] **Step 4: Run GREEN and commit**

```bash
git add Sources/RecorderApp/LiveTranscript/WhisperLiveKitProtocol.swift Sources/RecorderApp/LiveTranscript/WhisperLiveKitLoopbackAdapter.swift Tests/RecorderAppTests/WhisperLiveKitLoopbackAdapterTests.swift
git commit -m "feat: connect whisperlivekit live transcript"
```

---

### Task 7: Hybrid, Cloud, and Privacy Fences

**Files:**
- Create: `Sources/RecorderApp/LiveTranscript/HybridLiveTranscriptService.swift`
- Create: `Sources/RecorderApp/LiveTranscript/CloudTextTranslationAdapter.swift`
- Create: `Sources/RecorderApp/LiveTranscript/CloudLiveTranscriptAdapter.swift`
- Create: `Sources/RecorderApp/LiveTranscript/LiveTranscriptFeature.swift`
- Create: `Tests/RecorderAppTests/HybridLiveTranscriptServiceTests.swift`
- Create: `Tests/RecorderAppTests/CloudTextTranslationAdapterTests.swift`
- Create: `Tests/RecorderAppTests/CloudLiveTranscriptAdapterTests.swift`

**Interfaces:**

```swift
protocol LiveTranscriptFeatureBoundary: AnyObject, Sendable {
    var providerRepositoryIdentity: ObjectIdentifier { get }
    var privacyAdmissionIdentity: ObjectIdentifier { get }
    nonisolated func offerMixedAudio(_ block: MixedAudioBlock, epoch: UInt64, sampleRate: Int)
    nonisolated func offerMicrophoneActivity(_ activity: LiveTranscriptMicrophoneActivity)
    func presentationUpdates() async -> AsyncStream<LiveTranscriptPresentation>
    func start(configuration: LiveTranscriptSessionConfiguration, epoch: UInt64, session: RecordingPendingSession) async
    func pause(epoch: UInt64) async
    func resume(epoch: UInt64) async
    func renameSpeaker(_ speakerID: LiveTranscriptSpeakerID, to name: String?, epoch: UInt64) async
    func stop(epoch: UInt64) async -> LiveTranscriptDraft?
    func publicationEnqueued(itemID: UUID, epoch: UInt64) async
    func bindPublishedSession(itemID: UUID, session: RecordingSession, workspaceFence: WorkspacePublicationFence) async
    func cancelThirdPartyWork() async
}
```

- [ ] **Step 1: Write RED Hybrid tests**

Prove audio frames reach only the local recognizer, translation starts only for confirmed nonempty text, translator input contains only `(text, source, target)`, tentative text is never sent, source text remains after translation failure, cancellation-ignoring late translation cannot update a cancelled generation, and Local mode makes zero cloud calls. When Privacy Mode turns on during Hybrid, cancel/fence translation exactly once, keep loopback original-text events eligible, publish `.translationUnavailable`, and never restart translation when Privacy Mode later turns off.

For `CloudTextTranslationAdapter`, assert one `POST` to the exact configured `https` endpoint with `Authorization: Bearer`, `Content-Type: application/json`, a bounded OpenAI-compatible chat-completions body containing only the configured model, `temperature: 0`, one fixed translation instruction, and the confirmed source text. Assert there is no segment ID, timestamp, speaker, epoch, recording/session/device metadata, endpoint echo, or audio. Accept only one bounded `choices[0].message.content` string; reject redirects to a different origin, payloads above 256 KiB, empty output, and malformed responses with fixed safe errors.

- [ ] **Step 2: Write RED Cloud/privacy tests**

Prove Cloud requires a cloud streaming profile and token, sends only the typed audio frame to the cloud recognizer, does not reuse existing non-streaming OpenAI-compatible settings, initial Privacy Mode enabled admits Local but rejects Hybrid/Cloud before provider creation, toggling Privacy Mode on cancels active cloud stream exactly once and makes the live session unavailable while recording continues, and toggling off does not resume old work. Cloud disconnect follows the same exact two-reconnect 500 ms/1,500 ms policy, drops pre-disconnect queued live frames, and becomes unavailable after the second failed reconnect.

- [ ] **Step 3: Run RED**

```bash
swift test --disable-sandbox --filter 'HybridLiveTranscriptServiceTests|CloudTextTranslationAdapterTests|CloudLiveTranscriptAdapterTests'
```

Expected: compile failure for missing compositions/adapters.

- [ ] **Step 4: Implement service composition**

Hybrid wraps the loopback recognizer/diarizer and the dedicated `CloudTextTranslationAdapter`; never expose the audio ingress to the translator. Cloud reuses the validated WhisperLiveKit native snapshot/diff decoder over `wss`, with the bearer token supplied only as an `Authorization` header at task creation and redirects constrained to the exact admitted cloud origin. `LiveTranscriptFeature` receives the exact retained provider-repository and `ThirdPartyProcessingAdmitting` identities used by `AppModel`; direct/factory injection must precondition both identities. At start, require the repository revision to equal the immutable Preflight snapshot, resolve selected profiles/tokens exactly once into a non-Codable in-memory runtime configuration, then retain that snapshot for the epoch. A revision mismatch makes live transcript unavailable without affecting recording. Local never calls the third-party admission gate; Hybrid and Cloud check it before client/task creation and before each new translation.

- [ ] **Step 5: Run GREEN and commit**

```bash
git add Sources/RecorderApp/LiveTranscript/HybridLiveTranscriptService.swift Sources/RecorderApp/LiveTranscript/CloudTextTranslationAdapter.swift Sources/RecorderApp/LiveTranscript/CloudLiveTranscriptAdapter.swift Sources/RecorderApp/LiveTranscript/LiveTranscriptFeature.swift Tests/RecorderAppTests/HybridLiveTranscriptServiceTests.swift Tests/RecorderAppTests/CloudTextTranslationAdapterTests.swift Tests/RecorderAppTests/CloudLiveTranscriptAdapterTests.swift
git commit -m "feat: route private live transcript modes"
```

---

### Task 8: Recording Lifecycle Integration and Canonical Reconciliation

**Files:**
- Modify: `Sources/RecorderApp/Audio/AudioFrameBlock.swift`
- Modify: `Sources/RecorderApp/RecordingEngine.swift`
- Modify: `Sources/RecorderApp/AppModel.swift`
- Modify: `Sources/RecorderApp/Transcription/TranscriptionFeatureModel.swift`
- Modify: `Sources/RecorderApp/Transcription/TranscriptionJobCoordinator.swift`
- Create: `Sources/RecorderApp/LiveTranscript/LiveTranscriptReconciler.swift`
- Modify: `Tests/RecorderAppTests/RecordingEngineStateTests.swift`
- Create: `Tests/RecorderAppTests/AppModelLiveTranscriptTests.swift`
- Create: `Tests/RecorderAppTests/LiveTranscriptReconcilerTests.swift`
- Modify: `Tests/RecorderAppTests/RecordingSessionPublisherTests.swift`
- Modify: `Tests/RecorderAppTests/AppModelTranscriptionTests.swift`
- Modify: `Tests/RecorderAppTests/TranscriptionJobCoordinatorTests.swift`

- [ ] **Step 1: Write RED engine-tap tests**

Inject a controlled `RecordingLiveAudioObserving`. Verify only mixed blocks produced after existing source-session/epoch guards are offered, offered samples exactly match the mixed blocks written to the media coordinator, Boolean microphone activity follows the exact `!muted && rms >= -48 dBFS` rule, observer work cannot suspend `RecordingEngine.receive`, stop prevents later offers, and a new recording uses a new epoch with no prior buffered block. The 16 kHz mono conversion is covered in `LiveTranscriptAudioIngressTests`, not on the recording actor.

- [ ] **Step 2: Write RED AppModel lifecycle tests**

Cover: disabled default creates no provider; effective Preflight override starts after `copyAdmittedPendingSession()` succeeds; failed retained-session admission creates no live session; live startup failure leaves recorder active; exactly one presentation stream is retained; stop calls live stop once with 750 ms cap and does not delay recorder finalization beyond that cap; double stop coalesces; late start/stop/events are fenced; the exact publication item ID is bound to the live epoch; mismatched completion/destination/workspace fence cannot rebind; a valid completion rebinds the latest in-memory draft to the published session; rename after stop updates that published draft; shutdown cancels; Privacy Mode cancels third-party work; Local survives Privacy Mode; and status remains safe fixed copy.

- [ ] **Step 3: Write RED reconciliation tests**

Define `live-transcript-speakers-v1.json` as an owner-only companion containing only canonical session ID, confirmed time ranges, anonymous speaker IDs, source class, and local manual names. Test that the existing publication inventory copies and digest-verifies `live-transcript-draft-v1.json` as a regular source artifact. Add a distinct `onCanonicalTranscriptCommitted` callback beside—never replacing—`onSuccessfulPublication`; verify both receive the same `TranscriptPublished`, callback removal/shutdown clear both, and reconciliation failure cannot change canonical transcription success or suppress the PRB publication event. Test that reconciliation runs against the published `RecordingSession` only after canonical full-file transcription succeeds, never edits canonical transcript text/manifest, rejects session/workspace-fence mismatch, omits tentative/translation/provider fields, writes through the shared `RecordingSessionMutationGate` with descriptor-relative atomic replacement, and removes the published `live-transcript-draft-v1.json` only after companion verification succeeds.

- [ ] **Step 4: Run RED**

```bash
swift test --disable-sandbox --filter 'RecordingEngineStateTests/testLiveTranscript|AppModelLiveTranscriptTests|LiveTranscriptReconcilerTests|RecordingSessionPublisherTests/testLiveTranscriptDraftIsCopiedAndDigestVerified|TranscriptionJobCoordinatorTests/testCanonicalCommit|AppModelTranscriptionTests/testCanonicalTranscriptionReconcilesLiveSpeakerMetadata'
```

Expected: compile failures for missing tap/lifecycle/reconciler APIs.

- [ ] **Step 5: Implement the tap and lifecycle**

Add an injected no-op observer to `RecordingEngine`. In `write(_:)`, after the mixer has produced the same epoch-fenced `MixedAudioBlock` that is enqueued to the media coordinator, synchronously offer that block without awaiting; never send microphone and system source blocks separately to recognition. In the accepted microphone-source path, offer only a Boolean local activity window computed as `!muted && snapshot.rms >= -48`, retaining no raw microphone copy outside the mixer. Resampling happens in `LiveTranscriptAudioIngress`, not on `RecordingEngine`'s actor. In `AppModel`, retain exactly one feature instance, one presentation consumer, one live epoch, and a saturating `UInt64` live privacy revision that advances before every Privacy Mode cancellation. Resolve Settings plus Preflight override into the immutable profile/repository/privacy snapshot before start, but call live `start` only after the recording engine and retained pending session are established. Stop the feature concurrently with recording finalization and cap only the live wait at 750 ms. Record fixed states (`Connecting`, `Live`, `Paused`, `Unavailable`, `Finishing`, `Stopped`) without raw errors.

- [ ] **Step 6: Implement reconciliation**

Before publication enqueue, await the bounded live stop so the latest confirmed draft is either safely persisted or the prior confirmed snapshot remains intact, then give the feature the exact publication item ID. The existing publisher copies and digest-verifies that regular file with the recording; do not add a publication exception or path-only copy. After AppModel accepts a matching publication completion and workspace fence, bind the feature to the resulting published `RecordingSession`; immediately persist the latest in-memory names so a rename made during publication is not lost, and route later stopped-session renames through published descriptor storage. `TranscriptionJobCoordinator` invokes its existing PRB publication callback and a separate canonical-commit callback after the canonical artifact has been read back and revision-verified. `AppModel` owns the canonical-commit callback, checks the captured workspace fence, and launches reconciliation independently so companion failure cannot alter the canonical success state. Pass the published `RecordingSession`, its mutation fence, and canonical session ID to `LiveTranscriptReconciler`. Open and validate the published session/draft by descriptor, write the companion `0600`, verify its schema/session, then remove the published draft. A crash before verified companion write leaves the draft recoverable in the published session.

- [ ] **Step 7: Run GREEN and commit**

```bash
git add Sources/RecorderApp/Audio/AudioFrameBlock.swift Sources/RecorderApp/RecordingEngine.swift Sources/RecorderApp/AppModel.swift Sources/RecorderApp/Transcription/TranscriptionFeatureModel.swift Sources/RecorderApp/Transcription/TranscriptionJobCoordinator.swift Sources/RecorderApp/LiveTranscript/LiveTranscriptReconciler.swift Tests/RecorderAppTests/RecordingEngineStateTests.swift Tests/RecorderAppTests/AppModelLiveTranscriptTests.swift Tests/RecorderAppTests/LiveTranscriptReconcilerTests.swift Tests/RecorderAppTests/RecordingSessionPublisherTests.swift Tests/RecorderAppTests/AppModelTranscriptionTests.swift Tests/RecorderAppTests/TranscriptionJobCoordinatorTests.swift
git commit -m "feat: integrate live transcript recording lifecycle"
```

---

### Task 9: Settings and Preflight Configuration UI

**Files:**
- Create: `Sources/RecorderApp/UI/LiveTranscriptSettingsView.swift`
- Create: `Sources/RecorderApp/UI/LiveTranscriptPreflightView.swift`
- Modify: `Sources/RecorderApp/UI/RecorderSettingsView.swift`
- Modify: `Sources/RecorderApp/UI/RecordDashboardView.swift`
- Modify: `Sources/RecorderApp/UI/RecorderActionID.swift`
- Create: `Tests/RecorderAppTests/LiveTranscriptPresentationTests.swift`
- Modify: `Tests/RecorderAppTests/RecorderWorkspaceRenderTests.swift`

**Exact UI copy:**

- Settings heading: `Live Transcript`
- Toggle: `Show live transcript while recording`
- Mode help:
  - Local: `Audio stays on this Mac and is sent only to your loopback WhisperLiveKit service.`
  - Hybrid: `Audio stays local. Confirmed transcript text is sent to the selected translation provider.`
  - Cloud: `Recording audio is sent to the selected streaming transcript provider.`
- Preflight heading: `Live Transcript for this recording`
- Unavailable warning: `Recording can continue, but live transcript is not ready.`
- Privacy warning: `Privacy Mode allows Local live transcript only.`

- [ ] **Step 1: Write RED pure presentation tests**

Cover effective default/override summary, exact mode disclosure, missing profile/credential/capability warning, profile-revision snapshot, Privacy Mode forcing Hybrid/Cloud unavailable without mutating saved defaults, and no raw URL/token/error in copy. Preflight validates configuration only; it does not open a network connection.

- [ ] **Step 2: Write RED mounted UI tests**

Mount Settings and Record Dashboard. Exercise the real toggle, mode picker, source/target pickers, profile selection, API-key save/clear, explicit `Test connection`, Preflight inherit/override, and disabled recording Start behavior unchanged. Verify warning state leaves recording Start enabled when the existing recording preflight is otherwise ready.

Use stable IDs with this exact namespace:

```swift
recorder.live-transcript.settings.enabled
recorder.live-transcript.settings.mode
recorder.live-transcript.settings.source-language
recorder.live-transcript.settings.target-language
recorder.live-transcript.settings.profile
recorder.live-transcript.settings.provider-kind
recorder.live-transcript.settings.provider-name
recorder.live-transcript.settings.provider-endpoint
recorder.live-transcript.settings.provider-model
recorder.live-transcript.settings.capability-recognition
recorder.live-transcript.settings.capability-diarization
recorder.live-transcript.settings.capability-translation
recorder.live-transcript.settings.credential
recorder.live-transcript.settings.clear-credential
recorder.live-transcript.settings.save-profile
recorder.live-transcript.settings.delete-profile
recorder.live-transcript.settings.test-connection
recorder.live-transcript.preflight.override
recorder.live-transcript.preflight.enabled
recorder.live-transcript.preflight.mode
recorder.live-transcript.preflight.source-language
recorder.live-transcript.preflight.target-language
recorder.live-transcript.preflight.status
recorder.live-transcript.open-window
```

- [ ] **Step 3: Run RED**

```bash
swift test --disable-sandbox --filter 'LiveTranscriptPresentationTests|RecorderWorkspaceRenderTests/testLiveTranscript'
```

Expected: compile/assertion failures because views/actions are absent.

- [ ] **Step 4: Implement minimal UI**

Embed Settings under the existing Transcription section. Keep provider list/editing in an inline disclosure group, not a new navigation tab. The profile form exposes kind, bounded display name, endpoint, model only for cloud translation, allowed capability toggles, credential save/clear, Save, Delete, and Test connection. Never show stored tokens; show `Credential saved` or `No credential saved`. Accept Local only with one selected loopback profile declaring recognition, diarization, and translation; Hybrid only with a selected loopback profile declaring recognition/diarization plus a selected cloud translation profile; Cloud only with one selected cloud streaming profile declaring all three capabilities. Otherwise preserve the prior saved mode and show the finite configuration warning. The Preflight control defaults to `Use Settings`; override values live in memory and reset after the recording attempt completes or is cancelled. Connection testing is user-initiated, bounded to five seconds, and never runs on app launch. A WLK test connects, validates config, then sends end-of-audio without meeting audio; a translation test sends only the fixed phrase `Connection test` with a fixed translation instruction and ignores the returned content.

- [ ] **Step 5: Run GREEN and commit**

```bash
git add Sources/RecorderApp/UI/LiveTranscriptSettingsView.swift Sources/RecorderApp/UI/LiveTranscriptPreflightView.swift Sources/RecorderApp/UI/RecorderSettingsView.swift Sources/RecorderApp/UI/RecordDashboardView.swift Sources/RecorderApp/UI/RecorderActionID.swift Tests/RecorderAppTests/LiveTranscriptPresentationTests.swift Tests/RecorderAppTests/RecorderWorkspaceRenderTests.swift
git commit -m "feat: configure live transcript per recording"
```

---

### Task 10: Separate Transcript Window and Speaker Rename

**Files:**
- Create: `Sources/RecorderApp/UI/LiveTranscriptWindow.swift`
- Create: `Sources/RecorderApp/UI/LiveTranscriptView.swift`
- Modify: `Sources/RecorderApp/LocalMeetingRecorderApp.swift`
- Modify: `Sources/RecorderApp/AppModel.swift`
- Create: `Tests/RecorderAppTests/LiveTranscriptWindowRenderTests.swift`

**Window contract:**

- Title: `Live Transcript`
- Minimum content size: `520 × 360`
- Default content size: `720 × 540`
- Status values: `Connecting`, `Live`, `Paused`, `Unavailable`, `Finishing`, `Stopped`
- Each row shows timestamp, speaker label, original text, and optional translated text.
- Toolbar actions: `Pause`, `Resume`, `Rename Speaker`, and `Close`.
- Backpressure copy is exactly `Catching up` while the bounded queue drains and `Live transcript incomplete` after any frame drop.

- [ ] **Step 1: Write RED presentation/window tests**

Cover empty/connecting/running/paused/unavailable/stopped views, confirmed versus tentative styling, original plus one translation, auto-scroll only while the reader is already at the bottom, user scroll position preservation, 10,000-row bounded projection, anonymous labels, rename/clear, one automatic window show when an enabled recording epoch enters Connecting, closing while recording keeps coordinator running and suppresses automatic reopening for that epoch, the explicit Open action restores current presentation, pause/resume routes exact epoch, and no participant/Teams language anywhere in the view model.

- [ ] **Step 2: Write RED mounted accessibility tests**

Mount the real view and verify exact IDs:

```swift
recorder.live-transcript.window
recorder.live-transcript.status
recorder.live-transcript.segment-list
recorder.live-transcript.pause
recorder.live-transcript.resume
recorder.live-transcript.rename-speaker
recorder.live-transcript.rename-field
recorder.live-transcript.rename-save
```

Exercise Pause, Resume, and rename through real controls. Verify resize to the minimum does not clip status or toolbar controls.

- [ ] **Step 3: Run RED**

```bash
swift test --disable-sandbox --filter LiveTranscriptWindowRenderTests
```

Expected: compile/assertion failures for missing window/view APIs.

- [ ] **Step 4: Implement the AppKit presenter and SwiftUI content**

Follow the existing `PlaybackWindowPresenting`/`NSWindowController` ownership pattern. Retain one presenter for app lifetime and reuse one window. Show it once when an enabled recording epoch enters Connecting. Close hides/releases window UI only and records an in-memory dismissed epoch so presentation updates do not reopen it; the explicit Open action clears that dismissal. Bind rows to `LiveTranscriptPresentation`; no view directly owns provider, storage, or recording lifecycle. Speaker rename calls `AppModel` with the captured epoch and speaker ID; stale epochs no-op.

- [ ] **Step 5: Run GREEN and commit**

```bash
git add Sources/RecorderApp/UI/LiveTranscriptWindow.swift Sources/RecorderApp/UI/LiveTranscriptView.swift Sources/RecorderApp/LocalMeetingRecorderApp.swift Sources/RecorderApp/AppModel.swift Tests/RecorderAppTests/LiveTranscriptWindowRenderTests.swift
git commit -m "feat: show live transcript window"
```

---

### Task 11: Integration Gate, Documentation, and Runtime UAT

**Files:**
- Modify: `README.md`
- Create: `docs/testing/2026-08-24-live-transcript-uat.md`

- [ ] **Step 1: Add operator documentation**

Document the exact three modes, default disabled state, pinned WhisperLiveKit v0.2.23+ `/asr?mode=diff` contract, explicit endpoint/port and `--pcm-input` requirements, Keychain secret handling, Privacy Mode behavior, confirmed-only persistence, anonymous/manual speakers, final canonical transcription, and limitations: no bundled WhisperLiveKit service, no Teams names, no guarantee against whole-screen sharing visibility, no background launch, and no automatic cloud fallback. Include this operator-owned example without executing it from the app:

```bash
wlk --host 127.0.0.1 --port 8000 --pcm-input --diarization --language auto --target-language zh-TW
```

State that WhisperLiveKit installation, model downloads, licenses, model terms, API tokens, runtime health, and upgrades remain the user's responsibility outside the recorder app.

- [ ] **Step 2: Run one bounded affected-suite gate**

Run exactly once after focused suites are green:

```bash
swift test --disable-sandbox --filter 'LiveTranscript|RecordingEngineStateTests|AppModelTranscriptionTests|RecorderWorkspaceRenderTests/testLiveTranscript'
```

Expected: all selected tests pass. Record the exact executed count in the UAT document. If a failure is unrelated, record and isolate it; do not broaden to the full suite.

- [ ] **Step 3: Build one release candidate**

```bash
swift build --disable-sandbox -c release
```

Expected: exit `0`. Do not install it yet.

- [ ] **Step 4: Perform bounded GUI/runtime UAT**

Using a disposable recording and non-sensitive spoken text, verify:

1. Disabled default starts/stops recording with no provider connection.
2. Local mode connects only to the configured loopback address; Cantonese, English, Mandarin, and Auto each produce confirmed rows.
3. Original text remains visible with exactly one target translation.
4. Two voices receive anonymous labels; rename persists locally across window close/reopen.
5. Pause/resume affects live transcription only; recording continues.
6. Closing/reopening the window does not stop the live session.
7. Loopback disconnect, malformed server event, cloud timeout, and translation error never stop recording.
8. Hybrid sends confirmed text only; capture traffic contains no audio request to the translator.
9. Privacy Mode cancels Hybrid translation and Cloud streaming, blocks new third-party work, keeps Hybrid loopback original text eligible, and leaves Local eligible.
10. Stop finishes within the 750 ms live deadline, retains confirmed draft, and recording publication proceeds normally.
11. Canonical full-file transcription remains unchanged and produces verified `live-transcript-speakers-v1.json` before removing the draft.
12. Recovery after forced app termination retains a validated confirmed-only draft through recovered recording publication; subsequent canonical transcription consumes it for speaker reconciliation, and tentative text is absent.

Record build number, commit, macOS version, WhisperLiveKit/provider versions, modes exercised, result of every item, and any deliberately unavailable provider. Do not include transcript text, speaker names, endpoint paths, tokens, or raw errors in the UAT file.

- [ ] **Step 5: Verify scope and commit documentation**

```bash
git diff --check
git status --short
git add README.md docs/testing/2026-08-24-live-transcript-uat.md
git commit -m "docs: record live transcript acceptance"
```

Before committing, verify no Windows files, existing Preflight user dirt, tokens, generated media, provider payloads, or local WhisperLiveKit configuration are staged.

---

## Final Acceptance Checklist

- [ ] Feature is disabled by default and recording remains independent of live-transcript health.
- [ ] Settings defaults and one-session Preflight overrides resolve deterministically.
- [ ] Local, Hybrid, and Cloud mode disclosure matches actual data egress.
- [ ] Local endpoints are loopback-only and credentials are Keychain-only.
- [ ] Privacy Mode prevents all new third-party live work and fences late completions.
- [ ] Audio ingress is bounded, non-blocking, and recording-epoch fenced.
- [ ] Tentative text is memory-only; confirmed text and manual speaker names are descriptor-bound and owner-only.
- [ ] Anonymous speakers and manual rename work without Teams integration.
- [ ] Separate window survives close/reopen, supports pause/resume, and remains resizable at `520 × 360`.
- [ ] Final full-file transcription remains canonical; companion metadata is verified before draft removal.
- [ ] Focused tests, one bounded gate, one release build, and bounded runtime UAT have recorded evidence.
- [ ] No staging replacement, CLI reinstall, GitHub push, release, Windows change, signing change, or sandbox change occurred without separate approval.

## Execution Order and Ownership

Tasks are intentionally sequential because later contracts depend on earlier types. Tasks 1–4 may be implemented in an isolated worktree without touching `AppModel`; Tasks 5–7 share live-transcript contracts and should not run concurrently in one worktree; Tasks 8–10 all touch lifecycle/UI integration and must be serialized. Task 11 runs only after independent implementation review reports no Critical or Important findings.

At each task boundary, stage only the listed files, run `git diff --cached --check`, inspect `git diff --cached --stat`, and commit the exact task. Preserve all pre-existing user changes and untracked files.

## Protocol References

- [WhisperLiveKit v0.2.24 native WebSocket API](https://github.com/QuentinFuxa/WhisperLiveKit/blob/v0.2.24/docs/API.md)
- [WhisperLiveKit v0.2.23 release: per-session language, translation target, and API-token support](https://github.com/QuentinFuxa/WhisperLiveKit/releases/tag/v0.2.23)
- [WhisperLiveKit supported transcription and translation language codes](https://github.com/QuentinFuxa/WhisperLiveKit/blob/main/docs/supported_languages.md)
