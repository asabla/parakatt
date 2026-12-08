# Speech engine migration screening

Baseline worker: `753f1a4eefed`. Migrated worker: `3fad32506755`. Both were built with Rust 1.100.1 and use the checksum-pinned ONNX Runtime 1.31.0 CPU library and four encoder/decoder threads. The benchmark host reported AMD EPYC 9V74 80-Core Processor (x86_64, 5 available CPUs).

The two offline runs each cover all 100 English and 100 Swedish fixtures from the pinned FLEURS manifest, in one warm pass. No cold runs were collected. All model files and fixtures were verified. The corpus is public and attributed in the [fixture notes](../../maintenance/fixtures.md).

| Language | Baseline WER | Migrated WER | Baseline median / p95 | Migrated median / p95 |
| --- | ---: | ---: | ---: | ---: |
| English | 5.0044% | 5.0044% | 815.5 / 1341.8 ms | 760.3 / 1304.3 ms |
| Swedish | 13.2429% | 13.2429% | 805.7 / 1414.1 ms | 804.4 / 1337.8 ms |

194 of 200 observations match in both text and segment timestamps. The six text/segment differences remove incorrect spaces adjacent to numerical punctuation (for example `40 ,000` becomes `40,000`); each observation retains its word error count. Both runs report CPU. The measured peak RSS is approximately 2.82 GB for each worker.

- [Baseline offline observations](baseline-linux-screen.json)
- [Migrated offline observations](migrated-linux-screen.json)

## Streaming compatibility

Both pre-existing Nemotron model installations were verified against the production manifests. The English-only worker processed one English fixture, and the multilingual worker processed one English and one Swedish fixture. These are compatibility smoke tests, with no streaming accuracy promotion claim.

- [English streaming observations](english-streaming-screen.json)
- [Multilingual streaming observations](multilingual-streaming-screen.json)

This is a screening run. The repository acceleration acceptance gate requires three cold starts and ten complete warm passes. Apple Silicon/WebGPU timing, live recording latency, and packaged macOS runtime remain separate validation requirements.
