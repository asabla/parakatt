import json
import os
import tempfile
import unittest
from datetime import date, timedelta
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock, patch

from parakatt_linux.meeting_notes import export_minutes, meeting_passages


class MinutesTests(unittest.TestCase):
    @unittest.skipUnless(
        (Path(__file__).parents[1] / "parakatt_linux/_native/parakatt_core.py").exists(),
        "Build native bindings",
    )
    def test_missing_owners_dates_and_timestamps_are_not_invented(self):
        from parakatt_linux.backend import Backend, Paths

        with tempfile.TemporaryDirectory() as root:
            backend = Backend(Paths.discover(data=root))
            core = backend.engine
            cue = "Review <script>alert(1)</script> [link](https://example.com)"
            data = json.dumps({"lines": [{"text": cue}]})
            row = core.import_transcript(backend.api.request("slack", "Meeting", data))
            core.add_meeting_action(row.id, "Review contract", None, None, 0)
            core.edit_transcription(row.id, "User's edited notes")
            output = export_minutes(core, row.id)
        self.assertIn("- [ ] Review contract", output)
        self.assertIn("## Edited notes", output)
        self.assertNotIn("<script>", output)
        self.assertIn(r"\[link\]", output)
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
            meeting_passages(core, row)
        core.get_transcription_segments.assert_not_called()

    def test_local_recordings_use_segments_without_reading_provider_metadata(self):
        core = Mock()
        row = SimpleNamespace(id="record", source="meeting", audio_source="microphone")
        self.assertIs(meeting_passages(core, row), core.get_transcription_segments.return_value)
        core.get_imported_utterances.assert_not_called()


@unittest.skipUnless(os.environ.get("PARAKATT_TEST_QT"), "Set PARAKATT_TEST_QT=1")
class ActionDialogTests(unittest.TestCase):
    def test_provider_is_explicit_and_suggestions_are_editable_before_confirmation(self):
        from PySide6.QtCore import QThreadPool
        from PySide6.QtWidgets import QApplication, QWidget

        from parakatt_linux.minutes_review import MinutesReview

        app = QApplication.instance() or QApplication([])
        core = Mock()
        core.get_transcription.return_value = SimpleNamespace(source="meeting", id="record")
        core.get_transcription_segments.return_value = [
            SimpleNamespace(speaker="Sam", text="Review it.")
        ]
        core.get_llm_settings.return_value = SimpleNamespace(
            provider="ollama", model="fixture", base_url="https://office.example.org/v1"
        )
        core.get_minute_entries.return_value = []
        core.suggest_minute.return_value = "Draft text"
        window = QWidget()
        dialog = MinutesReview(window, core, "record")
        dialog.passage.setCurrentIndex(0)
        dialog.kind.setCurrentIndex(2)
        dialog.provider.setCurrentIndex(2)
        self.assertIn("office.example.org", dialog.hint.text())
        core.suggest_minute.assert_not_called()
        dialog.suggest.click()
        self.assertTrue(QThreadPool.globalInstance().waitForDone(3000))
        app.processEvents()
        self.assertEqual(dialog.draft.toPlainText(), "Draft text")
        core.confirm_minute.assert_not_called()
        dialog.draft.setPlainText("Reviewed")
        dialog.confirm.click()
        core.confirm_minute.assert_called_once_with(
            "record", dialog.kinds[2], "Reviewed", 0, "Review it."
        )
        window.close()

    def test_review_requires_confirmation_and_exports_the_reviewed_snapshot(self):
        from PySide6.QtWidgets import QApplication, QWidget

        from parakatt_linux.backend import Backend, Paths
        from parakatt_linux.minutes_review import MinutesReview

        app = QApplication.instance() or QApplication([])
        self.assertIsNotNone(app)
        with tempfile.TemporaryDirectory() as directory:
            backend = Backend(Paths.discover(data=directory))
            core = backend.engine
            content = (Path(__file__).parents[2] / "Tests/Fixtures/huddle.json").read_text()
            record = core.import_transcript(backend.api.request("slack", "Weekly", content))
            window = QWidget()
            dialog = MinutesReview(window, core, record.id)
            dialog.passage.setCurrentIndex(0)
            self.assertFalse(dialog.suggest.isEnabled())
            dialog.provider.setCurrentIndex(1)
            dialog.suggest.click()
            self.assertEqual(dialog.draft.toPlainText(), "No timestamp here.")
            self.assertFalse(core.get_minute_entries(record.id))
            dialog.passage.setCurrentIndex(1)
            self.assertEqual(dialog.draft.toPlainText(), "")
            self.assertFalse(dialog.confirm.isEnabled())
            dialog.draft.setPlainText("Edited decision")
            dialog.confirm.click()
            entry = core.get_minute_entries(record.id)[0]
            self.assertEqual(entry.source_quote, "Uppföljning på fredag.")
            dialog.draft.setPlainText("Unconfirmed")
            dialog.tabs.setCurrentIndex(2)
            dialog.template.setCurrentIndex(1)
            snapshot = dialog.preview.toPlainText()
            self.assertNotIn("Unconfirmed", snapshot)
            self.assertNotIn("## Source transcript", snapshot)
            self.assertIn("Edited decision", snapshot)
            core.remove_minute(record.id, entry.id)
            dest = Path(directory) / "review.md"
            with patch(
                "parakatt_linux.minutes_review.QFileDialog.getSaveFileName",
                return_value=(str(dest), ""),
            ):
                dialog.save.click()
            self.assertEqual(dest.read_text(), snapshot)
            window.close()

    def test_daily_view_filters_and_reschedules_the_original_actions(self):
        from PySide6.QtWidgets import QApplication, QWidget

        from parakatt_linux.action_board import ActionBoard
        from parakatt_linux.backend import Backend, Paths

        app = QApplication.instance() or QApplication([])
        self.assertIsNotNone(app)
        with tempfile.TemporaryDirectory() as directory:
            backend = Backend(Paths.discover(data=directory))
            core = backend.engine
            record = core.import_transcript(
                backend.api.request("slack", "Weekly", '{"lines":[{"text":"Send the plan"}]}')
            )
            today = date.today()
            for days in [-1, 0, 7, 8, None]:
                due = (today + timedelta(days=days)).isoformat() if days is not None else None
                core.add_meeting_action(record.id, f"Review {days}", "Åsa", due, 0)
            window = QWidget()
            board = ActionBoard(window, core)
            self.assertEqual(len(board.entries), 5)
            board.status.setCurrentText("Daily")
            self.assertEqual(
                [r.action.text for r in board.entries], ["Review -1", "Review 0", "Review 7"]
            )
            self.assertIn("Overdue 1", board.summary.text())
            self.assertIn("Due today 1", board.summary.text())
            self.assertIn("Next 7 days 1", board.summary.text())
            self.assertIn("Due today", board.items.item(1).text())
            board.owner_filter.setText("ås")
            board.status.setCurrentText("Overdue")
            board.items.setCurrentRow(0)
            ident = board.entries[0].action.id
            self.assertEqual(board.evidence.toPlainText(), "Send the plan")
            board.due.setText(today.isoformat())
            board.save.click()
            self.assertFalse(board.entries)
            self.assertFalse(board.toggle.isEnabled())
            self.assertIn("Due today 2", board.summary.text())
            board.status.setCurrentText("Due today")
            board.items.setCurrentRow(
                next(i for i, row in enumerate(board.entries) if row.action.id == ident)
            )
            board.toggle.click()
            self.assertEqual(len(board.entries), 1)
            board.status.setCurrentText("Completed")
            self.assertEqual(board.entries[0].action.id, ident)
            self.assertTrue(board.summary.isHidden())
            board.status.setCurrentText("Next 7 days")
            self.assertEqual([r.action.text for r in board.entries], ["Review 7"])
            board.owner_filter.setText("unmatched")
            board.refresh()
            self.assertFalse(board.entries)
            self.assertIn("Next 7 days 0", board.summary.text())
            window.close()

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
