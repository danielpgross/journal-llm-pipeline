# VoiceNotesPipeline (macOS)

A fully-local, unattended pipeline for Apple Voice Memos that:

- Copies new `.m4a` and `.qta` recordings from the protected Voice Memos container
- Converts mono, stereo, and iPhone Spatial Audio recordings to mono before transcription and archival
- Transcribes locally via the **MacWhisper CLI**: **Cohere Transcribe 2 (8-bit)** for journals and **Parakeet v3** for discussions
- Archives mono audio as Opus (`audio.opus`)
- Generates a daily Markdown summary + a one-line “themes” tag list via a local LLM (llama.cpp)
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
  - Folder lookup database: `CloudRecordings.db` in this directory (fixed path in `pipeline.rb`).
- **Local workspace**: `~/Library/Application Support/VoiceNotesPipeline/`
  - `inbox/` (staging; `.m4a` and `.qta` copies land here)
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
  - `ffmpeg` and `ffprobe` (`brew install ffmpeg`) — used for audio track selection, mono conversion, and Opus archival
- **MacWhisper Pro** with the command-line tool installed at `/usr/local/bin/mw`
  - Install it from **MacWhisper → Settings → Advanced → Command-Line Tool**
  - Verify with: `mw version`
  - Download **Cohere Transcribe 2 (8-bit)** for journals and **Parakeet v3** for discussions in MacWhisper. Verify both are listed by `mw models list` if you process both kinds of recordings.
- **Ruby** at: `~/.rubies/ruby-current/bin/ruby`
- **llama.cpp**, with `llama-server` installed at `/opt/homebrew/bin/llama-server`
  - The pipeline manages the server process and uses its OpenAI-compatible endpoint
  - The configured model is `unsloth/gemma-4-31B-it-GGUF:UD-Q5_K_XL`

## iPhone and iCloud setup

- On the iPhone, go to **Settings → Apps → Voice Memos → Recording Mode → Mono** (where available). Spatial Audio recordings may use the `.qta` format, which the pipeline does not currently support; it scans only `.m4a` files. Changing the recording mode applies to new recordings, not existing ones. See [Apple's Voice Memos recording guide](https://support.apple.com/guide/iphone/iph4d2a39a3b/ios).
- Enable Voice Memos in iCloud settings on the iPhone and Mac, using the same Apple Account. If Voice Memos is missing from the Mac's iCloud settings, open the Voice Memos app first, then check the settings again. Enable iCloud Drive on the Mac for pipeline outputs. See [Apple's synchronization guide](https://support.apple.com/guide/voice-memos/vma6cc4d0571/mac).

## Install

1) Run the installer:

```bash
./install.sh
```

This will:

- compile the Zig launcher and embed it into `VoiceNotesPipeline.app` before signing
- ad-hoc sign `VoiceNotesPipeline.app` (stable signature for TCC)
- copy the app to `~/Library/Application Support/VoiceNotesPipeline.app`
- install the pipeline LaunchAgent plist to `~/Library/LaunchAgents/`
- create workspace directories under `~/Library/Application Support/VoiceNotesPipeline/`
- symlink your checkout to `~/Library/Application Support/VoiceNotesPipeline/pipeline` so the app can find `pipeline.rb`

2) Grant permissions (required):

- **Full Disk Access**: System Settings → Privacy & Security → Full Disk Access → add  
  `~/Library/Application Support/VoiceNotesPipeline.app`
- **iCloud Drive access**: typically prompted/recorded on first run; ensure iCloud Drive is enabled

3) Pre-download the LLM (recommended):

The model is approximately 22 GB. Populate llama.cpp's shared model cache in advance so the first scheduled pipeline run does not have to download it:

```bash
/opt/homebrew/bin/llama-cli \
  -hf unsloth/gemma-4-31B-it-GGUF:UD-Q5_K_XL \
  --no-mmproj \
  --single-turn \
  --prompt " " \
  --predict 0
```

This command downloads and briefly loads the model, then exits without generating tokens. The pipeline manages `llama-server` itself; do not leave a separate server running.

### Optional: use a shared local GGUF model

To reuse the same model weights from multiple macOS accounts, place the GGUF file in a shared location readable by both accounts (for example, `/Users/Shared/VoiceNotesPipeline/models/`). Keep the model files writable only by their owner or administrator. Only share model weights, not journal data, logs, or private context.

Set this variable in each account's shell before running the installed launcher:

```bash
export LLAMA_SERVER_MODEL_PATH="/Users/Shared/VoiceNotesPipeline/models/gemma-4-31b-it.gguf"
"$HOME/Library/Application Support/VoiceNotesPipeline.app/Contents/MacOS/VoiceNotesPipeline"
```

Use the actual filename of your GGUF model. If the model is split into multiple GGUF shards, keep them together and point to the first shard. Configure your journal/discussion folder UUIDs as usual for manual runs. For LaunchAgent runs, set the same variable in its `EnvironmentVariables` dictionary instead.

When set, the pipeline passes `-m` with this local file instead of `-hf`, and no Hugging Face model download is needed. An unreadable or missing file causes LLM startup to fail rather than silently downloading a different model. If unset or empty, the existing `LLAMA_SERVER_HF_MODEL` behavior is unchanged. Run only one pipeline at a time when sharing a memory-constrained Mac; this setting does not coordinate concurrent runs.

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

Load the pipeline LaunchAgent:

```bash
launchctl bootstrap "gui/$(id -u)" \
  "$HOME/Library/LaunchAgents/com.voicenotes.llm.pipeline.plist"
```

The pipeline plist is configured to run **every 2 hours between 08:00 and 00:00 inclusive** (08:00, 10:00, …, 22:00, 00:00). Missed runs (e.g. asleep) are skipped. `llama-server` only runs during a pipeline execution that actually needs LLM inference.

## Standalone period rollups

Generate one Markdown input for manual analysis by an external LLM from all journal transcripts in an inclusive date range:

```bash
ruby scripts/generate_rollup.rb \
  --start-date 2026-01-01 \
  --end-date 2026-03-31
```

Dates are required and must use `YYYY-MM-DD`. The script reads journals only; it does not ingest recordings, scan discussions, run the scheduled pipeline, start `llama-server`, or make an inference request. Optional flags are:

- `--voice-notes-root PATH` — defaults to `~/Library/Mobile Documents/com~apple~CloudDocs/VoiceNotes`
- `--output PATH` — defaults to `journal-rollup-<start>_to_<end>.md` in the current directory

The output contains optional private context from `~/Library/Application Support/VoiceNotesPipeline/global_context.txt`, when nonempty, followed by `prompts/rollup_analysis_system.txt` and the dated transcripts. It sanitizes UTF-8, removes only a conservative set of unambiguous speech fillers, and collapses transcript whitespace without changing the source files. Writes are atomic, so repeating the same command replaces the default output.

**Treat generated rollups as sensitive:** they can contain both private global context and complete journal transcripts. Because this command runs directly under Ruby, the terminal application invoking it must have permission to read the iCloud VoiceNotes directory; it does not inherit `VoiceNotesPipeline.app`'s TCC permissions.

## Audio formats

For iPhone Spatial Audio, the pipeline uses the [stereo AAC compatibility track](https://developer.apple.com/videos/play/wwdc2025/251/?time=237), not the separate Apple Positional Audio Codec (APAC) track. Stereo is mixed left/right at equal gain. MacWhisper receives a temporary mono WAV, and new archives are saved as mono Opus. Original Voice Memos and existing Opus archives are left unchanged. A Spatial Audio file without a stereo AAC track is left in the inbox and logged as an error.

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

- `transcript.txt` (from `mw transcribe` stdout)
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

1. **Create a folder in Voice Memos** (iOS/macOS) for journals or discussions
2. **Find the folder's UUID** in the CloudRecordings database:
   ```bash
   sqlite3 -readonly ~/Library/Group\ Containers/group.com.apple.VoiceMemos.shared/Recordings/CloudRecordings.db \
     "SELECT ZUUID FROM ZFOLDER;"
   ```
   Folder labels may be encrypted or unavailable (`ZFOLDER.ZCUSTOMLABEL` is absent on some systems). Compare the UUID list before and after creating a folder if necessary. Terminal may require temporary Full Disk Access for this read-only query; revoke it afterward if no longer needed.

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
   - Transcribe with Parakeet v3 by default and speaker detection enabled (`--speakers`). Journals default to Cohere Transcribe 2 with speaker detection disabled (`--no-speakers`).
   - Generate per-recording summaries
   - Skip daily rollups and index updates

## Configuration

Environment variables:

| Variable | Description | Default |
|----------|-------------|---------|
| `JOURNAL_FOLDER_UUIDS` | Comma-separated Voice Memos folder UUIDs to treat as journals | (empty = process nothing) |
| `DISCUSSION_FOLDER_UUIDS` | Comma-separated Voice Memos folder UUIDs to treat as discussions | (empty = no discussions) |
| `MACWHISPER_CLI` | Path to the MacWhisper CLI executable | `/usr/local/bin/mw` |
| `MACWHISPER_MODEL` | Shared model override from `mw models list`, used when no per-kind override is set | (unset) |
| `MACWHISPER_JOURNAL_MODEL` | Model override for journals; takes precedence over `MACWHISPER_MODEL` | `cohere-local:cohere-transcribe-2.0-Q8_0` |
| `MACWHISPER_DISCUSSION_MODEL` | Model override for discussions; takes precedence over `MACWHISPER_MODEL` and must support speaker detection | `parakeet-pro:nvidia_parakeet-v3` |
| `LLAMA_SERVER_BIN` | Path to the managed llama.cpp server executable | `/opt/homebrew/bin/llama-server` |
| `LLAMA_SERVER_HF_MODEL` | Hugging Face model and quantization passed to `-hf` when no local model path is configured | `unsloth/gemma-4-31B-it-GGUF:UD-Q5_K_XL` |
| `LLAMA_SERVER_MODEL_PATH` | Optional local GGUF file passed to `-m` (takes precedence over `LLAMA_SERVER_HF_MODEL`) | (empty) |
| `LLAMA_SERVER_PORT` | Local port for the managed server | `9931` |
| `LLAMA_SERVER_START_TIMEOUT` | Seconds to wait for model download/loading and server readiness | `1800` |
| `LLAMA_SERVER_CTX_SIZE` | Context tokens shared by input and generated output | `24576` |
| `LLAMA_SERVER_BATCH_SIZE` | Logical prompt-processing batch size | `256` |
| `LLAMA_SERVER_UBATCH_SIZE` | Physical prompt-processing batch size (keep ≤ logical batch) | `128` |
| `LLAMA_SERVER_CACHE_RAM` | Extra host-memory prompt cache limit, MiB (`0` disables; `-1` unlimited) | `0` |
| `LLAMA_SERVER_REASONING` | Thinking mode: `auto`, `on`, or `off` | `auto` |
| `LLM_MODEL` | Model alias sent to the OpenAI-compatible API | `gemma-4-31b-it` |

Set a model override to an empty string to use MacWhisper's active model instead of passing `--model`. If it applies to discussions, the active model must support speaker detection.

### llama.cpp performance tuning

The defaults target a 32 GB Apple Silicon Mac: full GPU offload for Gemma 4 31B, one request slot, Flash Attention, Q8 K/V cache, and no vision projector. The model/quantization, sampling, context size, batch sizes, and template-default reasoning behavior are unchanged.

- **Avoid extra KV snapshots:** `--cache-ram 0` disables llama.cpp's additional host-memory prompt cache (upstream default limit: 8192 MiB; not an upfront allocation). Active-slot prefix reuse remains enabled via `--cache-prompt`. This favors memory headroom for our mostly single-pass transcripts over retaining old prompts. A nonzero cache may help workloads that repeatedly revisit earlier prompts.
- **Measure before enlarging batches:** try batch/ubatch `512`/`256`, then `2048`/`512` if memory permits. Larger physical batches may improve prompt processing but need more working memory; they are not a guaranteed decoding-speed improvement. The conservative `256`/`128` defaults remain until benchmarked locally.
- **Optional latency/quality tradeoff:** set `LLAMA_SERVER_REASONING=off` to avoid requested thinking tokens; compare summary quality before keeping it. `--reasoning-format none` is not equivalent: it merely leaves reasoning unparsed in the output.
- **Context and measurement:** reduce `LLAMA_SERVER_CTX_SIZE` only if the longest transcript plus output fits. `pipeline.log` records startup settings/load time and each successful request's wall time, evaluated/cached prompt tokens, generated tokens, and prompt/generation tokens per second (when returned by the server), without logging successful response text. Compare equivalent inputs with similar cache hits; otherwise prompt-cache reuse can masquerade as a batch-size speedup.

Flags and timing fields were checked against llama.cpp 0.6.0 (Homebrew `0.6.0_1`, build 11429, `d81235049`); the invocation also passed a `--help` smoke check without loading a model. No local throughput gain has been measured. MTP speculative decoding is another experiment, not enabled by default: a [published M3 Ultra benchmark](https://github.com/chanunc/local-llm-mac-studio/blob/main/docs/servers/llama-cpp-mtp/summary.md) found shallow drafting faster but deeper drafting slower; that does not establish a win on an M1 Pro.

References: [llama-server options/API at the checked build](https://github.com/ggml-org/llama.cpp/blob/d81235049/tools/server/README.md), [host-memory caching design](https://github.com/ggml-org/llama.cpp/pull/16391), [Gemma 4 thinking](https://ai.google.dev/gemma/docs/capabilities/thinking).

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
  - `ffmpeg` and `ffprobe` at `/opt/homebrew/bin/ffmpeg` and `/opt/homebrew/bin/ffprobe`
- **MacWhisper CLI missing**: install it from MacWhisper → Settings → Advanced, or set `MACWHISPER_CLI` to the `mw` path.
- **Model errors**: run `mw models list` to verify the required models are installed. If a discussion fails because its model does not support speaker detection, set `MACWHISPER_DISCUSSION_MODEL` to a compatible model such as Parakeet v3.
- **Pipeline says it’s already running**: delete the stale lockfile after confirming nothing is running:  
  `~/Library/Application Support/VoiceNotesPipeline/state/lockfile`
- **LLM failures**: inspect `pipeline.log` and `llama-server.stderr.log` under `~/Library/Application Support/VoiceNotesPipeline/logs/`.
- **Port 9931 already in use**: stop any manually running `llama-server`, or set `LLAMA_SERVER_PORT` to another unused local port.
- **Initial model download/load exceeds 30 minutes**: pre-download the model or increase `LLAMA_SERVER_START_TIMEOUT`.

