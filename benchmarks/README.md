# Parakeet runtime experiments

These workers are development tools. They are not app dependencies or release
assets. Keep the production model registry and the compatibility frontend until
the candidate passes the English and Swedish acceptance checks.

`model-manifests.json` pins the experimental ONNX and GGUF files. Download each
file from `https://huggingface.co/REPO/resolve/REVISION/FILE` (the ONNX files are
under `parakeet-tdt-0.6b-v3/`). Verify the listed byte sizes and SHA-256 values.
Keep downloads and external build directories under ignored `target/`.

## Application model sources

In the two model registries under `crates/parakatt-core/`, `revision` identifies
the verified files for local installations, benchmark reports and backend validation.
Use `download_revision` when present for the Hugging Face URL only. The original
Parakeet v3 revision `8f23f0c0` became unavailable. Revision `676e7dfc` in the
same repository supplies the same FP32 and INT8 files. A source change must
preserve every file size and SHA-256 digest. Changed weights require a new
model revision and validation.

## Application worker

```sh
cargo build --locked --release --features webgpu --example model_bench
python3 scripts/benchmark.py --model /path/to/production/model --backend webgpu \
  --threads 4 --profile --subset --fixtures target/fixtures/thread-screen.json \
  --cold-runs 0 --warm-runs 3 --output target/performance/profile
```

`--decoder-threads` can vary the decoder session independently. The normal app
continues to use the saved CPU thread count for both sessions. Profiling measures
the frontend, encoder (including host/device transfers), decoder, timestamps,
and model-lock wait. It does not measure capture, queue wait before the provider,
display latency, or LLM work. Use unprofiled workers for acceptance timing.

When copying a WebGPU-enabled executable, put the verified
`target/release/libwebgpu_dawn.dylib` beside it as well. Its loader path is
relative to the executable. Record the library with `--runtime-file`.
Each output prefix also gets an `.observations.jsonl` journal. Completed
observations survive a later worker failure; use a new prefix for each attempt.

`preview_contention_bench` is a separate synthetic worker. Build it with the
same feature flags, then pass a model directory and `cpu` or `webgpu`. Supply
fixture WAV paths on stdin. It compares a final request alone with one arriving
after a 30-second repeated-audio preview request, ten trials per fixture. Its
10 ms head start is a test condition; the recorded provider-lock wait shows
whether contention occurred. It does not run the app's capture, scheduler, UI,
or LLM pipeline and must not be reported as live capture latency.

## Alternative TDT exports (screening only)

The application-worker candidate pins live in
[`crates/parakatt-core/model-candidates.json`](../crates/parakatt-core/model-candidates.json).
The candidate downloader verifies sizes and SHA-256 hashes just as for production
models, but candidates are not included in the installed-model picker.

Parakeet Ultra is the [Moondream checkpoint](https://huggingface.co/moondream/parakeet-ultra),
under CC BY 4.0; the pinned ONNX files are the third-party
[altunenes conversion](https://huggingface.co/altunenes/parakeet-rs/tree/6dc29320cd91b7f89552bd27cf2042faebc65f70/parakeet-ultra).
The INT8 export is from [istupakov](https://huggingface.co/istupakov/parakeet-tdt-0.6b-v3-onnx).
Neither candidate changes the production default.

Use the explicit frontend option for reproducible comparisons:

```sh
python3 scripts/benchmark.py --model /path/to/ultra --model-id parakeet-ultra \
  --backend cpu --threads 4 --frontend upstream --subset \
  --cold-runs 0 --warm-runs 1 --output target/performance/ultra-screen
```

The worker must confirm the selected frontend at readiness. The legacy
frontend remains the application default; changing it requires its own
accuracy validation. Native/streaming workers cannot use this flag.

## Cohere Nano screening

[Cohere Transcribe 2.0 Nano](https://huggingface.co/CohereLabs/cohere-transcribe-2.0-nano)
is Apache-2.0 and its pinned [third-party ONNX conversion](https://huggingface.co/altunenes/parakeet-rs/tree/6dc29320cd91b7f89552bd27cf2042faebc65f70/cohere-transcribe-2.0-nano)
has an INT8 encoder/decoder and optional FP32 alignment head. Swedish is not
one of its 14 supported languages; do not compare it as a multilingual default.
The development worker requires an explicit English-only subset.

```sh
cargo build --locked --release --features benchmark-cohere --example cohere_bench
python3 scripts/benchmark.py --model /path/to/cohere-nano \
  --model-id cohere-transcribe-2.0-nano-int8 --backend cpu --threads 4 \
  --binary target/release/examples/cohere_bench --subset \
  --fixtures target/fixtures/english-screen.json --cold-runs 0 --warm-runs 1 \
  --output target/performance/cohere-nano
```

## Recognition hotwords

Use `--hotwords PATH` with an explicit `--frontend legacy` and `--subset`
to screen local recognition bias. For the streaming worker use `--streaming`
instead of a frontend selection. The JSON file has fields `enabled`,
`phrases` and `strength`; the worker confirms it loaded the requested
configuration and the report records its SHA-256 hash. Only use public
or synthetic vocabulary for checked-in benchmark artifacts. Do not use
confidential office terms or personal data.

## Local meeting attribution

Build the two dedicated workers and screen deterministic mixtures of
attributed public FLEURS source recordings:

```sh
cargo build --locked --release --example diarization_bench
cargo build --locked --release --features benchmark-multitalker --example multitalker_bench
python3 scripts/benchmark-meetings.py --model-root /path/to/models \
  --fixtures target/fixtures/fleurs/manifest.json \
  --diarization-worker target/release/examples/diarization_bench \
  --multitalker-worker target/release/examples/multitalker_bench \
  --runtime-file /path/to/libonnxruntime.so --output target/performance/meetings.json
```

The workers verify all model files. Two clips from different source voices
per language are mixed, repeated, and partially overlapped. The reference
is clip spans (including silence), not human-annotated speaker activity.
Report the resulting clip-activity error proxy and overlap recall separately
from permutation-invariant concatenated speaker WER. This is not a
real-meeting diarization acceptance corpus.

## Nemotron Labs Unified ASR

The candidate is NVIDIA's [multilingual Unified ASR 0.6B](https://huggingface.co/nvidia/nemotron-labs-unified-asr-0.6b)
(OpenMDW-1.1), via the pinned third-party
[ONNX conversion](https://huggingface.co/altunenes/parakeet-rs/tree/6dc29320cd91b7f89552bd27cf2042faebc65f70/nemotron-labs-unified-asr-0.6b).
It shares weights with independent decoder state per recording. The worker
takes explicit fixture or automatic language prompts, reports the actual
mode, and supports both offline and buffered streaming inference.

```sh
cargo build --locked --release --example unified_bench
python3 scripts/benchmark.py --backend cpu \
  --model-id nemotron-labs-unified-asr-0.6b --model /path/to/unified \
  --binary target/release/examples/unified_bench --threads 4 \
  --unified-language fixture --subset --cold-runs 0 --warm-runs 1 \
  --output target/performance/unified-offline
```

Add `--streaming` for buffered streaming or `--unified-language auto`
for automatic language prompting. The default profile uses 5.6 s left
context, 560 ms chunk and 560 ms right context. It recomputes the buffered
window; the audio needed for first text is not a measured real-time desktop
latency. Reports distinguish elapsed compute, first-text audio position
and final flush time.

## Burn/Metal and Burn/Vulkan workers

```sh
cargo build --locked --release --manifest-path benchmarks/parakeet-metal/Cargo.toml
python3 scripts/benchmark.py --backend burnmetal --model /path/to/candidate/onnx \
  --model-manifest /path/to/single-candidate-manifest.json \
  --binary benchmarks/parakeet-metal/target/release/parakatt-metal-bench \
  --runtime-lock benchmarks/parakeet-metal/Cargo.lock \
  --subset --fixtures target/fixtures/thread-screen.json --cold-runs 0 \
  --warm-runs 3 --output target/performance/burn-screen
```

The same isolated package builds the native Vulkan worker on Linux; use
`--backend burnvulkan` there. It registers the exact CubeCL default device
with a named graphics API and rejects CPU, software and unverified adapters.
The acceptance gate requires native hardware adapter metadata as well as
actual inference backend selection. The encoder is on the verified native
GPU and the per-token decoder remains on Burn CPU; the worker records this.

The worker uses upstream feature extraction and the new upstream FP32 export.
That pair must be compared with the production pair; identical model names do
not prove equal transcripts. The first inference can compile and tune kernels.

## Isolated ONNX Runtime candidate

The production runtime remains 1.31.0. A binary linked to that version cannot
be run against the 1.32.0 wheel simply by changing a symlink; the Linux ELF
symbol version changes. Use a separate, checksum-verified candidate and
relink the same worker source:

```sh
candidate="$(python3 scripts/prepare-ort-candidate.py)"
ORT_LIB_PATH="$candidate" ORT_PREFER_DYNAMIC_LINK=1 \
  LD_LIBRARY_PATH="$candidate" cargo build --locked --release --example model_bench
cp target/release/examples/model_bench target/performance/model-bench-ort132
LD_LIBRARY_PATH="$candidate" python3 scripts/benchmark.py \
  --model /path/to/production/model --backend cpu --threads 4 --frontend legacy \
  --binary target/performance/model-bench-ort132 --runtime-file "$candidate/libonnxruntime.so.1.32.0" \
  --runtime-file "$candidate/libonnxruntime_providers_shared.so" \
  --subset --cold-runs 0 --warm-runs 1 --output target/performance/ort132
```

The candidate installer retains the upstream license and third-party notices
and validates the archive plus both native file hashes. Do not bundle this
runtime or change the production lock without separate package/API and
target-machine validation.

## NVIDIA native worker

Check out the three exact source commits in `native-sources.json`. Initialize
the runtime's `llama.cpp` submodule and verify its commit. Build SentencePiece's
`sentencepiece-static` target with `SPM_BUILD_TEST=OFF`, `SPM_ENABLE_SHARED=OFF`,
and `SPM_ENABLE_TCMALLOC=OFF`. Put its archive and public processor header in
`DEPENDENCY_PREFIX/sentencepiece/{lib,include}`. No global installation is needed.

Configure the NVIDIA source with CMake Release and these options:

```text
GGML_METAL=ON
GGML_CCACHE=OFF
NEMO_SPEECH_GGML_PATCHED=OFF
NEMO_SPEECH_BUILD_ASR=ON
NEMO_SPEECH_BUILD_DIAR=OFF
NEMO_SPEECH_BUILD_TTS=OFF
NEMO_SPEECH_BUILD_NMT=OFF
NEMO_SPEECH_BUILD_CLI=OFF
NEMO_SPEECH_BUILD_MIC_CAPTURE=OFF
NEMO_SPEECH_DEPENDENCY_PREFIX=/absolute/path/to/DEPENDENCY_PREFIX
```

Build the shared ASR library. Compile `nemo-metal/worker.cpp` with C++17, the
runtime's `include` and `examples` directories, and `llama.cpp/vendor` on the
include path. Link `nemo_speech_asr_c` and set an rpath to the build's `bin`.
Use that executable with `scripts/benchmark.py --backend nemometal`, the verified
GGUF directory, its single model manifest, and `--runtime-lock
benchmarks/native-sources.json`. Pass the native ASR and ggml libraries with
`--runtime-file` to retain their hashes. This C ABI uses its default CPU thread
policy, `min(8, hardware threads)`; the worker rejects a nonzero `--threads`.
GPU initialization failure is fatal in the pinned runtime.

## Acceptance

Stop task builds and other task benchmarks before timing. Record other host
workloads. A subset or fewer than three cold starts and ten full warm passes is
a screening run. Preserve failures and first-run compilation costs. Never use
screening results to promote a production backend.

```sh
python3 scripts/compare-benchmarks.py target/performance/cpu.json \
  target/performance/webgpu.json --acceleration --output target/performance/gates.json
```

Both reports must use schema 2, the same hardware, exact OS build, dataset,
fixture/reference manifest, and verified model manifest. Native experiments
with another export require both `--expected-backend burnmetal` (or
`nemometal`) and `--allow-model-change`. Those flags identify a comparison; they
do not enable the backend in the app. The gate recomputes summary statistics,
requires complete samples, and rejects fallback. Check subtitles, edge audio,
packaged startup, and real capture-to-display latency separately. Power is
unmeasured unless a separate energy trace is retained.

For each required language, acceleration acceptance requires no higher word
error rate, at least 10% lower median inference time, and no higher p95 time.
Historical schema-1 reports remain evidence of their original runs; collect a
fresh schema-2 baseline before using the current acceptance command.

## App stop-to-final replay

Build the app before running:

```sh
python3 scripts/measure-recording-latency.py /absolute/path/to/Parakatt.app \
  --models "$HOME/Library/Application Support/Parakatt/models" \
  --output target/recording-latency/baseline --trials 5
```

The opt-in app mode loads verified public English and Swedish fixtures into an
isolated recording buffer and calls the normal Stop path. It measures the
600 ms capture-drain period, processing queue, inference, history save, and final
published state. It covers a three-second single-shot path, an eight-second
incremental tail, and a preloaded twenty-second incremental backlog. Each shape
and preview condition is warmed before measurements. CPU and automatic WebGPU
run in separate app processes. Final text must remain identical with preview
on and off. Outputs contain text hashes, not transcript text.

This does not open a microphone, paste text, call an LLM, measure capture-device
latency, or measure compositor frames. Preloading the backlog is a stress case,
not a live twenty-second recording. State observation uses one-millisecond
polling. Do not run competing builds or benchmarks while measuring. The report
retains source, model, fixture, launcher, framework, and native-runtime hashes.
