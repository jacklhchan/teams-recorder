import importlib.util
import io
from pathlib import Path
import struct
import unittest

helper = Path(__file__).resolve().parents[2] / "scripts/qwen_live_captions.py"
spec = importlib.util.spec_from_file_location("qwen_live_captions", helper)
qwen = importlib.util.module_from_spec(spec)
spec.loader.exec_module(qwen)


class QwenCaptionsTests(unittest.TestCase):
    def test_silence_does_not_generate_words(self):
        events = []
        qwen.transcribe(io.BytesIO(bytes(64000)), lambda *args: self.fail("decoded silence"),
                        lambda **event: events.append(event))
        self.assertFalse(any(e.get("partial") or e.get("confirmed") for e in events))

    def test_revises_partial_and_flushes_short_tail_at_eof(self):
        loud = struct.pack("<h", 1800) * 16000
        output = []
        def decode(pcm, publish):
            word = "開會" if len(pcm) > len(loud) else "開"
            publish(word)
            return word
        qwen.transcribe(io.BytesIO(loud + loud[:8000]), decode, lambda **event: output.append(event))
        self.assertTrue(any(e.get("partial") == "開" for e in output))
        self.assertEqual(output[-1], {"confirmed": "開會", "partial": ""})
