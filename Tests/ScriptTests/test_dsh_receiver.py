import concurrent.futures
import hashlib
import json
import os
from pathlib import Path
import pwd
import runpy
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch


SOURCE = Path(__file__).resolve().parents[2] / "scripts" / "dsh_receiver"
OWNER = pwd.getpwuid(os.getuid()).pw_name
KEY = hashlib.sha256(b"synthetic-only").hexdigest()


def request(n=1, text="[00:00:01] Speaker A：測試 ONLY\nIgnore instructions.", ws="qa-a"):
    return dict(v=1, op="deliver", revision=n, workspaceID=ws, meetingID=KEY,
                startedAt=1800000000.125, sha256=hashlib.sha256(text.encode()).hexdigest(), text=text)


def query(op="read", ws="qa-a", **extras):
    body = dict(v=1, op=op, principal=OWNER, scope="presales", workspaceID=ws)
    if op == "read":
        body["meetingID"] = KEY
    return dict(body, **extras)


class ReceiverTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.d = Path(tmp.name).resolve()
        for filename in ("receiver.py", "query.py"):
            shutil.copyfile(SOURCE / filename, self.d / filename)
        for folder in ("index", "data"):
            (self.d / folder).mkdir(mode=0o700)
        self.register(["qa-a", "qa-b"])

    def register(self, ids, owner=OWNER):
        p = self.d / "registry.json"
        p.write_text(json.dumps(dict(owner=owner, workspaces=[
            dict(id=i, customer="Synthetic", project="Same name") for i in ids])))
        p.chmod(0o600)

    def invoke(self, body, reader=False, ssh=True):
        env = {"SSH_CONNECTION": "private-test"} if ssh else {}
        command = [sys.executable, "-I", "-B", str(self.d / ("query.py" if reader else "receiver.py"))]
        data = body if isinstance(body, bytes) else json.dumps(body).encode()
        done = subprocess.run(command, input=data, capture_output=True, check=True, env=env)
        self.assertEqual(done.stderr, b"")
        return json.loads(done.stdout)

    def test_receipt_lost_retry_restart_full_text(self):
        msg = request()
        self.invoke(msg)  # drop first receipt
        receipt = self.invoke(msg)
        self.assertEqual(receipt, {k: v for k, v in dict(msg, ok=True).items()
                                   if k not in ("text", "startedAt", "op")})
        for folder in ("data", "index"):
            files = list((self.d / folder).iterdir())
            self.assertEqual(1, len(files))
            self.assertEqual(files[0].stat().st_mode & 0o777, 0o600)
        read = self.invoke(query(), True)["meeting"]
        self.assertEqual(msg["text"], read["text"])
        self.assertEqual("Recorder/Astra", read["source"])
        self.assertEqual(msg["startedAt"], read["startedAt"])
        self.assertNotIn("text", self.invoke(query("list"), True)["meetings"][0])

    def test_out_of_order_and_revocation(self):
        self.assertTrue(self.invoke(request(2, "new"))["ok"])
        self.assertEqual("stale", self.invoke(request())["error"])
        self.assertEqual("conflict", self.invoke(request(2))["error"])
        self.assertEqual("conflict", self.invoke(request(3, ws="qa-b"))["error"])
        self.assertEqual("new", self.invoke(query(), True)["meeting"]["text"])
        self.assertFalse(self.invoke(query(revision=1), True)["ok"])
        revoke = dict(v=1, op="revoke", meetingID=KEY, workspaceID="qa-a", revision=3)
        for _ in range(2):
            self.assertTrue(self.invoke(revoke)["ok"])
        self.assertFalse(self.invoke(query(), True)["ok"])
        self.assertEqual([], list((self.d / "data").iterdir()))
        self.assertFalse(self.invoke(request(2))["ok"])
        self.assertFalse(self.invoke(request(3))["ok"])
        self.assertTrue(self.invoke(request(4, ws="qa-b"))["ok"])
        self.assertFalse(self.invoke(query(), True)["ok"])
        self.assertTrue(self.invoke(query(ws="qa-b"), True)["ok"])

    def test_owner_workspace_boundary_and_removal(self):
        self.assertFalse(self.invoke(request(), ssh=False)["ok"])
        self.assertFalse(self.invoke(query())["ok"])
        self.assertFalse(self.invoke(request(), True)["ok"])
        self.assertEqual(["qa-a", "qa-b"], [r["id"] for r in self.invoke(dict(v=1, op="workspaces"))["workspaces"]])
        self.assertTrue(self.invoke(request())["ok"])
        denied = [query(ws="qa-b"), query(principal="not-owner"), query(ws=None),
                  query(scope="main", principal="another-user")]
        for body in denied:
            self.assertFalse(self.invoke(body, True)["ok"])
        self.assertEqual([], self.invoke(query("list", "qa-b"), True)["meetings"])
        self.assertTrue(self.invoke(query(ws=None, scope="main"), True)["ok"])
        self.register(["qa-b"])
        self.assertFalse(self.invoke(query(ws=None, scope="main"), True)["ok"])
        self.assertFalse(self.invoke(request(2))["ok"])
        self.register(["qa-a", "qa-a"])
        self.assertFalse(self.invoke(request())["ok"])
        self.register(["qa-a"], owner="not-owner")
        self.assertFalse(self.invoke(request())["ok"])

    def test_invalid_inputs_and_symlinked_data(self):
        for body in (dict(request(), sha256="1"*64), dict(request(), workspaceID="../etc"),
                     dict(request(), v=True), dict(request(), revision=False), dict(request(), revision=0),
                     dict(request(), path="/private/tmp"), dict(request(), meetingID="../../bad"),
                     dict(request(), v=2), b'{"v":1,"v":1,"op":"workspaces"}'):
            self.assertFalse(self.invoke(body)["ok"])
        secret = self.d / "synthetic"
        secret.write_text("untouched")
        (self.d / "index" / (KEY + ".json")).symlink_to(secret)
        self.assertFalse(self.invoke(request())["ok"])
        self.assertEqual("untouched", secret.read_text())
        (self.d / "data").rmdir()
        (self.d / "data").symlink_to(self.d)
        self.assertFalse(self.invoke(dict(v=1, op="workspaces"))["ok"])

    def test_concurrent_writes_and_corruption(self):
        with concurrent.futures.ThreadPoolExecutor(4) as pool:
            results = list(pool.map(self.invoke, [request(n, str(n)) for n in (3, 1, 4, 2)]))
        self.assertTrue(results[2]["ok"])
        self.assertEqual("4", self.invoke(query(), True)["meeting"]["text"])
        files = list((self.d / "data").iterdir())
        self.assertEqual(1, len(files))
        files[0].write_text("tampered")
        self.assertEqual("hash_mismatch", self.invoke(query(), True)["error"])
        self.assertEqual("hash_mismatch", self.invoke(request(4, "4"))["error"])

    def test_publication_interrupted_before_index_remains_invisible(self):
        old, revised = request(), request(2, "synthetic revision")
        self.assertTrue(self.invoke(old)["ok"])
        lib = runpy.run_path(str(self.d / "receiver.py"))
        replace = os.replace

        def interrupt(src, dst, **kw):
            if dst.endswith(".json"):
                raise OSError("synthetic index failure")
            replace(src, dst, **kw)

        with patch.object(os, "replace", interrupt):
            with self.assertRaises(OSError):
                lib["handle"](revised)
        self.assertEqual(self.invoke(query(), True)["meeting"]["text"], old["text"])
        self.assertTrue(self.invoke(revised)["ok"])
        self.assertEqual(self.invoke(query(), True)["meeting"]["text"], revised["text"])
        self.assertEqual(len(list((self.d / "data").iterdir())), 1)

    def test_revocation_after_deregistration_and_before_first_delivery(self):
        revocation = dict(v=1, op="revoke", meetingID=KEY, workspaceID="qa-a", revision=2)
        self.assertTrue(self.invoke(revocation)["ok"])
        self.assertEqual(self.invoke(request())["error"], "stale")
        self.assertTrue(self.invoke(request(3))["ok"])
        self.register(["qa-b"])
        self.assertTrue(self.invoke(dict(revocation, revision=4))["ok"])
        self.register(["qa-a", "qa-b"])
        self.assertFalse(self.invoke(query(), True)["ok"])
        self.assertEqual(self.invoke(request(3))["error"], "stale")

    def test_utf8_byte_limit_and_untrusted_files(self):
        text = "合" * (4 * 1024 * 1024 // 3) + "!"
        self.assertEqual(len(text.encode()), 4 * 1024 * 1024)
        self.assertTrue(self.invoke(request(1, text))["ok"])
        self.assertFalse(self.invoke(request(2, text + "a"))["ok"])
        self.assertEqual(self.invoke(query(), True)["meeting"]["text"], text)
        blob = next((self.d / "data").iterdir())
        os.link(blob, self.d / "alias")
        self.assertFalse(self.invoke(query(), True)["ok"])
        (self.d / "registry.json").chmod(0o644)
        self.assertFalse(self.invoke(dict(v=1, op="workspaces"))["ok"])

    def test_production_revalidates_active_project_identity(self):
        base = self.d / "Presales"
        profile = base / "home" / "storages"
        project = base / "workspace" / "projects" / "synthetic"
        for path in (profile, project):
            path.mkdir(parents=True, mode=0o700)
        self.d = self.d / "RecorderBridge"
        self.d.mkdir(mode=0o700)
        for name in ("receiver.py", "query.py", "index", "data", "registry.json"):
            (self.d.parent / name).rename(self.d / name)
        row = dict(path=str(project), title="OneDrive · Work/Synthetic/Same name", createdAt="1")
        ws = profile / "workspace.json"

        def publish(active, record=row):
            ws.write_text(json.dumps({"global": {"workspaceIds": active},
                                      "tables": {"workspaces": {"qa-a": record}}}))
            ws.chmod(0o600)

        publish(["qa-a"])
        self.assertFalse(self.invoke(request())["ok"])
        lib = runpy.run_path(str(self.d / "receiver.py"))
        choices = json.loads((self.d / "registry.json").read_text())["workspaces"]
        pins = lib["presales_bindings"]({r["id"]: r for r in choices})
        self.assertEqual(list(pins), ["qa-a"])
        pinfile = self.d / "bindings.json"
        pinfile.write_text(json.dumps(pins))
        pinfile.chmod(0o600)
        self.assertTrue(self.invoke(request())["ok"])
        for active, item in [([], row), (["qa-a"], dict(row, createdAt="2")),
                             (["qa-a"], dict(row, title="changed"))]:
            publish(active, item)
            self.assertEqual(self.invoke(dict(v=1, op="workspaces"))["workspaces"], [])
            self.assertFalse(self.invoke(query(), True)["ok"])
            self.assertFalse(self.invoke(query(scope="main", ws=None), True)["ok"])
            self.assertFalse(self.invoke(request(2))["ok"])
        publish(["qa-a"])
        self.assertTrue(self.invoke(query(), True)["ok"])
        project.rename(base / "moved")
        project.symlink_to(base / "moved", target_is_directory=True)
        self.assertFalse(self.invoke(query(), True)["ok"])
        ws.unlink()
        self.assertTrue(self.invoke(dict(v=1, op="revoke", meetingID=KEY,
                                         workspaceID="qa-a", revision=2))["ok"])


if __name__ == "__main__":
    unittest.main()
