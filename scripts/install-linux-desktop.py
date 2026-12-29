#!/usr/bin/env python3
"""Install per-user desktop launchers from a local build or a Linux wheel bundle."""

import argparse
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import sys
import tempfile


def desktop_exec(launcher: Path) -> str:
    value = str(launcher)
    if any(ord(char) < 32 for char in value):
        raise ValueError("The install path contains control characters")
    # Desktop Entry escaping is decoded before Exec quoting and field codes.
    escaped = "".join("\\" + char if char in '\\"$`' else char for char in value)
    return '"' + escaped.replace("\\", "\\\\").replace("%", "%%") + '"'


def replace_text(path: Path, text: str, mode: int) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=path.parent) as temp:
        staged = Path(temp) / path.name
        staged.write_text(text, encoding="utf-8")
        staged.chmod(mode)
        staged.replace(path)


def prepare_environment(bundle: Path, install: Path) -> Path:
    wheels = list(bundle.glob("parakatt_desktop-*.whl"))
    if len(wheels) != 1:
        raise ValueError("The bundle must contain exactly one Parakatt desktop wheel")
    install.mkdir(parents=True, exist_ok=True)
    # A virtual environment embeds its absolute path in entry points. Never
    # rename it or clear the working environment during an upgrade.
    release = Path(tempfile.mkdtemp(prefix="release-", dir=install))
    python = release / "bin/python"
    try:
        subprocess.run([sys.executable, "-I", "-m", "venv", release], check=True)
        pip = [python, "-I", "-m", "pip", "--disable-pip-version-check"]
        subprocess.run(
            [
                *pip,
                "install",
                "--require-hashes",
                "--only-binary=:all:",
                "-r",
                bundle / "requirements.lock",
            ],
            check=True,
        )
        subprocess.run([*pip, "install", "--no-deps", "--no-index", wheels[0]], check=True)
        subprocess.run([*pip, "check"], check=True)
        subprocess.run(
            [
                python,
                "-I",
                "-c",
                "from parakatt_linux.app import main; from parakatt_linux.native import NativeAPI; NativeAPI()",
            ],
            check=True,
        )
        for name in ("parakatt-desktop", "parakatt-import"):
            if not os.access(release / "bin" / name, os.X_OK):
                raise ValueError(f"Missing entry point {name}")
        return release
    except BaseException:
        shutil.rmtree(release)
        raise


def install_desktop(prefix: Path, data: Path, source: Path, *, bundle: bool) -> None:
    launcher = prefix / "bin/parakatt-desktop"
    desktop = data / "applications/parakatt.desktop"
    template = source / "parakatt.desktop" if bundle else source / "linux/parakatt.desktop"
    content = template.read_text(encoding="utf-8")
    content = content.replace("Exec=parakatt-desktop", f"Exec={desktop_exec(launcher)}")
    if bundle:
        install = prefix / "lib/parakatt"
        current = install / "current"
        release = prepare_environment(source, install)
        with tempfile.TemporaryDirectory(dir=install) as temp:
            link = Path(temp) / "current"
            link.symlink_to(release)
            link.replace(current)
        environment = current
    else:
        environment = source / "target/linux-venv"
        if not (environment / "bin/parakatt-desktop").is_file():
            raise ValueError("Run make linux-desktop first")
    for name in ("parakatt-desktop", "parakatt-import"):
        executable = environment / "bin" / name
        command = f'#!/bin/sh\nexec {shlex.quote(str(executable))} "$@"\n'
        replace_text(prefix / "bin" / name, command, 0o755)
    replace_text(desktop, content, 0o644)
    print(f"Desktop entry: {desktop}")
    for action in ("--toggle", "--meeting"):
        print(f"GNOME custom shortcut command: {shlex.quote(str(launcher))} {action}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--prefix", type=Path, default=Path.home() / ".local")
    parser.add_argument(
        "--bundle", action="store_true", help="Install the wheel beside this script"
    )
    args = parser.parse_args()
    directory = Path(__file__).resolve().parent
    prefix = args.prefix.resolve()
    data = Path(os.environ.get("XDG_DATA_HOME", prefix / "share"))
    try:
        install_desktop(
            prefix, data, directory if args.bundle else directory.parent, bundle=args.bundle
        )
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        parser.error(str(error))


if __name__ == "__main__":
    main()
