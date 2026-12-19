from pathlib import Path
import sys
import unittest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
from dialogue_captions import Dialogue
from remote_speakers import MeetingSpeakers


class SpeakerTests(unittest.TestCase):
    def test_source_labels_remain_local_to_each_meeting_and_uncertain_turns_are_unassigned(self):
        group = MeetingSpeakers()
        self.assertEqual(group.match([1., 0.]), 1)
        self.assertEqual(group.match([0., 1.]), 2)
        self.assertEqual(group.match([0.99, 0.01]), 1)
        self.assertIsNone(group.match([0.7, 0.7]))
        self.assertIsNone(group.match([0., 0.]))
        self.assertEqual(MeetingSpeakers().match([0., 1.]), 1)

    def test_committed_remote_turn_keeps_worker_row_id_and_speaker_id(self):
        dialogue = Dialogue(named_speakers=True)
        dialogue.update(1, {"start": 42, "partial": "早"})
        dialogue.update(1, {"start": 42, "commit": "早晨", "speaker_number": 2})
        dialogue.update(0, {"start": 99, "commit": "收到"})
        remote, mic = dialogue.snapshot()["committedRows"]
        self.assertEqual(remote, {"id": "42:1", "text": "早晨", "speaker": "對方 2", "speakerId": "remote-2"})
        self.assertEqual(mic["speakerId"], "me")
        dialogue.update(1, {"start": 120, "commit": "嗯"})
        self.assertNotIn("speakerId", dialogue.snapshot()["committedRows"][-1])

    def test_postcall_windows_exclude_other_voices_and_preserve_short_turns(self):
        from remote_speakers import postcall_windows
        self.assertEqual(postcall_windows([[0, 3000], [2500, 5000], [5000, 5100]]),
                         [(0, 2500), (3000, 5000), None])
        self.assertEqual(postcall_windows([[0, 9000], [1000, 8000], [3000, 5000]]),
                         [None, None, None])
        self.assertEqual(postcall_windows([[0, 6000], [2000, 3000]]), [(3000, 6000), None])

    def test_short_reply_can_only_match_an_existing_unambiguous_centre(self):
        group = MeetingSpeakers()
        self.assertIsNone(group.match_known([1., 0.]))
        group.match([1., 0.])
        group.match([0., 1.])
        snapshot = list(group.centres)
        self.assertEqual(group.match_known([0.9, 0.1]), 1)
        self.assertIsNone(group.match_known([0.65, 0.65]))
        self.assertIsNone(group.match_known([-1., 0.]))
        self.assertEqual(group.centres, snapshot)
