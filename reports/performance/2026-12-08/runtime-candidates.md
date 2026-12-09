# Unified ASR and native runtime screening

Linux x86_64 CPU, four threads, one warm run and no controlled cold starts.
All reports contain exact model revision, verified model files, worker,
runtime, corpus hashes, hardware/OS and raw timed observations. All timed
segments from the six workers were within the tested input duration.
No candidate has passed release acceptance.

## Same-source ONNX Runtime comparison

The official pinned Linux x86_64 1.32.0 wheel is in
[benchmarks/ort-1.32-linux.json](../../../benchmarks/ort-1.32-linux.json);
the candidate installer verifies its wheel and native libraries and retains
LICENSE and ThirdPartyNotices. The existing 1.31-linked executable failed
at the Linux ELF loader before model readiness when pointed at 1.32:
it requires VERS_1.31.0, whereas the new library exports VERS_1.32.0.
Changing a symlink is not a valid runtime upgrade.

Independently built both workers from the same clean source commit using
the pinned Rust ORT 2.0.0-rc.15 bindings. The ELF version requirements and
ldd library paths confirmed the separate native versions. Both used the
same FP32 v3 model, legacy frontend, disabled hotwords and all 100 English
plus 100 Swedish FLEURS clips.

| Native runtime | EN WER | SV WER | EN median / p95 | SV median / p95 | Peak RSS |
| --- | ---: | ---: | ---: | ---: | ---: |
| ORT 1.31.0 | 5.0044% | 13.2429% | 799 / 1386 ms | 877 / 1369 ms | 2.63 GiB |
| ORT 1.32.0 (relinked) | 5.0044% | 13.2429% | 734 / 1294 ms | 791 / 1223 ms | 2.63 GiB |

All 200 text and timestamp results were exactly identical, with lower
latencies in this one-pass CPU screen. Single initializations: 5.39 vs
4.76 s, not controlled cold starts. The observed median improvements are
roughly 8% English and 10% Swedish, not a validated acceleration result.
The current app native runtime and Rust ORT pin remain unchanged.
A matching macOS/WebGPU artifact, minimum OS packaging, full cold/warm
benchmark acceptance and actual target devices are still required.

## Unified ASR offline

| Model, 100 clips per language | EN WER | SV WER | EN median / p95 | SV median / p95 | Peak RSS |
| --- | ---: | ---: | ---: | ---: | ---: |
| Existing v3 (same-source ORT 1.31 run) | 5.0044% | 13.2429% | 799 / 1386 ms | 877 / 1369 ms | 2.63 GiB |
| Unified, explicit language prompt | 5.0479% | 14.0384% | 930 / 1538 ms | 880 / 1594 ms | 3.02 GiB |

Unified offline uses known fixture languages, which is not identical to
the production v3 auto-detection policy. It regressed both languages and
increased p95 latency in this run. For the first ten English and ten
Swedish clips, Unified explicit/automatic WER was 5.7292%/5.7292% and
10.8108%/9.7297%, respectively; this small subset is not evidence for
generalizing the automatic mode across the full corpus.

## Unified buffered streaming versus cached Nemotron 3.5

Same first ten English and ten Swedish clips as the earlier multilingual
Nemotron hotwords-disabled screen. Unified default profile: 5.6 seconds
left context, 560 ms input chunk, 560 ms right context (1.12 seconds
algorithmic chunk/lookahead). It recomputes the buffered window instead
of using the existing cache-aware model.

| Preview model / prompt | EN WER | SV WER | EN total median / p95 | SV total median / p95 | EN / SV first-text audio median |
| --- | ---: | ---: | ---: | ---: | ---: |
| Current Nemotron 3.5 | 10.4167% | 20.0000% | 3.89 / 5.05 s | 4.15 / 6.19 s | 1.68 / 2.24 s |
| Unified, fixture language | 6.2500% | 13.5135% | 6.87 / 10.44 s | 7.65 / 11.84 s | 2.24 / 2.52 s |
| Unified, automatic | 6.2500% | 14.5946% | 6.84 / 11.08 s | 7.21 / 12.62 s | 2.24 / 2.52 s |

For fixture-language Unified, median first raw-text CPU compute was
0.60 s EN and 0.85 s SV versus 0.71 s and 0.88 s for current Nemotron.
The audio position required for first text is later, and total processing
is substantially slower. These workers feed audio as fast as they can
compute; neither first compute nor total inference is measured desktop
capture-to-text latency. The reports retain chunk and flush timings.
The accuracy/latency tradeoff does not justify replacing the live preview.

## Native Burn/Metal and Burn/Vulkan

The isolated worker now uses parakeet-rs 0.5.0, CubeCL 0.11.3 and pinned
dependency locks. It registers its actual default GPU device on a named
Metal or Vulkan API, refuses software/CPU/virtual adapters, and records
adapter type, name and graphics backend. The decoder remains on Burn CPU.
Both the benchmark driver and acceptance gate require verified hardware
adapter metadata, in addition to actual backend selection.

Local Linux Vulkan compile check passed (4m01s) and strict Clippy passed.
The isolated license/source policy audit passed after declaring the
repository's MIT license and adding the scoped permissive rustc_apfloat
exception. App and fuzz policies were not weakened. Targeted CI compiles
and lints both Linux and macOS; this is not a GPU inference test.

The Cloud machine exposes no /dev/dri device and no Apple Silicon Metal
hardware. No native GPU WER, timing, packaged runtime, or acceleration
claim is made. Actual hardware comparison and the three-cold/ten-full-warm
acceptance protocol remain outstanding. Do not promote any backend.

## Full local stack validation

297 Rust tests passed, four ignored; strict Clippy, rustfmt, app/fuzz and
isolated benchmark license/source checks passed. All 83 Linux desktop
tests passed with actual audio, diarization, video and native bindings
from the unmodified 1.31.0 production installation path. Pyright recorded
zero diagnostics; Ruff, actionlint and 93 script tests (one skip) passed.
Mac compilation and sanitizers run in hosted CI. Actual macOS 14 and GNOME
Wayland desktop, permissions, GPU and release package acceptance require
target-machine validation.
