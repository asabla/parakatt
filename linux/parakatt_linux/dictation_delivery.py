"""Deliver a finished dictation on the Qt GUI thread."""

from collections.abc import Callable
from typing import Protocol

from PySide6.QtCore import QObject, QProcess


class Clipboard(Protocol):
    def setText(self, text: str, /) -> None: ...
    def text(self) -> str: ...
    def ownsClipboard(self) -> bool: ...


def deliver_dictation(
    text: str,
    get_clipboard: Callable[[], Clipboard],
    *,
    copy_enabled: bool,
    auto_paste: bool,
    wayland: bool,
    focused: bool,
    session: str | None,
    paste: Callable[[], None],
) -> str:
    """Only request paste for a fresh, verified X11 clipboard selection."""
    if not copy_enabled or not text.strip():
        return "Recording saved."
    if wayland and not focused:
        return "Recording saved. Copy it from History."

    clipboard = get_clipboard()
    clipboard.setText(text)
    x11 = not wayland and session == "x11"
    # Check ownership first to avoid reading another application's selection.
    if (x11 and not clipboard.ownsClipboard()) or clipboard.text() != text:
        return "Recording saved. Could not verify the copy. Copy it from History."
    if x11 and auto_paste:
        # Start immediately. A queued worker could run after the selection changes.
        paste()
    return "Recording saved. Text copied."


def request_paste(parent: QObject, report_error: Callable[[str], None]) -> None:
    """Start xdotool without blocking the GUI thread serving the X11 selection."""
    process = QProcess(parent)

    def failed(error: QProcess.ProcessError) -> None:
        if error == QProcess.ProcessError.FailedToStart:
            process.deleteLater()
            report_error("Could not start xdotool. Paste manually with Ctrl+V.")

    def finished(code: int, status: QProcess.ExitStatus) -> None:
        process.deleteLater()
        if code != 0 or status != QProcess.ExitStatus.NormalExit:
            report_error("Automatic paste failed. Paste manually with Ctrl+V.")

    process.errorOccurred.connect(failed)
    process.finished.connect(finished)
    process.start("xdotool", ["key", "--clearmodifiers", "ctrl+v"])
