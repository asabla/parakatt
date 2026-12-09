# Local speaker separation screening

Linux CPU, four threads, ONNX Runtime 1.31.0. Two deterministic synthetic
mixtures of pinned, public FLEURS clips (one English, one Swedish) from
distinct source voices. Each voice re-enters, and the clips overlap by
two seconds. The references are source clip spans, including interior
silence, not manually annotated speech activity. This is explicitly a
clip-activity error proxy, not a real-meeting diarization error rate.

## Measured results

| Metric | English | Swedish |
| --- | ---: | ---: |
| Mixture duration | 38.62 s | 38.42 s |
| Sortformer clip-activity error proxy | 35.05% | 23.66% |
| Overlap recall against clip spans | 0.00% | 26.50% |
| v3 + word attribution concatenated speaker WER | 32.89% | 50.00% |
| Multitalker Ultra concatenated speaker WER | 11.84% | 19.70% |
| v3 + attribution inference time | 4.57 s | 4.14 s |
| Diarization component | 1.12 s | 1.02 s |
| Multitalker inference time | 8.16 s | 7.17 s |

The attribution worker found two local speaker labels in both mixtures,
and retained unknown or overlapping words without assigning a fabricated
identity. The synthetic clip-span score had zero speaker confusion or
false-alarm frames under the best two-speaker permutation, but substantial
missed frames (some may be silence). In particular, overlap recall was
poor. Multitalker improved speaker-attributed word errors but requires
more inference time and a separate 2.58 GB model; it remains nonselectable.

Peak worker RSS: 3.24 GiB for v3 plus diarization, 3.77 GiB for Multitalker.
Single initialization: 11.97 s and 8.28 s respectively, not controlled cold
starts. All timed segments in both modes were within the input duration.

The full JSON includes source IDs, original hashes, derived mixture hash and
reference turns, model manifests, runtime/binary hashes, raw activity,
attributed text, timing and scoring metadata. The result is not a basis
for declaring automatic identity, real-meeting accuracy or production
Multitalker acceptance. Keep local speaker separation experimental and
off by default; verify labels and correct them yourself.

## Application validation

- 297 Rust tests passed, four ignored; strict Clippy, rustfmt and both
  app and fuzz dependency license/source checks passed.
- All 83 Linux native and Qt tests passed, including real diarization model
  recognition via the recording engine, search, history, reversible speaker
  correction, media playback, editing, and overlap export.
- Pyright zero diagnostics; Ruff and Python scripts passed.
- macOS build and sanitizer checks run in hosted CI.
- Actual office room acoustics, long multi-person meetings, real capture
  permissions and correctly attributed overlap need target-machine
  validation with human-annotated English and Swedish meeting fixtures.
