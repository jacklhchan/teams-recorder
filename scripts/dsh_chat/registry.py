"""Export eligible DSH projects from a private reviewed id -> customer map.

Run in the DSH deployment directory. Never grants access by itself, and never
touches a live registry. Unmapped workspaces are not exported.
"""
import json
import os
from pathlib import Path
import pwd
import stat
import sys


def export(root, approved):
    user = pwd.getpwuid(os.getuid()).pw_name
    if not isinstance(approved, dict) or os.getuid() != os.geteuid() or os.getuid() == 0:
        raise ValueError("expected local owner and approved project map")
    path = root / "Presales/home/storages/workspace.json"
    if path.resolve() != path or path.stat().st_uid != os.getuid():
        raise ValueError("require local owner registry")
    store = json.loads(path.read_bytes())
    ids = store["global"]["workspaceIds"]
    rows = store["tables"]["workspaces"]
    paths = [rows[key]["path"] for key in ids]
    result = []
    for key, customer in approved.items():
        if ids.count(key) != 1 or not isinstance(customer, str) or not customer.strip():
            raise ValueError("unknown or ambiguous customer/project")
        row = rows[key]
        directory = Path(row["path"])
        if (directory.parent != root / "Presales/workspace/projects" or directory.resolve() != directory
                or not directory.is_dir() or directory.stat().st_uid != os.getuid()
                or paths.count(str(directory)) != 1):
            raise ValueError("invalid local project")
        title = row["title"]
        if title.startswith("OneDrive · "):
            prefix = "OneDrive · Work/" + customer + "/"
            if not title.startswith(prefix):
                raise ValueError("customer mismatch")
            title = title[len(prefix):]
        if not all(0 < len(item.strip()) <= 512 and item.isprintable() for item in [title, customer]):
            raise ValueError("invalid project label")
        result.append(dict(id=key, customer=customer, project=title))
    return {"owner": user, "workspaces": result}


def unique(pairs):
    result = dict(pairs)
    if len(result) != len(pairs):
        raise ValueError("duplicate identifier")
    return result


if __name__ == "__main__":
    os.umask(0o077)
    target = Path(sys.argv[1]).absolute()
    if (target.parent.resolve() != target.parent or target.parent.stat().st_uid != os.getuid()
            or stat.S_IMODE(target.parent.stat().st_mode) != 0o700 or target.name == "registry.json"):
        raise ValueError("write only a new review file in an owner-private directory")
    registry = export(Path.cwd(), json.load(sys.stdin, object_pairs_hook=unique))
    with target.open("x", encoding="utf-8") as stream:
        json.dump(registry, stream, ensure_ascii=False)
        stream.write("\n")
    print("Verified registered workspaces", len(registry["workspaces"]))
