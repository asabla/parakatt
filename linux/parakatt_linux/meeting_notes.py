"""Deterministic minutes export. Does not infer decisions, assignments, or dates."""

from __future__ import annotations

from collections.abc import Iterable
from typing import TYPE_CHECKING, Protocol

if TYPE_CHECKING:
    from ._native.parakatt_core import Engine, StoredTranscription


class Utterance(Protocol):
    text: str
    speaker: str | None

    @property
    def start_secs(self) -> float | None: ...


def is_provider_transcript(row: StoredTranscription) -> bool:
    return row.source == "import" and row.audio_source in ("teams", "slack")


def meeting_passages(core: Engine, row: StoredTranscription) -> Iterable[Utterance]:
    # Timed segments would silently drop untimed provider turns and shift quote indexes.
    if is_provider_transcript(row):
        return core.get_imported_utterances(row.id)
    return core.get_transcription_segments(row.id)


def export_minutes(core: Engine, record_id: str, template: str = "full") -> str:
    from ._native.parakatt_core import MinutesTemplate

    templates = {
        "full": MinutesTemplate.FULL,
        "brief": MinutesTemplate.BRIEF,
        "agenda": MinutesTemplate.AGENDA,
    }
    return core.render_meeting_minutes(record_id, templates[template])
