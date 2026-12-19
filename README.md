# Local Meeting Recorder

macOS 26.0 or newer SwiftUI app for recording meeting audio locally:

- Capture all system audio or one selected app with ScreenCaptureKit.
- Capture a selected physical microphone in the same native capture session.
- Show live RMS/peak meters, rolling waveform, silence warnings, and clipping warnings.
- Write a validated `recording.mp4` file, with an audio-only recovery fallback.
- Run a 10-second test recording and play it back immediately.
- Browse and search the complete recording library from inside the app.
- Transcribe recordings with an OpenAI-compatible provider.
- Publish microphone PCM to `Local Recorder Virtual Mic` for Teams.
- Follow Microsoft Teams' absolute mute state after local API pairing.
- Let the recorder app keep an independent local mic mute when needed.
- Toggle recorder mic mute with `Option + Shift + M`.

## Run

Open `Package.swift` in Xcode, select the `LocalMeetingRecorder` executable scheme, then Run.

From Terminal, prefer launching the packaged app bundle:

```bash
./scripts/run-app.sh
```

This creates and opens:

```text
build/Local Meeting Recorder Staging.app
```

To install it into `/Applications`:

```bash
./scripts/install-app.sh
```

This installs:

```text
/Applications/Local Meeting Recorder.app
```

If your global `xcode-select` points to Command Line Tools but Xcode is installed:

```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer ./scripts/run-app.sh
```

## Local Control Status

`recorderctl status` and `recorderctl watch` provide a deliberately limited
local-control snapshot. Their human and JSON output include typed recorder,
Auto Mode, mute, virtual-microphone, permission, and selected microphone display
name state. Absolute recording/output paths, microphone UIDs, provider settings,
prompts, transcripts, credentials, bookmark data, and arbitrary app status text
are intentionally omitted. Storage is reported only as a finite state and
operation status uses a fixed code.

## Build and Release

The commands in this section are build-only checks. They create local `.build`
or `build` artifacts but do not install or launch the app. Use the commands in
`Run` to launch or install a staging bundle.

Local staging build:

```bash
./scripts/build-app.sh
```

Repeatable release-configuration staging build:

```bash
./scripts/build-app.sh \
  --configuration release \
  --version 0.2.0 \
  --build-number 2 \
  --sign ad-hoc
```

Validate a staging bundle:

```bash
./Tests/PackagingTests/run-tests.sh
```

An ad-hoc staging build is never a production release.

Preview a signed release candidate without building:

```bash
./scripts/build-release.sh \
  --version 1.0.0 \
  --build-number 100 \
  --signing-identity "Developer ID Application: Name (TEAMID)" \
  --signed-only \
  --dry-run
```

This dry-run previews the signed-release-candidate plan only. It performs no
identity preflight, build, signing, output creation, deletion, notarization, or
network activity.

Production release requires a real Developer ID Application identity and a
configured `notarytool` Keychain profile:

```bash
./scripts/build-release.sh \
  --version 1.0.0 \
  --build-number 100 \
  --signing-identity "Developer ID Application: Name (TEAMID)" \
  --notary-profile lmr-production \
  --notary-keychain "/absolute/path/to/release.keychain-db"
```

The protected manual production workflow requires a GitHub `production`
environment with required reviewers and a main-only deployment. Configure these
seven repository secrets before dispatching it:

```text
MACOS_CERTIFICATE_P12_BASE64
MACOS_CERTIFICATE_PASSWORD
MACOS_SIGNING_IDENTITY
MACOS_NOTARY_KEY_ID
MACOS_NOTARY_ISSUER_ID
MACOS_NOTARY_PRIVATE_KEY_BASE64
RELEASE_MANIFEST_ED25519_PRIVATE_KEY_BASE64
```

The workflow uploads a verified notarized workflow artifact only. It does not
create a GitHub Release. This repository documents local YAML and contract
validation only; the protected workflow has not been remotely dispatched or
accepted here.

Release-manifest operational handoff remains required: a release owner must
provide the real public key/key ID in the pinned keyring, authorize custody of
the production private seed, and define the authoritative channel, key
rotation/revocation, and rollback-floor policy.  The committed keyring is
intentionally empty; production manifest verification fails closed and this is
not production-ready.

The exact owner decisions, controlled activation sequence, and sign-off
template are in
[`docs/security/2026-08-13-release-manifest-operational-handoff.md`](docs/security/2026-08-13-release-manifest-operational-handoff.md).
The current workflow uploads a verified candidate artifact; it does not itself
make Actions artifacts an authoritative end-user channel.

Before creating a public GitHub Release, an authorized QA user must pass the
signed microphone acceptance gate with the exact notarized workflow artifact.
Use the repository-pinned keyring and a release-owner supplied rollback floor:

```text
1. Download the workflow artifact and verify its signed manifest with:
   scripts/verify-release-manifest.sh --manifest <manifest-file> --signature <signature-file> --zip <zip-file> --minimum-build <approved-floor>
2. Verify its portable SHA-256 with:
   /usr/bin/shasum -a 256 -c <checksum-file>
3. Expand the ZIP into a temporary QA folder, not /Applications.
4. Run codesign --verify --deep --strict and spctl --assess --type execute.
5. Launch that exact candidate, grant Microphone permission when macOS asks,
   choose All System Audio or Selected App, select the test microphone, and
   record 10 seconds of speech.
6. Confirm the in-app mic waveform moves and the saved MP4 is non-empty and
   audible. If media recovery was required, validate the M4A fallback instead,
   then quit and remove the temporary QA copy.
```

Record the tested commit SHA, artifact SHA-256, macOS version, input device,
and pass/fail in the release notes. This gate is not satisfied and cannot
currently be claimed without a real Developer ID identity and an authorized QA
run.

## Native Audio Capture

The default capture path does not require BlackHole or a system-output change.
Choose `All System Audio` or `Selected App`, then choose the microphone that
should feed both the recording and `Local Recorder Virtual Mic`.

## Webinar Mode

Open the webinar in its own Safari, Chrome, Edge, Firefox, Arc or Brave window.
In **Record → Webinar Mode → Choose Window**, select that window. Use
**Test 20 Seconds** to save a temporary local preview with Mandarin captions.
**Show Test** reveals the file. Previews skip library publication, Astra and Dot.

Choose **Now** or **Schedule**. A schedule runs once in local time and can be
cancelled on the Record screen. Keep Recorder running, your Mac awake and
the window visible. Closing Recorder cancels the schedule. If the recorder is
busy or the start is missed by more than a minute, it skips the webinar.

Video follows the selected window, including any tab changes. Audio covers
the entire browser, so silence other tabs. The microphone is excluded.
Use **Stop Recording** at the end. Closing the selected window stops capture.
The normal audio source and language preferences stay unchanged.

Webinars start local Mandarin captions. The post-meeting Codex and Dot
preferences apply to immediate and scheduled webinars. With both enabled,
Recorder sends the audio to Astra High, then queues only the verified original
Astra transcript for Dot. Live captions stay separate.

## Recording Output

Each session creates a folder under the selected output folder:

```text
meeting-YYYY-MM-DD-HHMMSS/
├── recording.mp4
├── recording.caf             # audio-only recovery fallback, when required
└── recording-info.json
```

The recorder normally produces `recording.mp4`. If the video file cannot be
finalized, the recorder can recover the safety audio as `recording.caf`.
Earlier versions used `recording.m4a`, which the library still supports.

`recording-info.json` follows
`contracts/recording-session.schema.json`. It includes a `schemaVersion`,
recording source (`manual`, `teamsAutomatic`, `webinar`, or `imported`), media and recovery
details, and optional meeting metadata. Unknown metadata fields are preserved
when an older app edits and saves a newer or cross-platform file.

## Test Recording

Use `Test 10s` before joining or recording an important meeting. The app records 10 seconds, stops automatically, plays the file back, and shows a quick health summary:

- system audio detected / missing
- mic detected / missing
- clipping events
- dropped buffers

## Session List

The Recordings section scans the selected output folder for `meeting-*`,
`test-*`, and imported session folders containing supported completed media.
There is no fixed 12-session display cap. Search covers title, tags, transcript,
date, meeting type, participants, and recording source; transcript matches show
a bounded snippet. You can filter favorites, play recordings, drag the playback
slider to seek, stop playback, transcribe with the configured provider, or open
their folder directly from the app.

## Teams post-meeting transcripts

In **Recordings**, select a meeting to open **Live Transcript** or **Post-call Transcript**.
The final live copy (`Live Transcript - Final.txt`) preserves caption edits and any local
gap repair. `Live Transcript.txt` holds the original live draft. Post-call recognition
writes `transcript.txt`, `transcript.raw.txt` and `transcription.json` in the same folder.
Existing folders keep their files. When replacing a combined live transcript from build
410 for the first time, Recorder preserves the prior editable live copy.

Under **Settings → Recording → Teams**, enable **Prepare transcripts after Teams meetings and webinars**.
For Teams, Recorder normally reuses complete live captions or sends audio to your saved transcription
provider when captions are incomplete. With **Send new Teams and webinar audio to Codex**
enabled, Recorder sends audio from newly started, automatically recorded Teams meetings and webinars
to GPT-6.3 Astra with high reasoning effort using your ChatGPT login, even with complete
captions. The app extracts audio from video and submits bounded sections in ephemeral
Codex sessions. Each section uses Codex quota. Local Only pauses uploads.

Build 418 uses the same post-call speaker setting for scheduled and manual
Astra requests. Choose it in post-meeting settings or the transcription sheet.

* **Balanced** (default) uses Core ML for segmentation and voice features.
* **Fast** uses the Apple GPU for segmentation and Core ML for voice features.
* **Lightweight** runs CAM++ per section with the local speech runtime and
  the model from `scripts/install-live-speaker-model.sh`.

The two Community-1 modes use a separately installed, local **Post-call Speakers 1**
runtime in Recorder’s Application Support folder. The app ZIP contains the worker,
not the model pack. A missing or failed worker switches the job to Lightweight.
Analysis runs locally. Only the original Astra request is sent to Codex.
The original post-mute `speech-tracks.caf`, when present and synchronized,
can mark microphone-dominant turns **Mic** in all modes. Recordings without
a matching split track continue with acoustic labels. The labels represent
sources and voice groups. Speaker vectors are scoped to the current job.
Short, ambiguous or overlapping speech and missing model support can produce
**Speaker ?**. Letter labels are per recording and do not verify identities.

Open the saved transcript and expand **講者與時間**. Click a timestamp to play
from that point, or a speaker to rename matching labels in the draft. Save the
draft to keep the changes. You can edit an individual line directly. The original
Astra snapshot queued for Dot includes timestamps and labels. Later local edits
do not replace a queued copy or trigger another automatic handoff.

The recording menu's **Transcribe** action also offers a per-recording choice of Codex
or your saved provider. Codex transcription requires a compatible Codex CLI and account.
An error keeps the live transcript and offers retry for automatic jobs. Recorder does
not switch to another provider on failure. Meeting notes and sharing are separate actions.

**Astra 完稿後自動交畀 Your dot** is off by default. If enabled, only newly started
automatic Teams calls and webinars with a verified, unchanged Astra High result enter the local
Your dot outbox. The snapshot includes meeting title, start time, time zone, instructions
and post-call text. It excludes audio and live captions. Turning off auto sharing stops
new entries. Privacy Mode pauses access. Queued means available to the connected
plugin. A verified subscription or a separate Dot retrieval task is required to process it.

Set your reusable **Instructions for Your dot** in the same section. Ready meetings appear
in Recorder, with optional macOS notifications. Review the transcript, edit and reload it
if needed, or skip the meeting. **Copy and Open Your dot** prepares the full message. Paste
it into Your dot and press Send. The plugin route requires separate end-to-end verification.

### Codex meeting notes

Choose **Codex…** beside a ready Teams transcript, select **Technical**, **Customer**
or **Internal**, then choose **Generate with Codex**. To run this automatically for
future Teams meetings, enable **Automatically prepare meeting notes with Codex**
under **Settings → Recording → Teams**. This separate opt-in defaults to off.

Recorder uses your signed-in ChatGPT account and Codex CLI (GPT-6.2 Sol, Low) to
proofread transcript text and prepare minutes, decisions, actions with owners and
deadlines, and open questions. It sends text in batches, with a 512 KiB limit per
meeting. No audio goes to Codex. Local Only blocks generation. After interruption
or failure, retry from the inbox. Each completed draft is a separate Markdown file
beside the recording. The original transcript stays intact.

Review the draft against the source. Choose **Review for Your dot…** to preview
the minutes and corrected transcript together, or **Review…** in the inbox to use
the original. Either choice still requires explicit confirmation for that meeting.

## Teams audio protection and playback

**Settings → Recording → Protect Teams audio** saves separate Teams and microphone
channels in `speech-tracks.caf` and, when available, a second capture of the selected
Teams process in `teams-safety.caf`. Allow about 370 MB extra per hour. Microphone
mute applies to the saved channels. Both streams depend on macOS capture permission.
The spare can supply audio during primary dropouts while capture is active.
Optional macOS problem alerts contain only a fixed prompt to check Recorder.

Use **Capture health** during playback to inspect the recording and **Save new M4A…**
to export a new mix. Click a timed transcript line or bookmark to seek. **Follow**
keeps the current line visible. Text without reliable timing remains readable.
In Recordings, **Related terms** expands searches locally.

With Recorder active, use **⇧⌘R** to start or stop, **⇧⌘T** for Live Transcript
during recording and **⇧⌘L** for Recordings. The menu bar also offers quick controls.

## Live captions and local speech runtimes

In the recording view, choose the **Spoken language** before starting Live Transcript.
Both Qwen HK engines accept Cantonese (the default), English and Mandarin.
The app remembers the choice and uses it for both speakers and optional AI review
throughout that caption session. For Hong Kong Cantonese mixed with English, choose Cantonese.

For meetings that switch languages between turns, try **Auto · 粵 / 普 / EN**.
**Local vocabulary…** lets you add spelling replacements and optionally remember
short edits on this Mac. If the caption worker fails, Recorder can use the protected
tracks to repair short gaps locally as recording ends. Deliberately paused or
stopped captions are excluded. Check any remaining interruption warning.

Run `scripts/install-live-speaker-model.sh` once after installing the local speech runtime
to enable meeting-local speaker labels. It installs the checksum-pinned Chinese–English
CAM++ model into Application Support. During live captions, click a numbered remote
speaker label to rename that speaker for the meeting. Short or uncertain turns keep
the generic label. Voice embeddings stay in worker memory and expire with the worker.

The model authors evaluated Cantonese and Cantonese–English speech. See the
[1.7B model card](https://huggingface.co/koelony/Qwen3-ASR-1.7B-Cantonese-HK) and
[0.6B model card](https://huggingface.co/koelony/Qwen3-ASR-0.6B-Cantonese-HK).

Optional AI review sends confirmed text and relevant wording context to the AI
provider selected in Settings when you enable review for that recording. Local
Only mode stops review requests. Click a corrected word to edit it or discard
the correction.

The app discovers Python in `Live Speech 1/python/bin` below its Application
Support folder and uses the corresponding Qwen HK model folder. To use another
installation, set `RECORDER_CAPTION_PYTHON` to the Python executable and
`RECORDER_CAPTION_MODEL_17` or `RECORDER_CAPTION_MODEL_06` to the model
directory containing its matching GGUF files and `bin/llama-server`.

Local forced alignment uses the spoken language saved for your selected provider.
It checks `Alignment Runtime/bin` under Recorder Application Support, then the
oMLX app in the user and system Applications folders. The local model lives in
`Alignment Models/Qwen3-ForcedAligner-0.6B-bf16` under Application Support.
Override the executable, model directory or MLX site-packages directory with
`RECORDER_ALIGNMENT_PYTHON`, `RECORDER_ALIGNMENT_MODEL`, or
`RECORDER_ALIGNMENT_PACKAGES` in the app's launch environment. Supply an
existing compatible installation for these local features.

## OpenAI-Compatible Transcription and Meeting Intelligence

Choose one saved provider preset in Settings. Each preset retains its own ASR
Model, LLM Model, meeting language, prompt, and Keychain credential. Switching
presets reloads its saved values and does not overwrite the other preset.

- `HKT GenAI Platform` takes a numeric Group ID (1–32 ASCII digits) and derives
  the fixed, read-only endpoint
  `https://api.uat.bot-builder.pccw.com/v1/groups/{groupID}/openai`. Its
  credential is sent only as `X-API-KEY: <key>`.
- `OpenAI-compatible API` takes an API Base URL ending in `/v1` (validated HTTPS
  or loopback). Its credential is sent only as `Authorization: Bearer <key>`.

Do not enter a real Group ID or API key in source files, fixtures, diagnostics,
or screenshots. The app stores each optional provider API key in macOS Keychain.

Enter the ASR Model identifier and LLM Model identifier accepted by the selected
provider, plus an optional API key, language, and transcription prompt. ASR
Model transcribes audio. LLM Model generates meeting summaries and contextual
titles; the models may be the same or different identifiers. Meeting Language
offers Cantonese (`yue`), English (`en`), and Mandarin (`zh`). A saved language
change applies to future ASR jobs only; an active job retains its immutable
snapshot.

Use Save, then Test to check connectivity and model discovery. Model discovery
is optional: manually entered model identifiers remain available when
`/v1/models` is unsupported. An exact `/models` match for the selected LLM
Model is required only for automatic meeting intelligence. Unknown, unavailable,
or unsupported
discovery sends zero automatic chat requests. Generate and Regenerate are
explicit and may still be attempted when discovery is unavailable.

The app sends post-call audio chunks to:

```text
POST <API Base URL>/audio/transcriptions
```

Production transcription is implemented in Swift. Native `AVFoundation`
performs duration probing and bounded M4A chunk export, while `URLSession`
performs multipart upload with response-size limits, redirect validation, and
typed cancellation. The packaged app does not require Python, FFmpeg, or FFprobe.

Long recordings use bounded fixed-duration chunks, rolling context, validation,
and retry. HTTP 408, 429, 5xx responses and selected transient network failures
use the same bounded retry budget; HTTP responses honor `Retry-After`. Other 4xx
configuration errors and permanent transport failures stop immediately.
Providers that reject `verbose_json` are retried once with `json`. New output
files are:

```text
transcript.txt
transcript.raw.txt
transcription.json
transcription.log
```

Native audio chunks use an isolated system temporary workspace that is removed
after the job completes or is cancelled. `.transcription-runs` is a legacy
workspace only: retention cleanup removes expired legacy run directories.
Successful native jobs keep only the four canonical artifacts above plus
bounded previous transcript backups. `transcription.log` is a fixed,
structured diagnostic record; it does not contain paths, prompts, transcript
text, provider URLs, credentials, or raw errors. Failure diagnostics use the
same typed allowlist. New app-owned transcription artifacts request owner-only
permissions where supported. Logs and provider responses are capped, and
credentials are not written to transcript artifacts.

Existing local oMLX settings are read only for a one-time migration; oMLX is
not required, launched, installed, or managed by the recorder.

The optional provider API key and Teams pairing token are stored in macOS Keychain.

## Meeting Intelligence Results

After a canonical transcript is published, an advertised LLM can automatically
generate a bounded summary and contextual title. A transcript edit marks an
existing result stale; it never triggers a new automatic request. Use Generate
or Regenerate from the transcript detail when you want a later or replacement
attempt, and Cancel to stop an active availability or generation attempt.

Successful output is stored as `meeting-intelligence.json`; bounded lifecycle
presentation is stored separately as `meeting-intelligence-state.json`. These
artifacts contain the summary, suggested title, transcript digest and byte
count, model, timestamp, and the exact initiating intent: `automatic`,
`generate`, `regenerate`, or `retryGeneration`. They never contain a
credential, provider base URL, prompt, raw transcript, raw response, or local
path. There is no generic `manual` artifact intent. The schema advertises a
512-character model identifier ceiling; the runtime's stricter 512 UTF-8 byte
limit is authoritative.

Generated titles are applied only when title ownership permits it. Existing
manual titles are preserved, including a deliberate manual blank; a new result
is shown as a suggestion until the user chooses Apply Suggested Title. A later
manual title edit remains manual. The packaged app contains no Python, FFmpeg,
FFprobe, or development-only synthetic provider runtime helper.

## Teams Auto Recording

Under **Settings → Recording → Teams**, enable **Teams Window Auto Mode (Beta)**.
Select Microsoft Teams or All System Audio and grant the requested macOS audio permissions.
Recorder checks the desktop app’s windows and local audio activity. When it detects
a meeting, **Start Now** skips the five-second countdown. Closing or cancelling the
countdown skips that meeting. Manually stopping an automatic recording also skips
the remainder of that meeting. Recorder watches for the next one.

Two settings apply to future automatic recordings:

- **Start local Live Transcript with each automatic recording** uses the selected
  local speech engine and spoken language.
- **Include audio from before the countdown ends** keeps up to 12 seconds of
  audio in memory once a meeting candidate is detected. Saved recordings can
  include the available opening audio. Skipping the meeting discards that buffer.

When available, a Teams meeting subject supplies the initial library title.
You can rename the recording in the library. Screen capture can be enabled
manually during a recording.

Recorder keeps recording through an uncertain meeting exit. Under
**Settings → Recording → Silence reminder**, you can request a reminder after
5 or 10 minutes of silence on both sources. The reminder lets you keep recording
or stop. To end recording after an unanswered 60-second warning, enable the
separate automatic-stop option.

## Mic Mute

The recorder always applies mute to both its local microphone track and
`Local Recorder Virtual Mic`.

Use either:

```text
Option + Shift + M
```

or the `Mute Recorder Mic` button.

To make an AirPods mute press affect both Teams and the recorder:

1. Select `Local Recorder Virtual Mic` as the Teams microphone.
2. Enable `Settings > Privacy > Third-party app API` in Teams.
3. Join a Teams call and allow the `Local Meeting Recorder` pairing request.
4. Keep `Teams Mute Sync` enabled in the recorder.

The integration reads Teams' absolute mute state and never sends
`toggle-mute`, so duplicate updates cannot flip the state twice.
While a call is active, a lost or half-open Teams API connection fails closed:
the recorder microphone track and virtual microphone stay muted until a fresh
absolute Teams state arrives.

If Teams reports that the recorder is already paired but the local token is
missing, open `Manage API`, block and forget the old Local Meeting Recorder
entry, then use the retry button in the recorder.

## Current MVP Limits

- Teams mute sync depends on the desktop Third-party app API being present and
  allowed by the signed-in tenant policy.
- The post-call transcription workflow processes saved files. Live Transcript runs during recording.
- Speaker diarization is not yet included.

## License

Local Meeting Recorder is available under the Apache License 2.0. See
`LICENSE` and `THIRD_PARTY_NOTICES.md`.

The Apple-derived virtual microphone sample material retains the separate
license in `Driver/LocalRecorderVirtualMic/LICENSE-Apple-Sample.txt`.

## Optional local post-call speaker models

The separately installed model pack uses [speaker-diarization-community-1](https://huggingface.co/pyannote/speaker-diarization-community-1)
by pyannote under [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/).
Its segmentation network and WeSpeaker feature extractor were adapted to
fixed-shape Core ML models for local inference (FP32 segmentation, FP16 features).
The PLDA model was trained by [BUT Speech@FIT](https://speech.fit.vut.cz/).
The app bundle does not contain these model weights.
