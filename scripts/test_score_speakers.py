"""Synthetic checks of speaker and identity scoring with overlapping turns."""

import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

from score_speakers import score


def turn(start, end, speaker, identity=None):
    return dict(start_secs=start, end_secs=end, speaker_id=speaker, identity=identity)


class ScoreTests(unittest.TestCase):
    def setUp(self):
        self.meeting = dict(
            kind="synthetic",
            language="mixed",
            acoustics="room",
            duration_secs=60,
            reference=[turn(0, 4, "private-a"), turn(3, 5, "private-b"), turn(5, 6, "private-c")],
            predicted=[turn(0, 4, "3", "private-a"), turn(3, 5, "2", "private-b"), turn(5, 6, "1")],
            correction_operations=2,
            review_secs=3,
            passages=[
                dict(expected="private-a", suggested="private-a"),
                dict(expected="private-b", suggested=None),
                dict(expected=None, suggested="private-a"),
            ],
        )

    def test_overlap_permutation_abstention_and_effort(self):
        report = score(self.meeting)
        self.assertEqual(report["diarization_error_rate"], 0)
        self.assertEqual(report["attribution_error_rate"], 0)
        self.assertAlmostEqual(report["correct_identity_coverage"], 6 / 7)
        self.assertEqual(report["suggestion_error_rate"], 0.5)
        self.assertEqual(report["abstentions"], 1)
        self.assertEqual(report["overlap_recall"], 1)
        self.assertEqual(report["corrections_per_hour"], 120)
        self.assertEqual(report["review_minutes_per_hour"], 3)
        self.assertNotIn("private", json.dumps(report))

    def test_wrong_name_is_independent_of_track_mapping(self):
        self.meeting["predicted"][0]["identity"] = "private-b"
        report = score(self.meeting)
        self.assertEqual(report["diarization_error_rate"], 0)
        self.assertEqual(report["wrong_identity_secs"], 4)
        self.assertAlmostEqual(report["attribution_error_rate"], 4 / 6)

    def test_merged_speakers_missed_overlap_and_false_alarm(self):
        self.meeting["predicted"] = [turn(0, 7, "single")]
        report = score(self.meeting)
        self.assertAlmostEqual(report["diarization_error_rate"], 4 / 7)
        self.assertEqual(report["confusion_secs"], 2)
        self.assertEqual(report["missed_secs"], 1)
        self.assertEqual(report["false_alarm_secs"], 1)
        self.assertEqual(report["overlap_recall"], 0)
        self.assertIsNone(report["attribution_error_rate"])
        self.meeting["predicted"] = []
        self.assertEqual(score(self.meeting)["diarization_error_rate"], 1)

    def test_consent_intervals_and_categories_fail_closed(self):
        for invalid in [
            dict(kind="consented"),
            dict(kind="consented", consent_confirmed=1),
            dict(acoustics="private-name"),
            dict(language="private-name"),
            dict(reference=[]),
            dict(review_secs=float("nan")),
            dict(correction_operations=True),
            dict(predicted=[turn(0, 1, "a"), turn(0.5, 2, "a")]),
            dict(predicted=[turn(1, 63, "a")]),
        ]:
            with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                score({**self.meeting, **invalid})

    def test_command_suppresses_private_paths_and_labels(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "sensitive-name.json"
            for data in (self.meeting, {**self.meeting, "kind": "consented"}):
                path.write_text(json.dumps(data))
                result = subprocess.run(
                    [sys.executable, str(Path(__file__).with_name("score_speakers.py")), str(path)],
                    capture_output=True,
                    text=True,
                )
                self.assertEqual(result.returncode, 0 if data["kind"] == "synthetic" else 2)
                for secret in ("sensitive-name", "private-a", directory):
                    self.assertNotIn(secret, result.stdout + result.stderr)
