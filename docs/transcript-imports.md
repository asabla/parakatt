# Transcript imports, meeting follow-up, and quality gates

This implementation adds shared Rust ingestion and persistence for Teams meeting transcripts and Slack Huddle transcripts. Chat/channel history is outside scope. Existing transcripts are imported without loading a speech model or sending text to an LLM. Speaker labels come from the source or explicit user corrections; the app does not identify voices or infer names from an attendee list.

## What is available

- **macOS:** `Import Transcript…` in the menu bar or **History → Import → Transcript** opens a review sheet for Teams `.vtt` or Slack Huddle `.json` files. Review every passage, including untimed turns, and edit the title. **Import** saves the reviewed content even if the file has since changed. **Cancel** leaves history untouched. Duplicates open the existing record and preserve edits.
- **Linux:** `Import transcript…` in Imports opens File, Teams and Slack sources with an explicit preview and Import step. History's More menu exposes speaker corrections and confirmed meeting actions. Markdown export includes source-attributed utterances, confirmed actions, supporting quotes, and saved edited notes.
- **Connector CLI:** `parakatt-import` supports file import, read-only Teams/Slack retrieval, reversible speaker corrections, explicit action items, and Markdown export. The connector commands are part of the Linux preview. macOS offers its own connected import sheet.
- **Shared engine:** bounded parsing, transactional insertion, original-content retention, duplicate detection, speaker aliases, and source-linked action storage. Backups retain this metadata.

The Linux interface follows the supplied macOS references. See [Linux interface review](linux-ux.md) for synthetic captures and reproduction commands.

## Installation and local use

```sh
make linux-desktop
target/linux-venv/bin/parakatt-import --data-dir ./office-data \
  file --provider teams --title "Weekly review" meeting.vtt
target/linux-venv/bin/parakatt-import --data-dir ./office-data \
  file --provider slack huddle.json
```

Omit `--data-dir` to use the same default data/config directory as the desktop. Import commands return JSON containing the history record ID, whether a new record was created, and the utterance count. Reimporting the same source/content preserves the existing record and edits. Changed source content creates a separate revision record. Original timestamps/labels/content remain retrievable from the engine.

The source file limit is 8 MiB, with at most 20,000 nonempty utterances. Timestamp pairs must be finite and increasing within each utterance; overlaps between speakers are allowed. Untimed Slack lines remain untimed and are not fabricated as subtitle cues. Notes summaries are rejected as transcripts. Existing audio/video import remains a separate path.

Teams WebVTT supports optional cue IDs, voice tags, cue settings, multiline text, and NOTE/STYLE/REGION blocks. Multiple voice tags in a single cue are explicitly rejected rather than assigned to the wrong person. Speaker tags are source labels, not independently verified human identities.

Slack ingestion currently accepts a file-object response, an object containing `huddle_transcription`, or the transcription object itself. Each `lines` entry must have string `text` or `contents`, optional string `user_id`/`speaker`, and either both numeric `start_time_ms`/`end_time_ms` or neither. Example **synthetic fixture**, not a captured production payload:

```json
{"huddle_transcription":{"lines":[{"user_id":"U123","contents":"Review the contract.","start_time_ms":0,"end_time_ms":2000}]}}
```

Unknown rich-block/line variants fail explicitly. The adapter has not been verified against an authorized transcript from your Slack workspace; that sample is still needed to establish exact format compatibility. It does not scrape Slack's UI or silently substitute AI notes.

## Connected imports on macOS

Open **History → Import → Transcript** and select a provider. Connecting is optional. File import needs no account. Parakatt stores one explicitly connected account per service in macOS Keychain. **Disconnect** deletes its local credential. Revocation at the service remains under your administrator’s control.

- **Teams** requires a single work directory ID and a public client ID, both UUIDs. The Entra app must allow device authorization. The app requests delegated [OnlineMeetingTranscript.Read.All](https://learn.microsoft.com/graph/api/calltranscript-get?view=graph-rest-1.0) for accessible meeting transcripts and [User.Read](https://learn.microsoft.com/graph/api/user-get?view=graph-rest-1.0) to check the signed-in user ID and show the display name. Review the tenant and app before approving the device code. Parakatt caches the access token in Keychain. When it expires, disconnect and sign in again.
- **Look up Teams meeting links** is off by default. Enable it before sign-in to request delegated [OnlineMeetings.Read](https://learn.microsoft.com/graph/api/onlinemeeting-get?view=graph-rest-1.0), which permits reading meeting details for the signed-in user. Accounts saved by earlier versions stay in ID-only mode until you reconnect with this option. Parakatt does not request calendar or write access.
- Enter the Graph meeting ID or paste a work meeting join link when lookup is enabled. Choose **Find transcripts**, select the transcript, then **Preview transcript**. Graph may return several pages. Parakatt lists the available transcripts together or shows an error when it cannot complete the list. Review the title and passages before choosing **Import**.
- **Slack** uses an administrator-approved app token with `files:read`. Check the workspace and account, then paste a file or canvas link, enter an ID or find a Huddle as described below. The app follows at most one transcript file reference. Speaker IDs remain available for manual correction. No name lookup or chat-history permission is required.

Before retrieval, Parakatt verifies the account against Microsoft Graph or Slack. Provider requests reject redirects, bound responses to 8 MiB and avoid exposing server error bodies. Review the returned passages before choosing **Import**. The local database retains the original source response, including metadata the provider supplies. Tests use synthetic responses. Live authorization, account revocation and payload compatibility still require an approved tenant and Slack workspace.

## Linux Teams sign-in and permissions

A Microsoft Entra app registration is required; no registration or administrator grant has been created automatically. Ask the administrator to register a public-client desktop application, enable the device authorization/public-client flow, and approve the delegated Microsoft Graph permission **OnlineMeetingTranscript.Read.All**. The transcript scope is required. In the desktop connection settings, optional meeting-link lookup additionally requests **OnlineMeetings.Read** to resolve a Teams join URL. Direct Graph meeting IDs do not require that optional scope. MSAL manages the standard sign-in/cache scopes. Tenant policy can prohibit device authorization, transcript access, or speaker attribution independently.

This is a delegated work-account flow, not application-wide background access with a client secret. It does not request mail, chat history, calendar writes, meeting creation, or message sending. Microsoft determines which meetings the signed-in account may access. Tenant approval requirements and the scope's breadth should be reviewed before installation.

```sh
target/linux-venv/bin/parakatt-import teams \
  --client-id YOUR_PUBLIC_CLIENT_ID --tenant YOUR_TENANT_ID \
  --meeting-id YOUR_GRAPH_MEETING_ID --transcript-id YOUR_TRANSCRIPT_ID \
  --title "Weekly review"
```

Follow the sign-in instructions shown in the terminal. The token cache is stored in Secret Service / GNOME Keyring, with no plaintext fallback. No client secret is accepted. Use the account that is authorized for the source; a cache containing multiple accounts is rejected rather than selecting one silently. The account/tenant-specific keyring entry can be removed to switch accounts.

In the desktop app, add or edit a Teams connection. Select **Allow meeting-link lookup** before signing in if you plan to use links. If the account needs the extra permission, sign in again. Choose the authorized account. The meeting owner defaults to `me`. Use the organizer’s Graph user ID only when your account has access. Sign out removes the selected account from the connection’s cache.

The CLI still requires explicit Graph meeting and transcript IDs; `--user-id` selects the source organizer/user route. Its cached multi-account case requires an explicit cache/account change rather than silently choosing one.

Access-token injection through `PARAKATT_TEAMS_ACCESS_TOKEN` is available for a controlled integration runner. Never put tokens in command-line arguments, repository files, screenshots, or chat. Tenant transcript and speaker-attribution restrictions return actionable errors; the app does not manufacture missing names or work around the policy.

## Finding Teams transcripts on either desktop

1. Paste the work meeting join URL from the invitation. Parakatt accepts HTTPS links on `teams.microsoft.com` and `teams.cloud.microsoft` with paths beginning `/l/meetup-join/` or `/meet/`. You can always enter the Graph online meeting ID instead. A numeric dial-in code is different from a Graph ID.
2. Select **Find transcripts**. For a link, Parakatt sends the exact URL to Microsoft Graph as a meeting filter. It never opens the link or joins the call. If Graph cannot match exactly one meeting, check the account and original invitation or use the Graph ID.
3. Pick one transcript by its creation time and ID. Only the metadata is listed. Preview downloads the selected transcript. Changing the meeting clears the selection. Nothing enters History until you confirm **Import**.
4. The saved source uses the resolved meeting and transcript IDs. Importing the same content by link and by Graph ID under the same owner reopens the existing record and preserves edits. The pasted join URL is not stored as the source identifier.

Parakatt follows [Graph result pages](https://learn.microsoft.com/graph/paging) within the selected collection. Each lookup or list is limited to 20 pages, 1,000 entries and 8 MiB of combined metadata. If a page fails, a cursor repeats, IDs are ambiguous or a limit is exceeded, the app discards the incomplete list. You can still import an authorized WebVTT export from a local file. A meeting without an accessible transcript cannot be imported by link.

## Slack Huddles on both desktops

Select **Slack** and connect the intended workspace with an approved token that has `files:read`. You have two ways to find a transcript.

- **Direct lookup** — Paste a file ID such as `F123`, a file permalink such as `https://work.slack.com/files/U123/F123/review`, or a canvas link such as `https://app.slack.com/docs/T123/F123`. Parakatt extracts the file ID locally. It checks any workspace ID in the path against the connected workspace and discards URL query parameters and fragments. A Huddle join link, message link or channel link does not identify a transcript file.
- **Find Huddle transcripts** — Optionally enter a channel ID such as `C123` to narrow the search. Find calls [files.list](https://docs.slack.dev/reference/methods/files.list/) for files visible to the app. Slack may include information about unrelated files or inline transcripts in these responses. Parakatt keeps only the choices in memory and shows a title and file ID for each file advertising a Huddle transcript. Nothing is selected automatically.

Choose a result or enter a link or ID directly, then preview the Huddle. Parakatt checks the workspace with `auth.test`, calls [files.info](https://docs.slack.dev/reference/methods/files.info/) for the selected file and follows at most one [linked transcript](https://docs.slack.dev/reference/objects/file-object/). It never opens the pasted URL or requests channel history. Review the title, speaker labels and text before choosing **Import**. The saved source key uses the workspace and original file IDs. Reimporting unchanged content via the same file ID or its link preserves edits.

A search covers at most 20 pages of 100 files and 8 MiB of combined list responses. Inconsistent page counts, repeated files or exceeded limits stop the search without offering a partial list. Try a narrower channel filter, direct lookup or an authorized local JSON export. Slack may omit transcript fields from the listing. AI notes alone cannot be imported as a transcript.

## Linux Slack access

Install a Slack app in the intended workspace with **files:read**, subject to workspace approval and channel/file visibility. Obtain its appropriately scoped token through your administrator's approved installation process. Store it without echoing it:

```sh
target/linux-venv/bin/parakatt-import set-slack-token --workspace YOUR_WORKSPACE_ID
target/linux-venv/bin/parakatt-import slack --workspace YOUR_WORKSPACE_ID \
  --file-id YOUR_HUDDLE_FILE_OR_CANVAS_ID --title "Project Huddle"
```

This retrieves `files.info`, reads an accessible Huddle transcription, or follows its documented transcript-file reference once. It does not follow arbitrary download URLs with a Slack token, collect chat history, or send messages. Slack's available fields and workspace plan/admin settings determine whether a transcript is accessible. A summary-only canvas produces a clear error.

By default stable user IDs remain speaker labels. Optional `--resolve-names` requests name resolution through `users.info` and therefore needs **users:read** in addition to files access. Only user IDs and display names are retained from lookup responses; email/profile payloads are not stored. Manual speaker correction works without that optional scope. `PARAKATT_SLACK_ACCESS_TOKEN` supports controlled runners; ordinary desktop use should use the keyring.

Linux stores the connected token in the desktop keyring. The optional speaker name lookup also requires **users:read**. The CLI continues to accept a file ID through `--file-id`.

Slack installation/token provisioning is manual, not a browser OAuth wizard. Live access and end-to-end speaker mapping still need testing with your authorized workspace.

## Speaker corrections and office follow-up

Use a provider-supplied speaker label/user ID as the original value:

```sh
target/linux-venv/bin/parakatt-import speaker --record-id RECORD_ID \
  --original U123 --name "Alex"
target/linux-venv/bin/parakatt-import action --record-id RECORD_ID \
  --text "Review the contract" --owner "Alex" --due-date 2026-11-20 \
  --source-utterance 0
target/linux-venv/bin/parakatt-import complete-action --record-id RECORD_ID \
  --action-id ACTION_ID
target/linux-venv/bin/parakatt-import export --record-id RECORD_ID --output minutes.md
```

Speaker corrections are scoped to one transcript and leave original attribution intact. An empty display name restores the original. Owner and due date are optional explicit inputs; missing information remains unset. The zero-based source utterance must exist, and the app stores an immutable supporting quote. Completed/open action state and quotes survive database backup/restore. Imported transcripts and completed local recordings with timestamped segments can support actions in the Linux desktop; the CLI uses the same source-aware Markdown export for both kinds of record.

On macOS, open **History → Meetings**, select a record and choose **… → Meeting actions…**. Select a passage to support the new action. Optional fields can stay blank. Use **Review minutes… → Export** and select Full minutes for Markdown with quotes, action status, saved edits and the complete source transcript. Untimed Huddle passages stay in their original positions.

In Linux History, choose **Meeting actions…** to review the supporting passage, enter an action and optionally add an owner and date. **Mark complete** and **Reopen** keep the original quote. If imported source data cannot be read, the editor and Markdown export report an error to avoid dropping untimed turns or shifting source indexes.

Automatic action/decision extraction, recurring-meeting agendas, calendar integration and live named attribution are not included. [Experimental local speaker separation](meeting-speakers.md) is available for separate system audio tracks. No meeting content is automatically posted or emailed.

## Quality and reliability

- Import and recording workers deliver completion even when cleanup/persistence fails; failure-injection tests cover the regressions.
- Invalid Linux settings are preserved in an `invalid-*` backup and safe defaults are loaded. Writes are validated and replaced atomically using private temporary files.
- The worker signal no longer shadows `QObject.event`. Native bindings are imported directly so type tools can inspect their definitions.
- Model enumeration/verification runs off the Linux GUI thread. Settings consume the resulting model catalog.
- Ruff now checks import ordering, comprehensions, simplifications, async patterns, stale suppressions, and selected unsafe operations in addition to existing correctness checks.
- Strict Pyright covers the connector and credential modules, backend workers, native adapter, preferences, dictation delivery, meeting actions, minutes rendering, appearance, ChatGPT account controls, the import CLI and the transcript import dialog. Pyright checks that each worker response matches the data its GUI handler expects. Generated bindings retain their type information, and narrow protocols isolate the MSAL and keyring APIs.
- Recording and media import lifecycles use explicit enums. Event overloads check payload types, and callbacks run outside lifecycle locks.
- Transcript preview calls the same shared Rust parser used by commit without loading a model or writing history. Import saves the reviewed content snapshot, preserving existing edits and speaker corrections on duplicate imports. Canceling source retrieval invalidates stale results.
- Connection metadata is validated and atomically replaced with private permissions; tokens remain exclusively in the OS keyring. Provider discovery has bounded pagination, cancellation and same-origin checks.
- Runtime dependencies have a complete hashed lockfile, and CI audits that set for published vulnerabilities. The selected MSAL release supports patched cryptography. The wheel build backend is pinned. Quality tools use a separate CI venv so they do not silently change application dependencies.
- Dependency update proposals and optional commit hooks are configured. Runtime dependencies still need their lock regenerated and audit rerun when versions change; updates are not auto-merged.
- The existing input fuzz harness now exercises both transcript parsers and checks accepted timestamp contracts.

```sh
python3 -m venv target/quality-venv
target/quality-venv/bin/python -m pip install -r requirements-quality.txt
target/quality-venv/bin/ruff check linux
target/quality-venv/bin/ruff format --check linux
target/quality-venv/bin/pyright --project linux/pyrightconfig.json
target/quality-venv/bin/pip-audit --strict --require-hashes --disable-pip -r linux/requirements.lock
target/quality-venv/bin/pre-commit install
make linux-test
```

Regenerate runtime pins with `uv pip compile --python-version 3.12 --generate-hashes linux/pyproject.toml -o linux/requirements.lock`, then install with `--require-hashes`, audit, and test. Existing Rust/macOS quality gates remain enabled; this change does not claim that every proposed formatter/lint or every module has been migrated to a stricter baseline.

Provider request tests use injected responses. Authentication tests mock the MSAL/keyring boundary; no real account was signed in. Real tenant/workspace retrieval and administrator consent still need validation with authorized accounts before release. No organization app registration, permission grant or live workspace connection has been created here.

## Cross-meeting actions and recurring agendas

Open **History → Actions** on macOS or **History → … → All meeting actions** on Linux. Filter by status, part of an owner name or an exact series name, then apply filters. Dated actions appear first. Select an action to update or clear its owner and due date, mark it complete, reopen it or show its supporting passage in context. Dates use YYYY-MM-DD. A changed source leaves the saved quote intact.

Choose **Daily** from the **Open** menu to see overdue actions, actions due today and actions due in the next seven calendar days, earliest deadline first. Choose **Overdue**, **Due today** or **Next 7 days** to focus on one group. For example, on March 1 the upcoming group covers March 2 through March 8. **Open** still includes later deadlines and undated actions.

The three totals reflect all open actions matching the owner and series filters in those groups, including results beyond the current page. The displayed date is the computer’s local date at the last refresh. Choose **Apply filters** to refresh after midnight or a time zone change. Saving an assignment or marking an item complete updates the original action and refreshes the list. Reopen it from **Completed**. No calendar connection or reminder service is needed.

To prepare for a recurring meeting, open **Meeting actions** on each related transcript, enter the same case-sensitive series name and choose **Save series**. **Next agenda** shows outstanding items across the series, including the current meeting. It reads each original action once. Completion, reopening and reassignment take effect when the agenda is refreshed. Clear the name and save to unlink a meeting. Deleting a source meeting also removes its actions. No title matching, calendar access or invitations are involved.

## Reviewing minutes

On macOS or Linux, open **Meeting actions → Review minutes**. Select a supporting passage and choose Decision, Note or Action. Write the entry yourself, choose the local quote option, or explicitly select the configured provider and model and request a suggestion. Choosing the provider alone sends nothing. Requesting a model suggestion shares the selected passage with that provider, which may be remote. The request excludes the rest of the meeting, preceding context and the active application. If provider, endpoint or model has changed, reopen the sheet to review the new choice.

Compare the editable draft with the quote. Model text can be inaccurate. **Confirm and save** checks the original passage again. An action starts without an owner or due date. Assign those manually in Actions. Unconfirmed suggestions stay out of storage and exports. Changing the passage or entry type clears the draft. No messages are sent to participants.

Choose a template and review the Markdown before saving a file.

- **Full minutes** include edited notes, confirmed decisions, notes and actions with their quotes, and the source transcript.
- **Brief minutes** include the confirmed items and quotes. The complete transcript and edited transcript text are omitted.
- **Next agenda** contains open actions and supporting quotes across the linked series. An unlinked meeting contributes only its own open actions.

The existing Linux Markdown export uses full minutes. The CLI accepts `parakatt-import export --record-id ID --template full --output minutes.md` with `full`, `brief` or `agenda`. The export command writes a local file from confirmed data without invoking a provider.
