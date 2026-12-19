"""Recorder's local Community-1 worker. Input is mono s16le, output is timing only."""
import hashlib
import json
import os
from pathlib import Path
import sys
import time

# Hashes pinned at packaging time. Never load untrusted checkpoints from a recording.
MODELS = {
    "community-1/config.yaml": "5ce2bfa9a938dc132cec1172592d65173cbb8f444ea1e4133f10f9391de155be",
    "community-1/plda/plda.npz": "9b77bcd840692710dd3496f62ecfeed8d8e5f002fd991b785079b244eab7d255",
    "community-1/plda/xvec_transform.npz": "325f1ce8e48f7e55e9c8aa47e05d2766b7c48c4b25b8de8dd751e7a4cc5fbe8f",
    "community-1/embedding/pytorch_model.bin": "6f10ff60898a1d185fa22e1d11e0bfa8a92efec811f11bca48cb8cafebefd929",
    "community-1/segmentation/pytorch_model.bin": "7ad24338d844fb95985486eb1a464e32d229f6d7a03c9abe60f978bacf3f816e",
    "Frame19.mlpackage/Data/com.apple.CoreML/model.mlmodel": "65789b22ef33fce69b2a7054b21ef39d35bb7a553c0bd21721a26b157b76e90c",
    "Frame19.mlpackage/Data/com.apple.CoreML/weights/weight.bin": "b8c030fc8b0053f9274f4f54a87e9c575ce2df9dd207f4098a1ca96ec0dfa57f",
    "Frame19.mlpackage/Manifest.json": "fb105e108904ea075e8bf466681260545b7b315358569ebde02588f28ab5158d",
    "Segment19.mlpackage/Data/com.apple.CoreML/model.mlmodel": "cb9269d0e88fb3d09b3c18e339ee2912abc982bb41fc8f91483707f0fa422269",
    "Segment19.mlpackage/Data/com.apple.CoreML/weights/weight.bin": "64f0b14bf92b04211a2c74decb073165bd850a5c9ef11ea4636676f7bbf20f68",
    "Segment19.mlpackage/Manifest.json": "935eb9fd332d364c8fc5ac273d961aa98ada6ef9f0bdc8d13bfa3f4450c1fd0d"
}


def run(root, mode):
    if mode not in ("balanced", "fast"):
        raise ValueError("unsupported mode")
    os.environ.update(HF_HUB_OFFLINE="1", HF_HUB_DISABLE_TELEMETRY="1",
                      PYANNOTE_METRICS_ENABLED="0", OMP_NUM_THREADS="4",
                      VECLIB_MAXIMUM_THREADS="4", OPENBLAS_NUM_THREADS="1",
                      MPLCONFIGDIR=str(root / "mpl"))
    for path, digest in MODELS.items():
        if mode == "fast" and path.startswith("Segment19"):
            continue
        if hashlib.sha256((root / path).read_bytes()).hexdigest() != digest:
            raise ValueError("unexpected model")
    sys.path.insert(0, str(root / "packages"))
    import numpy as np
    import torch
    torch.backends.mkldnn.enabled = False
    torch.set_num_threads(4)
    torch.set_num_interop_threads(1)
    torch.manual_seed(42)
    np.random.seed(42)
    from pyannote.audio import Pipeline
    sys.path.insert(0, str(root / "mltools"))
    import coremltools as ct

    pipeline = Pipeline.from_pretrained(root / "community-1")
    pipeline.to(torch.device("cpu"))
    pipeline.embedding_batch_size = 3
    pipeline.segmentation_batch_size = 16 if mode == "fast" else 1
    if mode == "fast":
        if not torch.backends.mps.is_available():
            raise RuntimeError("Metal unavailable")
        pipeline._segmentation.to(torch.device("mps"))
    else:
        segment = ct.models.MLModel(str(root / "Segment19.mlpackage"), compute_units=ct.ComputeUnit.ALL)

        def segment_one(wave):
            if wave.shape[0] != 1:
                raise ValueError("wrong segmentation batch")
            return torch.from_numpy(segment.predict({"wave": wave.numpy()})["probs"])
        pipeline._segmentation.model.forward = segment_one

    encoder = ct.models.MLModel(str(root / "Frame19.mlpackage"), compute_units=ct.ComputeUnit.ALL)
    original = pipeline._embedding
    model = original.model_

    class SharedEncoder:
        # Community-1 produces three masks per window. Encode identical audio
        # once, then apply the original weighted pooling separately to each mask.
        dimension = original.dimension
        sample_rate = original.sample_rate
        min_num_samples = original.min_num_samples

        @torch.inference_mode()
        def __call__(self, waveforms, masks):
            if len(waveforms) != 3 or not all(torch.equal(waveforms[0], x) for x in waveforms[1:]):
                raise ValueError("incompatible pyannote window layout")
            features = model.compute_fbank(waveforms[:1]).numpy()
            frames = torch.from_numpy(encoder.predict({"features": features})["encoded"])
            return model.forward_embedding(frames, weights=masks[None]).reshape(3, -1).numpy()

    pipeline._inferences["_embedding"] = SharedEncoder()
    pcm = bytearray()
    while block := sys.stdin.buffer.read(1024 * 1024):
        pcm.extend(block)
    if not pcm or len(pcm) % 2:
        raise ValueError("invalid PCM")
    audio = torch.frombuffer(pcm, dtype=torch.int16).unsqueeze(0).float().div_(32768)
    del pcm
    last = {}

    def progress(step_name, step_artifact, file=None, completed=None, total=None, **kwargs):
        if step_name not in ("segmentation", "embeddings") or completed is None or not total:
            return
        now = time.monotonic()
        if now - last.get(step_name, -10) >= 1 or completed == total:
            print(json.dumps({"step": step_name, "percent": min(100, int(100 * completed / total))}), flush=True)
            last[step_name] = now

    result = pipeline({"waveform": audio, "sample_rate": 16000}, hook=progress)
    speakers = {}
    regions = []
    for interval, _, label in result.exclusive_speaker_diarization.itertracks(yield_label=True):
        number = speakers.setdefault(label, len(speakers) + 1)
        regions.append([interval.start, interval.end, number])
    print(json.dumps({"regions": regions, "samples": audio.shape[-1]}, allow_nan=False), flush=True)


if __name__ == "__main__":
    run(Path(sys.argv[1]).resolve(), sys.argv[2])
