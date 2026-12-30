"""Verify the offline retrieval screen without any model or runtime dependency."""

from pathlib import Path
import runpy
import tempfile
import unittest

BENCHMARK = runpy.run_path(str(Path(__file__).with_name("benchmark-archive.py")))
SCORE = BENCHMARK["score"]


class ArchiveScreenTests(unittest.TestCase):
    def test_literal_baseline_abstains_on_all_six_unanswerable_questions(self):
        self.assertEqual(
            SCORE(BENCHMARK["literal_scores"](), 1),
            dict(supported=4, wrong_source=0, missed=6, false_citation=0, abstained=6),
        )

    def test_ambiguity_abstains_and_wrong_sources_count_separately(self):
        rows = [[0.0] * len(BENCHMARK["PASSAGES"]) for _ in BENCHMARK["CASES"]]
        rows[0][0] = rows[0][1] = 0.9
        rows[1][0] = 0.9
        rows[-1][0] = 0.85
        self.assertEqual(
            SCORE(rows, 0.85),
            dict(supported=0, wrong_source=1, missed=9, false_citation=1, abstained=5),
        )
        with self.assertRaises(ValueError):
            SCORE(rows[:-1], 0.85)
        rows[0][0] = float("nan")
        with self.assertRaises(ValueError):
            SCORE(rows, 0.85)

    def test_unverified_assets_fail_before_opening_a_session(self):
        with tempfile.TemporaryDirectory() as root:
            (Path(root) / "tokenizer.json").write_text("{}")
            with self.assertRaisesRegex(ValueError, "Unexpected file hash"):
                BENCHMARK["semantic_scores"](Path(root))
