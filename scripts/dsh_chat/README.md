# DSH Recorder read-only tools

`host.mjs` registers `recorder_meetings` on the owner’s authenticated Presales
Web service. `main.mjs` separately registers it on the owner’s private Main
Web service. Both sit alongside the Python receiver in `RecorderBridge`.
Keep Main pinned to its owner login, private workspace ID, single Main
workspace directory and read-only policy. Use only these private web profiles.

A project may ask to list authorized Astra finals and then request an exact
meeting ID and revision. Source, start time, content SHA-256 and workspace ID
are retained. Pages of up to 3,500 Unicode code points keep timestamps intact
in the combined result. Content requires a one-time user grant for each page.
The receiver revalidates permissions and the current revision on every query.
Chat may keep approved responses and send them to the selected model. Removing
access blocks future reads. It cannot recall content already shared with a
model or retained in chat history. There is no background model invocation.

## Deployment

Use the [receiver setup](../dsh_receiver/README.md) first. For optional private
registry preparation run `registry.py RecorderBridge/proposed.json` from the DSH
deployment directory with a private JSON map of approved workspace IDs to full
customer names on stdin. Review the proposed labels before installing any
registry. This helper does not alter the live registry or grant access.

Stage these scripts in `RecorderBridge/chat-419/dsh_chat` under the deployment
root with an owner-only parent (0700) and files (0600). For synthetic testing,
copy only the receiver and query source files into the sibling `dsh_receiver`
folder, then run `node test.mjs` from the script directory. It creates and
cleans an isolated synthetic store and uses an in-process DSH session fixture.
No model, network or real session is required.

Check Recorder is idle and coordinate with other DSH changes before activation.
Run `python3 -I -B RecorderBridge/chat-419/dsh_chat/deploy.py prepare` followed by
the reviewed SHA-256s of the Presales market overlay and Main safety overlay
as arguments. It backs them up and composes both with the real DSH runtime.
Run the same script with `activate`. It checks DSH session status, appends the
isolated registrations and restarts one service at a time. Confirm registration
in each service and recheck both statuses. To restore, wait for idle and run
the same script with `rollback`. It preserves stored meetings and refuses to
overwrite intervening changes. If overlays have since changed, merge out only
each saved `.overlay.yml` addition.

The authorization boundary is the authenticated single-owner DSH Web backend
and this tool. General tools get an additional explicit path guard. A process
with full access to the same macOS login can read that login’s files. Do not
grant untrusted agents that access or expose the receiver as a public service.
