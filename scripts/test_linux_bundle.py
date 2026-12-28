"""Installation tests keep all launchers and data inside temporary directories."""

import contextlib
import importlib.util
import io
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location(
    "desktop_install", Path(__file__).with_name("install-linux-desktop.py")
)
installer = importlib.util.module_from_spec(spec)
spec.loader.exec_module(installer)


class LinuxBundleTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        root = Path(temporary.name)
        self.prefix = root / "install 100% $user's"
        self.data = root / "data"
        self.bundle = root / "package"
        self.bundle.mkdir()
        (self.bundle / "parakatt.desktop").write_text("[Desktop Entry]\nExec=parakatt-desktop\n")
        self.install = self.prefix / "lib/parakatt"

    def activate(self, release):
        for name in ("parakatt-desktop", "parakatt-import"):
            executable = release / "bin" / name
            executable.parent.mkdir(parents=True, exist_ok=True)
            executable.write_text(f'#!/bin/sh\necho "{release.name}:$1"\n')
            executable.chmod(0o755)
        with (
            patch.object(installer, "prepare_environment", return_value=release),
            contextlib.redirect_stdout(io.StringIO()),
        ):
            installer.install_desktop(self.prefix, self.data, self.bundle, bundle=True)

    def test_upgrade_switches_both_commands_and_preserves_user_files(self):
        self.data.mkdir()
        history = self.data / "history"
        history.write_text("unchanged")
        for version in ("first", "second"):
            self.activate(self.install / version)
            for name in ("parakatt-desktop", "parakatt-import"):
                output = subprocess.check_output(
                    [self.prefix / "bin" / name, "two words"], text=True
                )
                self.assertEqual(output.strip(), f"{version}:two words")
        desktop = (self.data / "applications/parakatt.desktop").read_text()
        self.assertIn("100%%", desktop)
        self.assertIn(r"\\$user", desktop)
        self.assertEqual(history.read_text(), "unchanged")

    def test_failed_upgrade_leaves_previous_environment_active(self):
        first = self.install / "first"
        self.activate(first)
        (self.bundle / "parakatt_desktop-test.whl").touch()
        with (
            patch.object(
                installer.subprocess, "run", side_effect=subprocess.CalledProcessError(1, ["venv"])
            ),
            self.assertRaises(subprocess.CalledProcessError),
        ):
            installer.install_desktop(self.prefix, self.data, self.bundle, bundle=True)
        self.assertEqual((self.install / "current").resolve(), first)
        self.assertEqual(list(self.install.glob("release-*")), [])

    def test_missing_ambiguous_or_invalid_install_inputs(self):
        with self.assertRaises(ValueError):
            installer.desktop_exec(Path("name\nExec=extra"))
        for count in (0, 2):
            for number in range(count):
                (self.bundle / f"parakatt_desktop-{number}.whl").touch()
            with self.assertRaises(ValueError):
                installer.prepare_environment(self.bundle, self.install)
        self.assertFalse(self.install.exists())
