# VoiceNotesPipeline (macOS)

A fully-local, unattended pipeline for Apple Voice Memos that:

- Copies new `.m4a` recordings from the protected Voice Memos container
- Transcribes via **MacWhisper** (watched-folder workflow)
- Archives audio as Opus (`audio.opus`)
- Generates a daily Markdown summary + a one-line “themes” tag list via a local LLM (LM Studio)
- Maintains a simple `index.md`
- Writes outputs directly to iCloud Drive for multi-device access

## How it works (high level)

- **Signed app bundle** (`VoiceNotesPipeline.app`) is the macOS TCC “security principal” (Full Disk Access + iCloud Drive).
- The bundle runs a tiny **Zig Mach-O launcher** (so the responsible process is the app bundle, not a shell).
- The launcher invokes Ruby (`~/.rubies/ruby-current/bin/ruby`) to run `pipeline.rb`, which:
  - copies new Voice Memos into a local **inbox**
  - processes recordings and writes outputs **directly to iCloud Drive**
  - deletes successfully processed inbox items

If you want the full design notes, see `plan.md`.

## Paths (important)

- **Voice Memos input (protected)**: `~/Library/Group Containers/group.com.apple.VoiceMemos.shared/Recordings/`
- **Local workspace**: `~/Library/Application Support/VoiceNotesPipeline/`
  - `inbox/` (staging; `.m4a` copies land here)
  - `logs/` (`pipeline.log`, `errors.log`)
  - `state/lockfile` (prevents overlapping runs)
  - `tmp/` (temp audio conversion)
- **iCloud output root (protected)**: `~/Library/Mobile Documents/com~apple~CloudDocs/VoiceNotes/`
  - `journals/` - personal journal entries (daily summaries, themes, index)
  - `discussions/` - multi-speaker conversations (per-recording summaries)

## Dependencies

- **macOS** (bundle declares minimum 12.0)
- **Zig** (`zig`) to build the app launcher
- **Homebrew tools**
  - `ffmpeg` (`/opt/homebrew/bin/ffmpeg`) — used for audio archival to Opus
- **MacWhisper Pro** — provides watched-folder auto-transcription
  - Configure a **Watch Folder** path (the pipeline copies audio here)
  - Enable **Auto-Transcribe** in MacWhisper settings
  - Add **two** Transcript export formats (both `.txt`, Style: Transcript):
    1. **Grouping = None** — used for journals (exported as `{name}.txt`)
    2. **Grouping = People** — used for discussions (exported as `{name} (1).txt`)
- **Ruby** at: `~/.rubies/ruby-current/bin/ruby`
- **LM Studio** running an OpenAI-compatible server at:
  - `http://localhost:1234/v1/chat/completions`
  - model name is configured in `pipeline.rb` (`LLM_MODEL`)

## Install

1) Run the installer:

```bash
./install.sh
```

This will:

- compile the Zig launcher and embed it into `VoiceNotesPipeline.app` before signing
- ad-hoc sign `VoiceNotesPipeline.app` (stable signature for TCC)
- copy the app to `~/Library/Application Support/VoiceNotesPipeline.app`
- install the LaunchAgent plist to `~/Library/LaunchAgents/`
- create workspace directories under `~/Library/Application Support/VoiceNotesPipeline/`
- symlink your checkout to `~/Library/Application Support/VoiceNotesPipeline/pipeline` so the app can find `pipeline.rb`

2) Grant permissions (required):

- **Full Disk Access**: System Settings → Privacy & Security → Full Disk Access → add  
  `~/Library/Application Support/VoiceNotesPipeline.app`
- **iCloud Drive access**: typically prompted/recorded on first run; ensure iCloud Drive is enabled

3) Ensure your local LLM is running:

- Start LM Studio server so `pipeline.rb` can reach `http://localhost:1234/v1/chat/completions`

## Run

### Manual run (recommended for first test)

Run the app (does copy → pipeline, writing outputs directly to iCloud):

```bash
"$HOME/Library/Application Support/VoiceNotesPipeline.app/Contents/MacOS/VoiceNotesPipeline"
```

### Run only the Ruby pipeline (logic only)

Note: running `pipeline.rb` directly from Terminal changes the macOS “responsible process” (TCC/FDA), so for protected-path access prefer running via the app bundle.

```bash
./pipeline.rb
```

### Scheduled run (launchd)

Load the LaunchAgent:

```bash
launchctl load "$HOME/Library/LaunchAgents/com.voicenotes.llm.pipeline.plist"
```

The plist is configured to run **every 2 hours between 08:00 and 00:00 inclusive** (08:00, 10:00, …, 22:00, 00:00). Missed runs (e.g. asleep) are skipped.

## Output format

The pipeline distinguishes between **journals** (personal single-speaker entries) and **discussions** (multi-speaker conversations).

### Journals

Personal journal entries are written under:

`~/Library/Mobile Documents/com~apple~CloudDocs/VoiceNotes/journals/YYYY-MM-DD/`

- `recordings/<time>-<UUID>/transcript.txt`
- `recordings/<time>-<UUID>/audio.opus`
- `summary.md` (daily rollup of all journals for that date)

Additionally:

- `~/Library/Mobile Documents/com~apple~CloudDocs/VoiceNotes/journals/index.md` contains lines like:
  - `**2026-01-25**: work planning, system design, automation ideas`

### Discussions

Multi-speaker discussions are written under:

`~/Library/Mobile Documents/com~apple~CloudDocs/VoiceNotes/discussions/YYYY-MM-DD/<time>-<UUID>/`

- `transcript.txt` (speaker grouping embedded by MacWhisper when applicable)
- `audio.opus`
- `summary.md` (per-discussion summary)

Discussions do **not** get daily rollups or index entries.

## Folder routing (journals vs discussions)

Recordings are only processed if they are explicitly in one of the configured Voice Memos folders:

- **Journals**: recordings in `JOURNAL_FOLDER_UUIDS`
- **Discussions**: recordings in `DISCUSSION_FOLDER_UUIDS`

Anything not in either list is ignored.

### Finding folder UUIDs

Find folder UUIDs from the CloudRecordings database:

1. **Create a folder in Voice Memos** (iOS/macOS) for discussions
2. **Find the folder's UUID** in the CloudRecordings database:
   ```bash
   sqlite3 -readonly ~/Library/Group\ Containers/group.com.apple.VoiceMemos.shared/CloudRecordings.db \
     "SELECT ZUUID AS folder_uuid, ZCUSTOMLABEL FROM ZFOLDER;"
   ```
   Note: Folder names in the database may be encrypted; use the UUID (`folder_uuid` / `ZUUID`) as the stable key.

### Configuring journals/discussions

Set the environment variables (LaunchAgent `EnvironmentVariables` or your shell):

```bash
export JOURNAL_FOLDER_UUIDS="JOURNAL_UUID1,JOURNAL_UUID2"
export DISCUSSION_FOLDER_UUIDS="DISCUSSION_UUID1,DISCUSSION_UUID2"
```

3. **Configure discussions** by setting the `DISCUSSION_FOLDER_UUIDS` environment variable:
   ```bash
   export DISCUSSION_FOLDER_UUIDS="ABC12345-1234-5678-90AB-CDEF01234567"
   ```
   For multiple folders, use comma-separated UUIDs:
   ```bash
   export DISCUSSION_FOLDER_UUIDS="UUID1,UUID2,UUID3"
   ```

4. **Move recordings** to your discussion folder in Voice Memos, and the pipeline will automatically:
   - Transcribe via MacWhisper (speaker grouping is embedded in the transcript)
   - Generate per-recording summaries
   - Skip daily rollups and index updates

## Configuration

Environment variables:

| Variable | Description | Default |
|----------|-------------|---------|
| `JOURNAL_FOLDER_UUIDS` | Comma-separated Voice Memos folder UUIDs to treat as journals | (empty = process nothing) |
| `DISCUSSION_FOLDER_UUIDS` | Comma-separated Voice Memos folder UUIDs to treat as discussions | (empty = no discussions) |
| `CLOUD_RECORDINGS_DB` | Path to Voice Memos database for folder lookup | `~/Library/Group Containers/group.com.apple.VoiceMemos.shared/CloudRecordings.db` |
| `MACWHISPER_WATCH_DIR` | Path to the MacWhisper watched folder | `~/Documents/MacWhisper/watch` |
| `MACWHISPER_TRANSCRIBE_TIMEOUT_S` | Max seconds to wait for MacWhisper to produce a transcript | `1800` (30 min) |
| `MACWHISPER_POLL_INTERVAL_S` | Seconds between polls when waiting for the transcript file | `2` |
| `MACWHISPER_STABLE_CHECKS` | Consecutive stable-size checks before considering the file complete | `3` |
| `MACWHISPER_TRANSCRIPT_GLOB` | Optional glob override for finding the transcript (use `BASENAME` as placeholder) | (auto: `<basename>*.txt`) |

## Prompts

- `prompts/summary_system.txt` controls daily journal summary generation
- `prompts/themes_system.txt` controls theme extraction (expected to return a single comma-separated line)
- `prompts/discussion_summary_system.txt` controls per-discussion summary generation

### Optional private global context

If you want the LLM to have stable background context about the journaler (name, family, job, location, etc.), create:

- `~/Library/Application Support/VoiceNotesPipeline/global_context.txt`

This file is **optional**. If present and non-empty, it is **prepended to the system prompt** for:

- journal summaries
- discussion summaries
- theme extraction

This file lives outside the repo, so it should not be committed to VCS.

## Troubleshooting

- **No permission to read Voice Memos**: Full Disk Access must be granted to the installed app bundle at `~/Library/Application Support/VoiceNotesPipeline.app` (not the copy in your repo).
- **iCloud write fails**: confirm iCloud Drive is enabled and the app has access; check `~/Library/Application Support/VoiceNotesPipeline/logs/errors.log`.
- **Missing tools**: `install.sh` prints dependency checks; `pipeline.rb` expects:
  - `ffmpeg` at `/opt/homebrew/bin/ffmpeg`
- **MacWhisper is not running**: the pipeline will log an error and skip transcription if MacWhisper is not running. Start it before running the pipeline.
- **MacWhisper transcript timeout**: if MacWhisper takes longer than expected (e.g., very long recordings), increase `MACWHISPER_TRANSCRIBE_TIMEOUT_S`.
- **Watch folder misconfigured**: verify `MACWHISPER_WATCH_DIR` matches the path configured in MacWhisper's settings, and that MacWhisper has Auto-Transcribe enabled with `.txt` Transcript export.
- **Pipeline says it’s already running**: delete the stale lockfile after confirming nothing is running:  
  `~/Library/Application Support/VoiceNotesPipeline/state/lockfile`
- **LLM failures**: ensure LM Studio server is reachable at `http://localhost:1234` and the configured model name in `pipeline.rb` matches what LM Studio exposes.

