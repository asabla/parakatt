#!/usr/bin/env python3
"""Score local speaker annotations. Never print labels, dialogue, file paths or audio."""

import argparse
from collections import Counter, defaultdict
import json
import math
from pathlib import Path


def seconds(value):
    if type(value) not in (int, float) or not 0 <= value <= 604800 or not math.isfinite(value):
        raise ValueError("Invalid time in seconds")
    return value


def intervals(rows, duration, *, predictions):
    result = []
    if not isinstance(rows, list) or len(rows) > 100000:
        raise ValueError("Expected up to 100000 annotated turns")
    for row in rows:
        start, end = seconds(row["start_secs"]), seconds(row["end_secs"])
        if not start < end <= duration:
            raise ValueError("Each interval must be positive and within the recording")
        speaker = row["speaker_id"]
        identity = row.get("identity") if predictions else speaker
        if not isinstance(speaker, str) or not speaker.strip():
            raise ValueError("Use a nonempty speaker code")
        if identity is not None and (not isinstance(identity, str) or not identity.strip()):
            raise ValueError("Use a pseudonymous identity code or null")
        result.append((start, end, speaker, identity))
    return result


def best_agreement(weights, tracks, people):
    # A track can be mapped to at most one reference person, and vice versa.
    # Bit masks bound the assignment search by the model's eight output tracks.
    tracks = sorted(tracks)
    scores = {0: 0.0}
    for person in sorted(people):
        previous = scores.copy()
        for mask, value in previous.items():
            for i, track in enumerate(tracks):
                bit = 1 << i
                if not mask & bit:
                    scores[mask | bit] = max(
                        scores.get(mask | bit, 0), value + weights[person, track]
                    )
    return max(scores.values())


def passage_scores(rows):
    if not isinstance(rows, list) or len(rows) > 100000:
        raise ValueError("Expected reviewed passage annotations")
    assigned = wrong = 0
    for row in rows:
        expected, suggested = row["expected"], row["suggested"]
        for code in (expected, suggested):
            if code is not None and (not isinstance(code, str) or not code.strip()):
                raise ValueError("Expected a speaker code or null")
        if suggested is not None:
            assigned += 1
            wrong += suggested != expected
    return dict(
        reviewed_passages=len(rows),
        abstentions=len(rows) - assigned,
        incorrect_suggestions=wrong,
        suggestion_error_rate=wrong / assigned if assigned else None,
    )


def score(meeting):
    if meeting["kind"] not in ("synthetic", "consented") or (
        meeting["kind"] == "consented" and meeting.get("consent_confirmed") is not True
    ):
        raise ValueError("Use synthetic data or confirm consent for evaluation")
    if meeting["language"] not in ("en", "sv", "mixed") or meeting["acoustics"] not in (
        "headset",
        "room",
        "reverberant",
        "other",
    ):
        raise ValueError("Invalid language or acoustic condition")
    duration = seconds(meeting["duration_secs"])
    if duration < 0.001:
        raise ValueError("Recording must span at least one millisecond")
    reference = intervals(meeting["reference"], duration, predictions=False)
    predicted = intervals(meeting["predicted"], duration, predictions=True)
    if not reference:
        raise ValueError("Reference speech is required")
    edits = meeting["correction_operations"]
    if type(edits) is not int or not 0 <= edits <= 1000000:
        raise ValueError("Invalid correction operation count")
    review = seconds(meeting["review_secs"])
    # Score continuous, half-open intervals with overlap and no forgiveness collar.
    events = defaultdict(list)
    for side, turns in enumerate((reference, predicted)):
        for start, end, track, identity in turns:
            events[start].append((side, track, identity, 1))
            events[end].append((side, track, identity, -1))
    tracks = {turn[2] for turn in predicted}
    people = {turn[2] for turn in reference}
    if len(tracks) > 8 or len(people) > 256:
        raise ValueError("Too many distinct speakers")
    active = [{}, {}]
    weights = Counter()
    total = missed = false = paired = overlap = detected = named = wrong = correct = 0.0
    previous = 0.0
    for time in sorted(events):
        span = time - previous
        ref, hyp = active
        total += span * len(ref)
        missed += span * max(0, len(ref) - len(hyp))
        false += span * max(0, len(hyp) - len(ref))
        paired += span * min(len(ref), len(hyp))
        if len(ref) > 1:
            overlap += span
            if len(hyp) > 1:
                detected += span
        for person in ref:
            for track in hyp:
                weights[person, track] += span
        identities = [name for name in hyp.values() if name is not None]
        matched = len(set(identities).intersection(ref))
        correct += span * matched
        named += span * len(identities)
        wrong += span * (len(identities) - matched)
        # Process stops before starts at a shared boundary.
        for side, track, identity, change in sorted(events[time], key=lambda item: item[3]):
            if change < 0:
                del active[side][track]
            elif track in active[side]:
                raise ValueError("Intervals for the same speaker must not overlap")
            else:
                active[side][track] = identity
        previous = time
    confusion = max(0.0, paired - best_agreement(weights, tracks, people))
    return dict(
        **passage_scores(meeting.get("passages", [])),
        kind=meeting["kind"],
        language=meeting["language"],
        acoustics=meeting["acoustics"],
        duration_secs=duration,
        reference_speakers=len(people),
        reference_speaker_secs=total,
        missed_secs=missed,
        false_alarm_secs=false,
        confusion_secs=confusion,
        diarization_error_rate=(missed + false + confusion) / total,
        overlap_secs=overlap,
        overlap_recall=detected / overlap if overlap else None,
        attributed_speaker_secs=named,
        wrong_identity_secs=wrong,
        attribution_error_rate=wrong / named if named else None,
        correct_identity_coverage=correct / total,
        correction_operations=edits,
        review_secs=review,
        corrections_per_hour=edits * 3600 / duration,
        review_minutes_per_hour=review * 60 / duration,
    )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("annotations", type=Path)
    args = parser.parse_args()
    try:
        if args.annotations.stat().st_size > 32 * 1024 * 1024:
            raise ValueError("Oversized input")
        report = score(json.loads(args.annotations.read_text(encoding="utf-8")))
        output = json.dumps(report, indent=2, allow_nan=False)
    except (OSError, ValueError, TypeError, KeyError, OverflowError, RecursionError):
        parser.error(
            "Cannot score these annotations. Check the input format and evaluation consent."
        )
    print(output)


if __name__ == "__main__":
    main()
