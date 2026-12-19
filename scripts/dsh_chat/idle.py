"""Passive DSH turn and pending-input guard. No transcript or session/page call."""
import http.cookiejar
import json
from pathlib import Path
import urllib.error
import urllib.parse
import urllib.request
import uuid


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args):
        return None


def idle(root, profile):
    port, tunnel = {"Presales": (3081, 33081), "Main": (3085, 33085)}[profile]
    home = root / profile / "home"
    url = urllib.parse.urlsplit((home / ".ssh-launch-url").read_text().strip())
    if url.netloc != f"127.0.0.1:{tunnel}":
        raise ValueError("unexpected endpoint")
    client = urllib.request.build_opener(
        NoRedirect(), urllib.request.ProxyHandler({}),
        urllib.request.HTTPCookieProcessor(http.cookiejar.CookieJar()))

    def request(path, body=None):
        headers = {"Host": url.netloc, "Origin": "http://" + url.netloc, "Content-Type": "application/json"}
        req = urllib.request.Request(f"http://127.0.0.1:{port}" + path, data=body, headers=headers)
        with client.open(req, timeout=5) as reply:
            return reply.read()

    try:
        request("/?" + url.query)
    except urllib.error.HTTPError as error:
        if error.code not in {302, 303, 307}:
            raise RuntimeError("DSH auth failed") from None

    def state(sid):
        rid = str(uuid.uuid4())
        body = dict(type="client-request", rpcId=rid, method="session/state",
                    payload={"args": {"request": {"sessionId": sid}}})
        response = json.loads(request("/api/session/state", json.dumps(body).encode()))
        if response.get("rpcId") != rid or not response.get("result", {}).get("ok"):
            raise RuntimeError("DSH metadata unavailable")
        value = response["result"]["value"]
        return bool(value["running"]), bool(value["pendingInput"]), bool(value["queue"])

    path = home / "storages/workspace.json"
    before = path.read_bytes()
    rows = json.loads(before)["tables"]["workspaces"].values()
    ids = {sid for row in rows for sid in row["sessionIds"]}
    states = [state(sid) for sid in ids]
    print(profile, "checked", len(ids), "running/pending/queued", [sum(col) for col in zip(*states)])
    if not states or any(any(s) for s in states) or path.read_bytes() != before:
        raise RuntimeError("DSH state active or changing")


if __name__ == "__main__":
    for profile in ("Presales", "Main"):
        idle(Path.cwd(), profile)
