import os
import subprocess
import unittest
from unittest.mock import Mock

from parakatt_linux.dictation_delivery import deliver_dictation


class DictationDeliveryTests(unittest.TestCase):
    def setUp(self):
        self.clipboard = Mock()
        self.clipboard.ownsClipboard.return_value = True
        self.clipboard.text.return_value = "New text"
        self.paste = Mock()

    def deliver(self, text="New text", **options):
        defaults = {
            "copy_enabled": True,
            "auto_paste": True,
            "wayland": False,
            "focused": False,
            "session": "x11",
        }
        return deliver_dictation(
            text, lambda: self.clipboard, paste=self.paste, **(defaults | options)
        )

    def test_disabled_copy_and_empty_dictation_preserve_previous_clipboard(self):
        self.deliver(copy_enabled=False)
        self.deliver("   ")
        self.assertFalse(self.clipboard.mock_calls)
        self.paste.assert_not_called()

    def test_lost_ownership_does_not_read_an_external_selection(self):
        self.clipboard.ownsClipboard.return_value = False
        self.assertIn("History", self.deliver())
        self.clipboard.text.assert_not_called()
        self.paste.assert_not_called()

    def test_wrong_readback_prevents_paste(self):
        self.clipboard.text.return_value = "Old text"
        self.assertIn("History", self.deliver())
        self.paste.assert_not_called()

    def test_wayland_background_preserves_focus_and_clipboard_even_with_x11_env(self):
        self.assertIn("History", self.deliver(wayland=True))
        self.assertFalse(self.clipboard.mock_calls)
        self.deliver(wayland=True, focused=True)
        self.clipboard.setText.assert_called_once_with("New text")
        self.paste.assert_not_called()

    def test_copy_only_and_unknown_sessions_never_paste(self):
        self.deliver(auto_paste=False)
        self.deliver(session=None)
        self.assertEqual(self.clipboard.setText.call_count, 2)
        self.paste.assert_not_called()

    def test_verified_copy_requests_one_paste(self):
        self.assertIn("Text copied", self.deliver())
        self.clipboard.setText.assert_called_once_with("New text")
        self.paste.assert_called_once_with()


@unittest.skipUnless(
    os.environ.get("PARAKATT_ISOLATED_X11") == "1",
    "Only send synthetic keys inside a dedicated Xvfb display",
)
class X11DeliveryTests(unittest.TestCase):
    def test_paste_into_focused_editor(self):
        from PySide6.QtTest import QTest
        from PySide6.QtWidgets import QApplication, QLineEdit

        from parakatt_linux.dictation_delivery import request_paste

        app = QApplication.instance() or QApplication([])
        self.assertEqual(app.platformName(), "xcb")
        editor = QLineEdit()
        self.addCleanup(editor.close)
        editor.show()
        self.assertTrue(QTest.qWaitForWindowExposed(editor))
        subprocess.run(["xdotool", "windowfocus", str(editor.winId())], check=True)
        clipboard = app.clipboard()
        clipboard.setText("Unrelated value")
        errors = []
        for enabled in (False, True):
            deliver_dictation(
                "Verified text",
                app.clipboard,
                copy_enabled=enabled,
                auto_paste=True,
                wayland=False,
                focused=True,
                session="x11",
                paste=lambda: request_paste(editor, errors.append),
            )
            QTest.qWait(500)
            self.assertEqual(errors, [])
            self.assertEqual(editor.text(), "Verified text" if enabled else "")
            self.assertEqual(clipboard.text(), "Verified text" if enabled else "Unrelated value")
