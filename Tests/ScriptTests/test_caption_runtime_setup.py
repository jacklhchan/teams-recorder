import os
from pathlib import Path
import pty
import select
import subprocess
import sys
import signal
import time
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts/connect-your-dot.command"


class DotDiscoveryTests(unittest.TestCase):
    def test_check_discovers_user_installation_and_does_not_start_client(self):
        with tempfile.TemporaryDirectory() as folder:
            home = Path(folder)
            bridge = home / "Applications/Local Meeting Recorder Staging.app/Contents/Resources/your_dot_bridge.py"
            bridge.parent.mkdir(parents=True)
            bridge.touch()
            client = home / "tunnel-client"
            marker = home / "ran-client"
            client.write_text('#!/bin/sh\ntouch "$HOME/ran-client"\n')
            client.chmod(0o700)
            environment = dict(os.environ, HOME=folder, PATH=f"{folder}:/usr/bin:/bin")
            result = subprocess.run([SCRIPT, "--check"], env=environment, capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(marker.exists())
            self.assertFalse((home / "Library").exists())
            environment["RECORDER_APP_PATH"] = str(home / "missing.app")
            result = subprocess.run([SCRIPT, "--check"], env=environment, capture_output=True, text=True)
            self.assertNotEqual(result.returncode, 0)

    def test_setup_validates_legacy_and_namespaced_ids_before_requesting_a_key(self):
        with tempfile.TemporaryDirectory() as folder:
            home = Path(folder)
            bundle = home / "Fixture.app"
            bridge = bundle / "Contents/Resources/your_dot_bridge.py"
            bridge.parent.mkdir(parents=True)
            bridge.touch()
            environment = dict(os.environ, HOME=folder, RECORDER_APP_PATH=str(bundle),
                               RECORDER_TUNNEL_CLIENT="/usr/bin/false")
            cases = {"tunnel_Legacy12": True, "tunnel_" + "a" * 32: True,
                     "tunnel_ab12_" + "c" * 32: True, "tunnel_abc_" + "c" * 32: False,
                     "tunnel_ab12_short": False}
            for identifier, valid in cases.items():
                with self.subTest(identifier=identifier):
                    master, slave = pty.openpty()
                    try:
                        with subprocess.Popen([SCRIPT, identifier], stdin=slave, stdout=slave, stderr=slave,
                                              env=environment) as process:
                            try:
                                output = b""
                                deadline = time.monotonic() + 4
                                while b"hidden; not saved" not in output and b"Invalid Tunnel ID" not in output:
                                    remaining = deadline - time.monotonic()
                                    self.assertGreater(remaining, 0, output)
                                    if select.select([master], [], [], remaining)[0]:
                                        output += os.read(master, 4096)
                                self.assertEqual(b"hidden; not saved" in output, valid, output)
                            finally:
                                # Stop the isolated shell at its prompt without providing any key.
                                if process.poll() is None:
                                    process.terminate()
                    finally:
                        os.close(slave)
                        os.close(master)

    def test_synthetic_setup_dry_run_uses_only_an_isolated_outbox(self):
        with tempfile.TemporaryDirectory() as folder:
            home = Path(folder)
            client = home / "tunnel-client"
            client.write_text('#!/bin/sh\ntouch "$HOME/ran-client"\n')
            client.chmod(0o700)
            run = subprocess.run([SCRIPT, "--synthetic-probe", "--check"], capture_output=True,
                                 text=True, timeout=5, env=dict(os.environ, HOME=folder, TMPDIR=folder,
                                 RECORDER_TUNNEL_CLIENT=str(client), RECORDER_APP_PATH=str(home / "missing.app")))
            self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
            self.assertIn('"first_marker"', run.stdout)
            self.assertIn("No Tunnel has been started", run.stdout)
            self.assertEqual(list(home.iterdir()), [client])


class CaptionOwnerTests(unittest.TestCase):
    def test_forced_owner_exit_reaps_local_model_server(self):
        # A synthetic model server only reports its PID. No GPU or audio access.
        with tempfile.TemporaryDirectory() as folder:
            model = Path(folder)
            server = model / "bin/llama-server"
            server.parent.mkdir()
            marker = model / "server.pid"
            server.write_text('#!/bin/sh\necho $$ > "$(dirname "$0")/../server.pid"\nexec sleep 30\n')
            server.chmod(0o700)
            supervisor = """
import os, subprocess, sys
child = subprocess.Popen(sys.argv[1:], stdin=subprocess.PIPE, stdout=subprocess.DEVNULL,
                         stderr=subprocess.DEVNULL, start_new_session=True,
                         env=dict(os.environ, RECORDER_WORKER_PARENT=str(os.getpid())))
print(child.pid, flush=True)
sys.stdin.buffer.read(1)
os._exit(0)
"""
            with subprocess.Popen([sys.executable, "-c", supervisor, sys.executable, "-I", "-B",
                                   ROOT / "scripts/dialogue_captions.py", "qwenHK17", model],
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE) as owner:
                worker = int(owner.stdout.readline())
                try:
                    deadline = time.monotonic() + 5
                    while not marker.exists() and time.monotonic() < deadline:
                        time.sleep(0.02)
                    self.assertTrue(marker.exists())
                    server_pid = int(marker.read_text())
                    owner.stdin.write(b"x")
                    owner.stdin.flush()
                    owner.wait(timeout=3)
                    deadline = time.monotonic() + 5
                    while time.monotonic() < deadline:
                        try:
                            os.kill(server_pid, 0)
                        except ProcessLookupError:
                            break
                        time.sleep(0.03)
                    else:
                        self.fail("Synthetic model server survived forced owner exit")
                finally:
                    try:
                        os.killpg(worker, signal.SIGKILL)
                    except ProcessLookupError:
                        pass
                    if owner.poll() is None:
                        owner.terminate()
