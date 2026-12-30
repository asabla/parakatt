# Privacy and meeting search

## Choose where text goes

Open Settings → LLM and enable **Local-only text processing**. Save settings on Linux. On macOS the switch applies immediately. Parakatt disconnects the desktop text provider, including custom Ollama and LM Studio servers. It cancels queued provider work. It cannot recall data already sent. Speech recognition, dictionary corrections, manual minutes and archive search still work locally. A speech model must be installed before offline recording.

This switch survives restarts and loading another profile. Credentials and saved model settings stay in place. Turn the switch off and explicitly select and apply a provider to resume processing. Before you apply, check the destination shown in settings. Processing modes may send recognized speech, instructions and up to 120 preceding words from the same recording and speaker. In minutes, choosing **Suggest wording** with a configured provider sends the selected quote and instructions. The local copy option keeps the quote on the device.

The switch controls desktop **text processing**. Model and media downloads, account sign-in, connected imports and explicitly invoked CLI providers are separate network operations. Use a local file for offline transcript import. The switch does not remove existing exports, clipboard contents or data already held by another service.

## Keep or delete history

In Settings → General, set the transcript and note periods separately. Both default to 0 days, which keeps everything until you delete it. Saving a period alone never deletes history. On Linux, save and open Tools & recovery → Retention cleanup → **Preview cleanup**. On macOS, select **Save and preview cleanup** in General. Review the counts and confirm or cancel. Repeat the preview if the deletion list changes.

| Item | When cleanup applies |
| --- | --- |
| Transcripts | Age starts when the recording or import enters history. Each day is 24 hours. Deleting a transcript also removes its source passages, search results, project, edits, speaker corrections, linked actions, notes and decisions, even if newer. |
| Notes and decisions | Age starts at confirmation. Existing entries without a date start aging on upgrade. Deleting these alone preserves the source and confirmed actions. |
| Recovery audio | Separate opt-in switch, off by default. Successful recordings remove checkpoints. Retained audio is limited to 512 MiB and expires after 24 hours on the next recovery access. Disabling the switch clears it and preserves recognized text. |

Unfinished media imports and recovery drafts need individual review. Manage link downloads in Imports so their media remains accessible for removal. A completed local file import can expire without removing the original file. History cleanup does not delete media files, models, exported minutes, clipboard copies or backups. Database deletion cannot guarantee forensic erasure from a filesystem or its snapshots.

A database backup contains sensitive text, including original imports, history edits, recognized recovery text, project names, speaker changes, notes, actions and media metadata. Protect it like the meeting itself. Parakatt strips temporary audio before publishing a backup and removes it when restoring older databases. Restore replaces current history and can bring back previously deleted items. Delete obsolete backups separately.

## Find a supporting passage

1. Optionally select a meeting or import in History and choose **Set project** from the transcript menu. Clear the name to remove the tag. A project can span several recurring meeting series.
2. Open **Search meeting passages** from the History toolbar on macOS or the toolbar overflow menu on Linux. Combine any of the filters. An empty search browses all supported meetings and imports.
3. Enter words in the order they were spoken. The participant filter matches the displayed speaker on that same passage, including corrections. Project names match exactly apart from case. Both date bounds include the whole UTC day of the history entry.
4. Select a match to see the meeting title, source, date, passage number, speaker, available timing and neighboring dialogue. Each meeting contributes its first matching passage. Slack passages without timestamps remain searchable.
5. Review the **masked excerpt** before copying. The copy excludes metadata and masks email addresses, web links with a scheme or www prefix, and numbers. Names, bare domains, confidential wording and other identifiers may remain. Clipboard managers and synchronized clipboards may keep a copy.

Search reads the original passages, including recognized video segments. Edited summaries, generated notes and voice dictation stay out of these results. Use the regular History search for edited text. No model or network is needed and no separate passage index is stored. If no passage supports the filters, Parakatt reports insufficient evidence. Try fewer filters or check the original recording. A missing match cannot establish that something was never said.

## Offline retrieval experiment

The shipped search uses literal matching. A separate [screening script](../scripts/benchmark-archive.py) compares literal matching with a multilingual embedding model on eight synthetic English and Swedish passages. Ten queries have one supporting passage, including paraphrases and cross-language questions. Six ask for missing details. No customer data or meeting files are involved.

The test picks at most one passage per query, abstaining on ties or scores below the cutoff. The literal baseline tests case-insensitive substring matching on the same passages. The desktop can show multiple matching meetings.

| Method | Correct of 10 | Wrong source | Missed | Unsupported citations of 6 | Correct abstentions |
| --- | ---: | ---: | ---: | ---: | ---: |
| Literal | 4 | 0 | 6 | 0 | 6 |
| Multilingual E5 at 0.80 | 7 | 1 | 2 | 4 | 2 |
| Multilingual E5 at 0.85 | 5 | 0 | 5 | 1 | 5 |
| Multilingual E5 at 0.90 | 1 | 0 | 9 | 0 | 6 |

At 0.85 the extra supported result came with an unsupported citation. At 0.90 the model missed nine supported queries. This small screen cannot establish a safe production threshold. Keep semantic retrieval out of the app pending broader evaluation of answerability, deletion and privacy.

Run the literal screen with `python3 scripts/benchmark-archive.py` on Python 3.11 or newer. For the optional model screen, use an isolated Python 3.12 environment with `onnxruntime==1.23.2`, `numpy==2.3.5` and `tokenizers==0.22.1`. Supply a local [multilingual E5 small snapshot](https://huggingface.co/Xenova/multilingual-e5-small/tree/761b726dd34fb83930e26aab4e9ac3899aa1fa78) containing `tokenizer.json` and `onnx/model_quantized.onnx`.

```sh
python3 scripts/benchmark-archive.py --model-dir /path/to/snapshot
```

The script verifies both SHA-256 digests before inference. It uses the CPU, one unpadded example at a time, E5 query and passage prefixes, mean pooling and cosine similarity. It prints aggregate counts and stores no vectors on disk. Neither the model nor the optional dependencies are part of the application.
