# VoiceNotesPipeline (macOS)

A fully-local, unattended pipeline for Apple Voice Memos that:

- Copies new `.m4a` recordings from the protected Voice Memos container
- Transcribes with `whisper-cpp` (`whisper-cli`)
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

## Dependencies

- **macOS** (bundle declares minimum 12.0)
- **Zig** (`zig`) to build the app launcher
- **Homebrew tools**
  - `ffmpeg` (`/opt/homebrew/bin/ffmpeg`)
  - `whisper-cli` from `whisper-cpp` (`/opt/homebrew/bin/whisper-cli`)
- **Whisper model** at: `~/.local/share/whisper/ggml-small.en.bin`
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

For each date, outputs are written under:

`~/Library/Mobile Documents/com~apple~CloudDocs/VoiceNotes/YYYY-MM-DD/`

- `recordings/<UUID>/transcript.txt`
- `recordings/<UUID>/audio.opus`
- `summary.md`

Additionally:

- `~/Library/Mobile Documents/com~apple~CloudDocs/VoiceNotes/index.md` contains lines like:
  - `2026-01-25: work planning, system design, automation ideas`

## Prompts

- `prompts/summary_system.txt` controls daily summary generation
- `prompts/themes_system.txt` controls theme extraction (expected to return a single comma-separated line)

## Troubleshooting

- **No permission to read Voice Memos**: Full Disk Access must be granted to the installed app bundle at `~/Library/Application Support/VoiceNotesPipeline.app` (not the copy in your repo).
- **iCloud write fails**: confirm iCloud Drive is enabled and the app has access; check `~/Library/Application Support/VoiceNotesPipeline/logs/errors.log`.
- **Missing tools / model**: `install.sh` prints dependency checks; `pipeline.rb` expects:
  - `ffmpeg` at `/opt/homebrew/bin/ffmpeg`
  - `whisper-cli` at `/opt/homebrew/bin/whisper-cli`
  - Whisper model at `~/.local/share/whisper/ggml-small.en.bin`
- **Pipeline says it’s already running**: delete the stale lockfile after confirming nothing is running:  
  `~/Library/Application Support/VoiceNotesPipeline/state/lockfile`
- **LLM failures**: ensure LM Studio server is reachable at `http://localhost:1234` and the configured model name in `pipeline.rb` matches what LM Studio exposes.

