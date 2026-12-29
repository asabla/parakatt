"""Review confirmed follow-up items against the exact source passage."""

from __future__ import annotations

from typing import TYPE_CHECKING

from PySide6.QtWidgets import (
    QComboBox,
    QDialog,
    QDialogButtonBox,
    QFormLayout,
    QHBoxLayout,
    QLabel,
    QLineEdit,
    QListWidget,
    QMessageBox,
    QPlainTextEdit,
    QPushButton,
    QVBoxLayout,
    QWidget,
)

from .action_board import ActionBoard
from .meeting_notes import meeting_passages
from .minutes_review import MinutesReview

if TYPE_CHECKING:
    from ._native.parakatt_core import Engine, MeetingAction


class ActionEditor(QDialog):
    def __init__(self, parent: QWidget, core: Engine, record_id: str, passages: list[str]):
        super().__init__(parent)
        self.core = core
        self.record_id = record_id
        self.setWindowTitle("Add confirmed action")
        self.resize(540, 220)
        layout = QFormLayout(self)
        self.passage = QComboBox()
        self.passage.setSizeAdjustPolicy(
            QComboBox.SizeAdjustPolicy.AdjustToMinimumContentsLengthWithIcon
        )
        self.passage.addItems([f"{i + 1}. {text[:160]}" for i, text in enumerate(passages)])
        self.quote = QPlainTextEdit()
        self.quote.setReadOnly(True)
        self.quote.setMaximumHeight(110)

        def show_quote(index: int) -> None:
            self.quote.setPlainText(passages[index] if 0 <= index < len(passages) else "")

        show_quote(self.passage.currentIndex())
        self.passage.currentIndexChanged.connect(show_quote)
        self.action = QLineEdit()
        self.owner = QLineEdit()
        self.due = QLineEdit()
        self.owner.setPlaceholderText("Optional")
        self.due.setPlaceholderText("YYYY-MM-DD (optional)")
        layout.addRow("Supporting passage", self.passage)
        layout.addRow("Quote", self.quote)
        layout.addRow("Action", self.action)
        layout.addRow("Owner", self.owner)
        layout.addRow("Due date", self.due)
        buttons = QDialogButtonBox(
            QDialogButtonBox.StandardButton.Save | QDialogButtonBox.StandardButton.Cancel
        )
        buttons.accepted.connect(self.save)
        buttons.rejected.connect(self.reject)
        layout.addRow(buttons)

    def save(self) -> None:
        try:
            self.core.add_meeting_action(
                self.record_id,
                self.action.text().strip(),
                self.owner.text().strip() or None,
                self.due.text().strip() or None,
                self.passage.currentIndex(),
            )
        except Exception as error:
            QMessageBox.warning(self, "Meeting action", str(error))
            return
        self.accept()


class MeetingActions(QDialog):
    def __init__(self, parent: QWidget, core: Engine, record_id: str):
        super().__init__(parent)
        self.core = core
        self.record_id = record_id
        self.entries: list[MeetingAction] = []
        self.setWindowTitle("Confirmed meeting actions")
        self.resize(680, 380)
        layout = QVBoxLayout(self)
        layout.addWidget(QLabel("Each action is linked to a supporting transcript passage."))
        recurring = QHBoxLayout()
        self.series = QLineEdit(core.get_meeting_series(record_id) or "")
        self.series.setPlaceholderText("Series name (clear to unlink)")
        link = QPushButton("Save series")
        agenda = QPushButton("Next agenda…")
        recurring.addWidget(self.series)
        recurring.addWidget(link)
        recurring.addWidget(agenda)
        layout.addLayout(recurring)
        link.clicked.connect(self.save_series)
        agenda.clicked.connect(self.show_agenda)
        self.items = QListWidget()
        self.items.setWordWrap(True)
        layout.addWidget(self.items)
        row = QHBoxLayout()
        add = QPushButton("Add action…")
        self.toggle = QPushButton("Mark complete")
        review = QPushButton("Review minutes…")
        review.clicked.connect(self.review_minutes)
        close = QPushButton("Close")
        for button in (add, self.toggle, review, close):
            row.addWidget(button)
        layout.addLayout(row)
        add.clicked.connect(self.add_action)
        self.toggle.clicked.connect(self.toggle_selected)
        close.clicked.connect(self.accept)
        self.items.currentRowChanged.connect(self.update_selection)
        self.refresh()

    def review_minutes(self) -> None:
        try:
            dialog = MinutesReview(self, self.core, self.record_id)
            dialog.exec()
            dialog.deleteLater()
            self.refresh()
        except Exception as error:
            QMessageBox.warning(self, "Meeting minutes", str(error))

    def save_series(self) -> None:
        try:
            self.core.set_meeting_series(self.record_id, self.series.text().strip() or None)
            self.series.setText(self.core.get_meeting_series(self.record_id) or "")
            QMessageBox.information(
                self,
                "Meeting series",
                "Series saved." if self.series.text() else "Meeting unlinked.",
            )
        except Exception as error:
            QMessageBox.warning(self, "Meeting series", str(error))

    def show_agenda(self) -> None:
        try:
            series = self.core.get_meeting_series(self.record_id)
            if not series or series != self.series.text().strip():
                QMessageBox.information(
                    self, "Next agenda", "Save the same series name on related meetings first."
                )
                return
            dialog = ActionBoard(self, self.core, series)
            dialog.exec()
            dialog.deleteLater()
            self.refresh()
        except Exception as error:
            QMessageBox.warning(self, "Next agenda", str(error))

    def refresh(self, selected: str | None = None) -> None:
        actions = self.core.get_meeting_actions(self.record_id)
        self.items.clear()
        self.entries = actions
        for index, action in enumerate(actions):
            details = " · ".join(value for value in (action.owner, action.due_date) if value)
            self.items.addItem(
                f"{'Done' if action.completed else 'Open'} · {action.text}"
                + (f" · {details}" if details else "")
                + f"\nSource: {action.source_quote}"
            )
            if action.id == selected:
                self.items.setCurrentRow(index)
        self.update_selection()

    def selected_action(self) -> MeetingAction | None:
        index = self.items.currentRow()
        return self.entries[index] if 0 <= index < len(self.entries) else None

    def update_selection(self) -> None:
        action = self.selected_action()
        self.toggle.setEnabled(action is not None)
        self.toggle.setText("Reopen" if action and action.completed else "Mark complete")

    def add_action(self) -> None:
        try:
            row = self.core.get_transcription(self.record_id)
            passages = [cue.text for cue in meeting_passages(self.core, row)]
            if not passages:
                QMessageBox.information(
                    self, "No source", "This recording has no source utterances yet."
                )
                return
            editor = ActionEditor(self, self.core, self.record_id, passages)
            if editor.exec() == QDialog.DialogCode.Accepted:
                self.refresh()
            editor.deleteLater()
        except Exception as error:
            QMessageBox.warning(self, "Meeting action", str(error))

    def toggle_selected(self) -> None:
        action = self.selected_action()
        if action is None:
            return
        try:
            self.core.complete_meeting_action(self.record_id, action.id, not action.completed)
            self.refresh(action.id)
        except Exception as error:
            QMessageBox.warning(self, "Meeting action", str(error))
