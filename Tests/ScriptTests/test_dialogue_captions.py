import importlib.util
from array import array
from pathlib import Path
import unittest

path = Path(__file__).resolve().parents[2] / "scripts/dialogue_captions.py"
spec = importlib.util.spec_from_file_location("dialogue_captions", path)
dialogue = importlib.util.module_from_spec(spec)
spec.loader.exec_module(dialogue)


class DialogueTests(unittest.TestCase):
    def assertSnapshot(self, event, expected):
        self.assertEqual({key: event[key] for key in ("confirmed", "partial")}, expected)
        for field, row_field in (("confirmed", "committedRows"), ("partial", "pendingRows")):
            rendered = "\n".join(r["speaker"] + "：" + r["text"] for r in event[row_field])
            self.assertEqual(event[field], rendered)

    def test_split_isolates_both_sources_including_silence(self):
        mic, remote = dialogue.split_channels(array("h", [0, 2, 1, 0, 3, 4]).tobytes())
        self.assertEqual(array("h", mic).tolist(), [0, 1, 3])
        self.assertEqual(array("h", remote).tolist(), [2, 0, 4])

    def test_turns_order_by_audio_time_even_with_late_results_and_revisions(self):
        state = dialogue.Dialogue()
        state.update(1, {"start": 3, "commit": "好"})
        state.update(0, {"start": 1, "partial": "聽"})
        state.update(0, {"start": 1, "partial": "聽到"})
        self.assertSnapshot(state.snapshot(), {"confirmed": "", "partial": "我：聽到\n對方：好"})
        state.update(0, {"start": 1, "commit": "聽到"})
        self.assertSnapshot(state.snapshot(), {"confirmed": "我：聽到\n對方：好", "partial": ""})

    def test_local_stream_preserves_overlap_and_trailing_speech_on_eof(self):
        from io import BytesIO
        pcm = array("h")
        for mic, remote, frames in [(0, -1000, 8000), (1000, -1000, 16000),
                                    (1000, 0, 8000), (0, 0, 9600), (0, -500, 1600)]:
            pcm.extend(array("h", [mic, remote]) * frames)
        events = []
        def decode(audio, preview):
            values = set(array("h", audio)) - {0}
            self.assertEqual(len(values), 1)
            word = {1000: "答覆", -1000: "提問", -500: "再見"}[values.pop()]
            preview(word[:1])
            return word
        dialogue.local_stream(BytesIO(pcm.tobytes()), decode, lambda **e: events.append(e))
        self.assertSnapshot(events[-1], {"confirmed": "對方：提問\n我：答覆\n對方：再見", "partial": ""})
        self.assertTrue(any(e["partial"] for e in events))

    def test_intake_keeps_reading_while_recognizer_is_busy(self):
        from io import BytesIO
        import threading
        drained = threading.Event()
        class Source(BytesIO):
            def read(self, size):
                data = super().read(size)
                if not data:
                    drained.set()
                return data
        pcm = (array("h", [800, 0]) * (1600 * 15)).tobytes()
        def decode(audio, publish):
            self.assertTrue(drained.wait(timeout=1), "PCM intake blocked on decode")
            return "示例"
        events = []
        dialogue.local_stream(Source(pcm), decode, lambda **event: events.append(event))
        self.assertEqual(events[-1]["confirmed"], "我：示例")

    def test_truncated_frame_is_reported(self):
        from io import BytesIO
        with self.assertRaisesRegex(ValueError, "frame"):
            dialogue.local_stream(BytesIO(bytes(7)), lambda *_: "", lambda **_: None)

    def test_split_preserves_frames_across_unaligned_short_reads(self):
        from io import BytesIO
        class Fragments(BytesIO):
            def read(self, size):
                return super().read(min(size, 7))
        frames = array("h", [3, -9]) * 1700
        pairs = list(dialogue.stereo_blocks(Fragments(frames.tobytes())))
        self.assertEqual(b"".join(a for a, _ in pairs), (array("h", [3]) * 1700).tobytes())
        self.assertEqual(b"".join(b for _, b in pairs), (array("h", [-9]) * 1700).tobytes())

    def test_retired_engines_are_rejected_before_audio_is_read(self):
        from unittest.mock import Mock
        for engine in ("google", "whisper"):
            with self.subTest(engine=engine):
                source, send = Mock(), Mock()
                with self.assertRaisesRegex(ValueError, "Unknown live caption engine"):
                    dialogue.run(engine, "", source, send)
                source.read.assert_not_called()
                send.assert_not_called()

    def test_google_stream_anchors_turns_to_voiced_audio_across_rotations(self):
        try:
            import google_live_captions as google
        except ImportError as error:
            self.skipTest(str(error))
        from datetime import timedelta
        from io import BytesIO
        from types import SimpleNamespace
        class Client:
            calls = 0
            def streaming_recognize(self, requests, timeout):
                self.calls += 1
                config, *chunks = list(requests)
                self_config = config.streaming_config.config
                assert self_config.explicit_decoding_config.audio_channel_count == 1
                def response(text, final, end):
                    result = SimpleNamespace(alternatives=[SimpleNamespace(transcript=text)],
                                             is_final=final, result_end_offset=timedelta(seconds=end))
                    return SimpleNamespace(results=[result])
                if self.calls == 1:
                    yield response("開始", False, 0.26)
                    yield response("開始", True, 0.3)
                else:
                    yield response("完結", True, 0.29)
        pcm = (bytes(3200 * 2) + (array("h", [1000]) * 1600).tobytes()) * 2
        turns = []
        client = Client()
        google.recognize(client, BytesIO(pcm), "example", None, chunks_per_stream=3,
                         on_turn=lambda **e: turns.append(e))
        self.assertEqual(client.calls, 2)
        self.assertEqual(turns, [{"start": 3200, "partial": "開始"},
                                 {"start": 3200, "commit": "開始"},
                                 {"start": 8000, "commit": "完結"}])

    def test_both_tracks_use_selected_language_and_matching_model_files(self):
        from io import BytesIO
        from unittest.mock import patch
        from contextlib import nullcontext
        import qwen_live_captions as qwen
        for engine, size in (("qwenHK", "0.6B"), ("qwenHK17", "1.7B")):
            for language in ("yue", "en", "zh"):
                with self.subTest(engine=engine, language=language):
                    events, seen = [], []
                    def decode(path, pcm, preview, language):
                        seen.append((set(array("h", pcm)), language))
                        return {"yue": "開會", "en": "meeting", "zh": "开会"}[language]
                    with patch.object(qwen, "model_server", return_value=nullcontext("endpoint")) as server, \
                            patch.object(qwen, "decode", decode):
                        dialogue.run(engine, "/model", BytesIO((array("h", [500, -500]) * 1600).tobytes()),
                                     lambda **e: events.append(e), language=language)
                    name = f"Qwen3-ASR-{size}-Cantonese-HK"
                    server.assert_called_once_with(Path("/model"), name + "-Q8_0.gguf", name + ".mmproj-Q8_0.gguf")
                    self.assertEqual(seen, [({500}, language), ({-500}, language)])
                    self.assertEqual(events[0], {"ready": True, "engine": engine, "language": language})
                    self.assertEqual(events[-1], {"finished": True, "engine": engine, "language": language})
                    self.assertEqual([r["speaker"] for r in events[-2]["committedRows"]], ["我", "對方"])

    def test_original_cli_defaults_to_cantonese_and_unknown_language_never_starts_server(self):
        from unittest.mock import Mock, patch
        import qwen_live_captions as qwen
        options = dialogue.arguments(["qwenHK17", "/fixture"])
        self.assertEqual(options.language, "yue")
        self.assertEqual(dialogue.arguments(["qwenHK17", "/fixture", "--language", "zh"]).language, "zh")
        self.assertEqual(qwen.arguments(["/fixture"]).language, "yue")
        self.assertEqual(qwen.arguments(["/fixture", "--language", "en", "--engine", "qwenHK17"]).engine, "qwenHK17")
        with patch.object(qwen, "model_server") as server:
            source = Mock()
            with self.assertRaisesRegex(ValueError, "language"):
                dialogue.run("qwenHK", "/fixture", source, Mock(), language="unsupported")
            server.assert_not_called()
            source.read.assert_not_called()

    def test_overlap_starts_inside_same_capture_block_preserve_order(self):
        from io import BytesIO
        audio = array("h")
        for i in range(1600):
            audio.extend([500 if i >= 800 else 0, -500 if i >= 200 else 0])
        events = []
        def decode(pcm, preview):
            return "早" if min(array("h", pcm)) < 0 else "後"
        dialogue.local_stream(BytesIO(audio.tobytes()), decode, lambda **e: events.append(e))
        self.assertEqual(events[-1]["confirmed"], "對方：早\n我：後")

    def test_late_pending_turn_moves_same_committed_id_between_snapshots(self):
        state = dialogue.Dialogue()
        state.update(1, {"start": 30, "commit": "收到"})
        original = {"id": "30:1", "speaker": "對方", "text": "收到"}
        self.assertEqual(state.snapshot().get("committedRows"), [original])
        state.update(0, {"start": 10, "partial": "收到"})
        self.assertEqual(state.snapshot()["committedRows"], [])
        self.assertEqual(state.snapshot()["pendingRows"], [
            {"id": "10:0", "speaker": "我", "text": "收到"}, original])
        state.update(0, {"start": 10, "commit": "收到"})
        self.assertEqual(state.snapshot()["committedRows"][-1], original)
        self.assertEqual(state.snapshot()["pendingRows"], [])
