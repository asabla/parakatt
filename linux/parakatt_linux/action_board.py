"""Review confirmed actions across meetings without duplicating their source records."""

from __future__ import annotations

from typing import TYPE_CHECKING

from PySide6.QtWidgets import (
    QComboBox,
    QDialog,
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

from .meeting_notes import meeting_passages

if TYPE_CHECKING:
    from ._native.parakatt_core import ActionRow, Engine


class ActionBoard(QDialog):
    def __init__(self, parent: QWidget, core: Engine, series: str = ""):
        from ._native.parakatt_core import ActionWindow

        super().__init__(parent)
        self.core = core
        self.entries: list[ActionRow] = []
        self.offset = 0
        self.resize(760, 500)
        self.setWindowTitle("Confirmed actions")
        layout = QVBoxLayout(self)
        filters = QHBoxLayout()
        self.status = QComboBox()
        self.status.setAccessibleName("Action view")
        self.status.addItem("Open", False)
        self.status.addItem("Completed", True)
        self.status.addItem("All")
        self.status.addItem("Daily", ActionWindow.DAILY)
        self.status.addItem("Overdue", ActionWindow.OVERDUE)
        self.status.addItem("Due today", ActionWindow.TODAY)
        self.status.addItem("Next 7 days", ActionWindow.UPCOMING)
        self.owner_filter = QLineEdit()
        self.owner_filter.setPlaceholderText("Filter by owner")
        self.series = QLineEdit(series)
        self.series.setPlaceholderText("Exact series name")
        apply = QPushButton("Apply filters")
        for control in (self.status, self.owner_filter, self.series, apply):
            filters.addWidget(control)
        layout.addLayout(filters)
        self.summary = QLabel()
        self.summary.setWordWrap(True)
        layout.addWidget(self.summary)
        self.heading = QLabel()
        layout.addWidget(self.heading)
        self.items = QListWidget()
        self.items.setWordWrap(True)
        layout.addWidget(self.items, 1)
        self.evidence = QPlainTextEdit()
        self.evidence.setReadOnly(True)
        self.evidence.setMaximumHeight(110)
        layout.addWidget(self.evidence)
        assignment = QFormLayout()
        self.owner = QLineEdit()
        self.due = QLineEdit()
        self.due.setPlaceholderText("YYYY-MM-DD")
        assignment.addRow("Owner", self.owner)
        assignment.addRow("Due date", self.due)
        layout.addLayout(assignment)
        buttons = QHBoxLayout()
        layout.addLayout(buttons)
        self.previous = QPushButton("Previous")
        self.next_page = QPushButton("Next")
        self.source = QPushButton("Show passage")
        self.save = QPushButton("Save assignment")
        self.toggle = QPushButton()
        close = QPushButton("Close")
        for button in (self.previous, self.next_page, self.source, self.save, self.toggle, close):
            button.setAutoDefault(False)
            buttons.addWidget(button)
        apply.clicked.connect(lambda: self.refresh())
        self.status.currentIndexChanged.connect(lambda: self.refresh())
        self.owner_filter.returnPressed.connect(lambda: self.refresh())
        self.series.returnPressed.connect(lambda: self.refresh())
        self.previous.clicked.connect(lambda: self.refresh(max(0, self.offset - 100)))
        self.next_page.clicked.connect(lambda: self.refresh(self.offset + 100))
        self.items.currentRowChanged.connect(self.select)
        self.source.clicked.connect(self.show_passage)
        self.save.clicked.connect(lambda: self.update_action(toggle=False))
        self.toggle.clicked.connect(lambda: self.update_action(toggle=True))
        close.clicked.connect(self.accept)
        self.refresh()

    def refresh(self, offset: int = 0) -> None:
        from ._native.parakatt_core import ActionWindow

        view: object = self.status.currentData()
        page = None
        series = self.series.text().strip() or None
        self.items.clear()
        self.entries = []
        self.select()
        self.summary.hide()
        self.previous.setEnabled(False)
        self.next_page.setEnabled(False)
        try:
            if isinstance(view, ActionWindow):
                page = self.core.daily_meeting_actions(
                    view, self.owner_filter.text(), series, offset
                )
                rows = page.rows
                heading = self.status.currentText()
                self.summary.setText(
                    f"{page.today}  ·  Overdue {page.overdue}  ·  Due today {page.due_today}  ·  Next 7 days {page.upcoming}"
                )
                self.summary.show()
            else:
                completed = view if isinstance(view, bool) else None
                rows = self.core.list_meeting_actions(
                    completed, self.owner_filter.text(), series, offset
                )
                heading = "Next agenda" if series and completed is False else "Confirmed actions"
        except Exception as error:
            self.heading.setText("Could not load actions")
            QMessageBox.warning(self, "Load actions", str(error))
            return
        if not rows and offset:
            self.refresh(offset - 100)
            return
        self.offset = offset
        self.entries = rows
        for row in rows:
            action = row.action
            status = "Done" if action.completed else "Open"
            if page is not None and action.due_date:
                if action.due_date < page.today:
                    status = "Overdue"
                elif action.due_date == page.today:
                    status = "Due today"
                else:
                    status = "Upcoming"
            due = f"Due {action.due_date}" if action.due_date else None
            details = [due, action.owner, row.title, row.created_at[:10], row.series]
            label = " · ".join(value for value in details if value)
            self.items.addItem(f"{status} · {action.text}\n{label}")
        self.heading.setText(
            f"{heading} · {offset + 1}–{offset + len(rows)}" if rows else "No matching actions"
        )
        self.previous.setEnabled(offset > 0)
        self.next_page.setEnabled(page.has_more if page is not None else len(rows) == 100)

    def selected(self) -> ActionRow | None:
        position = self.items.currentRow()
        return self.entries[position] if 0 <= position < len(self.entries) else None

    def select(self) -> None:
        row = self.selected()
        for control in (self.owner, self.due, self.save, self.toggle, self.source):
            control.setEnabled(row is not None)
        action = row.action if row else None
        self.toggle.setText("Reopen" if action and action.completed else "Mark complete")
        self.owner.setText((action.owner or "") if action else "")
        self.due.setText((action.due_date or "") if action else "")
        self.evidence.setPlainText(action.source_quote if action else "")

    def update_action(self, *, toggle: bool) -> None:
        row = self.selected()
        if row is None:
            return
        try:
            if toggle:
                self.core.complete_meeting_action(
                    row.record_id, row.action.id, not row.action.completed
                )
            else:
                self.core.assign_meeting_action(
                    row.record_id,
                    row.action.id,
                    self.owner.text().strip() or None,
                    self.due.text().strip() or None,
                )
            self.refresh(self.offset)
        except Exception as error:
            QMessageBox.warning(self, "Update action", str(error))

    def show_passage(self) -> None:
        row = self.selected()
        if row is None:
            return
        try:
            record = self.core.get_transcription(row.record_id)
            passages = list(meeting_passages(self.core, record))
            index = row.action.source_utterance
            if index >= len(passages) or passages[index].text != row.action.source_quote:
                raise ValueError(
                    "The original passage changed. The saved quote is still available."
                )
            view = QDialog(self)
            view.setWindowTitle(row.title)
            view.resize(600, 400)
            layout = QVBoxLayout(view)
            transcript = QListWidget()
            transcript.setWordWrap(True)
            for i, passage in enumerate(passages):
                speaker = f"{passage.speaker}: " if passage.speaker else ""
                transcript.addItem(f"{i + 1}. {speaker}{passage.text}")
            layout.addWidget(transcript)
            transcript.setCurrentRow(index)
            transcript.scrollToItem(transcript.currentItem())
            view.exec()
            view.deleteLater()
        except Exception as error:
            QMessageBox.warning(self, "Supporting passage", str(error))
