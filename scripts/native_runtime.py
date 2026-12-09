"""Verify a built native library against its checksum-pinned source archive."""

import hashlib
import lzma
from pathlib import Path
import shutil
import tarfile
import tempfile
import urllib.request
import zipfile


def verify_native(native, archive, expected_hash):
    with archive.open("rb") as stream:
        if hashlib.file_digest(stream, "sha256").hexdigest() != expected_hash:
            raise RuntimeError("Native runtime archive checksum mismatch")
    expected = []
    # ort-sys distributes raw LZMA2 with a 64 MiB dictionary, rather than XZ.
    with (
        lzma.open(
            archive,
            format=lzma.FORMAT_RAW,
            filters=[{"id": lzma.FILTER_LZMA2, "dict_size": 1 << 26}],
        ) as stream,
        tarfile.open(fileobj=stream, mode="r|") as package,
    ):
        for member in package:
            if Path(member.name).name != native.name:
                continue
            if not member.isfile() or member.size > 512 * 1024 * 1024:
                raise RuntimeError("Invalid native runtime library in archive")
            source = package.extractfile(member)
            if source is None:
                raise RuntimeError("Native runtime library is unreadable")
            with source:
                expected.append(hashlib.file_digest(source, "sha256").hexdigest())
    if len(expected) != 1:
        raise RuntimeError("Expected exactly one native runtime library in archive")
    with native.open("rb") as stream:
        if hashlib.file_digest(stream, "sha256").hexdigest() != expected[0]:
            raise RuntimeError("Built native runtime differs from its pinned source archive")


def verify_webgpu(root, native, manifest):
    cache = root / "target/native-runtime"
    cache.mkdir(parents=True, exist_ok=True)
    archive = cache / (manifest["archive_sha256"] + ".tar.lzma2")
    if not archive.exists():
        with tempfile.NamedTemporaryFile(dir=cache, delete=False) as output:
            temporary = Path(output.name)
            try:
                with urllib.request.urlopen(manifest["archive_url"], timeout=60) as source:
                    shutil.copyfileobj(source, output)
                output.flush()
                with temporary.open("rb") as stream:
                    if (
                        hashlib.file_digest(stream, "sha256").hexdigest()
                        != manifest["archive_sha256"]
                    ):
                        raise RuntimeError("Native runtime archive checksum mismatch")
                temporary.replace(archive)
            finally:
                temporary.unlink(missing_ok=True)
    verify_native(native, archive, manifest["archive_sha256"])


def install_linux_runtime(manifest, cache):
    """Extract selected libraries and notices from a verified versioned wheel."""
    cache.mkdir(parents=True, exist_ok=True)
    archive = cache / manifest["url"].rsplit("/", 1)[-1]
    runtime = cache / manifest["directory"]
    library = runtime / "lib"
    library.mkdir(parents=True, exist_ok=True)
    versioned = f"libonnxruntime.so.{manifest['version']}"
    soname = f"libonnxruntime.so.{manifest['version'].split('.')[0]}"
    with tempfile.TemporaryDirectory(dir=cache) as staging:
        staged = Path(staging)
        source_archive = archive if archive.is_file() else staged / archive.name
        if source_archive != archive:
            with (
                urllib.request.urlopen(manifest["url"], timeout=60) as source,
                source_archive.open("wb") as output,
            ):
                shutil.copyfileobj(source, output)
        with source_archive.open("rb") as stream:
            if hashlib.file_digest(stream, "sha256").hexdigest() != manifest["sha256"]:
                source_archive.unlink()
                raise RuntimeError("ONNX Runtime checksum mismatch; the archive was discarded")
        if source_archive != archive:
            source_archive.replace(archive)
        with zipfile.ZipFile(archive) as package:
            members = [
                (f"onnxruntime/capi/{versioned}", library / versioned),
                ("onnxruntime/LICENSE", runtime / "LICENSE"),
                ("onnxruntime/ThirdPartyNotices.txt", runtime / "ThirdPartyNotices.txt"),
            ]
            expected_files = manifest.get("libraries", {})
            for name in expected_files:
                if name == versioned:
                    continue
                if name != "libonnxruntime_providers_shared.so":
                    raise RuntimeError("Unexpected extra runtime library")
                members.append((f"onnxruntime/capi/{name}", library / name))
            for member, destination in members:
                temporary = staged / destination.name
                with package.open(member) as source, temporary.open("wb") as output:
                    shutil.copyfileobj(source, output)
                if destination.name in expected_files:
                    expected = expected_files[destination.name]
                    with temporary.open("rb") as stream:
                        checksum = hashlib.file_digest(stream, "sha256").hexdigest()
                    if (
                        temporary.stat().st_size != expected["size"]
                        or checksum != expected["sha256"]
                    ):
                        raise RuntimeError(
                            "Extracted runtime library differs from the pinned candidate"
                        )
                temporary.replace(destination)
        for alias in (soname, "libonnxruntime.so"):
            link = staged / alias
            link.symlink_to(versioned)
            link.replace(library / alias)
    return library
