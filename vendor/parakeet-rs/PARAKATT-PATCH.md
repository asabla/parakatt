# Parakatt compatibility patch

Source: crates.io parakeet-rs 0.5.0 (archive SHA-256 `d7b670d1b7da5f4b0aa10d636f6d2b6e954da3c5e50071cdd3bbac1e4cbb0a69`). The source archive contains the library and its original license. Trailing whitespace in its contribution guide is normalized. Local changes are limited to `src/audio.rs`, `src/parakeet_tdt.rs`, `src/model_tdt.rs`, `src/timing.rs`, its re-export in `src/lib.rs`, and the explicit CPU-provider configuration in `src/execution.rs`.

Upstream centers the Hann window in the FFT buffer and omits the last feature frame. The earlier 0.3.4 frontend starts the window at offset zero and includes that frame. On the pinned English and Swedish FLEURS corpus, the unmodified 0.3.8 update increased WER in both languages. The `with_legacy_frontend` option retains the measured frontend for the existing final-transcription model. The default upstream frontend remains available. The FFT plan and mel filterbank remain cached, and Nemotron uses its upstream frontend.

The optional `transcribe_samples_profiled` method measures feature extraction, encoder execution including output transfer, decoder execution, and timestamp processing. Both profiled and normal inference use the same decoder and timestamps. These measurements are local to the caller.

The application now provides the shared ORT environment explicitly through upstream's `with_environment` API. The default CPU configuration avoids automatic device selection so the packaged CPU path and strict WebGPU registration behave as before. ORT remains pinned to rc.15 and native runtime 1.31.0.

Retain the compatibility path until English and Swedish accuracy gates pass for a proposed replacement. Benchmark artifacts must record the model/runtime revision and actual backend.
