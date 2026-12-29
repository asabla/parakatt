"""The shortcut check is read-only and never copies service error messages."""

import os
import unittest
from unittest.mock import Mock, patch

from parakatt_linux.shortcut_portal import _probe, shortcut_portal


@unittest.skipUnless(os.environ.get("PARAKATT_TEST_QT"), "Set PARAKATT_TEST_QT=1")
class ShortcutPortalTests(unittest.TestCase):
    def setUp(self):
        from PySide6.QtDBus import QDBusMessage

        self.bus = Mock()
        self.reply = self.bus.call.return_value
        self.reply.type.return_value = QDBusMessage.MessageType.ReplyMessage

    def test_only_queries_version_without_activation_or_binding(self):
        from PySide6.QtDBus import QDBus, QDBusVariant

        self.reply.arguments.return_value = [QDBusVariant(2)]
        self.assertEqual(_probe(self.bus), "GlobalShortcuts version 2 advertised")
        self.bus.call.assert_called_once()
        message, mode, timeout = self.bus.call.call_args.args
        self.assertEqual(mode, QDBus.CallMode.Block)
        self.assertEqual(timeout, 750)
        self.assertFalse(message.autoStartService())
        self.assertEqual(message.service(), "org.freedesktop.portal.Desktop")
        self.assertEqual(message.path(), "/org/freedesktop/portal/desktop")
        self.assertEqual(message.interface(), "org.freedesktop.DBus.Properties")
        self.assertEqual(message.member(), "Get")
        self.assertEqual(message.arguments(), ["org.freedesktop.portal.GlobalShortcuts", "version"])
        self.reply.arguments.return_value = [1]
        self.assertIn("version 1", _probe(self.bus))

    def test_invalid_version_is_not_a_positive_result(self):
        for arguments in ([], [0], [True], [-1], [1, 2], ["2"], [2**32]):
            with self.subTest(arguments=arguments):
                self.reply.arguments.return_value = arguments
                self.assertEqual(_probe(self.bus), "Invalid portal response")

    def test_service_errors_are_distinct_and_redacted(self):
        from PySide6.QtDBus import QDBusMessage

        for name, result in {
            "NameHasNoOwner": "Desktop portal not running",
            "ServiceUnknown": "Desktop portal not running",
            "UnknownInterface": "GlobalShortcuts not advertised",
            "UnknownProperty": "GlobalShortcuts not advertised",
            "NoReply": "Portal timed out",
            "Timeout": "Portal timed out",
            "Unexpected": "Portal check failed",
        }.items():
            with self.subTest(name=name):
                self.bus.call.return_value = QDBusMessage.createError(
                    "org.freedesktop.DBus.Error." + name, "Private details"
                )
                self.assertEqual(_probe(self.bus), result)

    def test_unavailable_session_bus(self):
        self.bus.isConnected.return_value = False
        self.assertEqual(_probe(self.bus), "Session bus unavailable")
        self.bus.call.assert_not_called()
        with patch("PySide6.QtDBus.QDBusConnection.sessionBus", side_effect=RuntimeError):
            self.assertEqual(shortcut_portal(), "D-Bus unavailable")
