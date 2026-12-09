#!/usr/bin/env python3
"""Measure pinned real speech, keeping raw observations for comparison."""

import argparse
import hashlib
import json
import math
import os
from pathlib import Path
import platform
import statistics
import subprocess
import unicodedata

ROOT = Path(__file__).resolve().parents[1]


def words(text):
    text = unicodedata.normalize("NFC", text).casefold()
    return "".join(c if c.isalnum() or c.isspace() or c == "'" else " " for c in text).split()


def errors(reference, hypothesis):
    a, b = words(reference), words(hypothesis)
    previous = list(range(len(b) + 1))
    for i, x in enumerate(a, 1):
        row = [i]
        for j, y in enumerate(b, 1):
            row.append(min(row[-1] + 1, previous[j] + 1, previous[j - 1] + (x != y)))
        previous = row
    return previous[-1], len(a)


def command(*args):
    return subprocess.check_output(args, text=True).strip()


def host_identity():
    if platform.system() == "Darwin":
        return command("sysctl", "-n", "machdep.cpu.brand_string"), command(
            "sysctl", "-n", "kern.osversion"
        )
    if platform.system() == "Linux":
        model = next(
            (
                line.split(":", 1)[1].strip()
                for line in Path("/proc/cpuinfo").read_text().splitlines()
                if line.startswith("model name") and ":" in line
            ),
            platform.processor() or platform.machine(),
        )
        hardware = f"{model} ({platform.machine()}, {len(os.sched_getaffinity(0))} available CPUs)"
        return hardware, f"{platform.release()} {platform.version()}"
    raise RuntimeError("Speech benchmarks require macOS or Linux")


def wait_for_worker(process):
    """Reap the specific worker and normalize its maximum RSS to bytes."""
    _, status, usage = os.wait4(process.pid, 0)
    process.returncode = os.waitstatus_to_exitcode(status)
    if process.returncode != 0:
        raise RuntimeError("benchmark worker failed")
    return usage.ru_maxrss * (1024 if platform.system() == "Linux" else 1)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--model-id", default="parakeet-tdt-0.6b-v3")
    parser.add_argument(
        "--backend",
        choices=["cpu", "webgpu", "burnmetal", "burnvulkan", "nemometal"],
        default="cpu",
    )
    parser.add_argument("--streaming", action="store_true")
    parser.add_argument(
        "--unified-language",
        choices=["fixture", "auto"],
        help="Unified worker language prompt (default: fixture language)",
    )
    parser.add_argument(
        "--hotwords", type=Path, help="Local benchmark hotword settings JSON (screening only)"
    )
    parser.add_argument(
        "--frontend",
        choices=["legacy", "upstream"],
        help="Require the application offline worker to use this exact audio frontend",
    )
    parser.add_argument(
        "--subset",
        action="store_true",
        help="Allow a screening or edge-case fixture subset; never a release acceptance run",
    )
    parser.add_argument("--threads", type=int, default=0)
    parser.add_argument("--decoder-threads", type=int)
    parser.add_argument(
        "--profile", action="store_true", help="Measure stages with the application worker"
    )
    parser.add_argument(
        "--model-manifest",
        type=Path,
        help="Verified candidate manifest, outside the production registry",
    )
    parser.add_argument("--runtime-lock", type=Path, default=ROOT / "Cargo.lock")
    parser.add_argument("--runtime-file", type=Path, action="append", default=[])
    parser.add_argument("--model", required=True, type=Path)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--binary", type=Path)
    parser.add_argument(
        "--fixtures", type=Path, default=ROOT / "target/fixtures/fleurs/manifest.json"
    )
    parser.add_argument("--warm-runs", type=int, default=10)
    parser.add_argument("--cold-runs", type=int, default=3)
    args = parser.parse_args()
    if args.backend in ("burnmetal", "burnvulkan", "nemometal") and (
        args.binary is None or args.model_manifest is None
    ):
        parser.error("Native candidates require --binary and --model-manifest")
    if args.backend in ("burnmetal", "burnvulkan", "nemometal") and (
        args.threads != 0 or args.decoder_threads is not None
    ):
        parser.error(
            "Native workers use their runtime thread policy; use --threads 0 without --decoder-threads"
        )
    if args.hotwords and (
        not args.subset
        or (not args.frontend and not args.streaming)
        or args.backend not in ("cpu", "webgpu")
        or (args.streaming and (args.decoder_threads is not None or args.profile))
    ):
        parser.error(
            "Hotword experiments require an application worker, --subset, and an explicit frontend for offline recognition"
        )
    if args.frontend and (args.streaming or args.backend not in ("cpu", "webgpu")):
        parser.error("Frontend selection requires the application offline worker")
    if args.profile and (args.streaming or args.backend not in ("cpu", "webgpu")):
        parser.error("Stage profiling requires the application offline worker")
    if args.binary is None and args.model_id == "nemotron-labs-unified-asr-0.6b":
        parser.error("Unified screening requires --binary with the dedicated unified_bench worker")
    if args.binary is None:
        args.binary = (
            ROOT
            / "target/release/examples"
            / ("streaming_bench" if args.streaming else "model_bench")
        )
    if args.warm_runs < 1 or args.cold_runs < 0 or args.threads < 0:
        parser.error("warm-runs must be positive; cold-runs and threads must be nonnegative")
    hardware, os_build = host_identity()
    manifest = json.loads(args.fixtures.read_text())
    samples = manifest["samples"]
    assert args.subset or all(
        sum(s["language"] == language for s in samples) == 100 for language in ("en_us", "sv_se")
    ), "Exactly 100 fixtures per required language are required"
    for sample in samples:
        assert hashlib.sha256(Path(sample["path"]).read_bytes()).hexdigest() == sample["sha256"]
    if not args.binary.exists():
        worker = "streaming_bench" if args.streaming else "model_bench"
        build = ["cargo", "build", "--locked", "--release", "--example", worker]
        if args.backend == "webgpu":
            build += ["--features", "webgpu"]
        subprocess.run(build, cwd=ROOT, check=True)
        if not args.binary.exists():
            raise FileNotFoundError(args.binary)
    provenance = {
        "schema_version": 2,
        "commit": command("git", "rev-parse", "HEAD"),
        "dirty": bool(command("git", "status", "--porcelain")),
        "runtime_lock_sha256": hashlib.sha256(args.runtime_lock.read_bytes()).hexdigest(),
        "fixture_manifest_sha256": hashlib.sha256(args.fixtures.read_bytes()).hexdigest(),
    }
    provenance["runtime_files"] = {
        str(path): hashlib.sha256(path.read_bytes()).hexdigest() for path in args.runtime_file
    }
    model_manifests = json.loads((ROOT / "crates/parakatt-core/model-manifests.json").read_text())
    model_manifests += json.loads((ROOT / "crates/parakatt-core/model-candidates.json").read_text())
    if args.hotwords:
        provenance["hotword_settings_sha256"] = hashlib.sha256(
            args.hotwords.read_bytes()
        ).hexdigest()
        hotword_settings = json.loads(args.hotwords.read_text())
    else:
        hotword_settings = None
    provenance["binary_sha256"] = hashlib.sha256(args.binary.read_bytes()).hexdigest()
    provenance["requested_backend"] = args.backend
    provenance["model_manifest"] = (
        json.loads(args.model_manifest.read_text())
        if args.model_manifest
        else next(m for m in model_manifests if m["id"] == args.model_id)
    )
    unified = provenance["model_manifest"].get("provider_type") == "unified"
    if args.unified_language is not None and not unified:
        parser.error("Unified language prompts require the Unified worker")
    if unified and (
        args.backend != "cpu"
        or args.frontend
        or args.profile
        or args.decoder_threads is not None
        or args.hotwords
    ):
        parser.error(
            "Unified screening uses its dedicated CPU worker and default decoder/thread policy"
        )
    if provenance["model_manifest"].get("provider_type") == "cohere" and (
        not args.subset
        or any(sample["language"] != "en_us" for sample in samples)
        or args.frontend is not None
        or args.streaming
    ):
        parser.error("Cohere Nano requires an English-only offline screening subset")
    for file in provenance["model_manifest"]["files"]:
        path = args.model / file["name"]
        if path.stat().st_size != file["size"]:
            raise RuntimeError(f"Model file size differs from manifest: {file['name']}")
        digest = hashlib.sha256()
        with path.open("rb") as source:
            for block in iter(lambda: source.read(1024 * 1024), b""):
                digest.update(block)
        if digest.hexdigest() != file["sha256"]:
            raise RuntimeError(f"Model file hash differs from manifest: {file['name']}")
    provenance["model_files_verified"] = True
    provenance["model_manifest_sha256"] = hashlib.sha256(
        json.dumps(provenance["model_manifest"], sort_keys=True).encode()
    ).hexdigest()
    observations, loads = [], []
    # Preserve completed observations even if a later request or worker fails.
    args.output.parent.mkdir(parents=True, exist_ok=True)
    journal_path = args.output.with_name(args.output.name + ".observations.jsonl")
    journal_path.write_text("")
    worker_args = [str(args.binary), str(args.model), args.backend, str(args.threads)]
    if args.decoder_threads is not None or args.profile or args.frontend:
        worker_args += [
            str(args.decoder_threads if args.decoder_threads is not None else args.threads)
        ]
    if args.frontend:
        worker_args += ["profile" if args.profile else "no-profile", args.frontend, args.model_id]
    elif args.profile:
        worker_args += ["profile"]
    if args.hotwords:
        worker_args += [str(args.hotwords.resolve())]
    if unified:
        worker_args += [
            "streaming" if args.streaming else "offline",
            args.unified_language or "fixture",
        ]
    for run in range(args.cold_runs + 1):
        process = subprocess.Popen(
            worker_args,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            text=True,
        )
        try:
            line = process.stdout.readline()
            if not line:
                raise RuntimeError("Benchmark worker failed before model readiness; see its stderr")
            loads.append(json.loads(line))
            actual = loads[-1]["backend"].replace("_", "").lower()
            if actual != args.backend:
                raise RuntimeError(f"Requested {args.backend}, worker loaded {actual}")
            if args.backend in ("burnmetal", "burnvulkan"):
                graphics_backend = "Metal" if args.backend == "burnmetal" else "Vulkan"
                if (
                    loads[-1].get("graphics_backend") != graphics_backend
                    or loads[-1].get("adapter_type") not in ("DiscreteGpu", "IntegratedGpu")
                    or not loads[-1].get("adapter_name")
                ):
                    raise RuntimeError("Burn worker did not verify a hardware adapter")
            if unified and (
                loads[-1].get("decode_mode") != ("streaming" if args.streaming else "offline")
                or loads[-1].get("language_prompt") != (args.unified_language or "fixture")
            ):
                raise RuntimeError(
                    "Unified worker did not confirm the requested decode mode and language prompt"
                )
            if args.frontend and loads[-1].get("frontend") != args.frontend:
                raise RuntimeError("Benchmark worker did not confirm the requested audio frontend")
            if hotword_settings is not None and (
                loads[-1].get("hotwords_enabled") != hotword_settings["enabled"]
                or loads[-1].get("hotword_count") != len(hotword_settings["phrases"])
                or not math.isclose(
                    loads[-1].get("hotword_strength", -1),
                    hotword_settings["strength"],
                    rel_tol=1e-6,
                )
            ):
                raise RuntimeError(
                    "Benchmark worker did not confirm the requested hotword settings"
                )
            iterations = 1 if run < args.cold_runs else args.warm_runs
            for iteration in range(iterations):
                batch = samples[:1] if run < args.cold_runs else samples
                for sample in batch:
                    process.stdin.write(
                        (json.dumps(sample) if args.streaming or unified else sample["path"]) + "\n"
                    )
                    process.stdin.flush()
                    line = process.stdout.readline()
                    if not line:
                        raise RuntimeError(
                            "Benchmark worker stopped before returning an observation; see its stderr"
                        )
                    result = json.loads(line)
                    actual = result.get("backend", "").replace("_", "").lower()
                    if actual != args.backend:
                        raise RuntimeError(f"Requested {args.backend}, inference used {actual}")
                    count, total = errors(sample["reference"], result["text"])
                    observation = dict(
                        result,
                        id=sample["id"],
                        language=sample["language"],
                        errors=count,
                        words=total,
                        phase="cold" if run < args.cold_runs else "warm",
                        run=iteration,
                    )
                    observations.append(observation)
                    with journal_path.open("a") as journal:
                        journal.write(json.dumps(observation) + "\n")
                print(
                    f"Completed {'cold' if run < args.cold_runs else 'warm'} run {(run if run < args.cold_runs else iteration) + 1}",
                    flush=True,
                )
            process.stdin.close()
            loads[-1]["peak_memory_bytes"] = wait_for_worker(process)
        finally:
            if process.poll() is None:
                process.kill()
                process.wait()
            process.stdin.close()
            process.stdout.close()
    summary = {}
    for language in sorted({s["language"] for s in samples}):
        rows = [r for r in observations if r["language"] == language and r["phase"] == "warm"]
        times = sorted(r["inference_secs"] for r in rows)
        summary[language] = {
            "wer": sum(r["errors"] for r in rows) / max(1, sum(r["words"] for r in rows)),
            "median_secs": statistics.median(times),
            "p95_secs": times[math.ceil(len(times) * 0.95) - 1],
            "real_time_factor": sum(times) / sum(r["audio_secs"] for r in rows),
        }
    report = {
        "commit": command("git", "rev-parse", "HEAD"),
        "dirty": bool(command("git", "status", "--porcelain")),
        "binary_sha256": hashlib.sha256(args.binary.read_bytes()).hexdigest(),
        "os": platform.platform(),
        "hardware": hardware,
        "runtime_lock_sha256": hashlib.sha256((ROOT / "Cargo.lock").read_bytes()).hexdigest(),
        "dataset_revision": manifest["revision"],
        "model_directory": str(args.model),
        "loads": loads,
        "summary": summary,
        "observations": observations,
    }
    report.update(provenance)
    report.update(
        cold_runs=args.cold_runs,
        warm_runs=args.warm_runs,
        screening=args.subset or args.warm_runs < 10 or args.cold_runs < 3,
        streaming=args.streaming,
        cpu_threads=args.threads,
        decoder_threads=args.decoder_threads,
        profiled=args.profile,
        frontend=args.frontend or loads[-1].get("frontend"),
        os_build=os_build,
    )
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.with_name(args.output.name + ".json").write_text(json.dumps(report, indent=2))
    markdown = (
        "# Speech benchmark\n\n"
        + f"Commit: {report['commit']} (dirty={report['dirty']})\n\nHardware: {report['hardware']}. OS: {report['os']} ({report['os_build']}).\n\nModel: {args.model_id}, revision `{report['model_manifest']['revision']}`. Backend: {loads[-1]['backend']}.\n\nRuntime lock SHA-256: `{report['runtime_lock_sha256']}`. Worker SHA-256: `{report['binary_sha256']}`.\n\n| Language | WER | Median seconds | p95 seconds | Real-time factor |\n|---|---:|---:|---:|---:|\n"
    )
    for language, row in summary.items():
        markdown += f"| {language} | {row['wer']:.4f} | {row['median_secs']:.4f} | {row['p95_secs']:.4f} | {row['real_time_factor']:.4f} |\n"
    markdown += "\nCold runs use new processes; the OS file cache is not purged. Peak memory is the worker process maximum RSS, normalized to bytes. Preview compute times exclude audio arrival; audio times report how much audio was available. UI latency requires separate measurements.\n"
    args.output.with_name(args.output.name + ".md").write_text(markdown)


if __name__ == "__main__":
    main()
