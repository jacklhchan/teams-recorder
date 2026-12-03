import os
from pathlib import Path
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
