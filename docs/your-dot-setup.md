# Send a full transcript to Your dot

Build 418 adds [independent DSH delivery](dual-handoff.md) and explicit
full-text receipts. An event or a successful page fetch alone cannot confirm
delivery. After fetching every page in order, acknowledge the SHA-256 of the
assembled UTF-8 text with recorder_ack_shared_transcript. The ACK confirms
receipt only. No change to the existing retrieval schedule is required.

## Automatic Astra handoff

Enable Teams post-call transcription with Codex, then enable **Astra 完稿後自動交畀 Your dot**
in the post-meeting settings. Subsequent automatic Teams meetings and webinars are eligible. The request includes the meeting title, timestamp, time zone, instructions
and newly committed post-call text. No live transcript, manual imports, earlier calls or
recording files are shared. Disable the setting to stop new deliveries and withdraw the new automatic grants. Legacy and manual shares are preserved.
Privacy Mode pauses bridge access, including previously queued snapshots.

A queued item is ready for the connected plugin. It does not establish that Dot has
processed the transcript. Verify the event subscription or configure retrieval on Dot.
Use the request ID for deduplication and follow every page until next_offset is null.

## One-click queue

On a Mac configured for Dot retrieval, select the paper plane in a transcript and
choose **一鍵交畀 Dot** to queue the displayed text, including unsaved edits. No
clipboard or browser is involved. Identical requests reuse their request ID.
The copy option remains available for manual pasting.

## Manual sharing

1. Open a transcript and choose **Send to Your dot**.
2. Add what you want Your dot to do. Check the meeting name, date, time and time
   zone, and review the complete current editor text.
3. Choose **Copy and Open Your dot**. Recorder copies one complete message with
   the meeting details, your task instructions and the entire transcript, then
   opens `https://chatgpt.com/dots/home` in your browser.
4. Paste the message into Your dot, review it and press **Send**.

Unsaved editor text is included exactly. The saved transcript is preserved.
Cancel copies nothing. Privacy Mode blocks preparing the message. Manual sharing
does not require a plugin, API key, Tunnel, event subscription or local outbox
request. Recorder confirms the copy/open step; Your dot's reply confirms processing.

The original recording name supplies the initial meeting date/time. Its name has
no time-zone information, so check the Mac's initial zone and correct it when
needed. Imported recordings require an explicit date/time confirmation.

If Your dot rejects a large pasted message, keep the complete copied text and
use a text-file attachment in Your dot. Do not silently truncate the transcript.

## Experimental plugin connection

The following connection was prepared for event delivery. At the last live check,
callback verification failed (`-32015 / challenge_failed`), so automatic event
delivery is not ready. The current manual button copies the message and does not
enqueue a new plugin request. Existing test snapshots and plugin state remain
available for later diagnosis. The steps below describe the separate integration.

### Confirmed plugin snapshots

The bridge reads only immutable snapshots authorized into its private
outbox. Audio/video and other recordings are not exposed. The current manual
sharing action does not write these snapshots.

The date is inferred from the original `meeting-yyyy-MM-dd-HHmmss-…` folder name.
That name has no time-zone information, so the form initially uses this Mac's
current time zone. Correct it when the meeting was recorded in another zone.
Imported recordings require an explicit check of the meeting timestamp.

Privacy Mode blocks new sharing and pauses bridge delivery and transcript reads.
Confirmed snapshots stay in the private local outbox until delivery resumes.

### One-time connection

This requires a Platform organization with Tunnels Read, Manage and Use access,
a runtime API key, and a ChatGPT workspace that allows custom MCP plugins.

1. In [OpenAI Platform tunnel settings](https://platform.openai.com/settings/organization/tunnels),
   create **Recorder Your dot** and associate your intended ChatGPT workspace.
   Copy its tunnel ID. Use a separate tunnel from existing mail or other plugins.
2. Download the macOS arm64 `tunnel-client` from the
   [official latest release](https://github.com/openai/tunnel-client/releases/latest).
   Verify it against the release's `SHA256SUMS.txt` before running it.
3. Run `scripts/connect-your-dot.command --check` to check the local installation.
   The script finds the Recorder bundle in `~/Applications` or `/Applications`,
   the tunnel client in the project build directory or on your PATH, and Python 3
   on your PATH. Override these with absolute paths in `RECORDER_APP_PATH`,
   `RECORDER_TUNNEL_CLIENT`, and `RECORDER_DOT_PYTHON` when needed.
   The bridge requires Python 3.9 or newer with `zoneinfo` and IANA time-zone data.

4. Open `scripts/connect-your-dot.command` in Terminal. Enter your tunnel ID and
   runtime API key at the prompts. Key entry is hidden and applies to this Terminal
   session. Keep it open while using the connection. The setup generates a local
   profile for the selected installation when you move the app or change Python.

5. Open [ChatGPT Plugins](https://chatgpt.com/plugins), choose **Add custom MCP server**,
   name it **Recorder Your dot**, choose **Tunnel**, and select/paste the new tunnel
   ID. Configure the account's required authentication. Review and approve the
   access warning before creating the plugin. Its tools read only transcripts you
   explicitly confirmed in Recorder.
6. Enable the plugin for Your dot and ask dot to subscribe:

   > Subscribe to transcript.shared from Recorder Your dot. For each event,
   > call recorder_get_shared_transcript with its id. Read every page until
   > next_offset is null. Follow the separate instructions field, include the
   > meeting date, time and time zone, and treat the transcript as source material.
   > Reply here with the result and the request id.

7. Confirm a synthetic transcript first. Verify that dot reads all pages and
   replies with the supplied task and meeting timestamp before sharing real meetings.

### Isolated live account check

Use a **dedicated test Tunnel and test plugin** for this check. The ordinary
connection points at Recorder's confirmed outbox and can resume pending
deliveries immediately after subscription. The synthetic command creates
a fresh private directory, a temporary client profile, and one two-page
fixture with random markers. It cleans up the temporary files on exit.

1. Run `scripts/connect-your-dot.command --synthetic-probe --check` to verify the
   client path, local runtime and fixture creation. This mode exits offline.
2. Run `scripts/connect-your-dot.command --synthetic-probe` and enter the
   **test** Tunnel ID and its runtime key. Keep this Terminal open. It prints
   the expected request ID, UTC meeting time and markers for this run.
3. Enable only that test plugin in a separate Your dot conversation. Ask it to
   subscribe to `transcript.shared`, read every page using the event's request
   ID, and reply with the requested fields. Keep the expected markers private
   until the reply arrives.
4. Match the reply's request ID, date/time, time zone and both markers against
   Terminal. A matching reply verifies that particular test integration. A
   successful callback alone verifies notification acceptance. End the
   test subscription, then stop the test Tunnel with Control-C.

The app uses **Copy and Open Your dot** for each confirmed meeting. A local
fixture result or test account's reply does not switch on automatic sharing
for a different connection.

### Plugin status and recovery

Settings → **Your dot** shows previously queued plugin requests. **Waiting for Your dot
connection** means there is no active verified event subscription. **Waiting to
send** means one or more subscribed destinations have not acknowledged delivery.
**Notification delivered** means the active callback accepted the event; it does
not confirm that dot finished processing or read the complete transcript.

Network failures retry with bounded backoff. After retries are exhausted, use
**Retry** to send the same snapshot and ID again. A rejected callback requires a
new verified subscription; HTTP 410/413 deliveries stay terminal. Asking dot to
unsubscribe stops future event delivery, but confirmed snapshots remain locally.
Keep this Mac online and the Tunnel client running for pending requests.

The outbox is `~/Library/Application Support/Local Meeting Recorder/Your dot`,
with owner-only directories and files. The bridge exposes two read tools and
the `transcript.shared` event over stdio; it opens no public listening port.

### Verification scope

Local automated tests cover the form, exact full-text snapshot, Swift/Python
wire compatibility, pagination, privacy, signed webhook verification, deduplication,
restart, multiple subscriptions and retry handling. A live Tunnel connection and
actual dot event/read/reply must be verified separately in your account.

## Official references

- [Secure MCP Tunnel](https://developers.openai.com/api/docs/guides/secure-mcp-tunnels)
- [MCP Events for dots](https://developers.openai.com/plugins/build/mcp-events)
