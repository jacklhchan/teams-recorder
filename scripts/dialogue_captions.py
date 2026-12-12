"""Live dialogue from independent microphone/system tracks, signed 16-bit stereo at 16 kHz."""
from array import array
import argparse
from bisect import bisect_left
import json
import os
import queue
import threading
from pathlib import Path
import signal
import sys

# Python -I omits the script directory. Only add the recorder's bundled helpers.
sys.path.insert(0, str(Path(__file__).resolve().parent))
from qwen_live_captions import BLOCK, RATE, DEFAULT_LANGUAGE, ENGINES, LANGUAGES, Segment, model_files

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
    def __init__(self, named_speakers=False):
        self.named_speakers = named_speakers
        self.turns = {}
        self._keys = []
        self._committed = []
        self._committed_key_count = 0
        self._dirty_keep = 0

    def _format_row(self, key, text, number):
        start, channel = key
        row = {"id": f"{start}:{channel}", "speaker": SPEAKERS[channel], "text": text}
        if self.named_speakers and channel == 0:
            row["speakerId"] = "me"
        elif number is not None:
            row.update(speaker=f"對方 {number}", speakerId=f"remote-{number}")
        return row

    def _rollback_from(self, idx, key):
        if idx < self._committed_key_count:
            while self._committed and self._committed[-1][0] >= key:
                self._committed.pop()
            if len(self._committed) < self._dirty_keep:
                self._dirty_keep = len(self._committed)
            self._committed_key_count = idx

    def _advance(self):
        while self._committed_key_count < len(self._keys):
            key = self._keys[self._committed_key_count]
            text, final, number = self.turns[key]
            if not final:
                break
            if text:
                self._committed.append((key, self._format_row(key, text, number)))
            self._committed_key_count += 1

    def _pending_rows(self):
        pending = []
        for idx in range(self._committed_key_count, len(self._keys)):
            key = self._keys[idx]
            text, _, number = self.turns[key]
            if text:
                pending.append(self._format_row(key, text, number))
        return pending

    def update(self, channel, event):
        key = event["start"], channel
        final = "commit" in event
        text = (event["commit"] if final else event["partial"]).strip()
        existed = key in self.turns
        if final and not text:
            if not existed:
                return
            idx = bisect_left(self._keys, key)
            self._rollback_from(idx, key)
            del self.turns[key]
            del self._keys[idx]
            self._advance()
            return
        self.turns[key] = text, final, event.get("speaker_number")
        idx = bisect_left(self._keys, key)
        self._rollback_from(idx, key)
        if not existed:
            self._keys.insert(idx, key)
        self._advance()

    def delta(self):
        keep = self._dirty_keep
        appended = [row for _, row in self._committed[keep:]]
        self._dirty_keep = len(self._committed)
        return {"delta": True, "keepCommitted": keep,
                "appendedCommitted": appended, "pendingRows": self._pending_rows()}

    def snapshot(self):
        committed = [row for _, row in self._committed]
        pending = self._pending_rows()

        def render(rows):
            return "\n".join(row["speaker"] + "：" + row["text"] for row in rows)

        return {"confirmed": render(committed), "partial": render(pending),
                "committedRows": committed, "pendingRows": pending}


def publisher(send, named_speakers=False, incremental=False):
    dialogue = Dialogue(named_speakers)
    if incremental:
        last_committed = 0
        last_pending = []

        def publish(channel, **event):
            nonlocal last_committed, last_pending
            dialogue.update(channel, event)
            update = dialogue.delta()
            if (update["keepCommitted"] != last_committed
                    or update["appendedCommitted"]
                    or update["pendingRows"] != last_pending):
                send(**update)
                last_committed = update["keepCommitted"] + len(update["appendedCommitted"])
                last_pending = update["pendingRows"]

        return publish

    previous = dialogue.snapshot()

    def publish(channel, **event):
        nonlocal previous
        dialogue.update(channel, event)
        current = dialogue.snapshot()
        if current != previous:
            send(**current)
            previous = current

    return publish


def local_stream(source, decode, send, preview_blocks=9, identify=None, incremental=False, report_progress=False):
    publish = publisher(send, identify is not None, incremental=incremental)
    end_frame = 0

    def report(channel, **event):
        publish(channel, **event)
        # Only acknowledge finalized audio. A progress tick may include a
        # partially recognized turn still held by the worker when it exits.
        if report_progress and "commit" in event:
            send(committedChannel=channel, committedThrough=end_frame)

    channels = [Segment(decode, lambda c=c, **event: report(c, **event), preview_blocks,
                        identify=identify if c == 1 else None)
                for c in range(2)]
    # Thirty seconds / 1.92 MB of stereo PCM. Only the main thread performs
    # inference and publishes results, in input order for both channels.
    pending = queue.Queue(maxsize=300)
    stopping = threading.Event()

    def enqueue(item):
        while not stopping.is_set():
            try:
                pending.put(item, timeout=0.1)
                return True
            except queue.Full:
                continue
        return False

    def intake():
        try:
            for block in stereo_blocks(source):
                if not enqueue(block):
                    return
        except Exception as error:
            enqueue(error)
        else:
            enqueue(None)

    threading.Thread(target=intake, name="caption-pcm-intake", daemon=True).start()
    position = 0
    next_progress = 2 * RATE
    try:
        while True:
            item = pending.get()
            if item is None:
                break
            if isinstance(item, Exception):
                raise item
            mic, system = item
            # Intermediate previews are expendable when over two seconds behind.
            # Continue processing every PCM frame and every final recognition.
            preview = pending.qsize() < 20
            end_frame = position + len(mic) // 2
            channels[0].feed(mic, position, preview=preview)
            channels[1].feed(system, position, preview=preview)
            position += len(mic) // 2
            # Acknowledge processing after both channels, including silent blocks.
            if report_progress and position >= next_progress:
                send(processedFrames=position)
                next_progress += 2 * RATE
        for channel in channels:
            channel.finish()
    finally:
        stopping.set()


def run(engine, argument, source, send, language=DEFAULT_LANGUAGE, speaker_model=None, incremental=False):
    from qwen_live_captions import decode, model_server
    files = model_files(engine)
    if language not in LANGUAGES:
        raise ValueError("Unsupported live caption language")
    with model_server(Path(argument), *files) as endpoint:
        tracker = None
        if speaker_model:
            try:
                from remote_speakers import LocalSpeakerTracker
                tracker = LocalSpeakerTracker(speaker_model)
            except Exception:  # Model/provider failures must not stop ASR.
                pass
        tracking = {"speakerTracking": tracker is not None} if speaker_model else {}
        send(ready=True, engine=engine, language=language, **tracking)
        def identify(pcm):
            nonlocal tracker
            try:
                return tracker.identify(pcm) if tracker else None
            except Exception:  # A failed optional speaker model leaves the turn anonymous.
                tracker = None
                return None
        local_stream(source, lambda pcm, preview: decode(endpoint, pcm, preview, language), send,
                     identify=identify if tracker else None, incremental=incremental, report_progress=incremental)
    send(finished=True, engine=engine, language=language)


def arguments(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("engine", choices=ENGINES)
    parser.add_argument("model_root", type=Path)
    parser.add_argument("--language", choices=LANGUAGES, default=DEFAULT_LANGUAGE)
    parser.add_argument("--speaker-model", type=Path)
    return parser.parse_args(argv)


if __name__ == "__main__":
    options = arguments()
    # Preserve the JSON pipe even when a native model writes directly to stdout.
    events = os.fdopen(os.dup(sys.stdout.fileno()), "w", encoding="utf-8", buffering=1)
    os.dup2(sys.stderr.fileno(), sys.stdout.fileno())

    def emit(**event):
        print(json.dumps(event, ensure_ascii=False), file=events)

    def stop(signum, frame):
        raise SystemExit(0)

    # A forced app exit bypasses Swift shutdown. Only the isolated group
    # created by Recorder is eligible for this fallback.
    owner = os.environ.get("RECORDER_WORKER_PARENT")
    if owner and owner.isdigit() and os.getpgrp() == os.getpid():
        def watch_owner():
            import time
            while os.getppid() == int(owner):
                time.sleep(0.5)
            os.killpg(os.getpid(), signal.SIGKILL)

        threading.Thread(target=watch_owner, name="caption-owner", daemon=True).start()

    signal.signal(signal.SIGTERM, stop)
    try:
        with os.fdopen(os.dup(sys.stdin.fileno()), "rb", buffering=0) as source:
            run(options.engine, options.model_root, source, emit, options.language, options.speaker_model,
                incremental=True)
    except Exception as error:
        emit(error=str(error) or type(error).__name__)
        sys.exit(1)
