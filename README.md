# VoiceNotesPipeline (macOS)

A fully-local, unattended pipeline for Apple Voice Memos that:

- Copies new `.m4a` recordings from the protected Voice Memos container
- Transcribes with `whisper-cpp` (`whisper-cli`)
- Archives audio as Opus (`audio.opus`)
- Generates a daily Markdown summary + a one-line “themes” tag list via a local LLM (LM Studio)
- Maintains a simple `index.md`
- Mirrors outputs to iCloud Drive for multi-device access

## How it works (high level)

- **Signed app bundle** (`VoiceNotesPipeline.app`) is the macOS TCC “security principal” (Full Disk Access + iCloud Drive).
- The bundle runs a **minimal Zsh wrapper** that is allowed to touch protected paths.
- The wrapper:
  - copies new Voice Memos into a local **inbox**
  - runs the **Ruby pipeline** (`pipeline.rb`)
  - mirrors local output to **iCloud Drive**

If you want the full design notes, see `plan.md`.

## Paths (important)

- **Voice Memos input (protected)**: `~/Library/Group Containers/group.com.apple.VoiceMemos.shared/Recordings/`
- **Local workspace**: `~/Library/Application Support/VoiceNotesPipeline/`
  - `inbox/` (staging; `.m4a` copies land here)
  - `output/` (derived artifacts; this is what gets mirrored)
  - `output/logs/` (`pipeline.log`, `errors.log`)
  - `output/state/lockfile` (prevents overlapping runs)
- **iCloud mirror target (protected)**: `~/Library/Mobile Documents/com~apple~CloudDocs/VoiceNotes/`

## Dependencies

- **macOS** (bundle declares minimum 12.0)
- **Homebrew tools**
  - `ffmpeg` (`/opt/homebrew/bin/ffmpeg`)
  - `whisper-cli` from `whisper-cpp` (`/opt/homebrew/bin/whisper-cli`)
- **Whisper model** at: `~/.local/share/whisper/ggml-small.en.bin`
- **Ruby** on your `PATH` (or set `RUBY_BIN`)
- **LM Studio** running an OpenAI-compatible server at:
  - `http://localhost:1234/v1/chat/completions`
  - model name is configured in `pipeline.rb` (`LLM_MODEL`)

## Install

1) Run the installer:

```bash
./install.sh
```

This will:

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

Run the app wrapper (does copy → pipeline → mirror):

```bash
"$HOME/Library/Application Support/VoiceNotesPipeline.app/Contents/MacOS/VoiceNotesPipeline"
```

### Run only the Ruby pipeline (logic only)

This expects `.m4a` files already in the local inbox:

```bash
./pipeline.rb
```

### Scheduled run (launchd)

Load the LaunchAgent:

```bash
launchctl load "$HOME/Library/LaunchAgents/com.voicenotes.llm.pipeline.plist"
```

The plist is configured to run daily at **03:00** and may wake the Mac (`WakeOrPowerOn`).

## Output format

For each date, outputs are written under:

`~/Library/Application Support/VoiceNotesPipeline/output/YYYY-MM-DD/`

- `recordings/<UUID>/transcript.txt`
- `recordings/<UUID>/audio.opus`
- `summary.md`

Additionally:

- `~/Library/Application Support/VoiceNotesPipeline/output/index.md` contains lines like:
  - `2026-01-25: work planning, system design, automation ideas`

When mirroring to iCloud Drive, the wrapper excludes `state/` and `logs/`.

## Prompts

- `prompts/summary_system.txt` controls daily summary generation
- `prompts/themes_system.txt` controls theme extraction (expected to return a single comma-separated line)

## Troubleshooting

- **No permission to read Voice Memos**: Full Disk Access must be granted to the installed app bundle at `~/Library/Application Support/VoiceNotesPipeline.app` (not the copy in your repo).
- **iCloud mirror fails**: confirm iCloud Drive is enabled and the app has access; check `output/logs/errors.log`.
- **Missing tools / model**: `install.sh` prints dependency checks; `pipeline.rb` expects:
  - `ffmpeg` at `/opt/homebrew/bin/ffmpeg`
  - `whisper-cli` at `/opt/homebrew/bin/whisper-cli`
  - Whisper model at `~/.local/share/whisper/ggml-small.en.bin`
- **Pipeline says it’s already running**: delete the stale lockfile after confirming nothing is running:  
  `~/Library/Application Support/VoiceNotesPipeline/output/state/lockfile`
- **LLM failures**: ensure LM Studio server is reachable at `http://localhost:1234` and the configured model name in `pipeline.rb` matches what LM Studio exposes.

