# Local model candidate screening

These are measured Linux CPU results, not acceptance or a release recommendation.
All TDT rows used the same pinned test corpus (100 English, 100 Swedish FLEURS
clips), four encoder and decoder threads, the verified ONNX Runtime 1.31.0,
one unprofiled warm pass and no cold starts. See the JSON artifacts for model
revision and file checksums, fixture identity, hardware, native library and
worker hashes, observed backend, text, timestamps and individual timings.

## TDT comparison

| Model / frontend | EN WER | SV WER | EN median / p95 | SV median / p95 | Peak RSS | Download bytes |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Existing v3 FP32 / legacy | 5.0044% | 13.2429% | 760 / 1304 ms | 804 / 1338 ms | 2.63 GiB | 2,549,805,858 |
| Ultra FP32 / upstream | 4.8303% | 13.0557% | 834 / 1371 ms | 792 / 1366 ms | 3.09 GiB | 2,552,491,649 |
| Ultra FP32 / legacy | 5.0479% | 13.0557% | 787 / 1395 ms | 836 / 1400 ms | 3.06 GiB | 2,552,491,649 |
| v3 INT8 / legacy | 7.1802% | 19.0922% | 485 / 847 ms | 517 / 1094 ms | 1.46 GiB | 670,479,942 |

The Ultra upstream pair improves both aggregate WERs slightly, but increases
English median and both p95s in this run. The legacy pair slightly regresses
English accuracy. The faster INT8 candidate reduces model bytes by about 74%,
but regresses both languages substantially. Keep the existing v3 and legacy
frontend as the production default. Ultra is worth a full acceptance run on
the target machines; INT8 does not pass the current quality bar.

The three candidate reports were recorded before the branch was rebased onto
the scoped UniFFI license-policy fix. Their original clean source commit
is 04b9d6e0e3ed0c5ab00281820feb61cfe9fa2aeb, equivalent candidate source in
the rebased commit ea257a7. The only intervening prerequisite change is
the dependency-policy exception. Baseline source and binary hashes are in
[migrated-linux-screen.json](migrated-linux-screen.json).

Measured single model initialization times: v3 8.09 s, Ultra upstream 8.87 s,
Ultra legacy 4.44 s, INT8 2.69 s. These are not a cold-start comparison;
OS cache state was not controlled. Peak RSS is per-worker process memory.

## Optional English-only Cohere Nano INT8

This development-only model has 14 supported languages, excluding Swedish.
Screened the first 20 English fixtures in the same corpus with the requested
English prompt, verbatim mode and word alignment enabled. All 20 returned
nonempty word-timestamp output.

| Model | WER (20 English clips) | Median / p95 | Peak RSS (Cohere) |
| --- | ---: | ---: | ---: |
| Existing v3 (same fixture IDs from baseline report) | 4.1667% | 764 / 1053 ms | — |
| Cohere Nano INT8 | 4.6296% | 679 / 773 ms | 1.03 GiB |

Cohere downloaded 731,746,147 bytes, with a single initialization of 2.56 s.
It is a plausible size/latency experiment, but accuracy regressed on this
small observed subset and it cannot replace the English/Swedish default.

## Remaining validation

Three cold starts and ten complete warm runs are mandatory for acceptance,
as are actual macOS/validated GPU measurements, long and edge-case recordings,
and desktop installation/repair/removal validation. No candidate is promoted.
The app's existing download verifier is used for the pinned candidates, and
the production registry remains unchanged.
