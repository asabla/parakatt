"""Passive discovery of the desktop's GlobalShortcuts portal."""

from __future__ import annotations

from typing import TYPE_CHECKING

if TYPE_CHECKING:
    from PySide6.QtDBus import QDBusConnection


def shortcut_portal() -> str:
    """Call on demand, off the UI thread, with a Qt application running."""
    try:
        from PySide6.QtDBus import QDBusConnection

        return _probe(QDBusConnection.sessionBus())
    except (ImportError, RuntimeError):
        return "D-Bus unavailable"


def _probe(bus: QDBusConnection) -> str:
    from PySide6.QtDBus import QDBus, QDBusMessage, QDBusVariant

    if not bus.isConnected():
        return "Session bus unavailable"

    request = QDBusMessage.createMethodCall(
        "org.freedesktop.portal.Desktop",
        "/org/freedesktop/portal/desktop",
        "org.freedesktop.DBus.Properties",
        "Get",
    )
    request.setAutoStartService(False)
    request.setArguments(["org.freedesktop.portal.GlobalShortcuts", "version"])
    reply = bus.call(request, QDBus.CallMode.Block, 750)
    if reply.type() == QDBusMessage.MessageType.ErrorMessage:
        # Never include arbitrary service error text in the copied report.
        match reply.errorName():
            case (
                "org.freedesktop.DBus.Error.ServiceUnknown"
                | "org.freedesktop.DBus.Error.NameHasNoOwner"
            ):
                return "Desktop portal not running"
            case (
                "org.freedesktop.DBus.Error.UnknownInterface"
                | "org.freedesktop.DBus.Error.UnknownProperty"
            ):
                return "GlobalShortcuts not advertised"
            case "org.freedesktop.DBus.Error.NoReply" | "org.freedesktop.DBus.Error.Timeout":
                return "Portal timed out"
            case _:
                return "Portal check failed"
    arguments = reply.arguments()
    if reply.type() == QDBusMessage.MessageType.ReplyMessage and len(arguments) == 1:
        version = arguments[0]
        if isinstance(version, QDBusVariant):
            version = version.variant()
        if type(version) is int and 0 < version <= 0xFFFFFFFF:
            return f"GlobalShortcuts version {version} advertised"
    return "Invalid portal response"
