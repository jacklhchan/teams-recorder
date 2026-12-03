"""Local, incremental Hong Kong Cantonese captions from the recording's mixed PCM."""
import base64
import contextlib
import http.client
import io
import json
from pathlib import Path
import signal
import socket
import subprocess
import sys
import tempfile
import time
import wave
from array import array

RATE = 16000
BLOCK = RATE * 2 // 10  # 100 ms, mono signed Int16
MODEL = "Qwen3-ASR-0.6B-Cantonese-HK-Q8_0.gguf"
PROJECTOR = "Qwen3-ASR-0.6B-Cantonese-HK.mmproj-Q8_0.gguf"


def emit(**event):
    print(json.dumps(event, ensure_ascii=False), flush=True)


class LocalConnection(http.client.HTTPConnection):
    def __init__(self, path):
        super().__init__("localhost", timeout=12)
        self.path = str(path)

    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(self.timeout)
        self.sock.connect(self.path)


@contextlib.contextmanager
def model_server(root, model=MODEL, projector=PROJECTOR):
    with tempfile.TemporaryDirectory(prefix="rec-qwen-", dir="/tmp") as folder:
        path = Path(folder) / "asr.sock"
        process = subprocess.Popen(
            [str(root / "bin/llama-server"), "-m", str(root / model),
             "--mmproj", str(root / projector), "--host", str(path),
             "-c", "4096", "-np", "1"],
            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=sys.stderr)
        try:
            deadline = time.monotonic() + 35
            while process.poll() is None and time.monotonic() < deadline:
                try:
                    with contextlib.closing(LocalConnection(path)) as connection:
                        connection.request("GET", "/health")
                        if connection.getresponse().status == 200:
                            break
                except OSError:
                    pass
                time.sleep(0.1)
            else:
                raise RuntimeError("could not load Hong Kong Qwen model")
            yield path
        finally:
            process.terminate()
            try:
                process.wait(timeout=3)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()


def decode(path, pcm, publish):
    audio = io.BytesIO()
    with wave.open(audio, "wb") as wav:
        wav.setparams((1, 2, RATE, 0, "NONE", ""))
        wav.writeframes(pcm)
    data = base64.b64encode(audio.getvalue()).decode("ascii")
    message = {"role": "user", "content": [{"type": "input_audio", "input_audio": {"data": data, "format": "wav"}}]}
    payload = json.dumps({"messages": [message], "stream": True, "temperature": 0, "seed": 1,
                          "cache_prompt": False, "max_tokens": 240})
    raw = ""
    text = ""
    with contextlib.closing(LocalConnection(path)) as connection:
        connection.request("POST", "/v1/chat/completions", payload, {"Content-Type": "application/json"})
        response = connection.getresponse()
        if response.status != 200:
            raise RuntimeError("local Qwen request failed")
        for line in response:
            if not line.startswith(b"data: "):
                continue
            if line.strip() == b"data: [DONE]":
                return text
            choice = json.loads(line[6:])["choices"][0]
            raw += choice["delta"].get("content") or ""
            _, marker, hypothesis = raw.partition("<asr_text>")
            if marker and hypothesis.strip() != text:
                text = hypothesis.strip()
                publish(text)
    raise RuntimeError("local Qwen response ended early")


def voice_offset(block):
    samples = array("h", block)
    if sum(x*x for x in samples) > len(samples) * 75**2:
        return next(i for i, sample in enumerate(samples) if abs(sample) > 75)
    return None


class Segment:
    """Bound one mono recognition window and anchor hypotheses to its first voiced sample block."""

    def __init__(self, recognize, send, preview_blocks=9):
        self.recognize = recognize
        self.send = send
        self.preview_bytes = BLOCK * preview_blocks
        self.audio = bytearray()
        self.preroll = bytearray()
        self.start = 0
        self.partial = ""
        self.quiet = 0
        self.last_decode = 0

    def preview(self, value):
        # Token streaming restarts from the beginning on each incremental decode.
        if value and not self.partial.startswith(value):
            self.partial = value
            self.send(start=self.start, partial=value)

    def decode(self, final):
        value = self.recognize(self.audio, self.preview)
        if final:
            self.send(start=self.start, commit=value)
            self.audio.clear()
            self.partial = ""
            self.last_decode = self.quiet = 0
        else:
            if value != self.partial:
                self.partial = value
                self.send(start=self.start, partial=value)
            self.last_decode = len(self.audio)

    def feed(self, block, position, preview=True):
        onset = voice_offset(block)
        if not self.audio and onset is None:
            self.preroll.extend(block)
            del self.preroll[:-2*BLOCK]
            return
        if not self.audio:
            self.start = position + onset
            self.send(start=self.start, partial="")
            self.audio.extend(self.preroll)
            self.preroll.clear()
        self.audio.extend(block)
        self.quiet = self.quiet + len(block) if onset is None else 0
        if self.quiet >= BLOCK*5 or len(self.audio) >= BLOCK*80:
            self.decode(True)
        elif preview and len(self.audio) - self.last_decode >= self.preview_bytes:
            self.decode(False)

    def finish(self):
        if self.audio:
            self.decode(True)


def transcribe(source, recognize, send):
    confirmed = ""

    def update(start, commit=None, partial=""):
        nonlocal confirmed
        if commit:
            confirmed = (confirmed + "\n" + commit).lstrip("\n")
        send(confirmed=confirmed, partial=partial)

    segment = Segment(recognize, update)
    position = 0
    while block := source.read(BLOCK):
        segment.feed(block, position)
        position += len(block) // 2
    segment.finish()


if __name__ == "__main__":
    def stop(signum, frame):
        raise SystemExit(0)

    signal.signal(signal.SIGTERM, stop)
    with model_server(Path(sys.argv[1])) as endpoint:
        emit(ready=True)
        transcribe(sys.stdin.buffer, lambda pcm, publish: decode(endpoint, pcm, publish), emit)
        emit(finished=True)
