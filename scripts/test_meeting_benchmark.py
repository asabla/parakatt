"""Synthetic scoring must be invariant to local speaker IDs and penalize ambiguity."""

import runpy
from pathlib import Path
import unittest

MODULE = runpy.run_path(str(Path(__file__).with_name("benchmark-meetings.py")))
DIARIZATION = MODULE["diarization_scores"]
CPWER = MODULE["speaker_word_errors"]


class MeetingScoringTests(unittest.TestCase):
    def setUp(self):
        self.reference = [
            dict(speaker_id=0, start_secs=0.0, end_secs=2.0, text="hello there"),
            dict(speaker_id=1, start_secs=1.0, end_secs=3.0, text="good morning"),
        ]

    def test_swapped_speaker_ids_and_overlap(self):
        predicted = [dict(turn, speaker_id=7 - turn["speaker_id"]) for turn in self.reference]
        report = DIARIZATION(self.reference, predicted, 3.0)
        self.assertEqual(report["clip_activity_error_rate"], 0.0)
        self.assertEqual(report["overlap_recall"], 1.0)
        predicted.pop()
        report = DIARIZATION(self.reference, predicted, 3.0)
        self.assertGreater(report["clip_activity_error_rate"], 0.0)
        self.assertEqual(report["overlap_recall"], 0.0)

    def test_permutation_invariant_speaker_word_errors(self):
        rows = [dict(turn, speaker=f"Speaker {7 - turn['speaker_id']}") for turn in self.reference]
        self.assertEqual(CPWER(self.reference, rows)["cpwer"], 0.0)
        rows[0]["speaker"] = "Unknown speaker"
        self.assertGreater(CPWER(self.reference, rows)["cpwer"], 0.0)
