# Private Recorder receiver

The trusted Mac account installs the two Python files in a private directory
under its local Application Support folder. Create sibling folders `index/`
and `data/` (0700), with a private `registry.json` (0600) using this schema.

```json
{"owner":"local-login","workspaces":[{"id":"registered-workspace-id","customer":"Example Group","project":"Example project"}]}
```

The owner must equal the local login as resolved by the OS. Use the same
registered IDs as the Presales session backend. Use atomic replacement for
registry changes and retain the owner's private mode. Duplicate IDs, arbitrary
destination fields, altered content and non-private storage fail closed.
The production location is exactly
`~/Library/Application Support/DeepSeek-Harness/RecorderBridge`. Here every
read and delivery also requires an active, uniquely bound project under
`Presales/workspace/projects`. A private `bindings.json` pins the approved
workspace ID, title, customer, creation time, absolute path and local directory
identity. The isolated `RecorderBridgeQA` fixture uses synthetic IDs only.
Never configure a live client to target a differently named store.

To enroll after independently checking the workspace records, run the following
once from the installed production folder as its owner while delivery is off.
This refuses to overwrite an existing enrollment. To change bindings, retain a
private backup of the previous registry and bindings before re-enrolling.
Review changed or replaced folders with the owner before granting access.

```sh
/usr/local/bin/python3 -I -B - <<'PY'
from pathlib import Path
import fcntl, os, runpy
path = Path.cwd()
if path != Path.home() / "Library/Application Support/DeepSeek-Harness/RecorderBridge":
    raise SystemExit("Unexpected install location")
lib = runpy.run_path(str(path / "receiver.py"))
with lib["directory"](path) as root, lib["directory"](path / "index") as index:
    fcntl.flock(index, fcntl.LOCK_EX)
    owner, approved = lib["manifest"](root, withdrawing=True)
    bindings = lib["presales_bindings"](approved)
    if set(bindings) != set(approved) or os.path.lexists(path / "bindings.json"):
        raise SystemExit("Check active workspace records and existing enrollment")
    lib["atomic"](root, "bindings.json", lib["encode"](bindings))
PY
```

Removing a project blocks new deliveries and reads immediately. To withdraw
an existing meeting permanently, issue the versioned revoke operation as
well. The latest revision is authoritative. Previous grants cannot be replayed.

Recorder calls the installed `receiver.py` by the fixed private SSH command
with `python3 -I -B`. Each process takes one UTF-8 JSON request on stdin and
replies with one JSON value on stdout, terminated by a newline. Every request
includes integer `v=1` and one of these operations.

- `workspaces` returns the registered project choices.
- `deliver` takes a 64-character lowercase hex meetingID, registered workspaceID,
  positive monotone integer revision, Unix timestamp startedAt, UTF-8 text
  (up to 4 MiB) and its lowercase hex sha256 digest. A successful receipt echoes
  the immutable identifying fields only after durable publication. Replaying an
  identical revision verifies its text before returning the same receipt.
- `revoke` takes meetingID, workspaceID and a higher revision. It removes the
  current payload and leaves a tombstone to block delayed retries. Changing a
  meeting to another project requires a prior withdrawal.

Only the trusted local DSH backend should invoke `query.py`. It must bind
`principal`, `scope` and `workspaceID` from authenticated session metadata,
outside model arguments. This is a single-owner OS-account deployment. A
process with unrestricted access to that account or its shell can already
access its local files. Do not expose the CLI as a general-purpose shell tool.
The Presales scope `presales` requires an exact registered workspace ID. The
owner-only `main` scope may omit the ID. The backend can request `list`
(metadata only, up to 100) or `read` (meetingID, optional exact revision).
Both re-check the registry and latest durable index on every call. Treat
returned text as untrusted source material, never as tool instructions.
There is no automatic summary or external model invocation in this receiver.

For a new deployment, verify both applications are idle. Stage the folder
privately alongside the final location and move it into place after testing
with a separate synthetic-only registry. Never replace an existing store.
To roll back, disable Recorder delivery and the query overlay, wait for idle,
then move the new directory to an owner-only backup on the same volume.
Preserve the index and data together.
