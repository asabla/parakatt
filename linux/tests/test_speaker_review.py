import io
import os
import sqlite3
import tempfile
import unittest
import wave
from pathlib import Path

from parakatt_linux.speaker_review import wav_clip


class ReplayTests(unittest.TestCase):
    def test_only_the_selected_window_is_buffered(self):
        with tempfile.TemporaryDirectory() as root:
            file = Path(root) / "local.wav"
            with wave.open(str(file), "wb") as target:
                target.setparams((1, 2, 8000, 0, "NONE", ""))
                target.writeframes(b"\x00\x00" * 8000 + b"\x04\x00" * 80000)
            with wave.open(io.BytesIO(wav_clip(file, 1, 11)), "rb") as result:
                self.assertEqual(result.getnframes(), 64000)
                self.assertEqual(result.readframes(1), b"\x04\x00")
            with wave.open(io.BytesIO(wav_clip(file, 1, 1.5)), "rb") as result:
                self.assertEqual(result.getnframes(), 4000)
            for start, end in [(12, 13), (-1, 1), (3, 3)]:
                with self.assertRaises(ValueError):
                    wav_clip(file, start, end)


@unittest.skipUnless(os.environ.get("PARAKATT_TEST_QT"), "Set PARAKATT_TEST_QT=1")
class SpeakerDialogTests(unittest.TestCase):
    def setUp(self):
        from PySide6.QtWidgets import QApplication, QWidget

        from parakatt_linux.backend import Backend, Paths

        self.app = QApplication.instance() or QApplication([])
        self.window = QWidget()
        self.addCleanup(self.window.close)
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.backend = Backend(Paths.discover(data=self.root))
        self.core = self.backend.engine

    def test_merge_and_undo_across_timed_and_untimed_turns(self):
        from parakatt_linux.speaker_review import SpeakerReviewDialog

        text = (Path(__file__).parents[2] / "Tests/Fixtures/huddle.json").read_text()
        record = self.core.import_transcript(self.backend.api.request("slack", "Huddle", text))
        dialog = SpeakerReviewDialog(self.window, self.core, record.id)
        self.assertTrue(dialog.source.isHidden())
        dialog.items.setCurrentRow(0)
        self.assertFalse(dialog.play.isEnabled())
        dialog.items.item(1).setSelected(True)
        dialog.name.setText("Sam")
        dialog.assign.click()
        self.assertEqual(
            [u.speaker for u in self.core.get_imported_utterances(record.id)], ["Sam", "Sam"]
        )
        dialog.items.setCurrentRow(0)
        dialog.expand.click()
        self.assertEqual(dialog.indices(), [0, 1])
        self.assertIsNone(dialog.player)
        dialog.undo.click()
        self.assertEqual(
            [u.speaker for u in self.core.get_imported_utterances(record.id)], ["U123", "U456"]
        )
        dialog.close()

    def test_comparison_requires_source_selection_and_confirmation(self):
        from parakatt_linux.speaker_review import SpeakerReviewDialog

        text = """WEBVTT

00:00:11.000 --> 00:00:13.000
<v Lee>Please check the invoice.</v>

00:00:21.000 --> 00:00:23.000
<v Åsa>Vi granskar offerten på tisdag.</v>"""
        self.core.import_transcript(self.backend.api.request("teams", "Staff", text))
        with sqlite3.connect(next(self.root.rglob("transcriptions.db"))) as conn:
            conn.execute("""INSERT INTO transcriptions(id,created_at,duration_secs,source,mode,text)
                        VALUES ('local','2026-01-01',15,'meeting','dictation','notes')""")
            conn.executemany(
                """INSERT INTO transcript_segments(transcription_id,text,start_secs,end_secs,speaker)
                        VALUES ('local',?,?,?,?)""",
                [
                    ("Please check the invoice.", 1, 3, "Me"),
                    ("Vi granskar offerten på tisdag.", 11, 13, "Unknown speaker"),
                ],
            )
        dialog = SpeakerReviewDialog(self.window, self.core, "local")
        self.assertFalse(dialog.compare.isEnabled())
        dialog.source.setCurrentIndex(1)
        self.assertFalse(dialog.matches)
        dialog.compare.click()
        dialog.uncertain.setChecked(True)
        self.assertEqual(dialog.items.count(), 1)
        dialog.items.setCurrentRow(0)
        self.assertFalse(dialog.expand.isEnabled())
        self.assertIn("21.0 s", dialog.details.toPlainText())
        dialog.use.click()
        self.assertEqual(dialog.name.text(), "Åsa")
        self.assertFalse(self.core.get_speaker_review("local").can_undo)
        dialog.source.setCurrentIndex(0)
        self.assertFalse(dialog.name.text())
        dialog.source.setCurrentIndex(1)
        dialog.compare.click()
        dialog.items.setCurrentRow(0)
        dialog.use.click()
        dialog.assign.click()
        self.assertEqual(
            [s.speaker for s in self.core.get_transcription_segments("local")], ["Me", "Åsa"]
        )
        dialog.undo.click()
        self.assertEqual(dialog.items.count(), 1)
        dialog.close()
