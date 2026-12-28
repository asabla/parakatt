"""Deterministic minutes export. Does not infer decisions, assignments, or dates."""

from __future__ import annotations

import html
import re
from collections.abc import Iterable
from typing import TYPE_CHECKING, Protocol

if TYPE_CHECKING:
    from ._native.parakatt_core import Engine, StoredTranscription


class Utterance(Protocol):
    text: str
    speaker: str | None

    @property
    def start_secs(self) -> float | None: ...


class Action(Protocol):
    text: str
    owner: str | None
    due_date: str | None
    completed: bool
    source_utterance: int
    source_quote: str


def escape(value: str) -> str:
    return re.sub(r"([\\`*_{}\[\]()#+!|>\-])", r"\\\1", html.escape(value, quote=False))


def render_minutes(
    title: str,
    provider: str,
    source_id: str,
    cues: Iterable[Utterance],
    actions: Iterable[Action],
    edited_notes: str | None = None,
) -> str:
    lines = [f"# {escape(title)}", "", f"Source: {escape(provider)} · {escape(source_id)}", ""]
    if edited_notes is not None:
        lines.extend(["## Edited notes", "", escape(edited_notes), ""])
    lines.extend(["## Confirmed actions", ""])
    for action in actions:
        details = " · ".join(v for v in (action.owner, action.due_date) if v)
        lines.extend(
            [
                f"- [{'x' if action.completed else ' '}] {escape(action.text)}"
                + (f" — {escape(details)}" if details else ""),
                f"  - Source utterance {action.source_utterance}: {escape(action.source_quote)}",
                "",
            ]
        )
    lines.extend(["## Source transcript", ""])
    for cue in cues:
        stamp = f"[{cue.start_secs:.3f}s] " if cue.start_secs is not None else ""
        speaker = f"{cue.speaker}: " if cue.speaker else ""
        lines.extend([escape(stamp + speaker + cue.text), ""])
    return "\n".join(lines)


def is_provider_transcript(row: StoredTranscription) -> bool:
    return row.source == "import" and row.audio_source in ("teams", "slack")


def meeting_passages(core: Engine, row: StoredTranscription) -> Iterable[Utterance]:
    # Timed segments would silently drop untimed provider turns and shift quote indexes.
    if is_provider_transcript(row):
        return core.get_imported_utterances(row.id)
    return core.get_transcription_segments(row.id)


def export_minutes(core: Engine, record_id: str) -> str:
    row = core.get_transcription(record_id)
    if is_provider_transcript(row):
        origin = core.get_transcript_origin(record_id)
        provider, source_id = origin.provider, origin.source_id
    else:
        provider, source_id = "local", record_id
    recognized = core.get_transcription_processing(record_id).recognized_text
    return render_minutes(
        row.title or "Meeting",
        provider,
        source_id,
        meeting_passages(core, row),
        core.get_meeting_actions(record_id),
        row.text if row.text != recognized else None,
    )
