"""Offline search of reviewed passages. Revalidate the source at copy time."""

from __future__ import annotations

from typing import TYPE_CHECKING

from PySide6.QtCore import QObject, QThreadPool, Signal, Slot
from PySide6.QtWidgets import (
    QApplication,
    QComboBox,
    QDialog,
    QGridLayout,
    QHBoxLayout,
    QLabel,
    QLineEdit,
    QListWidget,
    QPlainTextEdit,
    QPushButton,
    QVBoxLayout,
    QWidget,
)

if TYPE_CHECKING:
    from ._native.parakatt_core import ArchiveHit, ArchivePage, Engine, TranscriptUtterance


class SearchSignals(QObject):
    finished = Signal(object, str)


def passage_text(passage: TranscriptUtterance) -> str:
    time = f" · {passage.start_secs:.1f}s" if passage.start_secs is not None else ""
    return f"{passage.speaker or 'Unlabelled'}{time} — {passage.text}"


SOURCES = {
    "": "All sources",
    "meeting": "Recordings",
    "teams": "Teams",
    "slack": "Slack",
    "video": "Video",
}


class ArchiveDialog(QDialog):
    def __init__(self, parent: QWidget, core: Engine):
        super().__init__(parent)
        self.core = core
        self.signals = SearchSignals()
        self.signals.finished.connect(self.display)
        self.hits: list[ArchiveHit] = []
        self.offset = 0
        self.setWindowTitle("Search meeting passages")
        self.resize(800, 620)
        layout = QVBoxLayout(self)
        layout.addWidget(QLabel("Search original passages on this device. Dates use UTC."))
        filters = QGridLayout()
        self.phrase = QLineEdit()
        self.speaker = QLineEdit()
        self.project = QLineEdit()
        self.start = QLineEdit()
        self.end = QLineEdit()
        self.source = QComboBox()
        for value, label in SOURCES.items():
            self.source.addItem(label, value)
        for field, hint, row, column in (
            (self.phrase, "Words spoken together", 0, 0),
            (self.speaker, "Participant", 0, 1),
            (self.project, "Exact project", 0, 2),
            (self.start, "From YYYY-MM-DD", 1, 0),
            (self.end, "Through YYYY-MM-DD", 1, 1),
        ):
            field.setPlaceholderText(hint)
            field.setAccessibleName(hint)
            field.textChanged.connect(self.clear_results)
            filters.addWidget(field, row, column)
        self.source.currentIndexChanged.connect(self.clear_results)
        filters.addWidget(self.source, 1, 2)
        self.search = QPushButton("Search")
        self.search.setDefault(True)
        self.search.clicked.connect(lambda: self.run(0))
        filters.addWidget(self.search, 0, 3, 2, 1)
        self.controls = QWidget()
        self.controls.setLayout(filters)
        layout.addWidget(self.controls)
        self.status = QLabel()
        layout.addWidget(self.status)
        self.items = QListWidget()
        self.items.setWordWrap(True)
        layout.addWidget(self.items, 2)
        self.context = QPlainTextEdit()
        self.context.setReadOnly(True)
        layout.addWidget(self.context, 1)
        layout.addWidget(
            QLabel("Preview before copying. Names and other sensitive details may remain.")
        )
        self.preview = QPlainTextEdit()
        self.preview.setReadOnly(True)
        self.preview.setMaximumHeight(74)
        layout.addWidget(self.preview)
        actions = QHBoxLayout()
        self.previous = QPushButton("Previous")
        self.next_page = QPushButton("Next")
        self.copy = QPushButton("Copy masked excerpt")
        close = QPushButton("Close")
        for button in (self.previous, self.next_page, self.copy, close):
            button.setAutoDefault(False)
            actions.addWidget(button)
        layout.addLayout(actions)
        self.items.currentRowChanged.connect(self.select)
        self.previous.clicked.connect(lambda: self.run(max(0, self.offset - 25)))
        self.next_page.clicked.connect(lambda: self.run(self.offset + len(self.hits)))
        self.copy.clicked.connect(lambda: self.select(copy=True))
        close.clicked.connect(self.accept)
        self.clear_results()

    def clear_results(self) -> None:
        self.hits = []
        self.items.clear()
        self.status.setText(
            "Select Search to see the first matching passage from each meeting or import."
        )
        self.previous.setEnabled(False)
        self.next_page.setEnabled(False)
        self.select()

    def run(self, offset: int) -> None:
        from ._native.parakatt_core import ArchiveQuery

        if not self.search.isEnabled():
            return
        self.clear_results()
        self.offset = offset
        self.controls.setEnabled(False)
        self.status.setText("Searching…")
        query = ArchiveQuery(
            phrase=self.phrase.text(),
            participant=self.speaker.text(),
            project=self.project.text(),
            source=self.source.currentData(),
            from_date=self.start.text(),
            through_date=self.end.text(),
        )
        core, signals = self.core, self.signals

        def work() -> None:
            try:
                page = core.search_archive(query, offset)
            except Exception as error:
                signals.finished.emit(None, str(error))
            else:
                signals.finished.emit(page, "")

        QThreadPool.globalInstance().start(work)

    @Slot(object, str)
    def display(self, page: ArchivePage | None, error: str) -> None:
        self.controls.setEnabled(True)
        if page is None:
            self.status.setText(error)
            return
        self.hits = page.hits
        self.previous.setEnabled(self.offset > 0)
        self.next_page.setEnabled(page.has_more)
        self.status.setText(
            "First matching passage per meeting or import"
            if self.hits
            else "No matching passage. There is insufficient evidence for these filters."
        )
        for hit in self.hits:
            heading = " · ".join(
                filter(
                    None,
                    (
                        hit.title,
                        SOURCES[hit.source],
                        hit.date,
                        hit.project,
                        f"Passage {hit.position + 1}",
                    ),
                )
            )
            self.items.addItem(f"{heading}\n{passage_text(hit.passage)[:240]}")
        if self.hits:
            self.items.setCurrentRow(0)

    def select(self, *, copy: bool = False) -> None:
        index = self.items.currentRow()
        self.context.clear()
        self.preview.clear()
        self.copy.setEnabled(False)
        if not 0 <= index < len(self.hits):
            return
        hit = self.hits[index]
        try:
            context = self.core.archive_context(hit)
        except Exception as error:
            self.clear_results()
            self.status.setText(str(error))
            return
        lines = [passage_text(context.before)] if context.before else []
        lines.append("▶ " + passage_text(hit.passage))
        if context.after:
            lines.append(passage_text(context.after))
        self.context.setPlainText("\n\n".join(lines))
        self.preview.setPlainText(context.masked)
        self.copy.setEnabled(True)
        if copy:
            QApplication.clipboard().setText(context.masked)
            self.status.setText("Masked excerpt copied.")
