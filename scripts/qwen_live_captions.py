"""Local incremental transcription with the Hong Kong Qwen ASR models."""
import argparse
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
ENGINES = {"qwenHK": "0.6B", "qwenHK17": "1.7B"}
LANGUAGES = {"yue": "Cantonese", "en": "English", "zh": "Chinese", "auto": None}
DEFAULT_LANGUAGE = "yue"


def model_files(engine):
    if engine not in ENGINES:
        raise ValueError("Unknown live caption engine")
    name = f"Qwen3-ASR-{ENGINES[engine]}-Cantonese-HK"
    return name + "-Q8_0.gguf", name + ".mmproj-Q8_0.gguf"


MODEL, PROJECTOR = model_files("qwenHK")


def asr_prefix(language):
    if language not in LANGUAGES:
        raise ValueError("Unsupported live caption language")
    return "" if language == "auto" else f"language {LANGUAGES[language]}<asr_text>"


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
             "-c", "4096", "-np", "1", "--prefill-assistant"],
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


# Runtimes may echo headers (including an unspecified language) before the
# continuation. Consume complete headers and withhold incomplete ones during SSE.
ASR_HEADERS = tuple(asr_prefix(code) for code in LANGUAGES if code != "auto") + ("language None<asr_text>", "<asr_text>")


def transcription_text(raw, final=False):
    text = raw.lstrip()
    while text:
        header = next((h for h in ASR_HEADERS if text.startswith(h)), None)
        if header is None:
            if not final and any(h.startswith(text) for h in ASR_HEADERS):
                return ""
            break
        text = text[len(header):].lstrip()
    return text.rstrip()


def decode(path, pcm, publish, language=DEFAULT_LANGUAGE):
    prefix = asr_prefix(language)
    audio = io.BytesIO()
    with wave.open(audio, "wb") as wav:
        wav.setparams((1, 2, RATE, 0, "NONE", ""))
        wav.writeframes(pcm)
    data = base64.b64encode(audio.getvalue()).decode("ascii")
    message = {"role": "user", "content": [{"type": "input_audio", "input_audio": {"data": data, "format": "wav"}}]}
    # Qwen3-ASR's forced-language token sequence goes immediately after
    # <|im_start|>assistant. Continue it without appending a new assistant turn.
    messages = [message]
    if prefix:
        messages.append({"role": "assistant", "content": prefix})
    payload = json.dumps({"messages": messages, "continue_final_message": bool(prefix),
                          "add_generation_prompt": not prefix,
                          "stream": True, "temperature": 0, "seed": 1, "cache_prompt": False, "max_tokens": 240})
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
                final = transcription_text(raw, final=True)
                if final != text:
                    publish(final)
                return final
            choice = json.loads(line[6:])["choices"][0]
            raw += choice["delta"].get("content") or ""
            hypothesis = transcription_text(raw)
            if hypothesis != text:
                text = hypothesis
                publish(text)
    raise RuntimeError("local Qwen response ended early")


def voice_offset(block):
    samples = array("h", block)
    if sum(x*x for x in samples) > len(samples) * 75**2:
        return next(i for i, sample in enumerate(samples) if abs(sample) > 75)
    return None


class Segment:
    """Bound one mono recognition window and anchor hypotheses to its first voiced sample block."""

    def __init__(self, recognize, send, preview_blocks=9, identify=None):
        self.identify = identify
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
            speaker = self.identify(self.audio) if value and self.identify else None
            label = {"speaker_number": speaker} if speaker is not None else {}
            self.send(start=self.start, commit=value, **label)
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


def arguments(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("model_root", type=Path)
    parser.add_argument("--engine", choices=ENGINES, default="qwenHK")
    parser.add_argument("--language", choices=LANGUAGES, default=DEFAULT_LANGUAGE)
    return parser.parse_args(argv)


if __name__ == "__main__":
    options = arguments()

    def stop(signum, frame):
        raise SystemExit(0)

    signal.signal(signal.SIGTERM, stop)
    with model_server(options.model_root, *model_files(options.engine)) as endpoint:
        emit(ready=True, engine=options.engine, language=options.language)
        transcribe(sys.stdin.buffer, lambda pcm, publish: decode(endpoint, pcm, publish, options.language), emit)
    emit(finished=True, engine=options.engine, language=options.language)
