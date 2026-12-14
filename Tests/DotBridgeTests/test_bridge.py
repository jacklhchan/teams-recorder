import base64
import hashlib
import hmac
import http.client
import importlib.util
import json
import os
import subprocess
import sys
from pathlib import Path
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[2] / "scripts" / "your_dot_bridge.py"


class FakeTransport:
    def __init__(self):
        self.calls = []
        self.status = 200

    def send(self, url, body, headers):
        self.calls.append((url, body, headers))
        value = json.loads(body)
        if value.get("type") == "verification":
            return 200, {"challenge": value["challenge"]}
        return self.status, {}


class BridgeTests(unittest.TestCase):
    def setUp(self):
        self.assertTrue(SCRIPT.exists(), "The Recorder MCP bridge has not been implemented")
        spec = importlib.util.spec_from_file_location("your_dot_bridge", SCRIPT)
        self.module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(self.module)
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name) / "outbox"
        self.transport = FakeTransport()
        self.now = 1791766800.0
        self.bridge = self.module.Bridge(self.root, self.transport, clock=lambda: self.now)
        self.bridge.disk.write("policy.json", {"schema_version": 1, "enabled": True})

    def request(self, text="完整逐字稿🙂\n", task="List decisions and deadlines"):
        sha = hashlib.sha256(text.encode()).hexdigest()
        title, start, zone = "Planning", "2026-10-12T09:00:32+08:00", "Asia/Hong_Kong"
        fields = ["1", title, start, zone, task, sha, str(len(text.encode()))]
        key = "".join(f"{len(field.encode())}:{field}" for field in fields)
        request_id = hashlib.sha256(key.encode()).hexdigest()
        value = dict(schema_version=1, id=request_id, meeting_title=title,
                     meeting_started_at=start, meeting_time_zone=zone, instructions=task,
                     transcript=text, transcript_sha256=sha, transcript_byte_count=len(text.encode()),
                     created_at="2026-10-12T01:01:00Z")
        self.bridge.disk.write(f"requests/{request_id}.json", value)
        return value

    def subscribe(self):
        self.secret = "whsec_" + base64.b64encode(b"a" * 32).decode()
        return self.bridge.subscribe(dict(name="transcript.shared", arguments={},
            delivery=dict(mode="webhook", url="https://receiver.example/events", secret=self.secret)))

    def test_isolated_probe_seeds_only_new_directory_and_requires_both_pages(self):
        # Running the real CLI with stdin closed also detects accidental server startup.
        folder = self.root.parent / "new-fixture"
        args = [sys.executable, "-I", "-B", str(SCRIPT), "--create-synthetic-probe", str(folder)]
        run = subprocess.run(args, input="", capture_output=True, text=True, timeout=4)
        self.assertEqual(run.returncode, 0, run.stderr)
        evidence = json.loads(run.stdout)
        probe = self.module.Bridge(folder, self.transport)
        self.assertTrue(probe.enabled())
        self.assertEqual(probe.disk.files("requests"), [evidence["id"]])
        self.assertEqual(self.bridge.disk.files("requests"), [])
        first = probe.get_transcript(evidence["id"])
        last = probe.get_transcript(evidence["id"], first["next_offset"])
        self.assertIsNone(last["next_offset"])
        self.assertIn(evidence["first_marker"], first["transcript"])
        self.assertNotIn(evidence["last_marker"], first["transcript"])
        self.assertIn(evidence["last_marker"], last["transcript"])
        self.assertNotIn(evidence["first_marker"], first["instructions"])
        self.assertNotIn(evidence["last_marker"], first["instructions"])
        # Never enable or add a fixture to an existing Recorder outbox.
        self.bridge.disk.write("policy.json", {"schema_version": 1, "enabled": False})
        again = subprocess.run(args[:-1] + [str(self.root)], input="", capture_output=True, text=True)
        self.assertNotEqual(again.returncode, 0)
        self.assertFalse(self.bridge.enabled())
        self.assertEqual(self.bridge.disk.files("requests"), [])

    def test_mcp_discovery_advertises_events_and_no_handshake_is_required(self):
        result = self.bridge.rpc(dict(jsonrpc="2.0", id=1, method="server/discover", params={}))
        self.assertEqual(result["result"]["supportedVersions"], ["2026-07-28"])
        self.assertIn("events", result["result"]["capabilities"])
        self.assertEqual(result["result"]["resultType"], "complete")
        self.assertIn("io.modelcontextprotocol/serverInfo", result["result"]["_meta"])
        self.assertNotIn("_meta", result)

    def test_callback_verification_failure_returns_endpoint_error_without_activation(self):
        self.transport.send = lambda *args: (200, {"challenge": "incorrect"})
        response = self.subscription_rpc()
        self.assertEqual(response["error"]["code"], -32015)
        self.assertEqual(response["error"]["data"]["reason"], "challenge_failed")
        self.assertEqual(self.bridge.disk.files("subscriptions"), [])

    def test_callback_timeout_returns_categorized_endpoint_error(self):
        def timeout(*args):
            raise TimeoutError("private callback detail")
        self.transport.send = timeout
        response = self.subscription_rpc()
        self.assertEqual(response["error"]["code"], -32015)
        self.assertEqual(response["error"]["data"]["reason"], "timeout")
        self.assertNotIn("private callback detail", json.dumps(response))
        self.assertEqual(self.bridge.disk.files("subscriptions"), [])

    def subscription_rpc(self):
        return self.bridge.rpc(dict(jsonrpc="2.0", id=2, method="events/subscribe",
            params=dict(name="transcript.shared", arguments={}, delivery=dict(mode="webhook",
                url="https://receiver.example/events", secret="whsec_" + base64.b64encode(b"a" * 32).decode()))))

    def test_malformed_callback_response_returns_endpoint_error(self):
        def invalid_response(*args):
            raise http.client.BadStatusLine("private response detail")
        self.transport.send = invalid_response
        response = self.subscription_rpc()
        self.assertEqual(response["error"]["code"], -32015)
        self.assertEqual(response["error"]["data"]["reason"], "connection_failed")
        self.assertNotIn("private response detail", json.dumps(response))
        self.assertEqual(self.bridge.disk.files("subscriptions"), [])

    def test_non_ascii_callback_challenge_returns_challenge_failed(self):
        self.transport.send = lambda *args: (200, {"challenge": "錯誤🙂"})
        response = self.subscription_rpc()
        self.assertEqual(response["error"]["code"], -32015)
        self.assertEqual(response["error"]["data"]["reason"], "challenge_failed")
        self.assertEqual(self.bridge.disk.files("subscriptions"), [])

    def test_full_unicode_transcript_is_read_in_pages_with_task_and_meeting_time(self):
        request = self.request("全文🙂\n" * 30000)
        parts, cursor = [], 0
        while True:
            page = self.bridge.get_transcript(request["id"], cursor)
            self.assertEqual(page["meeting_started_at"], request["meeting_started_at"])
            self.assertEqual(page["meeting_time_zone"], "Asia/Hong_Kong")
            self.assertEqual(page["instructions"], request["instructions"])
            parts.append(page["transcript"])
            if page["next_offset"] is None:
                break
            cursor = page["next_offset"]
        self.assertEqual("".join(parts), request["transcript"])
        self.assertGreater(len(parts), 1)

    def test_verified_subscription_sends_signed_metadata_event_with_stable_id(self):
        request = self.request("large transcript" * 30000)
        subscription = self.subscribe()
        self.bridge.deliver_pending()
        _, body, headers = self.transport.calls[-1]
        for _, _, sent in self.transport.calls:
            self.assertEqual(sent["User-Agent"], "LocalMeetingRecorder/0.2.0 (Your dot bridge)")
            self.assertEqual(sent["Accept"], "application/json")
        event = json.loads(body)
        self.assertEqual(event["eventId"], request["id"])
        self.assertEqual(event["data"]["meeting_started_at"], request["meeting_started_at"])
        self.assertNotIn("transcript", event["data"])
        self.assertLess(len(body), 256 * 1024)
        signed = f"{headers['webhook-id']}.{headers['webhook-timestamp']}.".encode() + body
        expected = base64.b64encode(hmac.new(b"a" * 32, signed, hashlib.sha256).digest()).decode()
        self.assertEqual(headers["webhook-signature"], "v1," + expected)
        self.assertEqual(headers["X-MCP-Subscription-Id"], subscription["id"])
        self.assertEqual(self.bridge.disk.read(f"receipts/{request['id']}.json")["state"], "delivered")
        count = len(self.transport.calls)
        self.bridge.deliver_pending()
        self.assertEqual(len(self.transport.calls), count)

    def test_subscription_and_delivery_state_survive_restart(self):
        request = self.request()
        first = self.subscribe()
        second = self.subscribe()
        self.assertEqual(first["id"], second["id"])
        restarted = self.module.Bridge(self.root, self.transport, clock=lambda: self.now)
        restarted.deliver_pending()
        self.assertEqual(restarted.disk.read(f"receipts/{request['id']}.json")["state"], "delivered")

    def test_terminal_failure_requires_reconnect_instead_of_false_retry(self):
        request = self.request()
        self.subscribe()
        self.transport.status = 401
        self.bridge.deliver_pending()
        receipt = self.bridge.disk.read(f"receipts/{request['id']}.json")
        self.assertEqual(receipt["state"], "failed")
        self.assertFalse(receipt["retryable"])
        self.assertIn("Reconnect", receipt["message"])
        self.transport.status = 200
        self.subscribe()
        self.bridge.deliver_pending()
        self.assertEqual(self.bridge.disk.read(f"receipts/{request['id']}.json")["state"], "delivered")

    def test_successful_callback_does_not_suppress_another_subscription_retry(self):
        request = self.request()
        self.subscribe()
        second = self.bridge.subscribe(dict(name="transcript.shared", arguments={},
            delivery=dict(mode="webhook", url="https://receiver.example/second", secret=self.secret)))
        original_send = self.transport.send
        def send(url, body, headers):
            self.transport.status = 503 if url.endswith("/events") and self.now < 1791766830 else 200
            return original_send(url, body, headers)
        self.transport.send = send
        self.bridge.deliver_pending()
        self.assertEqual(self.bridge.disk.read(f"receipts/{request['id']}.json")["state"], "queued")
        count = len(self.transport.calls)
        self.now += 31
        self.bridge.deliver_pending()
        self.assertEqual(len(self.transport.calls), count + 1)
        self.assertEqual(self.bridge.disk.read(f"receipts/{request['id']}.json")["state"], "delivered")

    def test_terminal_callback_does_not_hide_retry_for_exhausted_network_failure(self):
        request = self.request()
        self.subscribe()
        self.bridge.subscribe(dict(name="transcript.shared", arguments={},
            delivery=dict(mode="webhook", url="https://receiver.example/second", secret=self.secret)))
        original_send = self.transport.send
        def send(url, body, headers):
            self.transport.status = 410 if url.endswith("/events") else 503
            return original_send(url, body, headers)
        self.transport.send = send
        for _ in range(6):
            self.bridge.deliver_pending()
            self.now += 1000
        receipt = self.bridge.disk.read(f"receipts/{request['id']}.json")
        self.assertEqual(receipt["state"], "failed")
        self.assertTrue(receipt["retryable"])
        count = len(self.transport.calls)
        self.bridge.disk.write(f"retry/{request['id']}.json", {})
        self.bridge.deliver_pending()
        self.assertEqual(len(self.transport.calls), count + 1)
        self.assertTrue(self.transport.calls[-1][0].endswith("/second"))

    def test_privacy_mode_blocks_reads_and_delivery(self):
        request = self.request()
        self.subscribe()
        self.bridge.disk.write("policy.json", {"schema_version": 1, "enabled": False})
        count = len(self.transport.calls)
        self.bridge.deliver_pending()
        self.assertEqual(len(self.transport.calls), count)
        with self.assertRaises(ValueError):
            self.bridge.get_transcript(request["id"], 0)

    def test_transient_failure_preserves_id_across_retry_and_410_stops(self):
        request = self.request()
        self.subscribe()
        self.transport.status = 503
        self.bridge.deliver_pending()
        first = self.transport.calls[-1]
        self.bridge.deliver_pending()
        self.assertEqual(self.transport.calls[-1], first)
        self.now += 31
        self.bridge.deliver_pending()
        self.assertEqual(json.loads(self.transport.calls[-1][1])["eventId"], request["id"])
        self.assertNotEqual(first[2]["webhook-timestamp"], self.transport.calls[-1][2]["webhook-timestamp"])
        self.transport.status = 410
        self.now += 100
        self.bridge.deliver_pending()
        count = len(self.transport.calls)
        self.now += 1000
        self.bridge.deliver_pending()
        self.assertEqual(len(self.transport.calls), count)

    def test_unsubscribe_and_expiration_stop_delivery(self):
        request = self.request()
        self.subscribe()
        self.bridge.unsubscribe(dict(name="transcript.shared", arguments={},
            delivery=dict(mode="webhook", url="https://receiver.example/events")))
        count = len(self.transport.calls)
        self.bridge.deliver_pending()
        self.assertEqual(len(self.transport.calls), count)
        self.assertTrue((self.root / f"requests/{request['id']}.json").exists())
        self.subscribe()
        self.now += 8 * 86400
        count = len(self.transport.calls)
        self.bridge.deliver_pending()
        self.assertEqual(len(self.transport.calls), count)

    def test_tampered_transcript_is_rejected(self):
        request = self.request()
        request["transcript"] = "Changed text"
        self.bridge.disk.write(f"requests/{request['id']}.json", request)
        with self.assertRaises(ValueError):
            self.bridge.get_transcript(request["id"], 0)

    def test_arbitrary_path_and_symlink_are_rejected(self):
        with self.assertRaises(ValueError):
            self.bridge.get_transcript("../../private", 0)
        request = self.request()
        path = self.root / f"requests/{request['id']}.json"
        original = path.read_bytes()
        path.unlink()
        target = Path(self.tmp.name) / "private"
        target.write_bytes(original)
        path.symlink_to(target)
        with self.assertRaises((ValueError, OSError)):
            self.bridge.get_transcript(request["id"], 0)

    def test_callback_url_and_signing_secret_are_validated(self):
        with self.assertRaises(ValueError):
            self.bridge.subscribe(dict(name="transcript.shared", arguments={},
                delivery=dict(mode="webhook", url="http://localhost/", secret="whsec_bad")))
        with self.assertRaises(ValueError):
            self.module.validate_callback("https://127.0.0.1/events")
        with self.assertRaises(ValueError):
            self.module.validate_callback("https://user:password@example.com/events")

    def test_subscription_diagnostics_keep_only_safe_status(self):
        secret = "whsec_" + base64.b64encode(b"a" * 32).decode()
        params = dict(name="transcript.shared", arguments={}, delivery=dict(
            mode="webhook", url="https://receiver.example/private-callback", secret=secret))
        result = self.bridge.rpc(dict(jsonrpc="2.0", id=1, method="events/subscribe", params=params))
        self.assertIn("result", result)
        report = self.bridge.disk.read("events-subscribe-status.json")
        self.assertTrue(report["succeeded"])
        self.assertEqual(report["method"], "events/subscribe")
        self.assertEqual(report["callback_verified"], True)
        self.assertNotIn(secret, json.dumps(report))
        self.assertNotIn("receiver.example", json.dumps(report))
        self.assertNotIn("private-callback", json.dumps(report))
        self.assertEqual((self.root / "events-subscribe-status.json").stat().st_mode & 0o777, 0o600)
        class TimeoutTransport:
            def send(self, url, body, headers):
                raise TimeoutError()
        self.bridge.transport = TimeoutTransport()
        result = self.bridge.rpc(dict(jsonrpc="2.0", id=2, method="events/subscribe", params=params))
        self.assertEqual(result["error"]["code"], -32015)
        report = self.bridge.disk.read("events-subscribe-status.json")
        self.assertFalse(report["succeeded"])
        self.assertEqual(report["error_code"], -32015)
        self.assertEqual(report["reason"], "timeout")

    def test_diagnostic_write_failure_does_not_change_protocol_result(self):
        original_write = self.bridge.disk.write
        def unavailable(name, value):
            if name.endswith("-status.json"):
                raise OSError("Diagnostic path unavailable")
            original_write(name, value)
        self.bridge.disk.write = unavailable
        secret = "whsec_" + base64.b64encode(b"a" * 32).decode()
        result = self.bridge.rpc(dict(jsonrpc="2.0", id=1, method="events/subscribe", params=dict(
            name="transcript.shared", arguments={}, delivery=dict(mode="webhook", url="https://receiver.example/events", secret=secret))))
        self.assertIn("result", result)

    def test_callback_rejection_diagnostics_exclude_response_content(self):
        self.transport.send = lambda *args: (403, {"error": "private callback detail"})
        response = self.subscription_rpc()
        self.assertEqual(response["error"]["code"], -32015)
        report = self.bridge.disk.read("events-subscribe-status.json")
        self.assertEqual(report["callback_http_status"], 403)
        self.assertEqual(report["callback_challenge_state"], "missing")
        self.assertNotIn("private callback detail", json.dumps(report))


if __name__ == "__main__":
    unittest.main()
