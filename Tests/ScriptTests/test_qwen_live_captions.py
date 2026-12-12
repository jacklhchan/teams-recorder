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


class ForcedLanguageTests(unittest.TestCase):
    def decode(self, chunks, language):
        import json
        from unittest.mock import MagicMock, patch
        client = MagicMock()
        reply = MagicMock(status=200)
        reply.__iter__.return_value = [
            ("data: " + json.dumps({"choices": [{"delta": {"content": part}}]}) + "\n").encode()
            for part in chunks
        ] + [b"data: [DONE]\n"]
        client.getresponse.return_value = reply
        published = []
        with patch.object(qwen, "LocalConnection", return_value=client):
            final = qwen.decode("/fixture-only", bytes(32), published.append, language)
        method, url, body, _ = client.request.call_args.args
        self.assertEqual((method, url), ("POST", "/v1/chat/completions"))
        return json.loads(body), published, final

    def test_asr_prefill_and_plain_continuations_for_each_language(self):
        for code, language, chunks in (("en", "English", ["Stand", " up"]),
                                       ("zh", "Chinese", ["大家", "早上好"]),
                                       ("yue", "Cantonese", ["大家", "早晨"])):
            with self.subTest(code=code):
                payload, updates, final = self.decode(chunks, code)
                self.assertEqual(payload["messages"][-1], {"role": "assistant", "content": f"language {language}<asr_text>"})
                self.assertTrue(payload["continue_final_message"])
                self.assertFalse(payload["add_generation_prompt"])
                self.assertEqual(payload["messages"][0]["content"][0]["type"], "input_audio")
                self.assertEqual(updates, [chunks[0], "".join(chunks)])
                self.assertEqual(final, "".join(chunks))

    def test_auto_allows_model_to_choose_language_per_utterance(self):
        payload, updates, final = self.decode(["language ", "English<asr_text>", "check BGP 路由"], "auto")
        self.assertEqual([m["role"] for m in payload["messages"]], ["user"])
        self.assertTrue(payload["add_generation_prompt"])
        self.assertEqual(updates, ["check BGP 路由"])
        self.assertEqual(final, updates[-1])

    def test_optional_echoed_prefill_is_hidden_even_when_split_across_tokens(self):
        _, updates, final = self.decode(["lang", "uage English<asr", "_text>", "First", " item"], "en")
        self.assertEqual(updates, ["First", "First item"])
        self.assertEqual(final, "First item")

    def test_empty_audio_header_and_repeated_asr_marker_stay_out_of_the_transcript(self):
        _, updates, final = self.decode(["language ", "None<asr_text>"], "en")
        self.assertEqual((updates, final), ([], ""))
        _, updates, final = self.decode(["<asr", "_text>", "你好"], "zh")
        self.assertEqual((updates, final), (["你好"], "你好"))

    def test_clustered_control_headers_never_hide_or_pollute_spoken_text(self):
        cases = [
            ["language ", "None<asr_text>", "Hello"],
            ["\nlang", "uage English<asr_text>", "<asr", "_text>Hello"],
            ["language Chi", "nese<asr_text>", "Hello"],
        ]
        for chunks in cases:
            with self.subTest(chunks=chunks):
                _, updates, final = self.decode(chunks, "en")
                self.assertEqual((updates, final), (["Hello"], "Hello"))

    def test_transcript_can_consist_of_the_literal_word_language(self):
        _, updates, final = self.decode(["lang", "uage"], "en")
        self.assertEqual(final, "language")
        self.assertEqual(updates[-1], "language")

    def test_launch_enables_assistant_prefill_with_the_matching_local_files(self):
        from unittest.mock import patch
        for engine in ("qwenHK", "qwenHK17"):
            with self.subTest(engine=engine):
                root = Path("/fixture/model")
                model, projector = qwen.model_files(engine)
                with patch.object(qwen.subprocess, "Popen") as spawn, patch.object(qwen, "LocalConnection") as connection:
                    spawn.return_value.poll.return_value = None
                    connection.return_value.getresponse.return_value.status = 200
                    with qwen.model_server(root, model, projector) as endpoint:
                        args = spawn.call_args.args[0]
                        self.assertIn("--prefill-assistant", args)
                        self.assertEqual(args[args.index("-m") + 1], str(root / model))
                        self.assertEqual(args[args.index("--mmproj") + 1], str(root / projector))
                        self.assertEqual(args[args.index("--host") + 1], str(endpoint))
                        self.assertEqual(endpoint.name, "asr.sock")
                    spawn.return_value.terminate.assert_called_once()
