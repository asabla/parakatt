"""Review a single passage, confirm the edited entry, then preview a local export."""

from __future__ import annotations

from typing import TYPE_CHECKING

from PySide6.QtCore import QIODevice, QObject, QSaveFile, QThreadPool, Signal, Slot
from PySide6.QtWidgets import (
    QComboBox,
    QDialog,
    QFileDialog,
    QHBoxLayout,
    QLabel,
    QListWidget,
    QMessageBox,
    QPlainTextEdit,
    QPushButton,
    QTabWidget,
    QVBoxLayout,
    QWidget,
)

from .meeting_notes import export_minutes, meeting_passages
from .providers import provider_destination

if TYPE_CHECKING:
    from ._native.parakatt_core import Engine


class DraftSignals(QObject):
    finished = Signal(str, str)


class MinutesReview(QDialog):
    def __init__(self, parent: QWidget, core: Engine, record_id: str):
        super().__init__(parent)
        from ._native.parakatt_core import MinuteKind

        self.core = core
        self.record_id = record_id
        self.passages = list(meeting_passages(core, core.get_transcription(record_id)))
        self.kinds = (MinuteKind.DECISION, MinuteKind.NOTE, MinuteKind.ACTION)
        self.settings = core.get_llm_settings()
        self.signals = DraftSignals()
        self.signals.finished.connect(self.finish_suggestion)
        self.setWindowTitle("Meeting minutes")
        self.resize(690, 540)
        layout = QVBoxLayout(self)
        self.tabs = QTabWidget()
        layout.addWidget(self.tabs)
        edit = QWidget()
        self.tabs.addTab(edit, "Review")
        form = QVBoxLayout(edit)
        self.passage = QComboBox()
        self.passage.setSizeAdjustPolicy(
            QComboBox.SizeAdjustPolicy.AdjustToMinimumContentsLengthWithIcon
        )
        for i, cue in enumerate(self.passages):
            self.passage.addItem(f"{i + 1}. {cue.speaker or 'Unlabelled'} · {cue.text[:100]}")
        self.passage.setCurrentIndex(-1)
        self.passage.setPlaceholderText("Select a supporting passage")
        form.addWidget(self.passage)
        self.quote = QPlainTextEdit()
        self.quote.setReadOnly(True)
        self.quote.setPlaceholderText("Original quote")
        form.addWidget(self.quote)
        controls = QHBoxLayout()
        self.kind = QComboBox()
        self.kind.addItems(["Decision", "Note", "Action"])
        self.provider = QComboBox()
        self.provider.addItems(["Choose a provider…", "Local · copy quote"])
        if self.settings.provider and self.settings.model:
            self.provider.addItem(f"{self.settings.provider} · {self.settings.model}")
        self.suggest = QPushButton("Suggest wording")
        controls.addWidget(self.kind)
        controls.addWidget(self.provider, 1)
        controls.addWidget(self.suggest)
        form.addLayout(controls)
        self.hint = QLabel()
        self.hint.setWordWrap(True)
        form.addWidget(self.hint)
        self.draft = QPlainTextEdit()
        self.draft.setPlaceholderText("Write or edit a draft. Only confirmed entries are saved.")
        form.addWidget(self.draft)
        self.confirm = QPushButton("Confirm and save")
        form.addWidget(self.confirm)
        confirmed = QWidget()
        self.tabs.addTab(confirmed, "Decisions and notes")
        saved = QVBoxLayout(confirmed)
        self.items = QListWidget()
        self.items.setWordWrap(True)
        saved.addWidget(self.items)
        self.remove = QPushButton("Remove selected entry…")
        self.remove.clicked.connect(self.remove_selected)
        saved.addWidget(self.remove)
        export = QWidget()
        self.tabs.addTab(export, "Export")
        files = QVBoxLayout(export)
        self.template = QComboBox()
        self.template.addItems(["Full minutes", "Brief minutes", "Next agenda"])
        files.addWidget(self.template)
        self.preview = QPlainTextEdit()
        self.preview.setReadOnly(True)
        files.addWidget(self.preview)
        self.save = QPushButton("Export reviewed Markdown…")
        files.addWidget(self.save)
        close = QPushButton("Done")
        layout.addWidget(close)
        for button in (self.suggest, self.confirm, self.remove, self.save, close):
            button.setAutoDefault(False)
        close.clicked.connect(self.reject)
        self.passage.currentIndexChanged.connect(self.change_source)
        self.kind.currentIndexChanged.connect(self.change_source)
        self.provider.currentIndexChanged.connect(self.update_controls)
        self.draft.textChanged.connect(self.update_controls)
        self.suggest.clicked.connect(self.request_suggestion)
        self.confirm.clicked.connect(self.confirm_draft)
        self.items.currentRowChanged.connect(self.update_controls)
        self.tabs.currentChanged.connect(self.update_preview)
        self.template.currentIndexChanged.connect(self.update_preview)
        self.save.clicked.connect(self.export_reviewed)
        self.refresh()

    def refresh(self) -> None:
        self.entries = self.core.get_minute_entries(self.record_id)
        self.items.clear()
        for entry in self.entries:
            label = "Decision" if entry.kind == self.kinds[0] else "Note"
            self.items.addItem(f"{label} · {entry.text}\n“{entry.source_quote}”")
        self.update_controls()

    def change_source(self) -> None:
        self.draft.clear()
        self.provider.setCurrentIndex(0)
        index = self.passage.currentIndex()
        self.quote.setPlainText(self.passages[index].text if index >= 0 else "")
        self.update_controls()

    def update_controls(self) -> None:
        selected = self.passage.currentIndex() >= 0
        self.suggest.setEnabled(selected and self.provider.currentIndex() > 0)
        self.confirm.setEnabled(selected and bool(self.draft.toPlainText().strip()))
        self.remove.setEnabled(self.items.currentRow() >= 0)
        self.hint.setText(
            f"Suggest wording sends only the selected quote to {provider_destination(self.settings.provider, self.settings.base_url)}. Check every claim before saving."
            if self.provider.currentIndex() == 2
            else "Write manually or choose a provider. Copying a quote stays on this device."
        )

    def request_suggestion(self) -> None:
        index = self.passage.currentIndex()
        choice = self.provider.currentIndex()
        if index < 0 or choice < 1:
            return
        if (
            self.draft.toPlainText().strip()
            and QMessageBox.question(
                self, "Replace draft?", "Replace the current draft with a suggestion?"
            )
            != QMessageBox.StandardButton.Yes
        ):
            return
        quote = self.passages[index].text
        if choice == 1:
            self.draft.setPlainText(quote)
            return
        kind = self.kinds[self.kind.currentIndex()]
        core, record, provider, signals = self.core, self.record_id, self.settings, self.signals
        self.tabs.setEnabled(False)
        self.hint.setText("Preparing a suggestion…")

        def run() -> None:
            try:
                result = core.suggest_minute(record, kind, index, quote, provider)
            except Exception as error:
                signals.finished.emit("", str(error))
            else:
                signals.finished.emit(result, "")

        QThreadPool.globalInstance().start(run)

    @Slot(str, str)
    def finish_suggestion(self, result: str, error: str) -> None:
        self.tabs.setEnabled(True)
        self.update_controls()
        if error:
            QMessageBox.warning(self, "Suggestion", error)
        else:
            self.draft.setPlainText(result)

    def confirm_draft(self) -> None:
        index = self.passage.currentIndex()
        if index < 0:
            return
        try:
            kind = self.kinds[self.kind.currentIndex()]
            self.core.confirm_minute(
                self.record_id, kind, self.draft.toPlainText(), index, self.passages[index].text
            )
            self.draft.clear()
            self.provider.setCurrentIndex(0)
            self.refresh()
            self.hint.setText(
                "Saved. Assign owners and dates in Actions."
                if kind == self.kinds[2]
                else "Saved to Decisions and notes."
            )
        except Exception as error:
            QMessageBox.warning(self, "Confirm entry", str(error))

    def remove_selected(self) -> None:
        index = self.items.currentRow()
        if (
            index < 0
            or QMessageBox.question(
                self,
                "Remove entry?",
                "Remove this entry from the minutes? The source transcript will stay in History.",
            )
            != QMessageBox.StandardButton.Yes
        ):
            return
        try:
            self.core.remove_minute(self.record_id, self.entries[index].id)
            self.refresh()
        except Exception as error:
            QMessageBox.warning(self, "Remove entry", str(error))

    def update_preview(self) -> None:
        self.save.setEnabled(False)
        self.preview.clear()
        if self.tabs.currentIndex() == 2:
            try:
                template = ("full", "brief", "agenda")[self.template.currentIndex()]
                self.snapshot = export_minutes(self.core, self.record_id, template)
                self.preview.setPlainText(self.snapshot)
                self.save.setEnabled(True)
            except Exception as error:
                QMessageBox.warning(self, "Minutes preview", str(error))

    def export_reviewed(self) -> None:
        if not self.save.isEnabled():
            return
        path, _ = QFileDialog.getSaveFileName(
            self, "Export reviewed minutes", "Minutes.md", "Markdown (*.md)"
        )
        if path:
            target = QSaveFile(path)
            data = self.snapshot.encode()
            if (
                not target.open(QIODevice.OpenModeFlag.WriteOnly)
                or target.write(data) != len(data)
                or not target.commit()
            ):
                target.cancelWriting()
                QMessageBox.warning(self, "Export failed", target.errorString())
