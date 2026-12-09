#!/usr/bin/env python3
"""Install an experimental ORT wheel without changing the production runtime."""

import argparse
import json
from pathlib import Path
import platform
import sys

from native_runtime import install_linux_runtime

ROOT = Path(__file__).resolve().parents[1]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, default=ROOT / "target/runtime-candidates")
    args = parser.parse_args()
    if sys.platform != "linux" or platform.machine() != "x86_64":
        parser.error("This candidate wheel targets Linux x86_64")
    manifest = json.loads((ROOT / "benchmarks/ort-1.32-linux.json").read_text())
    print(install_linux_runtime(manifest, args.output.resolve()))


if __name__ == "__main__":
    main()
