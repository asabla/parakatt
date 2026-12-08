#!/usr/bin/env python3
"""Screen local speaker separation on deterministic synthetic public speech mixtures."""

import argparse
import array
import hashlib
import itertools
import json
import math
import platform
from pathlib import Path
import subprocess
import sys
import wave

from benchmark import command, errors, host_identity, wait_for_worker

ROOT = Path(__file__).resolve().parents[1]
RATE = 16_000
# Different source voices (FLEURS test.tsv labels), not inferred personal identities.
SOURCES = {
    "en_us": ["en_us:1660:12742373433258665797.wav", "en_us:1662:10614481583312370701.wav"],
    "sv_se": ["sv_se:1660:11017371815100260878.wav", "sv_se:1661:485880107959944598.wav"],
}


def digest(path):
    with Path(path).open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def decode(path):
    raw = subprocess.check_output(
        [
            "ffmpeg",
            "-nostdin",
            "-v",
            "error",
            "-i",
            str(path),
            "-ac",
            "1",
            "-ar",
            str(RATE),
            "-f",
            "f32le",
            "pipe:1",
        ]
    )
    audio = array.array("f")
    audio.frombytes(raw)
    if sys.byteorder != "little":
        audio.byteswap()
    if not audio or any(not math.isfinite(value) for value in audio):
        raise ValueError("invalid fixture audio")
    return audio


def make_fixtures(manifest, folder):
    by_id = {s["id"]: s for s in manifest["samples"]}
    fixtures = []
    folder.mkdir(parents=True, exist_ok=True)
    for language, ids in SOURCES.items():
        sources = [by_id[ident] for ident in ids]
        clips = []
        for source in sources:
            if digest(source["path"]) != source["sha256"]:
                raise ValueError("fixture checksum mismatch")
            clips.append(decode(source["path"]))
        # Repeat source voices to test re-entry. Alternate turns with one 2 s overlap
        # across clips, and a 0.5 s pause on the others.
        mixed = array.array("f", [0.0] * (RATE // 2))
        turns = []
        for index, speaker in enumerate((0, 1, 0, 1)):
            clip = clips[speaker]
            start = len(mixed) + RATE // 2 if index != 2 else len(mixed) - 2 * RATE
            end = start + len(clip)
            mixed.extend([0.0] * max(0, end - len(mixed)))
            for sample, value in enumerate(clip, start):
                mixed[sample] += value * 0.45
            turns.append(
                dict(
                    speaker_id=speaker,
                    start_secs=start / RATE,
                    end_secs=end / RATE,
                    text=sources[speaker]["reference"],
                    source_id=sources[speaker]["id"],
                )
            )
        mixed.extend([0.0] * (RATE // 2))
        pcm = array.array("h", (round(max(-1.0, min(1.0, value)) * 32767) for value in mixed))
        if sys.byteorder != "little":
            pcm.byteswap()
        path = folder / f"{language}-meeting.wav"
        with wave.open(str(path), "wb") as output:
            output.setparams((1, 2, RATE, 0, "NONE", "not compressed"))
            output.writeframes(pcm.tobytes())
        fixtures.append(
            dict(
                language=language,
                path=str(path.resolve()),
                sha256=digest(path),
                sources=sources,
                turns=turns,
                audio_secs=len(mixed) / RATE,
            )
        )
    return fixtures


def frame_sets(intervals, frames):
    grid = [set() for _ in range(frames)]
    for item in intervals:
        if not (0 <= item["start_secs"] <= item["end_secs"] and math.isfinite(item["end_secs"])):
            raise ValueError("invalid activity interval")
        for index in range(
            min(frames, round(item["start_secs"] * 100)), min(frames, round(item["end_secs"] * 100))
        ):
            grid[index].add(item["speaker_id"])
    return grid


def diarization_scores(reference, predicted, audio_secs):
    """DER-like error against clip spans, not human-annotated speech boundaries."""
    frames = math.ceil(audio_secs * 100)
    ref, hyp = frame_sets(reference, frames), frame_sets(predicted, frames)
    ids = sorted({speaker for speakers in hyp for speaker in speakers})
    # Map at most two distinct predicted IDs to the two known synthetic voices.
    candidates = ids + [None, None]
    maps = ({a: 0, b: 1} for a, b in itertools.permutations(candidates, 2) if a != b or a is None)
    mapping = max(
        maps,
        key=lambda m: sum(
            len(a & {m.get(s, -1) for s in b}) for a, b in zip(ref, hyp, strict=True)
        ),
    )
    missed = false = confusion = total = overlap_total = overlap_found = 0
    for a, b in zip(ref, hyp, strict=True):
        total += len(a)
        missed += max(0, len(a) - len(b))
        false += max(0, len(b) - len(a))
        confusion += min(len(a), len(b)) - len(a & {mapping.get(s, -1) for s in b})
        if len(a) > 1:
            overlap_total += 1
            overlap_found += int(len(b) > 1)
    return dict(
        reference_speaker_frames=total,
        missed_speaker_frames=missed,
        false_alarm_speaker_frames=false,
        confusion_speaker_frames=confusion,
        clip_activity_error_rate=(missed + false + confusion) / max(1, total),
        reference_overlap_frames=overlap_total,
        detected_overlap_frames=overlap_found,
        overlap_recall=overlap_found / max(1, overlap_total),
    )


def speaker_word_errors(reference, segments):
    """Permutation-invariant concatenated WER, including unmatched/ambiguous text."""
    target = [
        " ".join(r["text"] for r in reference if r["speaker_id"] == speaker) for speaker in (0, 1)
    ]
    hypothesis = {}
    for segment in sorted(segments, key=lambda value: value["start_secs"]):
        label = segment.get("speaker") or "Unknown speaker"
        hypothesis[label] = (hypothesis.get(label, "") + " " + segment["text"]).strip()
    ids = [label for label in sorted(hypothesis) if label.startswith("Speaker ")] + [None, None]
    scores = []
    for a, b in itertools.permutations(ids, 2):
        if a == b and a is not None:
            continue
        edits = (
            errors(target[0], hypothesis.get(a, ""))[0]
            + errors(target[1], hypothesis.get(b, ""))[0]
        )
        edits += sum(
            errors("", text)[0] for label, text in hypothesis.items() if label not in (a, b)
        )
        scores.append(edits)
    count = sum(errors(text, "")[1] for text in target)
    return dict(errors=min(scores), words=count, cpwer=min(scores) / max(1, count))


def run_worker(binary, model_root, threads, fixtures):
    process = subprocess.Popen(
        [str(binary), str(model_root), str(threads)],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        text=True,
    )
    try:
        load = json.loads(process.stdout.readline())
        if load["backend"] != "Cpu":
            raise RuntimeError("unexpected backend")
        rows = []
        for fixture in fixtures:
            process.stdin.write(fixture["path"] + "\n")
            process.stdin.flush()
            row = json.loads(process.stdout.readline())
            if row["backend"] != "Cpu" or row["path"] != fixture["path"]:
                raise RuntimeError("unexpected worker result")
            row["language"] = fixture["language"]
            row["invalid_timed_segments"] = sum(
                not (
                    math.isfinite(segment["start_secs"])
                    and math.isfinite(segment["end_secs"])
                    and 0
                    <= segment["start_secs"]
                    <= segment["end_secs"]
                    <= fixture["audio_secs"] + 0.1
                )
                for segment in row["segments"]
            )
            row["speaker_word_errors"] = speaker_word_errors(fixture["turns"], row["segments"])
            if "activity" in row:
                row["diarization"] = diarization_scores(
                    fixture["turns"], row["activity"], fixture["audio_secs"]
                )
            rows.append(row)
        process.stdin.close()
        load["peak_memory_bytes"] = wait_for_worker(process)
        return dict(binary_sha256=digest(binary), load=load, observations=rows)
    finally:
        if process.poll() is None:
            process.kill()
            process.wait()
        process.stdin.close()
        process.stdout.close()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--model-root", type=Path, required=True)
    parser.add_argument("--fixtures", type=Path, required=True)
    parser.add_argument("--diarization-worker", type=Path, required=True)
    parser.add_argument("--multitalker-worker", type=Path, required=True)
    parser.add_argument("--runtime-file", type=Path, required=True)
    parser.add_argument("--threads", type=int, default=4)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    if not 1 <= args.threads <= 32:
        parser.error("choose 1–32 CPU threads")
    manifest = json.loads(args.fixtures.read_text())
    fixtures = make_fixtures(manifest, args.output.parent / "meeting-fixtures")
    manifests = json.loads((ROOT / "crates/parakatt-core/model-manifests.json").read_text())
    manifests += json.loads((ROOT / "crates/parakatt-core/model-candidates.json").read_text())
    models = [
        m
        for m in manifests
        if m["id"]
        in ("parakeet-tdt-0.6b-v3", "nemotron-3-diarization", "multitalker-parakeet-ultra")
    ]
    for model in models:
        folder = args.model_root / model["id"]
        if (folder / model["revision"]).is_dir():
            folder /= model["revision"]
        for file in model["files"]:
            path = folder / file["name"]
            if path.stat().st_size != file["size"] or digest(path) != file["sha256"]:
                raise ValueError(f"model file verification failed: {path}")
    hardware, os_build = host_identity()
    report = dict(
        screening=True,
        dataset=manifest["dataset"],
        dataset_revision=manifest["revision"],
        fixture_manifest_sha256=digest(args.fixtures),
        fixtures=fixtures,
        models=models,
        model_files_verified=True,
        runtime_sha256=digest(args.runtime_file),
        runtime_lock_sha256=digest(ROOT / "Cargo.lock"),
        hardware=hardware,
        os=platform.platform(),
        os_build=os_build,
        commit=command("git", "rev-parse", "HEAD"),
        dirty=bool(command("git", "status", "--porcelain")),
        threads=args.threads,
        ffmpeg_version=command("ffmpeg", "-version").splitlines()[0],
        note="Synthetic clip activity, not manually annotated speech; not production diarization acceptance.",
    )
    report["source_attribution"] = run_worker(
        args.diarization_worker, args.model_root, args.threads, fixtures
    )
    # Preserve the first result even if the multitalker candidate later fails.
    args.output.write_text(json.dumps(report, indent=2) + "\n")
    report["multitalker"] = run_worker(
        args.multitalker_worker, args.model_root, args.threads, fixtures
    )
    args.output.write_text(json.dumps(report, indent=2) + "\n")


if __name__ == "__main__":
    main()
