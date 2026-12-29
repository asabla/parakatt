"""Passage-level speaker review and optional, session-only playback."""

from __future__ import annotations

import io
import wave
from pathlib import Path
from typing import TYPE_CHECKING

from PySide6.QtCore import QBuffer, QIODevice, QSignalBlocker, Qt, QUrl
from PySide6.QtMultimedia import QAudioOutput, QMediaPlayer
from PySide6.QtWidgets import (
    QAbstractItemView,
    QCheckBox,
    QComboBox,
    QDialog,
    QFileDialog,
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

from .meeting_notes import is_provider_transcript

if TYPE_CHECKING:
    from ._native.parakatt_core import Engine, TeamsMatch


def wav_clip(path: Path, start: float, end: float) -> bytes:
    """Read at most eight seconds. Leave the source on disk untouched."""
    if not path.is_file() or not 0 <= start < end:
        raise ValueError("Choose an available recording and a timed passage.")
    with wave.open(str(path), "rb") as source:
        rate = source.getframerate()
        if not 8000 <= rate <= 192000 or source.getnchannels() not in (1, 2):
            raise ValueError("Choose a mono or stereo PCM WAV file.")
        frame = int(start * rate)
        if frame >= source.getnframes():
            raise ValueError("The recording ends before this passage.")
        source.setpos(frame)
        data = source.readframes(max(1, round(min(end - start, 8.0) * rate)))
        if not data:
            raise ValueError("No audio available for this passage.")
        output = io.BytesIO()
        with wave.open(output, "wb") as target:
            target.setnchannels(source.getnchannels())
            target.setsampwidth(source.getsampwidth())
            target.setframerate(rate)
            target.writeframes(data)
        return output.getvalue()


class SpeakerReviewDialog(QDialog):
    def __init__(self, parent: QWidget, core: Engine, record_id: str):
        super().__init__(parent)
        self.core = core
        self.record_id = record_id
        self.review = core.get_speaker_review(record_id)
        self.matches: dict[int, TeamsMatch] = {}
        self.recording: Path | None = None
        self.player: QMediaPlayer | None = None
        self.buffer = QBuffer(self)
        self.setWindowTitle("Review speakers")
        self.resize(790, 560)
        layout = QVBoxLayout(self)
        filters = QHBoxLayout()
        self.uncertain = QCheckBox("Needs review only")
        self.source = QComboBox()
        self.source.setSizeAdjustPolicy(
            QComboBox.SizeAdjustPolicy.AdjustToMinimumContentsLengthWithIcon
        )
        self.source.addItem("Choose a Teams transcript…")
        self.compare = QPushButton("Compare")
        row = core.get_transcription(record_id)
        local = row.source == "meeting" or (
            row.source == "import" and not is_provider_transcript(row)
        )
        if local:
            for source in core.list_teams_sources():
                self.source.addItem(
                    f"{source.title} · {source.imported_at[:19]} · {source.id[:8]}", source.id
                )
        self.source.setVisible(local)
        self.compare.setVisible(local)
        filters.addWidget(self.uncertain)
        filters.addWidget(self.source, 1)
        filters.addWidget(self.compare)
        layout.addLayout(filters)
        self.items = QListWidget()
        self.items.setSelectionMode(QAbstractItemView.SelectionMode.ExtendedSelection)
        self.items.setWordWrap(True)
        layout.addWidget(self.items, 1)
        self.details = QPlainTextEdit()
        self.details.setReadOnly(True)
        self.details.setMaximumHeight(105)
        layout.addWidget(self.details)
        media = QHBoxLayout()
        self.choose = QPushButton("Choose local WAV…")
        self.play = QPushButton("Replay up to 8 s")
        self.stop = QPushButton("Stop")
        self.expand = QPushButton("Select matching labels")
        self.use = QPushButton("Use Teams name")
        self.use.setVisible(local)
        for button in (self.choose, self.play, self.stop, self.use, self.expand):
            media.addWidget(button)
        layout.addLayout(media)
        layout.addWidget(
            QLabel(
                "Select some turns to split a speaker, or select several speakers to merge them under one name."
            )
        )
        edit = QHBoxLayout()
        self.name = QLineEdit()
        self.name.setPlaceholderText("Confirmed name or speaker label")
        self.assign = QPushButton("Confirm")
        self.reset = QPushButton("Clear override")
        self.undo = QPushButton("Undo last change")
        for control in (self.name, self.assign, self.reset, self.undo):
            edit.addWidget(control)
        layout.addLayout(edit)
        footer = QHBoxLayout()
        self.status = QLabel()
        self.status.setTextFormat(Qt.TextFormat.PlainText)
        self.status.setWordWrap(True)
        footer.addWidget(self.status, 1)
        done = QPushButton("Done")
        footer.addWidget(done)
        layout.addLayout(footer)
        for button in self.findChildren(QPushButton):
            button.setAutoDefault(False)
        done.clicked.connect(self.accept)
        self.finished.connect(self.stop_audio)
        self.items.itemSelectionChanged.connect(self.select)
        self.uncertain.toggled.connect(self.populate)
        self.source.currentIndexChanged.connect(self.clear_comparison)
        self.compare.clicked.connect(self.compare_source)
        self.use.clicked.connect(self.use_match)
        self.choose.clicked.connect(self.choose_audio)
        self.play.clicked.connect(self.replay)
        self.stop.clicked.connect(self.stop_audio)
        self.expand.clicked.connect(self.select_matching)
        self.name.textChanged.connect(self.validate)
        self.assign.clicked.connect(lambda: self.apply_change("assign"))
        self.reset.clicked.connect(lambda: self.apply_change("reset"))
        self.undo.clicked.connect(lambda: self.apply_change("undo"))
        self.clear_comparison()

    def indices(self) -> list[int]:
        return sorted(
            int(item.data(Qt.ItemDataRole.UserRole)) for item in self.items.selectedItems()
        )

    def clear_comparison(self) -> None:
        self.matches.clear()
        self.compare.setEnabled(self.source.currentIndex() > 0)
        self.populate()

    def populate(self) -> None:
        self.items.clear()
        for index, row in enumerate(self.review.passages):
            if self.uncertain.isChecked() and not row.uncertain:
                continue
            cue = row.passage
            stamp = "Untimed" if cue.start_secs is None else f"{cue.start_secs:.1f} s"
            mark = (
                " · Teams suggestion"
                if index in self.matches
                else (" · Needs review" if row.uncertain else "")
            )
            self.items.addItem(f"{stamp} · {cue.speaker or 'Unlabelled'}{mark}\n{cue.text[:180]}")
            self.items.item(self.items.count() - 1).setData(Qt.ItemDataRole.UserRole, index)
        self.status.setText(f"{self.items.count()} passages shown")
        self.undo.setEnabled(self.review.can_undo)
        self.select()

    def validate(self) -> None:
        self.assign.setEnabled(bool(self.indices() and self.name.text().strip()))

    def matching_labels(self) -> set[str]:
        labels = {self.review.passages[i].passage.speaker for i in self.indices()}
        if None in labels or labels.intersection(
            {"Unknown speaker", "Overlapping speech", "System audio"}
        ):
            return set()
        return {name for name in labels if name}

    def select_matching(self) -> None:
        labels = self.matching_labels()
        with QSignalBlocker(self.items):
            for position in range(self.items.count()):
                item = self.items.item(position)
                index = int(item.data(Qt.ItemDataRole.UserRole))
                if self.review.passages[index].passage.speaker in labels:
                    item.setSelected(True)
        self.select()

    def select(self) -> None:
        self.stop_audio()
        self.name.clear()
        self.expand.setEnabled(bool(self.matching_labels()))
        chosen = self.indices()
        self.assign.setText(f"Confirm ({len(chosen)})")
        self.reset.setEnabled(any(self.review.passages[i].corrected for i in chosen))
        self.validate()
        single = chosen[0] if len(chosen) == 1 else None
        self.use.setEnabled(single is not None and single in self.matches)
        self.play.setEnabled(False)
        if single is None:
            self.details.setPlainText(
                f"{len(chosen)} passages selected"
                if chosen
                else "Choose a passage to see the original label and supporting dialogue."
            )
            return
        row = self.review.passages[single]
        self.play.setEnabled(self.recording is not None and row.passage.start_secs is not None)
        text = f"Original · {row.original or 'Unlabelled'}\n{row.passage.text}"
        if match := self.matches.get(single):
            text += f"\nTeams · {match.teams_start:.1f} s · {match.name} — {match.quote}"
        self.details.setPlainText(text)

    def compare_source(self) -> None:
        source_id = self.source.currentData()
        if not source_id:
            return
        self.clear_comparison()
        try:
            rows = self.core.compare_teams(self.record_id, self.review.revision, source_id)
            self.matches = {row.index: row for row in rows}
            self.populate()
            self.status.setText(
                f"{len(rows)} suggestions. Review the quotes before confirming."
                if rows
                else "No unambiguous matches. No names changed."
            )
        except Exception as error:
            QMessageBox.warning(self, "Teams comparison", str(error))

    def use_match(self) -> None:
        chosen = self.indices()
        if len(chosen) == 1 and (match := self.matches.get(chosen[0])):
            self.name.setText(match.name)

    def apply_change(self, operation: str) -> None:
        chosen = self.indices()
        try:
            if operation == "undo":
                self.core.undo_speakers(self.record_id, self.review.revision)
            else:
                name = self.name.text().strip() if operation == "assign" else None
                self.core.edit_speakers(self.record_id, self.review.revision, chosen, name)
            self.review = self.core.get_speaker_review(self.record_id)
            if self.matches:
                self.compare_source()
            else:
                self.populate()
        except Exception as error:
            QMessageBox.warning(self, "Speaker review", str(error))

    def choose_audio(self) -> None:
        self.stop_audio()
        path, _ = QFileDialog.getOpenFileName(
            self, "Choose the matching local recording", "", "PCM audio (*.wav)"
        )
        if path:
            self.recording = Path(path)
            self.choose.setText("Change WAV…")
            self.choose.setToolTip(path)
            self.select()
            self.status.setText(f"Replay from {self.recording.name} for this review only.")

    def stop_audio(self) -> None:
        if self.player is None:
            return
        self.player.stop()
        self.player.setSource(QUrl())
        self.buffer.close()
        self.buffer.setData(b"")

    def replay(self) -> None:
        self.stop_audio()
        chosen = self.indices()
        if not self.recording or len(chosen) != 1:
            return
        cue = self.review.passages[chosen[0]].passage
        if cue.start_secs is None or cue.end_secs is None:
            return
        try:
            self.buffer.setData(wav_clip(self.recording, cue.start_secs, cue.end_secs))
            if not self.buffer.open(QIODevice.OpenModeFlag.ReadOnly):
                raise ValueError("Cannot open the clip.")
            if self.player is None:
                self.player = QMediaPlayer(self)
                self.audio = QAudioOutput(self)
                self.player.setAudioOutput(self.audio)
                self.player.errorOccurred.connect(
                    lambda: self.status.setText(
                        "Cannot play this recording. Check the WAV file and audio output."
                    )
                )
            self.player.setSourceDevice(self.buffer)
            self.player.play()
        except (OSError, ValueError, EOFError, wave.Error) as error:
            QMessageBox.warning(self, "Replay", str(error))
