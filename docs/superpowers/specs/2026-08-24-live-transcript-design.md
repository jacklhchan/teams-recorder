# Configurable Live Transcript Design

**Date:** 2026-08-24

**Status:** Approved design

**Platform:** macOS only; the Windows branch is out of scope

## Goal

Add a live meeting transcript that starts with recording, separates speakers,
shows the original text beside one translated language, survives an app crash,
and never reduces recording reliability. Users choose Local, Hybrid, or Cloud
processing in Settings and can override that choice for one recording in the
recording preflight.

Live output is a recovery draft. The existing full-file transcription remains
the authority for the final transcript after recording stops.

## Product Decisions

- Settings stores the default live-transcript configuration.
- Recording preflight can override the default for the next recording only.
- Source language choices are Auto, Cantonese, English, and Mandarin. Auto is
  the default and may contain code-switching among those languages.
- The window displays the original text and exactly one target language:
  Traditional Chinese (`zh-Hant`), English (`en`), or Simplified Chinese
  (`zh-Hans`, labeled Mandarin). This identifies the written output rather than
  treating spoken Mandarin as a separate writing system.
- Speaker labels begin as `You`, `Speaker 2`, `Speaker 3`, and so on. Users may
  rename a speaker during or after the meeting; one rename updates the whole
  session.
- The app does not integrate with Teams participant names, scan the Teams UI,
  enroll voiceprints, or infer real names.
- Live Transcript follows recording start automatically when enabled. Failure
  to prepare, transcribe, diarize, or translate never blocks or stops recording.
- The primary UI is a separate, resizable Live Transcript window. A persistent
  always-on overlay is not part of v1.

## Processing Modes

### Local

Audio and text remain on the Mac. V1 connects to a user-configured
WhisperLiveKit-compatible loopback service. A Local endpoint must resolve to a
loopback address; redirects or connections to a non-loopback host fail closed.
The app does not install, bundle, download, or launch Python, FFmpeg, models, or
WhisperLiveKit. If the configured local service lacks ASR, diarization, or
translation capability, Local is unavailable for that recording.

### Hybrid

Audio is sent only to the configured loopback service for live ASR and speaker
diarization. Only confirmed transcript text is sent to the selected translation
provider. Raw audio, tentative text, speaker embeddings, and local file data do
not leave the Mac through the translation boundary.

### Cloud

Audio is streamed to a separately configured cloud live-transcription provider
that declares ASR, diarization, and translation capability. Existing
non-streaming OpenAI-compatible transcription settings are not silently treated
as a live provider. The UI states that meeting audio and resulting text leave
the Mac before the user enables this mode.

### Privacy Mode

Privacy Mode permits Local only. Enabling Privacy Mode cancels in-flight Hybrid
translation and Cloud streaming, invalidates their generations, and prevents
late results from mutating the session. If Local is unavailable, Live
Transcript becomes unavailable while recording continues normally.

## Architecture

### Session configuration

`LiveTranscriptPolicyStore` persists non-secret defaults. Provider credentials
remain in Keychain through the existing provider repository. At preflight,
`LiveTranscriptSessionConfiguration` snapshots:

- enabled state;
- Local, Hybrid, or Cloud mode;
- provider identities and capability revision;
- source language mode;
- target language;
- diarization enabled state;
- privacy-policy identity and revision.

The snapshot is immutable after recording starts. Configuration changes apply
to the next session, not the active one.

### Audio fan-out

`RecordingEngine` remains the sole recording owner. Its capture callback makes
a bounded, nonblocking copy of the audio frames needed by
`LiveTranscriptCoordinator`. The coordinator may drop live-transcript frames
under backpressure, but the recording writer must never await the live pipeline
or share its queue.

The coordinator receives a recording epoch and source identity. Stop,
shutdown, epoch replacement, Privacy Mode, and explicit live-transcript pause
invalidate the generation before cancelling work. Late provider events are
ignored.

### Provider boundaries

The coordinator composes three narrow capabilities:

- `LiveSpeechRecognizing`: audio input to tentative and confirmed text;
- `LiveSpeakerDiarizing`: time ranges to anonymous speaker identities;
- `LiveTranslating`: confirmed text to one target-language result.

Adapters emit typed events rather than raw provider payloads. A combined
provider may implement multiple capabilities, but the coordinator and UI do not
depend on a concrete provider. Provider errors are mapped to finite safe error
categories.

### Transcript model

Each segment contains:

- stable segment ID and recording epoch;
- monotonic start and end time;
- anonymous stable speaker ID;
- source channel classification when known;
- original text;
- optional translated text;
- tentative or confirmed state;
- bounded revision number.

Tentative segments may be replaced or withdrawn and remain memory-only.
Confirmed segments are append-only except for a bounded translation update and
speaker-name projection. Provider timestamps and revisions must not reorder an
already confirmed segment.

### Safe local persistence

`LiveTranscriptStore` writes only to the admitted pending recording session by
retained descriptor. It uses owner-only files, no-follow operations, atomic
replacement for compact state, bounded file sizes, and the existing recording
epoch/source identity.

Persisted data contains confirmed segments, anonymous speaker IDs, the manual
speaker-name map, safe configuration identifiers, and finite state. It excludes
raw audio copies, credentials, endpoints, raw errors, prompts, provider
responses, filesystem paths, and voice embeddings.

The durable live draft is a recovery artifact, not the canonical transcript.
It remains governed by the recording publication and retention boundaries.

### Final transcript reconciliation

After recording stops, the existing full-file transcription pipeline runs on
the complete recording. It produces the canonical transcript using its current
validation and publication rules. Manual speaker names are then projected onto
matching anonymous speaker IDs where a safe mapping exists. The live draft is
retained as recovery evidence until canonical publication succeeds; it is not
presented as equal in accuracy to the final transcript.

## User Interface

### Settings

The Live Transcript section contains:

- default enabled switch;
- processing mode picker;
- mode-specific provider readiness and data-egress copy;
- source language and translation target;
- local or cloud service test action;
- a fixed explanation that live failure never affects recording.

Mode selection is accepted only when required capabilities are ready. Testing a
service is explicit and never occurs at app startup.

### Recording preflight

Preflight displays the effective setting and permits a one-session override.
Unavailable engines are warnings, not recording blockers. Cloud and Hybrid show
the exact data class leaving the Mac. Privacy Mode replaces those choices with
Local or unavailable.

### Live window

The separate window includes:

- Local, Hybrid, or Cloud status;
- source-to-target language summary;
- scrollable original and translated segments;
- visually distinct tentative text;
- anonymous speaker labels and Rename Speaker;
- Pause/Resume Live Transcript and Hide Window;
- bounded connection or backpressure warning.

Closing or hiding the window does not stop recording or the enabled live
session. The app does not promise that a window is invisible to every
third-party whole-screen sharing implementation; users should share a specific
application window when privacy matters.

## Failure and Recovery

- Provider preparation failure leaves recording active and displays a safe
  unavailable state.
- Network loss retains confirmed content and performs only bounded reconnects.
  It does not accumulate an unbounded audio upload backlog.
- Backpressure drops only pending live frames and displays `Catching up` or
  `Live transcript incomplete`.
- Translation failure leaves the original transcript usable.
- Diarization failure falls back to source-level labels when possible, otherwise
  one anonymous `Speaker` label.
- Persistence failure stops further live-draft writes, keeps recording active,
  and shows a safe needs-attention warning.
- Crash recovery loads only validated confirmed segments from the admitted
  pending session. Tentative text is intentionally lost.
- Stop finalizes the live input with a short deadline, then proceeds with normal
  recording finalization even if a provider does not respond.

## Security and Privacy

- Local endpoints are loopback-only and redirect validation is fail closed.
- Hybrid translation receives confirmed text only.
- Cloud audio egress requires explicit configuration and visible disclosure.
- Privacy Mode cancels and fences all third-party live work.
- No credentials, raw errors, endpoints, paths, voiceprints, or arbitrary
  provider payloads enter UI diagnostics or durable live artifacts.
- Logging uses fixed phase, count, duration, provider-class, and safe error-code
  fields.
- The feature does not add Teams Accessibility, a Teams app, Graph permissions,
  or inbound public network listeners.

## Testing and Acceptance

Focused automated coverage must prove:

- policy persistence and preflight override without mutating the default;
- capability admission for all three modes;
- Local loopback enforcement and redirect rejection;
- Hybrid sends confirmed text but never audio to translation;
- Privacy Mode produces zero cloud calls and fences late completions;
- recording callbacks never wait on the live pipeline;
- bounded backpressure does not change recorded-frame counts;
- tentative replacement and confirmed append/revision ordering;
- speaker rename updates every segment and survives recovery;
- descriptor-bound owner-only persistence and corrupt-state fail closed;
- stop, shutdown, epoch replacement, and crash recovery;
- translation, diarization, persistence, and provider failures leave recording
  active;
- final full-file transcription remains canonical.

Bounded GUI UAT covers Cantonese/English/Mandarin code-switching, one translated
target, tentative-to-confirmed transitions, anonymous speaker rename, hide and
restore, Local/Hybrid/Cloud disclosure, Privacy Mode, network interruption, and
successful final transcript reconciliation. UAT must not claim speaker-name
accuracy or invisibility from third-party whole-screen sharing.

## Explicit Non-Goals

- Teams participant or attendance integration;
- automatic real-name assignment or voiceprint enrollment;
- more than one simultaneous translation target;
- injecting captions into Teams;
- an always-on caption overlay;
- bundling or installing WhisperLiveKit, Python, FFmpeg, or model files;
- replacing the existing canonical post-recording transcript pipeline;
- Windows implementation or Windows branch changes.

## References

- [WhisperLiveKit](https://github.com/QuentinFuxa/WhisperLiveKit)
- [Apple Speech framework](https://developer.apple.com/documentation/speech/)
- [Apple SpeechAnalyzer](https://developer.apple.com/documentation/speech/speechanalyzer)
