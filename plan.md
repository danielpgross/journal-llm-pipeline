## Automated Voice Memo Archival, Daily Summarization & Theme Indexing (macOS)

---

## 0. Purpose

Build a **fully local, unattended macOS pipeline** that:

* Ingests Apple Voice Memos from iCloud
* Transcribes each recording
* Archives audio efficiently (Opus)
* Produces **one daily summary**
* Extracts **daily open-ended themes**
* Maintains a **human-readable index**
* Runs nightly and **wakes the MacBook from sleep**
* Uses **Ruby for almost all logic**
* Uses **Zsh only for protected I/O** (Voice Memos input + iCloud Drive output)
* Uses a **signed app bundle** for TCC (FDA + iCloud Drive) + launchd

---

## 1. Operating Constraints (Updated)

* Platform: **macOS (Apple Silicon)**
* Pipeline language: **Ruby (primary)** + **Zsh (minimal wrapper)**
* ASR: **whisper-cpp (`whisper-cli`) + `ggml-large-v3.bin` + Silero VAD**
* LLM: **Qwen3 MoE via LM Studio (OpenAI-compatible API)**
* Audio codec: **Opus**
* Language scope: **English only**
* Retention: **Archive all recordings indefinitely**
* No cloud services
* No metadata files
* No sentiment analysis
* No HealthKit integration
* No automatic deletion from Voice Memos
* Ruby can invoke external tools (ffmpeg, whisper, curl, etc) as needed
* Ruby style constraints:
  * Functional style only (no OOP/classes; overkill for this pipeline)
  * System calls should be written using heredoc format with interpolation for readability
* Zsh must handle any reads/writes to protected locations:
  * Voice Memos recordings directory (input)
  * iCloud Drive archive location (output/mirror)

---

## 2. High-Level Architecture

```text
Signed App Bundle (TCC principal: FDA + iCloud)
        ↓
Zsh wrapper (runs from inside the bundle)
  - rsync/cp from protected Voice Memos → local unprivileged inbox
  - invokes Ruby pipeline for processing
  - rsync mirror local output → iCloud Drive archive
        ↓
Ruby pipeline (all business logic)
  - reads from local inbox/staging
  - transcribes + re-encodes
  - generates daily summary + themes + index
  - writes output to local unprivileged location
```

### Key principle

> **Zsh touches protected paths.
> Ruby owns the logic.**

---

## 3. Filesystem Layout (Authoritative)

### Protected locations (Zsh-only)

```text
Input (Voice Memos): ~/Library/Group Containers/group.com.apple.VoiceMemos.shared/Recordings/
Output (iCloud Drive): ~/Library/Mobile Documents/com~apple~CloudDocs/VoiceNotes/
```

### Local unprivileged workspace (Ruby reads/writes here)

```text
~/Library/Application Support/VoiceNotesPipeline/
├── inbox/                   # Zsh copies new .m4a here (staging)
├── output/                  # Ruby writes the full derived tree here
│   ├── YYYY-MM-DD/
│   │   ├── recordings/
│   │   │   ├── UUID1/
│   │   │   │   ├── audio.opus
│   │   │   │   └── transcript.txt
│   │   │   ├── UUID2/
│   │   │   │   ├── audio.opus
│   │   │   │   └── transcript.txt
│   │   │   └── ...
│   │   └── summary.md
│   ├── index.md
│   ├── state/
│   │   └── lockfile
│   └── logs/
│       ├── pipeline.log
│       └── errors.log
└── tmp/                     # scratch space (wav, intermediate files)
```

### iCloud Drive archive (mirrored by Zsh after Ruby completes)

```text
~/Library/Mobile Documents/com~apple~CloudDocs/VoiceNotes/
└── (mirror of local output/)
```

### Principles

* Filesystem **is the database**
* Presence of `transcript.txt` + `audio.opus` = processed
* Summaries and index entries are **derived artifacts**
* iCloud Drive is treated as a **read-only mirror target** (for integrity + multi-device access)

---

## 4. Entrypoints & Code Location

### Zsh wrapper (inside bundle)

```text
~/Library/Application Support/VoiceNotesPipeline.app/Contents/MacOS/VoiceNotesPipeline
# (execs /bin/zsh inside the bundle context)
```

### Ruby pipeline (logic)

* Runs in an unprivileged context (it never needs direct access to protected locations)
* Can live in the repo during development, and/or be packaged alongside the app bundle
* All tool invocation and processing logic lives here

---

## 5. Signed App Bundle (TCC Wrapper)

### Purpose

* Responsibilities:

  * Act as **TCC security principal** (grant FDA + iCloud Drive access to the bundle)
  * Act as **launchd entry point**
  * Run a minimal Zsh wrapper from the bundle that performs protected I/O

### Source of truth (in-repo)

The app bundle should be **scaffolded and built in this repo**, committed alongside the rest of the project:

```text
VoiceNotesPipeline.app/
```

Do **not** rely on a separate script that generates the bundle; the repo should directly contain the bundle contents so it’s easy to edit, sign, and ship as a single artifact.

### Behavior

```zsh
# Zsh wrapper runs from the app bundle so TCC grants cover it.
# It should:
# 1) rsync/cp new .m4a from Voice Memos → local inbox/
# 2) invoke Ruby pipeline for all processing
# 3) rsync --delete local output/ → iCloud Drive VoiceNotes/
```

### Notes

* App is ad-hoc signed
* Permissions granted **only to the app**
* Because the Zsh wrapper runs from the bundle, granting FDA + iCloud permissions to the bundle
  also covers those filesystem operations

---

## 6. Input Source (Read-Only)

### Voice Memos location (confirmed)

```text
~/Library/Group Containers/group.com.apple.VoiceMemos.shared/Recordings/
```

Example file:

```text
~/Library/Group Containers/group.com.apple.VoiceMemos.shared/Recordings/20260125 120414-4525A250.m4a
```

### Rules

* Never modify or delete Voice Memo files
* Filenames contain:
  * a recording date (`YYYYMMDD` prefix), and
  * a stable UUID-like suffix (e.g. `20260125 120414-4525A250.m4a` → date `2026-01-25`, UUID `4525A250`)
* This date+UUID is the key used throughout the pipeline to decide:
  * where outputs live (`output/YYYY-MM-DD/recordings/UUID/`), and
  * whether a recording is already processed (presence of required outputs)

---

## 7. Execution Model (Zsh wrapper + Ruby pipeline)

### Nightly, single-run pipeline

```text
Zsh (privileged I/O):
  rsync/cp from Voice Memos recordings → local inbox/
  invoke Ruby pipeline
  rsync mirror local output/ → iCloud Drive archive

Ruby (logic, unprivileged):
  Acquire lock (local)
  Scan local inbox/
  For each unprocessed recording:
    Determine recording date + UUID
    Create output/YYYY-MM-DD/recordings/UUID/
    Transcribe audio → transcript.txt
    Re-encode audio → audio.opus
    (Optional) delete inbox copy after successful processing (or let Zsh do it)
  For each YYYY-MM-DD touched:
    Generate daily summary from all transcripts
    Extract daily themes
    Update index.md
  Release lock
```

---

## 8. Locking & Safety

### Lockfile

* Path: `~/Library/Application Support/VoiceNotesPipeline/output/state/lockfile` (local, unprivileged)
* Created at start
* If present → exit immediately
* Removed on clean exit or signal

Purpose:

* Prevent overlapping runs
* Protect against wake + manual invocation races

---

## 9. Transcription (Whisper.cpp)

### Command (Authoritative)

```bash
# 1) Convert Voice Memos m4a → wav (whisper-cli supports wav/flac/mp3/ogg only)
/opt/homebrew/bin/ffmpeg -y -i input.m4a -ar 16000 -ac 1 -c:a pcm_s16le __input.wav

# 2) Transcribe
/opt/homebrew/bin/whisper-cli \
  -m models/ggml-large-v3.bin \
  -f __input.wav \
  -l en \
  --max-context 64 \
  --entropy-thold 2.8 \
  --vad --vad-model models/ggml-silero-v6.2.0.bin \
  --vad-min-silence-duration-ms 500 \
  --vad-speech-pad-ms 150 \
  -nt \
  -otxt \
  -of <recording_dir>/transcript
```

### Output

```text
transcript.txt
```

### Notes

* No silence trimming
* Required preprocessing: m4a → 16kHz mono wav
* Safe to delete `__input.wav` after transcription
* English-only

---

## 10. Audio Archival

### Post-transcription re-encode

```bash
/opt/homebrew/bin/ffmpeg -i input.m4a -c:a libopus -b:a 24k audio.opus
```

### Guarantees

* High speech quality
* Compact storage
* Future ASR-friendly
* Original `.m4a` not retained

---

## 11. Daily Summarization (LLM)

### Prompts (already in this repo)

The system prompt is already checked in under `prompts/`:

```text
prompts/summary_system.txt
```

### Input Construction

Concatenate all transcripts for the day:

```text
--- Recording 1 ---
<transcript>

--- Recording 2 ---
<transcript>
```

### Prompt Contract

* Output Markdown
* Bullet points
* Faithful to content
* No hallucinations
* No timestamps

### Output

```text
summary.md
```

---

## 12. Daily Theme Extraction (LLM)

### Purpose

Provide a **fast semantic overview** of each day.

### Prompts (already in this repo)

The system prompt is already checked in under `prompts/`:

```text
prompts/themes_system.txt
```

### Input

* `summary.md`

### Prompt Rules

* Extract **5–10 concise theme terms**
* Open-ended vocabulary
* Lowercase
* Nouns or short noun phrases
* No explanations
* Output as **one comma-separated line**

### Example

```text
work planning, system design, automation ideas, personal workflow
```

---

## 13. Global Index

### File

```text
VoiceNotes/index.md
```

### Format

```markdown
2026-01-21: work planning, system design, automation ideas
2026-01-22: health reflections, routines, long-term goals
```

### Rules

* One line per day
* Append-only unless regenerating explicitly
* Canonical record of themes

---

## 14. Determining “Already Processed”

For a given recording (identified by date + UUID parsed from the filename):

| Condition                | Action              |
| ------------------------ | ------------------- |
| UUID folder missing      | Process             |
| `transcript.txt` missing | Retry transcription |
| `audio.opus` missing     | Retry encoding      |
| Both present             | Skip                |

### Notes

* The canonical check is:
  * `output/YYYY-MM-DD/recordings/UUID/audio.opus` exists
* Because the **date is in the input filename**, Zsh can cheaply infer where to look and does not need to search across all days.
* Inbox space-saving policy:
  * Ruby should delete `inbox/<original>.m4a` after the above condition becomes true.
  * No separate state file is required.

---

## 15. Logging

### Logs

* `logs/pipeline.log`: normal progress
* `logs/errors.log`: failures

### Failure behavior

* Silent (no notifications)
* Partial output left in place
* Safe to retry next night

---

## 16. Scheduling & Wake (launchd)

### LaunchAgent location

```text
~/Library/LaunchAgents/com.voicenotes.llm.pipeline.plist
```

### ProgramArguments

```xml
<string>/bin/zsh</string>
<string>-lc</string>
<string>exec "$HOME/Library/Application Support/VoiceNotesPipeline.app/Contents/MacOS/VoiceNotesPipeline"</string>
```

### Required features

* Daily schedule (`StartCalendarInterval`)
* `WakeOrPowerOn = true`
* Log paths defined

### Preconditions

* MacBook plugged into power
* Sleeping (not shut down)
* Lid may remain closed

---

## 17. Final Mental Model

> **App bundle = permissions + scheduling**
> **Zsh wrapper = protected I/O (Voice Memos + iCloud)**
> **Ruby pipeline = logic + tool orchestration**
> **Filesystem = state**
> **Index = memory compression**

This system is:

* minimal
* robust
* re-runnable
* future-proof
* TCC-correct
* easy to iterate on