#!/usr/bin/env python3
"""Offline screening only. No user archive, network requests or persisted embeddings."""

import argparse
import hashlib
import json
import math
from pathlib import Path

# Xenova/multilingual-e5-small at 761b726dd34fb83930e26aab4e9ac3899aa1fa78
TOKENIZER = "0b44a9d7b51c3c62626640cda0e2c2f70fdacdc25bbbd68038369d14ebdf4c39"
MODEL = "f80102d3f2a1229f387d3c81909990d8945513e347b0eab049f7de3c6f98c193"

# Pairs of related topics make wrong citations possible even with very little data.
PASSAGES = (
    "We will postpone the launch until the security review is complete.",
    "The launch budget was approved last Monday.",
    "Finance will send revised invoices to the supplier on Friday.",
    "The supplier has not confirmed the delivery date.",
    "Vi flyttar veckomötet till torsdag efter lunch.",
    "Vi bokade konferensrummet för kundbesöket på fredag.",
    "Supporten tar över ansvaret för introduktion av nya kunder.",
    "Vi väntar fortfarande på besked om hur många kunder som kommer.",
)

# Query, index of supporting passage. None means that no citation is justified.
CASES = (
    ("postpone the launch", 0),
    ("revised invoices", 2),
    ("torsdag efter lunch", 4),
    ("nya kunder", 6),
    ("reason for delaying the release", 0),
    ("when spending on the launch was authorized", 1),
    ("vem sköter kundernas uppstart", 6),
    ("lokal för besökande kunder", 5),
    ("when the weekly check-in was rescheduled", 4),
    ("vilken dag skickas de ändrade fakturorna", 2),
    ("the approved budget amount", None),
    ("name of the person who approved the security review", None),
    ("the new launch date", None),
    ("adressen till leverantören", None),
    ("antalet deltagare som tackat ja till veckomötet", None),
    ("vilken tid börjar kundbesöket", None),
)


def verify(path, expected):
    with path.open("rb") as stream:
        if hashlib.file_digest(stream, "sha256").hexdigest() != expected:
            raise ValueError(f"Unexpected file hash for {path.name}")


def score(rows, threshold):
    """Count wrong evidence separately from queries with no answer."""
    if len(rows) != len(CASES):
        raise ValueError("Missing query scores")
    counts = dict(supported=0, wrong_source=0, missed=0, false_citation=0, abstained=0)
    for row, (_, expected) in zip(rows, CASES, strict=True):
        if len(row) != len(PASSAGES) or not all(math.isfinite(x) for x in row):
            raise ValueError("Invalid passage scores")
        best = max(row)
        predicted = row.index(best) if best >= threshold and row.count(best) == 1 else None
        if expected is None:
            counts["abstained" if predicted is None else "false_citation"] += 1
        elif predicted is None:
            counts["missed"] += 1
        else:
            counts["supported" if predicted == expected else "wrong_source"] += 1
    return counts


def literal_scores():
    return [[float(q.lower() in p.lower()) for p in PASSAGES] for q, _ in CASES]


def semantic_scores(root):
    tokenizer_path = root / "tokenizer.json"
    model_path = root / "onnx/model_quantized.onnx"
    verify(tokenizer_path, TOKENIZER)
    verify(model_path, MODEL)
    import numpy as np
    import onnxruntime as ort
    from tokenizers import Tokenizer

    tokenizer = Tokenizer.from_file(str(tokenizer_path))
    options = ort.SessionOptions()
    options.intra_op_num_threads = 1
    session = ort.InferenceSession(str(model_path), options, providers=["CPUExecutionProvider"])

    def embed(text):
        tokens = tokenizer.encode(text)
        fields = {
            "input_ids": tokens.ids,
            "attention_mask": tokens.attention_mask,
            "token_type_ids": tokens.type_ids,
        }
        inputs = {
            item.name: np.array([fields[item.name]], dtype=np.int64)
            for item in session.get_inputs()
        }
        # One unpadded example per inference. Pool every non-padding token.
        hidden = session.run(["last_hidden_state"], inputs)[0][0]
        vector = hidden.mean(axis=0)
        return vector / np.linalg.norm(vector)

    passages = np.stack([embed("passage: " + p) for p in PASSAGES])
    return [(passages @ embed("query: " + q)).tolist() for q, _ in CASES]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--model-dir", type=Path, help="Local multilingual E5 small snapshot")
    args = parser.parse_args()
    report = {"literal": score(literal_scores(), 1)}
    if args.model_dir:
        rows = semantic_scores(args.model_dir)
        for threshold in (0.8, 0.85, 0.9):
            report[f"e5_{threshold}"] = score(rows, threshold)
    print(json.dumps(report, indent=2))


if __name__ == "__main__":
    main()
