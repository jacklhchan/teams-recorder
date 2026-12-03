"""Live dialogue from independent microphone/system tracks, signed 16-bit stereo at 16 kHz."""
from array import array
import json
import os
from pathlib import Path
import signal
import sys

# Python -I omits the script directory. Only add the recorder's bundled helpers.
sys.path.insert(0, str(Path(__file__).resolve().parent))
from qwen_live_captions import BLOCK, Segment

SPEAKERS = ("我", "對方")


def split_channels(data):
    if len(data) % 4:
        raise ValueError("Incomplete stereo PCM frame")
    samples = array("h", data)
    return samples[0::2].tobytes(), samples[1::2].tobytes()


def stereo_blocks(source):
    pending = bytearray()
    while chunk := source.read(2 * BLOCK - len(pending)):
        pending.extend(chunk)
        if len(pending) == 2 * BLOCK:
            yield split_channels(pending)
            pending.clear()
    if pending:
        yield split_channels(pending)


class Dialogue:
    def __init__(self):
        self.turns = {}

    def update(self, channel, event):
        key = event["start"], channel
        final = "commit" in event
        text = (event["commit"] if final else event["partial"]).strip()
        if final and not text:
            self.turns.pop(key, None)
        else:
            self.turns[key] = text, final

    def snapshot(self):
        committed, pending = [], []
        stable = True
        for (start, channel), (text, final) in sorted(self.turns.items()):
            stable = stable and final
            if text:
                row = {"id": f"{start}:{channel}", "speaker": SPEAKERS[channel], "text": text}
                (committed if stable else pending).append(row)

        def render(rows):
            return "\n".join(row["speaker"] + "：" + row["text"] for row in rows)

        return {"confirmed": render(committed), "partial": render(pending),
                "committedRows": committed, "pendingRows": pending}


def publisher(send):
    dialogue = Dialogue()
    previous = dialogue.snapshot()

    def publish(channel, **event):
        nonlocal previous
        dialogue.update(channel, event)
        current = dialogue.snapshot()
        if current != previous:
            send(**current)
            previous = current

    return publish


def local_stream(source, decode, send, preview_blocks=9):
    publish = publisher(send)
    channels = [Segment(decode, lambda c=c, **event: publish(c, **event), preview_blocks)
                for c in range(2)]
    position = 0
    for mic, system in stereo_blocks(source):
        channels[0].feed(mic, position)
        channels[1].feed(system, position)
        position += len(mic) // 2
    for channel in channels:
        channel.finish()


def run(engine, argument, source, send):
    if engine not in ("qwenHK", "qwenHK17"):
        raise ValueError("Unknown live caption engine")
    from qwen_live_captions import decode, model_server
    size = "1.7B" if engine == "qwenHK17" else "0.6B"
    name = f"Qwen3-ASR-{size}-Cantonese-HK"
    with model_server(Path(argument), name + "-Q8_0.gguf", name + ".mmproj-Q8_0.gguf") as endpoint:
        send(ready=True)
        local_stream(source, lambda pcm, preview: decode(endpoint, pcm, preview), send)
    send(finished=True)


if __name__ == "__main__":
    # Preserve the JSON pipe even when a native model writes directly to stdout.
    events = os.fdopen(os.dup(sys.stdout.fileno()), "w", encoding="utf-8", buffering=1)
    os.dup2(sys.stderr.fileno(), sys.stdout.fileno())

    def emit(**event):
        print(json.dumps(event, ensure_ascii=False), file=events)

    def stop(signum, frame):
        raise SystemExit(0)

    signal.signal(signal.SIGTERM, stop)
    try:
        with os.fdopen(os.dup(sys.stdin.fileno()), "rb", buffering=0) as source:
            run(sys.argv[1], sys.argv[2], source, emit)
    except Exception as error:
        emit(error=str(error) or type(error).__name__)
        sys.exit(1)
