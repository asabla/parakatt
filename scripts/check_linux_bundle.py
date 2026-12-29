#!/usr/bin/env python3
"""Exercise installation and replacement without touching the user's desktop."""

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile


def main():
    root = Path(__file__).resolve().parents[1]
    bundle = root / "target/linux-package"
    with tempfile.TemporaryDirectory() as directory:
        home = Path(directory)
        prefix = home / "Parakatt Desktop"
        env = os.environ.copy()
        for key in ("PYTHONPATH", "LD_LIBRARY_PATH", "ORT_LIB_PATH", "VIRTUAL_ENV"):
            env.pop(key, None)
        env.update(
            HOME=directory,
            XDG_DATA_HOME=str(home / "share"),
            XDG_CONFIG_HOME=str(home / "config"),
            QT_QPA_PLATFORM="offscreen",
            XDG_CACHE_HOME=os.environ.get("XDG_CACHE_HOME", str(Path.home() / ".cache")),
        )

        def run(*command):
            try:
                return subprocess.check_output(command, cwd=home, env=env, text=True)
            except subprocess.CalledProcessError as error:
                print(error.output)
                raise

        original = None
        previous = None
        for expected in (True, False):
            run(sys.executable, bundle / "install-linux-desktop.py", "--bundle", "--prefix", prefix)
            active = (prefix / "lib/parakatt/current").resolve(strict=True)
            if active == previous:
                raise RuntimeError("The upgrade reused the active environment")
            previous = active
            if not (home / "share/applications/parakatt.desktop").is_file():
                raise RuntimeError("No desktop entry")
            json.loads(run(prefix / "bin/parakatt-desktop", "--diagnostics"))
            result = json.loads(
                run(
                    prefix / "bin/parakatt-import",
                    "--data-dir",
                    home / "history",
                    "file",
                    "--provider",
                    "slack",
                    "--title",
                    "Synthetic",
                    root / "Tests/Fixtures/huddle.json",
                )
            )
            if result["created"] is not expected:
                raise RuntimeError("The upgrade changed duplicate detection")
            if expected:
                original = result["id"]
            elif result["id"] != original:
                raise RuntimeError("The upgrade did not retain the imported record")
    print("Clean install, upgrade and retained meeting passed")


if __name__ == "__main__":
    main()
