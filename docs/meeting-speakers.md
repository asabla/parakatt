# Local meeting speaker separation

Parakatt can keep microphone and system audio separate. Its existing source
labels use `Me` for microphone audio and a single system-audio group. This is
not voice identification, and the microphone may contain other voices.

The optional **Local speaker separation (experimental)** setting enables
recording-local system speaker attribution. Install **Nemotron 3 Diarization**
in Settings → Models, then enable the setting under General. The model is
downloaded explicitly and verified against its pinned size and SHA-256. It
runs locally on the CPU; no attendee list, voiceprint or audio is sent to
Teams or Slack. The existing optional remote text-processing settings still
apply to recognized text, not to the voice model.

- Speaker numbers are local to one recording and not persistent identities.
- Words with insufficient activity are marked **Unknown speaker**, and
  simultaneous activity is marked **Overlapping speech**.
- If a model is missing or fails, the recording continues and system audio
  is labeled **System audio** rather than inventing speaker identities.
- Separate microphone and system tracks are required to distinguish remote
  system speakers. A mic-only capture cannot identify remote attendees.
- Use the history action **Correct speaker name…** to confirm a display name
  for an existing original label. Clearing the name restores that label.
  Unknown/overlapping/system-wide labels are not recording-wide identities.
  Provider-supplied Teams and Slack transcript labels are kept as separate
  source evidence, including untimed turns. The original import is unmodified.

Names, labels and timestamps are available in recognized timelines and
timestamp-based exports. A display correction does not rewrite the original
source content or user-edited processed text. No meeting roster or guess from
voice is automatically treated as an identity.

## Model attribution and limits

[NVIDIA Nemotron-3 Diarization](https://huggingface.co/nvidia/Nemotron-3-Diarization)
is released under OpenMDW-1.1. We use the third-party
[altunenes ONNX conversion](https://huggingface.co/altunenes/parakeet-rs/tree/6dc29320cd91b7f89552bd27cf2042faebc65f70/nemotron-3-diarization),
not an official NVIDIA ONNX release. The model supports at most eight speaker
tracks; room acoustics, overlap and voice similarity can degrade attribution.
The separately pinned Multitalker Parakeet Ultra conversion is CC BY 4.0,
based on the Moondream Parakeet Ultra checkpoint. It remains benchmark-only.

This feature is experimental and off by default. Synthetic screening is not
evidence of reliability in actual offices or meetings. Obtain applicable
meeting recording consent and test on your target desktop before relying on
the labels.
