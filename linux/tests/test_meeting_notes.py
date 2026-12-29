import os
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock, patch

from parakatt_linux.meeting_notes import export_minutes, meeting_passages, render_minutes


class MinutesTests(unittest.TestCase):
    def test_missing_owners_dates_and_timestamps_are_not_invented(self):
        cue = SimpleNamespace(
            text="Review <script>alert(1)</script> [link](https://example.com)",
            speaker=None,
            start_secs=None,
        )
        action = SimpleNamespace(
            text="Review contract",
            owner=None,
            due_date=None,
            completed=False,
            source_utterance=0,
            source_quote=cue.text,
        )
        output = render_minutes("Meeting", "teams", "id", [cue], [action], "User's edited notes")
        self.assertIn("- [ ] Review contract", output)
        self.assertIn("## Edited notes", output)
        self.assertNotIn("<script>", output)
        self.assertIn("\\[link\\]", output)
        self.assertNotIn("0.000s", output)
        self.assertNotIn("Owner:", output)

    def test_failed_provider_reads_do_not_fall_back_to_incomplete_local_segments(self):
        core = Mock()
        row = SimpleNamespace(id="record", source="import", audio_source="slack", title="Review")
        core.get_transcription.return_value = row
        core.get_imported_utterances.side_effect = RuntimeError("Read failed")
        with self.assertRaisesRegex(RuntimeError, "Read failed"):
            meeting_passages(core, row)
        with self.assertRaisesRegex(RuntimeError, "Read failed"):
            export_minutes(core, row.id)
        core.get_transcription_segments.assert_not_called()

    def test_local_recordings_use_segments_without_reading_provider_metadata(self):
        core = Mock()
        row = SimpleNamespace(id="record", source="meeting", audio_source="microphone")
        self.assertIs(meeting_passages(core, row), core.get_transcription_segments.return_value)
        core.get_imported_utterances.assert_not_called()


@unittest.skipUnless(os.environ.get("PARAKATT_TEST_QT"), "Set PARAKATT_TEST_QT=1")
class ActionDialogTests(unittest.TestCase):
    def test_board_edits_the_original_action_and_filters_the_agenda(self):
        from PySide6.QtWidgets import QApplication, QDialog, QListWidget, QWidget

        from parakatt_linux.action_board import ActionBoard
        from parakatt_linux.backend import Backend, Paths

        app = QApplication.instance() or QApplication([])
        self.assertIsNotNone(app)
        with tempfile.TemporaryDirectory() as directory:
            backend = Backend(Paths.discover(data=directory))
            core = backend.engine
            content = (Path(__file__).parents[2] / "Tests/Fixtures/huddle.json").read_text()
            record = core.import_transcript(backend.api.request("slack", "Weekly", content))
            action = core.add_meeting_action(record.id, "Review", None, None, 1)
            core.set_meeting_series(record.id, "Staff")
            window = QWidget()
            board = ActionBoard(window, core, "Staff")
            self.assertFalse(board.save.isEnabled())
            board.items.setCurrentRow(0)
            self.assertEqual(board.evidence.toPlainText(), action.source_quote)
            with patch.object(QDialog, "exec", return_value=0):
                board.source.click()
                self.assertEqual(board.findChild(QDialog).findChild(QListWidget).currentRow(), 1)
            board.owner.setText("Åsa")
            board.due.setText("2026-02-29")
            with patch("parakatt_linux.action_board.QMessageBox.warning") as warning:
                board.save.click()
                warning.assert_called_once()
            self.assertEqual(board.owner.text(), "Åsa")
            board.due.setText("2028-02-29")
            board.save.click()
            board.owner_filter.setText("ås")
            board.refresh()
            board.items.setCurrentRow(0)
            board.toggle.click()
            self.assertFalse(board.entries)
            board.status.setCurrentIndex(1)
            board.items.setCurrentRow(0)
            self.assertEqual(board.toggle.text(), "Reopen")
            board.toggle.click()
            stored = core.get_meeting_actions(record.id)[0]
            self.assertEqual(
                (stored.id, stored.owner, stored.due_date), (action.id, "Åsa", "2028-02-29")
            )
            self.assertFalse(stored.completed)
            window.close()

    def test_huddle_action_quotes_untimed_turn_and_can_be_reopened(self):
        from PySide6.QtWidgets import QApplication, QDialog, QWidget

        from parakatt_linux.backend import Backend, Paths
        from parakatt_linux.meeting_actions import ActionEditor, MeetingActions

        app = QApplication.instance() or QApplication([])
        self.assertIsNotNone(app)
        with tempfile.TemporaryDirectory() as directory:
            backend = Backend(Paths.discover(data=directory))
            core = backend.engine
            content = (Path(__file__).parents[2] / "Tests/Fixtures/huddle.json").read_text()
            record = core.import_transcript(backend.api.request("slack", "Review", content))
            window = QWidget()
            dialog = MeetingActions(window, core, record.id)
            self.assertFalse(dialog.toggle.isEnabled())
            passages = [
                cue.text for cue in meeting_passages(core, core.get_transcription(record.id))
            ]
            editor = ActionEditor(dialog, core, record.id, passages)
            editor.passage.setCurrentIndex(1)
            self.assertEqual(editor.quote.toPlainText(), "Uppföljning på fredag.")
            editor.passage.setCurrentIndex(0)
            editor.action.setText("Check schedule")
            editor.due.setText("not a date")
            with patch("parakatt_linux.meeting_actions.QMessageBox.warning") as warning:
                editor.save()
                warning.assert_called_once()
            self.assertFalse(core.get_meeting_actions(record.id))
            self.assertEqual(editor.action.text(), "Check schedule")
            editor.due.clear()
            editor.save()
            self.assertEqual(editor.result(), QDialog.DialogCode.Accepted)
            dialog.refresh()
            dialog.items.setCurrentRow(0)
            dialog.toggle.click()
            self.assertEqual(dialog.toggle.text(), "Reopen")
            self.assertTrue(core.get_meeting_actions(record.id)[0].completed)
            dialog.toggle.click()
            saved = core.get_meeting_actions(record.id)[0]
            self.assertFalse(saved.completed)
            self.assertIsNone(saved.owner)
            self.assertIsNone(saved.due_date)
            self.assertEqual(saved.source_quote, "No timestamp here.")
            self.assertIn("No timestamp here.", export_minutes(core, record.id))
            window.close()


if __name__ == "__main__":
    unittest.main()
