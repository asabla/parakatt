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

## Review speakers in History

Open the transcript’s **… → Review speakers** menu on macOS or Linux.
Choose **Needs review only** to show unlabelled turns, local numbered speakers,
unknown speakers, system audio and overlap. This filter uses label categories.
It does not estimate a probability.

1. Select one passage, or use Shift and Command on macOS or Shift and Ctrl
   on Linux to select several. **Select matching labels** extends the selection
   to visible turns with the same displayed labels. It is unavailable for
   unknown, unlabelled, overlapping or undifferentiated system audio.
   Inspect the original label and dialogue.
2. Enter a name or label and check the selection count before choosing
   **Confirm**. Assigning a new label to part of a speaker’s turns splits
   the group. Giving turns from several groups one label merges the selection.
   The text, time boundaries and action references stay in place.
3. **Clear override** restores the current recording-wide alias or original label.
   **Undo last change** reverses one selection at a time, even after reopening
   History. Recording-wide aliases remain separate. Passage overrides take
   precedence in the timeline, imported passages and full minutes.

For timed passages, choose the matching local WAV with the same time origin
as the transcript. Select **Replay up to 8 s** to hear the start of the passage.
Use a mono or stereo PCM WAV at 8–192 kHz for both desktops. The app does
not verify that the file matches the transcript. The selection lasts for this
review only. No audio is added to history or recovered from expired drafts.

### Compare with Teams

On a local meeting or video, choose a previously imported Teams transcript
and select **Compare**. The comparison runs locally. Check the original and
Teams passages and both start times. **Use Teams name** fills the editor.
Only **Confirm** saves the name. No participant list, voiceprint, network
request or automatic naming of other turns is involved.

Comparison requires two exact dialogue matches after lowercasing and ignoring
punctuation and spacing. Each must occur once on each side and contain at
least four words and twelve letters or digits. Anchors must be at least five
seconds apart in the local recording, in the same order, with duration
differences and variation in clock offset of at most 1.5 seconds. Overlapping
cues and ambiguous or edited Teams labels are excluded. Only uncertain
local turns with qualifying evidence receive suggestions. Different wording,
cue boundaries or clock drift can leave no matches. A match is evidence to
review, never proof of identity.

## Local evaluation

Real English and Swedish meeting evaluation remains pending. Record and
annotate meetings only with appropriate consent. Keep the recordings,
reference labels, provider files and annotations outside the repository.
Use unrelated pseudonymous codes for each meeting. The scoring script reads
one local JSON file and prints aggregate counts and rates. It needs no audio,
dialogue, account or model. The consent field records the evaluator’s
attestation and cannot establish consent itself.

Run the following synthetic example from the repository root.

```sh
python3 scripts/score_speakers.py scripts/fixtures/speaker-evaluation.json
```

For each approved evaluation, copy the example outside the repository.

- Set `kind` to `consented` and `consent_confirmed` to true. Use `language`
  of `en`, `sv` or `mixed` and `acoustics` of `headset`, `room`,
  `reverberant` or `other`. Include speaker changes, returns, overlapping
  speech, mixed-language dialogue and different room conditions across the set.
- Align all intervals to the same recording clock. Mark speech for each
  reference person independently, including simultaneous speech. Use half-open
  intervals in seconds. Use stable recording-local output tracks for
  `predicted` (up to eight). Omit missed speech and include false alarms.
  Split a track interval when its proposed identity changes. Use a reference
  person code for `identity` or null when no name is proposed.
- Before correction, review each passage independently. Record `expected` as
  a reference code or null for ambiguous speech. Use `suggested` for the
  proposed code or null for abstention. Include abstentions in the sample.
- Time the active review in `review_secs`. Count each confirmed change,
  clear or undo as one `correction_operations` event regardless of selection
  size. Record effort manually. The app does not collect usage telemetry.

Diarization error sums missed, extra and confused speaker-seconds after the
best one-to-one track assignment, divided by reference speaker-seconds.
Overlap counts for every active speaker, with no tolerance around boundaries.
Attribution error counts incorrect named speaker-seconds among named output.
Correct identity coverage uses all reference speaker-seconds. Simultaneous
speakers can have the correct active set while their words are swapped, so
also report the passage suggestion error rate and abstentions. Undefined
rates are null. Report individual conditions and review time per recording
hour separately. Synthetic scores only verify the calculation.
