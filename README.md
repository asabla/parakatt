# Parakatt

Local-first voice-to-text transcription for macOS. Lives in your menu bar, transcribes speech using [NVIDIA Parakeet](https://huggingface.co/istupakov/parakeet-tdt-0.6b-v3-onnx) running entirely on-device, and pastes the result into whatever app you're using.

An experimental [Linux desktop frontend](docs/linux.md) shares the same Rust engine and supports dictation, meeting capture, history, settings, and media imports. Its first target is Ubuntu/Fedora with GNOME on Wayland. The macOS frontend remains the stable release.

[Transcript import and office follow-up](docs/transcript-imports.md) add shared Teams WebVTT/structured Slack Huddle ingestion, source attribution, reversible speaker labels, and confirmed action items. Both desktops can list accessible Teams transcripts by Graph meeting ID or by join link with optional read permission. For Slack Huddles, paste a file or canvas link or find transcripts by channel ID. Choose one transcript to preview before saving it. In Actions, choose **Daily** to review overdue work, today’s deadlines and the next seven days.

## Features

- Menu bar app with global hotkey (Option+Space) to start/stop recording
- On-device speech-to-text via Parakeet TDT 0.6B (ONNX Runtime)
- Meeting transcription with dual audio capture (microphone + system audio)
- Sentence-level timestamps with timeline navigation in transcription history
- Per-chunk LLM processing for responsive long-form transcription
- Optional LLM post-processing (Ollama, LM Studio, ChatGPT plan, OpenAI API, Anthropic)
- Dictionary rules for domain-specific word corrections
- Text cleanup choices: Off, Punctuation, Grammar + punctuation, and specialized Email/Code/custom modes
- Transcription history with full-text search, markdown export with timestamps
- Auto-paste transcribed text into the active application

## Requirements

- macOS 14.0 (Sonoma) or later
- Apple Silicon (ARM64)
- ~2.5 GB disk space for the speech recognition model (downloaded explicitly in Settings)

## Installation

### Download

Download the latest `.dmg` from [GitHub Releases](https://github.com/asabla/parakatt/releases), open it, and drag Parakatt to your Applications folder.

### Homebrew

```bash
brew tap asabla/tap
brew install --cask parakatt
```

### Build from Source

Use the Rust version in `rust-toolchain.toml`. You also need [XcodeGen](https://github.com/yonaskolb/XcodeGen) and Xcode 16+. The release package targets Apple Silicon and macOS 14.

```bash
# Install build tools
./scripts/install-xcodegen.sh  # XcodeGen 2.49.0
export PATH="/tmp/parakatt-xcodegen/.build/release:$PATH"

# Build everything
make all

# Run the app
make run
```

`make run` and `make run-detached` open the built Debug app through Launch Services. It has a separate bundle ID and permission grants. Microphone permission is checked when recording starts. If macOS asks for access, grant it and start recording again. Use **Input Device > MacBook Pro Microphone** to test the built-in microphone explicitly; **System Default** follows macOS, including connected headsets.

Make prefers tools in `target/tools/bin` and uses `target/xcode` for Xcode build output. This keeps generated bindings separate from older global Xcode artifacts. Set `PARAKATT_DERIVED_DATA` to use a different build directory.

## Experimental file CLI

The source tree includes an output-only file CLI for macOS and Linux. It uses the pinned Parakeet v3 model and CPU backend. Ordinary transcription does not read app settings or credentials, save history, apply dictionary rules, or run LLM processing. ChatGPT text processing is available through an explicit option.

Build it with the pinned Rust toolchain:

```bash
make cli
```

Install the model explicitly before transcription. On macOS, the CLI can use the model installed through the app's Settings. Its default model root is `~/Library/Application Support/Parakatt/models`. On Linux, it is `$XDG_DATA_HOME/parakatt/models`, or `~/.local/share/parakatt/models` when that variable is unset. To install into another directory:

```bash
cargo run --locked --release -p parakatt-core --example install_model -- ./models parakeet-tdt-0.6b-v3
target/release/parakatt --models-dir ./models transcribe speech.wav
target/release/parakatt --models-dir ./models transcribe speech.wav --format json
```

Transcription verifies the model files and does not download missing files. Input must be mono at 16000 Hz, with at most 30 seconds of audio. Supported WAV formats are 16/24/32-bit integer PCM and 32-bit float. Use `--raw-f32le` for headerless little-endian float samples. Float samples must be finite and between -1 and 1. The file size is capped at 1,985,536 bytes, including metadata. Oversized, empty, and all-zero inputs return an error. Longer files must be split before use.

Text output contains the recognized text followed by a newline. JSON output includes the file source and sentence timestamps:

```json
{"source":{"kind":"file","path":"speech.wav"},"model":"parakeet-tdt-0.6b-v3","backend":"cpu","text":"Example speech.","duration_secs":2.0,"segments":[{"text":"Example speech.","start_secs":0.0,"end_secs":1.8}]}
```

Output goes to stdout; errors and diagnostic messages go to stderr. Exit codes are `0` for success, `1` for input, model, or runtime errors, `2` for invalid arguments, and `3` when recognition succeeds but requested LLM processing fails. Exit code `3` still writes the recognized transcript to stdout. JSON requires a UTF-8 input path. The CLI has its own experimental version and is built from source; the macOS app release remains separate. CI checks macOS and Ubuntu 24.04 builds and runs English/Swedish CPU recognition on Linux.

### ChatGPT plan in the CLI

Sign in once on each computer. On macOS, the app and CLI share saved ChatGPT accounts in Keychain. On Linux, the desktop and CLI share accounts in Secret Service / GNOME Keyring; unlock your desktop keyring before signing in. The owner-only directory `$XDG_CONFIG_HOME/parakatt/accounts` (default `~/.config/parakatt/accounts`) holds the process lock. Existing Linux account files migrate only after a verified keyring write, then the old file is removed. There is no plaintext fallback when Secret Service is unavailable. Account commands do not load a speech model or open history.

```bash
parakatt auth login
parakatt auth list
parakatt auth use <account-id>
parakatt auth status
parakatt llm models --provider chatgpt
parakatt transcribe speech.wav --llm chatgpt --llm-model <model-slug> --mode clean
parakatt auth logout
```

Use `auth login --account <account-id>` to sign in again to a saved registration. `clean`, `email`, and `code` use the built-in processing prompts; `clean` is the default. Both `--llm chatgpt` and `--llm-model` are required to send text to OpenAI. Audio stays on the device.

With text output, completed processing replaces the recognized text. With JSON, `text` and `segments` retain the recognized transcript and timeline; a separate `processing` object contains the result or a safe error code. Failed processing returns exit code `3` and preserves recognized text. A new explicit CLI invocation retries the selected account after a usage pause. Parakatt never changes to an API key or another provider automatically.

## Permissions

Open **Settings → Dashboard → System Health** to check microphone access, Accessibility and keyboard event posting separately. The panel also checks the running app’s signing identity, other registered copies with the same bundle ID, available inputs, model inventory and storage. **Copy Report** copies only the displayed status values. No diagnostic report is sent automatically.

After a Homebrew upgrade, make sure the installed app in Applications is running. Check each affected privacy pane and return to Parakatt to refresh permissions. Use **Check Again** to rescan the installation. Verify paste in a separate editor. Meeting audio reflects actual capture observations, so start a meeting with system audio enabled and play sound before interpreting the result. Silence alone does not establish a permission failure.

Parakatt requires the following macOS permissions:

- **Microphone** — for capturing audio to transcribe
- **Accessibility** — for inserting transcribed text into other applications
- **Screen & System Audio Recording** (macOS 14.2+, optional) — for capturing system audio during meeting transcription

You'll be prompted to grant these when needed. They can be managed in **System Settings > Privacy & Security**.

## Configuration

Configuration is stored at `~/Library/Application Support/Parakatt/config/config.toml`. Text cleanup defaults to Off, with auto-paste enabled.

Select speech models and execution settings in **Settings > Models**. Downloads use pinned revisions and verify every required file. Parakeet v3 produces the final transcript. Nemotron 3.5 is an optional multilingual preview; select English, Swedish, or Automatic language detection. New preview downloads do not change an existing selection.

Automatic execution uses WebGPU only for combinations in `crates/parakatt-core/backend-validation.json`. Other systems use CPU in Automatic mode. To try GPU acceleration on another Apple Silicon Mac, select **WebGPU** under **Settings > Models > Speech settings > Execution**, then click **Apply speech settings**. This selection does not require a validation-list entry. If GPU initialization or inference fails, Parakatt uses CPU. The encoder uses WebGPU; the decoder and Nemotron streaming preview use CPU. See [maintenance validation](reports/maintenance/README.md) for measured results and limits.

Configure optional AI processing in **Settings > LLM**. Choose a provider from the dropdown, configure its connection, select a model, and click **Apply**. Ollama and LM Studio connect to your inference server; OpenAI API and Anthropic use separate Keychain credentials. For **ChatGPT plan**, click **Continue with ChatGPT**, complete OpenAI sign-in, then select and apply an available model. Eligible requests use the connected ChatGPT plan or available credits; **Manage usage** opens ChatGPT usage settings. Selecting **None** stops AI requests without deleting saved provider settings or credentials. Switching providers requires Apply before processing resumes. Unsupported generation settings are hidden under Advanced. Recognized text appears first; failures and queue limits preserve it. History keeps the recognized timeline separate from processed text.

**Text cleanup** has one shared selection in LLM settings, General settings, and the menu bar: **Off** keeps transcription and dictionary corrections local; **Punctuation** adjusts punctuation, capitalization, and spacing without rewriting words; **Grammar + punctuation** also corrects grammar and spelling. Email, Code, and custom modes remain specialized alternatives, not additional processing passes. Remote providers receive transcript text and use their normal usage allowance. Each recording keeps its selected mode at its start. Punctuation uses a conservative validator that rejects changed, added, removed, or reordered words, changed numbers, and edits to protected symbols/identifiers; rejected results keep the pre-LLM text, including dictionary corrections. Original recognized text and timestamps remain in history. Existing Dictation-plus-punctuation preferences and per-app defaults migrate to Punctuation; plain Dictation becomes Off and Clean becomes Grammar + punctuation. Ordinary CLI transcription is unchanged.

Push-to-talk recordings keep the mode and application context selected at their start, including per-app mode defaults. The global mode selection is saved for the next launch. Recognized words are preserved before dictionary rules and optional LLM processing; English filler expressions are not removed automatically from multilingual speech. Live chunks remove overlap using word timing before grouping sentences.

Use **Test connection** to apply the selected configuration and check connection, authentication, model, and a complete synthetic streaming response. It does not send a recording; provider usage may apply. When AI processing runs, recent speech is supplied as context automatically: up to 120 words from the two preceding recognized chunks of the same speaker/source and session. There is no separate context switch, and original text remains available.

For reproducible benchmarks, fixture attribution, and release checks, see [the validation commands](reports/maintenance/README.md).

For version preparation, packaging, publication, and Homebrew updates, see [the release process](docs/releasing.md).

## Privacy and meeting search

[Choose where text goes, preview cleanup and find supporting passages](docs/privacy-and-search.md). Both desktops can search original dialogue by source, participant, project and date while text providers are disconnected.

## Recording recovery and corrections

History marks a recording as incomplete if speech recognition fails. An incomplete recording is not pasted into another app. Use **Review recovery** in History to save the available recognized text or retry retained audio. The text is saved after each submitted speech chunk. With temporary audio retention enabled, audio checkpoints start at capture, including while the speech model loads. Recovery can restore audio through the last completed checkpoint. A process exit can lose pending writes (up to two seconds of mono audio).

Temporary audio retention is off by default. Enable it in Settings only if you want audio recovery. Successful recordings remove their recovery records immediately. Temporary audio expires after 24 hours when the app next accesses recovery data, with a total retention limit of 512 MiB. Turning the setting off clears retained audio. Backups include recognized recovery text, but exclude temporary audio. If capture writes or speech processing cannot keep up with their bounded queues, recording stops and remains marked incomplete.

In the history detail menu, use **Retry failed processing** to process failed LLM sections again. **Edit processed text** changes the display and export text. The original recognized text and timestamps remain available. **Undo last text change** restores the previous display text. Copy uses the selected transcript view.

For imports, saved edits remain the display and export text through pause, resume, completion, and restart. Recognition continues to update the original timeline. Undoing the first manual edit returns to the latest generated text, including chunks committed after the edit. Undoing a later edit or processing retry restores the preceding display text.

History loads 100 recordings per page. Use **Load more recordings** to browse older entries. Query failures show a retry action. Use **Cmd+Shift+F** to search within a transcript and **Cmd+G** / **Cmd+Shift+G** to move between matches. **Cmd+F** searches recording history.

The recording overlay shows the actual input device, model readiness, and missing or silent input. Scrolling pauses automatic following; **Follow live** returns to the latest text. Stop instructions follow the configured hold or toggle shortcut. Normal logs contain character counts, not transcript text.

## Unsigned Builds

Releases through 0.8.0 used ad-hoc signing. Prefer a notarized release when available. For a verified older download, use Apple’s [Open Anyway instructions](https://support.apple.com/en-us/102445) if macOS blocks it.

After changing from an ad-hoc release to Developer ID, macOS may ask for access again. Open Parakatt from Applications. To enable automatic paste, use **Settings → Dashboard → Open Accessibility Settings** and enable the installed app. If it isn’t listed, add it from Applications. When access is unavailable, the saved transcript can be copied from History.

For Homebrew upgrades that lose grants, check the terminal’s **App Management** permission and relaunch Parakatt from Applications after the upgrade. [Homebrew’s upgrade FAQ](https://docs.brew.sh/FAQ#why-do-my-cask-apps-lose-their-dock-position--launchpad-position--permission-settings-when-i-run-brew-upgrade)

## Troubleshooting

**"No audio captured" after recording**
- Check that Parakatt has Microphone permission in System Settings > Privacy & Security > Microphone
- If using Bluetooth headphones, try switching to the built-in microphone — some Bluetooth devices cause issues with AVAudioEngine

**Model download stalls or fails**
- The Parakeet model is ~2.5GB; ensure a stable internet connection
- If download fails partway, restart the app — it will skip already-downloaded files and resume
- Check Console.app for `[Parakatt]` logs for detailed error messages

**LLM post-processing not working**
- Use the "Test Connection" button in Settings > LLM to verify connectivity
- For Ollama: ensure the server is running (`ollama serve`) and the model is pulled (`ollama pull llama3.2`)
- For OpenAI: verify your API key is correct and has available credits
- Text cleanup set to Off skips AI processing — choose Punctuation, Grammar + punctuation, Email, or Code, and apply a provider/model configuration

**Meeting transcription: no system audio captured**
- System Audio Recording permission is required: System Settings > Privacy & Security > Screen & System Audio Recording
- On macOS 15+, only "System Audio Recording" is needed (not full Screen Recording)
- If the selected app is not running, start it and select it again, or explicitly select all system audio. Parakatt does not expand capture automatically.

**Hotkey not working**
- Ensure Accessibility permission is granted in System Settings > Privacy & Security > Accessibility
- Option+Space may conflict with system input source switching — check System Settings > Keyboard > Shortcuts
- Hotkey may not work in full-screen apps or during Screen Time restrictions

**Text not pasted after recording**
- Parakatt needs Accessibility permission to insert text directly
- If paste fails, the transcription is still available in the menu bar and history
- Check that "Auto-paste transcription" is enabled in Settings > General

## License

[MIT](LICENSE)

## Video imports

Use **Import Video…** or **Import Link…** in the menu or History. The import window also accepts dropped MP4, MOV, MKV, and WebM files. Select an audio track when the video has more than one. Imports default to text cleanup Off; Punctuation and Grammar + punctuation use the configured provider.

Direct HTTP/HTTPS links must return a video file. Finite YouTube videos are supported, including Shorts. Other website pages, playlists, live streams, and DRM are not supported. YouTube downloads select the best available video and audio. Website changes can require a Parakatt update.

YouTube can require sign-in even for a public video. Select a browser under **YouTube sign-in** before importing a link, or use **Retry with Browser** on a failed import. Sign in to YouTube in that browser first. In the folder chooser, open the browser profile folder to grant access. Safari needs the folder that contains `Cookies.binarycookies`. If a selected folder has multiple profiles, the most recently used cookie database is selected. The choice applies to one import attempt. Cookies are not kept in Parakatt history or backups. **Resume** uses no browser session unless you select one again. If YouTube still blocks the request, use **Locate File** with a local copy of the video.

Parakatt bundles its media tools: users do not need Homebrew, Python, Deno, FFmpeg, or VLC installed. The existing speech model setup in Settings is still required. Once the model is available, local imports and retained-video playback work offline.

Imports run one at a time and yield between audio chunks to live recording. Pause keeps committed speech and timestamps; Resume validates the source and continues at the next checkpoint. Closing the app marks unfinished work as interrupted. Interrupted downloads start again; completed downloads are reused. Keep the same model and processing settings when resuming. A file changed during transcription requires a new import.

Local files stay in place. Use **Locate File…** if a source moves. Downloaded videos remain in Parakatt's application data until you remove them. **Remove Downloaded Media** preserves the transcript. Deleting an import removes its transcript and app-owned media but never deletes an external source file. Database backups preserve transcripts and import metadata, not media files; locate missing source media after restoring.

In History, use **Load Video** to play the original video with the bundled VLCKit engine. MP4, MOV, MKV, and WebM playback does not need a conversion or a separate playback copy. This also applies to existing imports; old review copies are ignored. Source checking and player loading show progress and can be cancelled. A player that cannot open the file reports an error after a bounded wait. Playback uses the audio track selected for transcription. In the recognized timeline, click a sentence to seek to it. Playback has play/pause, seeking, volume, speed selection, and optional transcript following. The transcript remains available when its video is missing.

Export SRT or WebVTT subtitles from History. Subtitles use recognized sentence timing, not LLM-rewritten text. The export dialog identifies incomplete transcripts. Automatic identification of individual speakers is not included.

The meeting setting **Microphone and system audio labels** labels microphone speech as **Me** and all system audio as **Speaker 1**. It does not distinguish individual system speakers or download speaker-identification models.

### Building bundled media tools

`make media-tools` requires Python 3.12 or later on the build machine and prepares the checksum-pinned tools listed in `config/media-tools.json`. The build downloads standalone yt-dlp (including EJS) and Deno, and builds FFmpeg with dav1d for AV1 decoding. Build-only Meson and Ninja versions are pinned in the preparation script. FFmpeg disables GPL, nonfree, and host-library auto-detection. Audio extraction remains separate from video playback.

The same target prepares VLCKit 3.7.3 from the official VideoLAN binary archive pinned in `config/playback-engine.json`. It retains the arm64 slice, sets its dynamic-library install name to `@rpath`, and signs the framework. The app embeds it in `Contents/Frameworks`. No player download or installation is required at runtime. The pinned VLCKit/libVLC sources, patches, and contrib source archives are included in the media source package; their notices ship in the app. The source package explains how to rebuild or replace the dynamically linked framework.

`make xcode`, `make build`, and `make release` prepare these tools automatically. Xcode copies the executables into the app's Helpers directory and notices into Resources. Runtime calls use absolute bundled paths, ignore user downloader configuration, and disable tool self-updates and remote component installation. Update the tool lock and release Parakatt to update these dependencies.

Release packages include a separate `*-media-sources.zip` with corresponding source archives, build options, and preparation instructions.

Run the packaged media check with:

```bash
python3 scripts/smoke-media.py /path/to/Parakatt.app /path/to/video.mp4 \
  --models "$HOME/Library/Application Support/Parakatt/models"
```

The check uses isolated application data and a system-only PATH. It runs the bundled tools, decodes media in bounded chunks, transcribes it, saves History, and creates subtitle output. It reports counts, not transcript text.

To check direct playback without running transcription:

```bash
python3 scripts/smoke-media.py /path/to/Parakatt.app /path/to/video.mkv --playback
```

This check verifies the original source path, displayed frames after seeks at the start, middle, and end, reloading, and source integrity. It fails if a playback copy is created.

On a test host without an accelerated display, add `--headless` to validate decoded frames and seeking. The report identifies this as `video_output: headless`; it does not prove display rendering. CI uses this mode, and `TEST_RUNNER_PARAKATT_TEST_HEADLESS_PLAYBACK=1` selects it when running playback unit tests through `xcodebuild`. Run the command without `--headless` on a Mac to verify displayed frames. Normal History playback always uses the window renderer.
