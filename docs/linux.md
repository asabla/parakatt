# Linux desktop

The experimental Linux frontend uses Qt (PySide6) and generated UniFFI Python bindings to the same Rust `Engine` used by the Swift app. It does not maintain a separate transcription implementation or database schema. The first target is x86_64 Ubuntu 24.04+ and current Fedora with GNOME on Wayland. This is an initial desktop port, not a claim of complete macOS feature parity or a validated distribution release.

## Build and run

Install Python 3.12+, the Rust toolchain pinned in `rust-toolchain.toml`, a C/C++ compiler, Make, pkg-config, CMake, and OpenSSL development headers. The desktop needs FFmpeg/FFprobe, the PulseAudio command-line tools (also used with PipeWire), and a running desktop session. Qt and the downloader install into a project-local virtual environment.

Ubuntu:

```sh
sudo apt-get install python3-venv build-essential pkg-config cmake libssl-dev \
  ffmpeg pulseaudio-utils libegl1 libopengl0 libxcb-cursor0 libva-drm2 libva-x11-2 \
  libwayland-cursor0 libwayland-egl1 libxkbcommon0 libxkbcommon-x11-0 libpulse0 \
  libgssapi-krb5-2 libatomic1 libgl1 libasound2t64
```

Fedora:

```sh
sudo dnf install python3 python3-pip gcc gcc-c++ make pkgconf-pkg-config cmake \
  openssl-devel ffmpeg-free pulseaudio-utils mesa-libEGL mesa-libGL xcb-util-cursor \
  libva libwayland-cursor libwayland-egl libxkbcommon libxkbcommon-x11 \
  libatomic krb5-libs pulseaudio-libs alsa-lib libglvnd-opengl
```

Codec availability depends on your distribution's FFmpeg packages. `ffmpeg-free` does not include every codec. YouTube imports also need a supported JavaScript runtime such as Deno on PATH; browser changes can require downloader updates.

```sh
make linux-desktop
target/linux-venv/bin/parakatt-desktop
```

`make linux-desktop` recreates its project-local virtual environment before installing the locked dependencies. This also replaces incomplete environments restored by build caches.

On x86_64 the build script downloads Microsoft's ONNX Runtime 1.31.0 wheel from PyPI, checks the SHA-256 pinned in `config/linux-runtime.json`, and extracts its native shared library and notices. The build does not install the wheel's Python bindings. `ORT_LIB_PATH` can select an existing matching runtime instead. Other architectures require an explicit compatible runtime and are not validated here. Parakatt's Python bindings are generated from an unstripped build; the installed library uses the release build. Wheels are architecture-specific and must be built on a compatible Linux baseline.

Model installation is explicit: open **Settings → Models → Manage downloads…**, select Parakeet v3, and choose **Download / repair**. An existing installation can be used with `--models-dir /path/to/models`. Use `--data-dir /path/to/isolated-data` for isolated testing. Offline dictation does not require any API credentials.

For a launcher in the application menu:

```sh
python3 scripts/install-linux-desktop.py
```

This creates a per-user launcher pointing at the project's virtual environment; keep that checkout and venv in place. It does not modify system packages or enable autostart.

## Per-user wheel bundle

`make linux-bundle` builds a directory in `target/linux-package` with the native wheel, dependency lock, installer, desktop entry and license. Use a trusted build from a compatible x86-64 Linux baseline. Copy the whole directory to a machine with the same Python minor version and the desktop runtime packages above. The recipient needs Python with venv support, network access to the pinned Python dependencies, FFmpeg and the desktop libraries. A Rust compiler and a checkout are only needed on the build machine.

For a CPython 3.12 bundle, install `python3.12-venv` on Ubuntu 24.04 or `python3.12` on Fedora 44, then run these commands inside the copied directory.

```sh
python3.12 install-linux-desktop.py --bundle
~/.local/bin/parakatt-desktop --diagnostics
```

The installer stages each build in a fresh private virtual environment. It checks dependency hashes, package consistency, Qt imports and native loading before switching `~/.local/lib/parakatt/current`. Both desktop and transcript CLI launchers use that link. Close Parakatt, then run the new bundle installer again to upgrade. Settings, credentials, history and models stay in their normal locations. Old `release-*` directories are retained. Remove obsolete ones only after checking which directory `current` points to and quitting older processes.

This bundle is an experimental local distribution format. It is unsigned. A source build can run `python3 scripts/check_linux_bundle.py` after packaging to check an isolated clean install, upgrade and duplicate detection without changing personal launchers or data.

## Desktop features

| Area | Linux implementation |
| --- | --- |
| Dictation | Mono 16 kHz microphone capture through FFmpeg's PulseAudio input, bounded chunk queue, shared dictionary and optional LLM processing |
| Preview | Buffered Parakeet preview; optional installed Nemotron streaming preview. Preview loss does not discard committed capture |
| Meetings | Separate transcription window, pause/resume and discard, selected microphone plus output monitor, optional **Me** / **Speaker 1** source labels |
| History | Split list/detail window, All/Notes/Meetings/Videos filters, full-text search, pagination, in-transcript find, editable processed text, recognized timeline, undo and retries |
| Export | Text, Markdown, SRT, and WebVTT; subtitle timing comes from recognized segments |
| Settings | Dashboard, General, Models, LLM, Dictionary and Statistics tabs; validated dictionary/mode editors; grouped model and provider settings; devices, clipboard/overlay behavior and retention |
| Transcript imports | File preview, Teams account/transcript selection, Slack workspace/source selection; save only after explicit Import |
| Tools | Backups & profiles, Recovery with empty/selection states, and Diagnostics with optional technical details |
| Credentials | Provider-specific API keys and shared desktop/CLI ChatGPT accounts in Secret Service / GNOME Keyring; no plaintext fallback. Verified migration of legacy keys and account files |
| Media | Local audio/video, multiple audio tracks, direct/YouTube links through yt-dlp, durable chunk checkpoints, pause/resume, source fingerprint checks |
| Playback | Qt multimedia plays the original source, with seeking, volume, speed, and sentence-to-time navigation |
| Recovery | Periodic audio checkpoints when enabled, retained interrupted drafts, recovery of committed text or saved audio |
| Backup | Shared Rust database export/import and retention cleanup |
| Desktop controls | Single-instance app, tray controls where supported, local Ctrl+Space, external `--toggle` and `--meeting` commands |

Imports run one at a time and yield to live capture between chunks. A changed source or changed processing configuration cannot silently resume an old import. Files imported from disk stay external; **Remove downloaded media** only removes files under Parakatt's own media directory. Removing a transcript does not delete external files. Database backups do not include source videos or downloaded speech models.

YouTube browser sign-in is selected for one attempt in **Parakatt → Imports…**. Sign into the browser first. Cookie access is handled by yt-dlp; the app does not save cookies or the browser selection in history or settings. Live streams, playlists, DRM, and non-media web pages are not a supported import contract.

## AI text cleanup and ChatGPT

General and LLM settings share one cleanup choice: **Off**, **Punctuation**, or **Grammar + punctuation**, plus Email, Code and saved custom modes. Off keeps local recognition and dictionary corrections without an AI request. AI processing automatically includes up to 120 preceding words from the same recording and speaker; remote providers receive this context. Failed processing preserves the recognized text and timeline.

In **Settings → LLM**, choose **ChatGPT plan**, then **Continue with ChatGPT**. Complete sign-in in your browser, select an available model and save. Account controls support adding accounts, signing in again and signing out. Switching accounts clears the model selection. Saved model names must be verified against the account's catalog before saving. **Test connection** applies the selected account/model and sends a short synthetic request; it can consume plan usage, but sends no recording. **Manage usage** opens ChatGPT's usage settings. A usage pause requires an explicit retry; Parakatt never falls back to API billing or another provider.

The desktop and CLI share ChatGPT accounts through Secret Service / GNOME Keyring. This requires a running, unlocked desktop keyring, including for CLI account commands. Older Linux account files are removed only after their contents are written to and verified in the keyring. Unavailable storage, corrupt files or conflicting file/keyring accounts produce an error without overwriting the existing data or falling back to a file. Account actions persist immediately; cancelling Settings does not undo a completed sign-in or sign-out.

Automated tests use mocked account responses. Live sign-in, refresh, revocation and usage-limit behavior still need verification with an authorized account on GNOME; no live account was used for the review captures.

## Interface and review screenshots

The Linux interface follows the supplied macOS references: compact history toolbar, blue selected list rows, processed text and timed timeline views, grouped settings, separate meeting controls, and a compact recording overlay. Linux keeps its own window decorations. Recording controls are in the **Parakatt** menu and tray where available; imports and recovery tools remain reachable in their own windows.

The **Meetings** filter includes imported Teams and Slack transcripts. **Videos** includes audio/video imports. The pencil enables editing; **Save changes** commits it, while background refreshes preserve an open edit. The transcript overflow menu exposes original recognized text, speaker corrections, meeting actions, undo, and retry. Ctrl+F focuses transcript find when an item is selected and history search otherwise. The selection control enables multiple selection and batch deletion.

The overlay uses measured microphone levels and follows **General → Show recording overlay**. On Wayland, dictation started by shortcut while another app is focused keeps the recording controls in Parakatt so the active app retains focus. Closing the meeting window leaves capture running; Stop finishes and saves, while Discard confirms deletion of the active recording and its recovery data. Pause drains incoming audio without retaining it for recognition or recovery; the elapsed timer excludes paused time. Recognition may still finish processing audio captured before the pause.

[Review screenshots and reproduction instructions](linux-ux.md) cover the empty/selected history states, timeline, settings and recording controls. All preview transcripts are synthetic.

## GNOME and Wayland

Use **Tools & Recovery → Diagnostics → Check shortcut portal** or `parakatt-desktop --diagnostics` to see whether a running desktop portal advertises the GlobalShortcuts interface. The probe reads only the version, with a 750 ms D-Bus call timeout. It does not activate the service, request permissions or register a shortcut. An advertised version alone cannot establish that the desktop will accept a binding. A stopped service may be available later in the session.

In **GNOME Settings → Keyboard → View and Customize Shortcuts → Custom Shortcuts**, bind the absolute command printed by the installer, followed by `--toggle`. The `--meeting` command toggles meeting recording. The first invocation starts the app if needed. The shortcut is a toggle; hold-to-talk is not implemented.

On GNOME Wayland, start Parakatt before using the shortcut from another app. The first invocation starts the window when Parakatt is closed. When a recording finishes in the background, open **History**, select the recording and choose **Copy**, then paste with Ctrl+V in the destination. GNOME does not allow Parakatt to set the clipboard while another app has focus. Automatic paste on X11 requires `xdotool` and **Copy completed dictation**. Parakatt checks that it owns the clipboard and that its contents match the finished transcription before requesting a paste. There is no automatic per-application context/default-mode detection on Wayland.

GNOME does not show StatusNotifier tray icons by default. Install a compatible AppIndicator extension if tray controls are wanted; otherwise the app remains a normal window and closing it stops active work and quits. Meeting output capture uses an output monitor, not macOS-style per-application audio isolation. It requires PipeWire's PulseAudio compatibility service or PulseAudio itself. Headphones help avoid microphone feedback.

Linux inference currently uses CPU. WebGPU acceleration, macOS permission prompts, hold-to-talk, and automatic focused-app context are not ported. The desktop is not packaged as a signed AppImage, Flatpak, or native distribution package yet.

## Validation

```sh
make linux-test
QT_QPA_PLATFORM=offscreen PARAKATT_TEST_QT=1 make linux-test
PARAKATT_TEST_MODELS=/path/to/models PARAKATT_TEST_AUDIO=/path/to/short-speech.wav \
  make linux-test
target/linux-venv/bin/parakatt-desktop --diagnostics
```

The tests cover checkpoint overlap and pause/resume, changed-source rejection, bounded capture behavior, paths, subtitles, native settings persistence, actual recognition/history edits when a model is supplied, and recording lifecycle/recovery using an injected audio source. The Qt tests exercise category filters and pagination (including Teams/Slack classification), find/timeline navigation, explicit edit/save, settings persistence, clipboard use, separate panels, pause/discard, and original-video playback. CI builds the native bindings and runs these checks on Ubuntu, including real recognition from pinned speech fixtures.

CI also runs the Qt suite against headless Mutter on Wayland. That exercises window creation, dialogs, and the local shortcut command socket with a real compositor. A logged-in GNOME session on Ubuntu and Fedora is still needed for these checks:

| Check | Expected behavior |
| --- | --- |
| GNOME custom shortcut | Launch with `--toggle`, then invoke it twice from another app. Capture starts and stops in the same Parakatt instance. Repeat with `--meeting`. |
| Clipboard and overlay | Open Parakatt, switch to a text editor, and start and stop dictation with the shortcut. The editor keeps focus. Copy the saved transcript from History and paste it into the editor. Start another dictation inside Parakatt to check the overlay and Stop button. |
| Meeting inputs | Select a microphone and output monitor. Speak and play test speech over headphones. Verify both sources appear in the timeline, pause excludes new audio, and Stop saves the transcript. |
| Media | Import and play a local video with sound. Seek from the timeline, then check browser-assisted import separately with an authorized session. |
| Desktop keyring and sign-in | Connect and test a permitted ChatGPT account. Restart, verify account and model availability, then sign out. Verify that a locked keyring gives a recoverable error. |

Playback defaults to Qt’s PulseAudio backend, matching the compatibility service used for capture on PipeWire desktops. This also avoids Qt 6.12’s native PipeWire backend crashing when the client library is present without its configuration. Set `QT_AUDIO_BACKEND` explicitly to override that choice. The desktop installation runs `pip check` to verify that the hashed runtime lock matches package requirements.
