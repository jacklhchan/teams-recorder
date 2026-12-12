"""Local-only Qwen MLX worker. Paths come from Recorder-owned private scratch.
No server or ASR decoding; aligns the supplied text to a bounded audio clip.
"""
import json
import math
import os
import sys
from pathlib import Path


def main():
    request_path, output_path = map(Path, sys.argv[1:])
    if request_path.stat().st_size > 2 * 1024 * 1024:
        raise ValueError('request too large')
    request = json.loads(request_path.read_text())
    language = {'yue': 'Cantonese', 'en': 'English', 'zh': 'Chinese'}[request['language']]
    jobs = request['jobs']
    if not 1 <= len(jobs) <= 60:
        raise ValueError('job count')
    import mlx.core as mx
    import numpy as np
    from scipy.signal import resample_poly
    from mlx_audio.stt import load
    mx.set_default_device(mx.gpu)
    model = load(request['modelPath'])
    results = []
    for job in jobs:
        audio_path = Path(job['audioPath'])
        if audio_path.parent.resolve() != request_path.parent.resolve():
            raise ValueError('audio outside scratch')
        if not 0 < audio_path.stat().st_size <= 96 * 1024 * 1024 or len(job['text']) > 32000:
            raise ValueError('input bounds')
        audio = np.fromfile(audio_path, dtype='<f4')
        rate = int(job['sampleRate'])
        if rate <= 0 or rate > 192000 or len(audio) / rate > 120.1 or not np.isfinite(audio).all():
            raise ValueError('invalid PCM')
        if rate != 16000:
            divisor = math.gcd(rate, 16000)
            audio = resample_poly(audio, 16000 // divisor, rate // divisor).astype(np.float32)
        aligned = model.generate(audio=audio, text=job['text'], language=language)
        results.append({'sourceID': job['sourceID'], 'words': [
            {'text': item.text, 'start': item.start_time, 'end': item.end_time}
            for item in aligned.items]})
    data = json.dumps({'device': 'gpu', 'model': 'Qwen3-ForcedAligner-0.6B-bf16', 'sources': results}, ensure_ascii=False, allow_nan=False)
    if len(data.encode()) > 8 * 1024 * 1024:
        raise ValueError('response too large')
    fd = os.open(output_path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, 'w') as stream:
        stream.write(data)


if __name__ == '__main__':
    main()
