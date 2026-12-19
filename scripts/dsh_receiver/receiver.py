#!/usr/bin/env python3
"""Recorder's private one-request SSH endpoint. Standard library only.

The installed directory, not a request member, determines every path.
Payloads become visible only when a durable, versioned index is published.
"""
import contextlib
import fcntl
import hashlib
import json
import math
import os
from pathlib import Path
import pwd
import re
import secrets
import stat
import sys
import time


MAX_TEXT = 4 * 1024 * 1024
MAX_WIRE = 6 * MAX_TEXT + 16 * 1024
ROOT = Path(__file__).absolute().parent
HEX = re.compile(r"[a-f0-9]{64}")
WS = re.compile(r"[A-Za-z0-9][A-Za-z0-9._:-]{0,159}")
DIR = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC
FILE = os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC | os.O_NONBLOCK


class Rejected(Exception):
    pass


def require(value, error="invalid"):
    if not value:
        raise Rejected(error)


def digest(data):
    return hashlib.sha256(data).hexdigest()


def unique(pairs):
    obj = dict(pairs)
    require(len(pairs) == len(obj))
    return obj


def encode(obj):
    return json.dumps(obj, ensure_ascii=False, allow_nan=False, separators=(",", ":")).encode()


def decode(raw):
    try:
        obj = json.loads(raw.decode("utf-8"), object_pairs_hook=unique)
        require(isinstance(obj, dict))
        return obj
    except (ValueError, RecursionError):
        raise Rejected("invalid") from None


def private(fd, *, directory=False):
    info = os.fstat(fd)
    require(info.st_uid == os.getuid() and not (info.st_mode & 0o077), "denied")
    if directory:
        require(stat.S_ISDIR(info.st_mode), "denied")
    else:
        require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1, "denied")


@contextlib.contextmanager
def directory(path):
    # Traverse from / without resolving symlinks (including in ancestors).
    require(path.is_absolute() and ".." not in path.parts, "denied")
    fd = os.open("/", DIR)
    try:
        for component in path.parts[1:]:
            child = os.open(component, DIR, dir_fd=fd)
            os.close(fd)
            fd = child
        private(fd, directory=True)
        yield fd
    finally:
        os.close(fd)


def read(folder, name, maximum):
    fd = os.open(name, FILE, dir_fd=folder)
    with os.fdopen(fd, "rb") as f:
        private(fd)
        data = f.read(maximum + 1)
        require(len(data) <= maximum, "invalid")
        return data


def atomic(folder, name, data):
    tmp = ".pending-" + secrets.token_hex(16)
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600, dir_fd=folder)
    try:
        with os.fdopen(fd, "wb") as f:
            private(fd)
            f.write(data)
            f.flush()
            os.fsync(fd)
            if hasattr(fcntl, "F_FULLFSYNC"):
                fcntl.fcntl(fd, fcntl.F_FULLFSYNC)
        os.replace(tmp, name, src_dir_fd=folder, dst_dir_fd=folder)
        os.fsync(folder)
    finally:
        with contextlib.suppress(FileNotFoundError):
            os.unlink(tmp, dir_fd=folder)


def valid_ws(value):
    return isinstance(value, str) and WS.fullmatch(value) and ".." not in value


def is_id(value):
    return isinstance(value, str) and HEX.fullmatch(value)


def revision(value):
    require(type(value) is int and 1 <= value < 2**53)


def presales_bindings(projects):
    """Match current active workspace records to owner-approved project IDs."""
    base = ROOT.parent / "Presales"
    with directory(base / "home" / "storages") as folder:
        state = decode(read(folder, "workspace.json", 16 * 1024 * 1024))
    active = state["global"]["workspaceIds"]
    rows = state["tables"]["workspaces"]
    require(type(active) is list and len(active) == len(set(active)) and type(rows) is dict, "denied")
    paths = [rows[key]["path"] for key in active]
    pins = {}
    for key, choice in projects.items():
        if key not in active:
            continue
        row = rows[key]
        title = choice["project"]
        path = Path(row["path"])
        if (paths.count(str(path)) != 1 or path.parent != base / "workspace" / "projects"
                or row["title"] not in (title, "OneDrive · Work/" + choice["customer"] + "/" + title)):
            continue
        try:
            with directory(path) as project:
                info = os.fstat(project)
                pins[key] = digest(encode([key, choice["customer"], title, row["title"], str(path),
                                           row["createdAt"], info.st_ino]))
        except (OSError, Rejected):
            continue
    return pins


def manifest(root, *, withdrawing=False):
    doc = decode(read(root, "registry.json", 2 * 1024 * 1024))
    owner = pwd.getpwuid(os.getuid()).pw_name
    require(os.getuid() == os.geteuid() != 0 and doc.get("owner") == owner, "denied")
    require(isinstance(doc.get("workspaces"), list), "denied")
    projects = {}
    for row in doc["workspaces"]:
        require(isinstance(row, dict) and set(row) == {"id", "customer", "project"}, "denied")
        key = row["id"]
        require(valid_ws(key) and key not in projects, "denied")
        for title in (row["project"], row["customer"]):
            require(type(title) is str and 0 < len(title.strip()) <= 512 and title.isprintable(), "denied")
        projects[key] = row
    # The QA fixture is isolated and deliberately has no actual DSH registry.
    # Allow withdrawal even if Presales is offline or the workspace was deleted.
    if ROOT.name == "RecorderBridge" and not withdrawing:
        pins = decode(read(root, "bindings.json", 2 * 1024 * 1024))
        active = presales_bindings(projects)
        projects = {key: row for key, row in projects.items()
                    if key in active and active[key] == pins.get(key)}
    return owner, projects


def load_index(index, meeting):
    require(is_id(meeting))
    try:
        row = decode(read(index, meeting + ".json", 8192))
    except FileNotFoundError:
        return None
    require(row.get("v") == 1 and row.get("meetingID") == meeting and valid_ws(row.get("workspaceID")))
    revision(row.get("revision"))
    require(row.get("revoked") is True or is_id(row.get("sha256")))
    return row


def blob_name(row):
    # No names supplied by the caller are used as paths. One current version
    # per meeting prevents an older workspace from observing reassigned text.
    return digest(encode([row["meetingID"], row["workspaceID"], row["sha256"]])) + ".txt"


def retrieve(data, row):
    raw = read(data, blob_name(row), MAX_TEXT)
    require(digest(raw) == row["sha256"], "hash_mismatch")
    return raw.decode("utf-8")


def update(index, data, projects, req):
    revoke = req["op"] == "revoke"
    fields = {"v", "op", "meetingID", "workspaceID", "revision"}
    require(set(req) == (fields if revoke else fields | {"sha256", "startedAt", "text"}))
    meeting, ws, rev = req["meetingID"], req["workspaceID"], req["revision"]
    require(valid_ws(ws))
    revision(rev)
    old = load_index(index, meeting)
    # Allow withdrawal of an existing grant after its project is deregistered.
    require(ws in projects or (revoke and old and old["workspaceID"] == ws), "denied")
    row = {"v": 1, "meetingID": meeting, "workspaceID": ws, "revision": rev}
    if old:
        require(rev >= old["revision"], "stale")
        require(old["workspaceID"] == ws or (old.get("revoked") and not revoke and rev > old["revision"]), "conflict")
        if rev == old["revision"]:
            require(bool(old.get("revoked")) == revoke, "conflict")
    if revoke:
        current = dict(row, revoked=True)
    else:
        text, started = req["text"], req["startedAt"]
        require(type(started) in (int, float) and 0 < started < 253402300800 and math.isfinite(started))
        require(type(text) is str and text.strip() and "\x00" not in text)
        raw = text.encode("utf-8")
        require(len(raw) <= MAX_TEXT)
        require(is_id(req["sha256"]) and digest(raw) == req["sha256"], "hash_mismatch")
        row["sha256"] = req["sha256"]
        if old and rev == old["revision"]:
            require(old["sha256"] == row["sha256"] and old["startedAt"] == started, "conflict")
            require(retrieve(data, old) == text, "hash_mismatch")
            os.fsync(index)
            return row
        current = dict(row, startedAt=started, receivedAt=time.time(), source="Recorder/Astra")
        name = blob_name(row)
        try:
            require(retrieve(data, row) == text, "hash_mismatch")
        except FileNotFoundError:
            atomic(data, name, raw)
        require(retrieve(data, row) == text, "hash_mismatch")
        os.fsync(data)
    atomic(index, meeting + ".json", encode(current))
    if old and not old.get("revoked") and (revoke or blob_name(old) != blob_name(row)):
        # Never return old text even if cleanup is interrupted.
        with contextlib.suppress(FileNotFoundError):
            os.unlink(blob_name(old), dir_fd=data)
        os.fsync(data)
    return row


def lookup(index, data, owner, projects, req):
    """Only the trusted, session-authorizing backend calls this entry point."""
    require(req.get("principal") == owner and req.get("scope") in ("presales", "main"), "denied")
    ws = req.get("workspaceID")
    if ws is None:
        require(req["scope"] == "main", "denied")
    else:
        require(valid_ws(ws) and ws in projects, "denied")
    fields = {"v", "op", "principal", "scope", "workspaceID"}

    def allowed(row):
        return row and not row.get("revoked") and row["workspaceID"] in projects and (
            ws is None or row["workspaceID"] == ws)

    if req["op"] == "list":
        require(set(req) <= fields | {"limit"})
        limit = req.get("limit", 50)
        require(type(limit) is int and 1 <= limit <= 100)
        rows = []
        for name in os.listdir(index):
            if name.endswith(".json"):
                row = load_index(index, name[:-5])
                if allowed(row):
                    rows.append(row)
        return {"meetings": sorted(rows, key=lambda r: r["startedAt"], reverse=True)[:limit]}
    require(req["op"] == "read" and set(req) <= fields | {"meetingID", "revision"})
    row = load_index(index, req.get("meetingID"))
    require(allowed(row), "denied")
    if "revision" in req:
        revision(req["revision"])
        require(req["revision"] == row["revision"], "stale")
    return {"meeting": dict(row, text=retrieve(data, row))}


def handle(req, *, query=False):
    require(type(req.get("v")) is int and req["v"] == 1 and type(req.get("op")) is str)
    with directory(ROOT) as root, directory(ROOT / "index") as index, directory(ROOT / "data") as data:
        # A directory lock avoids lock-file symlink races. Readers take a
        # shared lock and never cache documents or authority across requests.
        fcntl.flock(index, fcntl.LOCK_SH if query else fcntl.LOCK_EX)
        owner, projects = manifest(root, withdrawing=not query and req["op"] == "revoke")
        if query:
            result = lookup(index, data, owner, projects, req)
        elif req["op"] == "workspaces":
            require(set(req) == {"op", "v"})
            result = {"workspaces": list(projects.values())}
        else:
            require(req["op"] in ("deliver", "revoke"))
            result = update(index, data, projects, req)
        return {"ok": True, "v": 1, **result}


def main(*, query=False):
    os.umask(0o077)
    try:
        require(len(sys.argv) == 1 and (query or os.environ.get("SSH_CONNECTION")), "denied")
        raw = sys.stdin.buffer.read(MAX_WIRE + 1)
        require(len(raw) <= MAX_WIRE)
        response = handle(decode(raw), query=query)
    except Rejected as error:
        response = {"v": 1, "ok": False, "error": str(error)}
    except Exception:
        response = {"v": 1, "ok": False, "error": "unavailable"}
    sys.stdout.buffer.write(encode(response) + b"\n")


if __name__ == "__main__":
    main()
