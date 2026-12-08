# Local recognition hotword screening

The opt-in feature is separate from post-recognition dictionary replacement.
These public test phrases were chosen after inspecting known errors in the
same FLEURS corpus: Goethe, Fichte, Schlegel, Cochamó, Yosemite, and Chandra
Shekhar Solanki. Strength 1.5, six phrases. This is a targeted vocabulary
screen, not a blind generalization test or a release acceptance benchmark.

Both offline and streaming workers used the pinned model revisions, verified
files and ONNX Runtime 1.31.0, CPU with four threads, one warm pass. The
streaming subset used the first ten English and ten Swedish fixtures for
multilingual Nemotron, and the first five English fixtures for the English
model. The offline run used all 100 clips per required language.

| Model / corpus | EN WER off | EN WER on | SV WER off | SV WER on |
| --- | ---: | ---: | ---: | ---: |
| Parakeet v3, 100+100 | 5.0044% | 4.6997% | 13.2429% | 13.0557% |
| Nemotron 3.5 multilingual, 10+10 | 10.4167% | 8.8542% | 20.0000% | 18.3784% |
| Nemotron English, 5 | 6.4516% | 3.2258% | — | — |

The disabled offline worker returned exactly the same text and timestamp
segments as the migrated v3 baseline for all 200 clips. With bias enabled,
four English and six Swedish transcripts changed, with aggregate word errors
falling by seven and four respectively. Examples include Fichte and Chandra
Shekhar Solanki. Two unrelated Swedish words also changed; a vocabulary list
can affect ordinary speech even when it contains only a few public names.
The feature remains disabled by default, and users can adjust strength or
disable it. All three actual available recognition models loaded and ran
with and without the same bias list.

The six JSON reports preserve individual outputs, exact runtime, binary and
model checksums and measured latency. Offline median/p95 with bias off:
772/1281 ms English and 770/1290 ms Swedish. With bias on: 706/1224 ms English
and 718/1200 ms Swedish. These one-pass differences are not evidence of a
speed gain. Streaming timings feed audio as fast as the worker can process;
they are not desktop capture-to-text latency.

## Validation

291 Rust tests passed, four ignored; all 81 Linux native/Qt desktop tests
passed with real audio and video, including hotword settings persistence;
strict Clippy, rustfmt, Pyright, Ruff and Python script tests passed.
The macOS build and sanitizer checks run in CI. The model must not be
promoted or strength raised based solely on this targeted screen.
