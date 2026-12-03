"""Stream this recording's 16 kHz mono PCM to the local Cantonese recognizer."""
from concurrent.futures import ThreadPoolExecutor
import asyncio
import json
import os
import sys

def emit(**event):
    print(json.dumps(event, ensure_ascii=False), file=events)


def local_decoder(model):
    # Load and infer on the same thread. MLX caches this single model for both channels.
    os.environ.update(HF_HUB_OFFLINE="1", TRANSFORMERS_OFFLINE="1")
    import mlx.core as mx
    import numpy as np
    from mlx_whisper.transcribe import ModelHolder, transcribe

    if not os.path.isfile(os.path.join(model, "weights.npz")):
        raise ValueError("Local Whisper weights are missing")
    ModelHolder.get_model(model, mx.float16)

    def decode(pcm, publish):
        audio = np.frombuffer(pcm, dtype="<i2").astype(np.float32) / 32768
        result = transcribe(audio, path_or_hf_repo=model, language="zh", temperature=0.0,
                            condition_on_previous_text=False, verbose=None)
        return result["text"].strip()

    return decode


def create_session(model):
    from whisperlivekit import AudioProcessor, TranscriptionEngine
    from whisperlivekit.config import WhisperLiveKitConfig

    config = WhisperLiveKitConfig(backend_policy="localagreement", backend="mlx-whisper",
                                  model_size="small", model_dir=model, lan="zh",
                                  warmup_file="", pcm_input=True, vac=True, vad=False,
                                  buffer_trimming_sec=6.0)
    engine = TranscriptionEngine(config=config)
    return AudioProcessor(transcription_engine=engine, language="zh")


async def transcribe(model):
    # MLX streams are thread-local. Construct and run the recognizer on one worker.
    loop = asyncio.get_running_loop()
    loop.set_default_executor(ThreadPoolExecutor(max_workers=1))
    session = await asyncio.to_thread(create_session, model)
    reader = asyncio.StreamReader()
    await loop.connect_read_pipe(lambda: asyncio.StreamReaderProtocol(reader), sys.stdin.buffer)
    results = await session.create_tasks()

    async def publish():
        previous = None
        async for result in results:
            if result.error:
                raise RuntimeError(result.error)
            confirmed = "\n".join(line.text for line in result.lines if line.text)
            current = (confirmed, result.buffer_transcription or "")
            if current != previous:
                emit(confirmed=current[0], partial=current[1])
                previous = current

    async def feed():
        while True:
            chunk = await reader.read(3200)
            await session.process_audio(chunk)
            if not chunk:
                break

    emit(ready=True)
    try:
        await asyncio.gather(publish(), feed())
        emit(finished=True)
    finally:
        await session.cleanup()


if __name__ == "__main__":
    events = os.fdopen(os.dup(sys.stdout.fileno()), "w", encoding="utf-8", buffering=1)
    os.dup2(sys.stderr.fileno(), sys.stdout.fileno())
    os.environ.update(HF_HUB_OFFLINE="1", TRANSFORMERS_OFFLINE="1")
    asyncio.run(transcribe(sys.argv[1]))
