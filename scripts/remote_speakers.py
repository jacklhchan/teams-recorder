"""Meeting-local remote speaker clustering for committed 16 kHz mono turns."""
import math


class MeetingSpeakers:
    def __init__(self):
        self.centres = []

    @staticmethod
    def unit(vector):
        length = math.sqrt(sum(float(x) ** 2 for x in vector))
        if not math.isfinite(length) or length < 1e-8:
            return None
        return tuple(float(x) / length for x in vector)

    def match(self, embedding):
        unit = self.unit(embedding)
        if unit is None:
            return None
        scores = sorted(((sum(x*y for x, y in zip(unit, centre)), i)
                         for i, centre in enumerate(self.centres)), reverse=True)
        if not scores or scores[0][0] < 0.38:
            if len(self.centres) >= 32:
                return None
            self.centres.append(unit)
            return len(self.centres)
        best, index = scores[0]
        if best < 0.55 or (len(scores) > 1 and best - scores[1][0] < 0.10):
            return None
        if best >= 0.68:
            self.centres[index] = self.unit([a * 0.8 + b * 0.2 for a, b in zip(self.centres[index], unit)])
        return index + 1

    def match_known(self, embedding):
        # Short replies may match established speakers but must never seed or move a centre.
        unit = self.unit(embedding)
        if unit is None:
            return None
        scores = sorted(((sum(x*y for x, y in zip(unit, centre)), i)
                         for i, centre in enumerate(self.centres)), reverse=True)
        if not scores or scores[0][0] < 0.57 or (len(scores) > 1 and scores[0][0] - scores[1][0] < 0.14):
            return None
        return scores[0][1] + 1


class LocalSpeakerTracker:
    def __init__(self, model):
        import numpy as np
        import onnxruntime as ort

        opts = ort.SessionOptions()
        opts.intra_op_num_threads = 2
        opts.inter_op_num_threads = 1
        self.session = ort.InferenceSession(str(model), opts, providers=["CPUExecutionProvider"])
        self.groups = MeetingSpeakers()
        self.np = np
        # Kaldi 16 kHz frontend: 25 ms Povey window, 10 ms shift, 80 mel filters.
        self.window = (np.hanning(400) ** 0.85).astype(np.float32)
        mel = lambda hz: 1127 * np.log1p(hz / 700)
        freq = mel(np.arange(257) * 16000 / 512)
        edges = np.linspace(mel(20), mel(8000), 82)
        left = (freq[:, None] - edges[:-2]) / (edges[1:-1] - edges[:-2])
        right = (edges[2:] - freq[:, None]) / (edges[2:] - edges[1:-1])
        self.filters = np.maximum(0, np.minimum(left, right)).astype(np.float32)

    def embed(self, samples):
        np = self.np
        frames = np.lib.stride_tricks.sliding_window_view(samples, 400)[::160].copy()
        frames -= frames.mean(axis=1, keepdims=True)
        frames[:, 1:] -= 0.97 * frames[:, :-1]
        frames[:, 0] *= 0.03
        power = np.abs(np.fft.rfft(frames * self.window, 512)) ** 2
        features = np.log(np.maximum(power @ self.filters, np.finfo(np.float32).eps))
        features -= features.mean(axis=0)
        result = self.session.run(["embedding"], {"x": features[None].astype(np.float32)})[0][0]
        return MeetingSpeakers.unit(result)

    def identify(self, pcm, *, match_short=False):
        np = self.np
        samples = np.frombuffer(pcm, dtype="<i2").astype(np.float32) / 32768
        n = len(samples) // 160
        minimum = 60 if match_short else 120
        if n < minimum:
            return None
        power = (samples[:n*160].reshape(n, 160) ** 2).mean(axis=1)
        active = np.flatnonzero(power > max((75/32768)**2, power.max() * 0.001))
        if len(active) < minimum:
            return None
        voiced = samples[active[0]*160:(active[-1]+1)*160]
        # A single ASR turn can contain multiple voices. Leave inconsistent long turns anonymous.
        if len(voiced) >= 4 * 16000:
            first = self.embed(voiced[:32000])
            last = self.embed(voiced[-32000:])
            if first is None or last is None or np.dot(first, last) < 0.38:
                return None
        embedding = self.embed(voiced)
        if match_short and len(active) < 120:
            return self.groups.match_known(embedding) if embedding is not None else None
        return self.groups.match(embedding) if embedding is not None else None


def postcall_windows(turns, minimum=1200):
    """Longest uncontested interval per turn, in ms. Never match overlapping speech."""
    windows = []
    for i, (start, end) in enumerate(turns):
        cursor, best = start, None
        for j, (a, b) in enumerate(turns):
            if j == i or b <= cursor:
                continue
            if a >= end:
                break
            if a - cursor >= minimum and (not best or a - cursor > best[1] - best[0]):
                best = cursor, a
            cursor = max(cursor, b)
        if end - cursor >= minimum and (not best or end - cursor > best[1] - best[0]):
            best = cursor, end
        windows.append(best)
    return windows


def postcall(model):
    # One bounded block over anonymous pipes. Neither text nor meeting paths enter this worker.
    import base64
    import hashlib
    import json
    import sys
    from pathlib import Path
    if hashlib.sha256(Path(model).read_bytes()).hexdigest() != '53cab20ba8f2eb2f6e2d89ecc18e88ef3222169b61b4419cbc13666744a4574b':
        raise ValueError("Unexpected speaker model")
    request = json.loads(sys.stdin.buffer.readline(8 * 1024 * 1024))
    pcm = base64.b64decode(request["pcm"], validate=True)
    turns = request["turns"]
    if len(turns) > 512 or len(request["centres"]) > 32 or len(pcm) > 120 * 32000:
        raise ValueError("Oversized speaker request")
    tracker = LocalSpeakerTracker(model)
    tracker.groups.centres = request["centres"]
    speakers = [None] * len(turns)
    windows = postcall_windows(turns, minimum=600)
    for short in (False, True):
        for i, window in enumerate(windows):
            if not window:
                continue
            start, end = window
            if (end - start < 1200) == short:
                speakers[i] = tracker.identify(pcm[start * 32:end * 32], match_short=True)
    print(json.dumps(dict(speakers=speakers, centres=tracker.groups.centres), allow_nan=False), flush=True)


if __name__ == "__main__":
    import sys
    if len(sys.argv) == 3 and sys.argv[1] == "--postcall":
        postcall(sys.argv[2])
