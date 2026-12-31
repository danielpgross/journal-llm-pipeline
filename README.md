# Voice Notes Pipeline

<p align="center">
  <img src="assets/logo.webp" width="80%" alt="A smiling cassette recorder writing in a journal">
</p>

Record a journal entry in Apple Voice Memos on your iPhone or Mac and move it to your journal folder. On the next run, the pipeline saves a transcript, a Markdown summary, and a compressed audio copy to **iCloud Drive → VoiceNotes**. The original memo stays untouched.

**Processing runs on your Mac.** [The Ruby pipeline](pipeline.rb) uses FFmpeg to convert `.m4a` and `.qta` recordings to mono, MacWhisper to transcribe the audio, and a local language model via llama.cpp to summarize the transcript.

For examples of journal entries and their summaries, see [How I automated my LLM-assisted journaling workflow](https://dgross.ca/blog/journaling-pipeline).

## What you get

Each recording gets a folder containing `audio.opus`, `transcript.txt`, and `summary.md`.

| Recording | Example folder under `VoiceNotes/` | Summary |
| --- | --- | --- |
| Journal | `journals/2026-01-01/recordings/18h42-B38E05D1/` | First-person bullet points |
| Discussion | `discussions/2026-01-05/19h26-A621C84F/` | Overview and key points by speaker |

For journals, the pipeline also extracts themes from each day's summaries. See `themes.txt` in the date folder or browse all days in `journals/index.md`.

**To fix a mistake**, edit `transcript.txt`. The next run updates that recording's summary and, for journals, the day's themes and the index. Delete a transcript to transcribe the audio again.

## Set up your Mac

The defaults target an Apple silicon Mac with 32 GB of memory. Before writing the first summary, llama.cpp downloads [Gemma 4 31B](https://huggingface.co/unsloth/gemma-4-31B-it-GGUF) (`UD-Q5_K_XL`, about 22 GB). To use an existing model instead, set `LLAMA_SERVER_MODEL_PATH` to its `.gguf` file.

1. Enable iCloud Drive. For iPhone recordings, enable Voice Memos sync in iCloud on both devices.
2. Install the Xcode Command Line Tools, [Zig](https://ziglang.org/download/) (tested with 0.15.1), and Ruby. The launcher expects `~/.rubies/ruby-current/bin/ruby`; `ruby-current` can be a symlink to your Ruby installation.
3. Run `brew install ffmpeg llama.cpp` using Homebrew under `/opt/homebrew`.
4. In **MacWhisper Pro → Settings → Advanced**, install the command-line tool (`/usr/local/bin/mw`). Download **Cohere Transcribe 2 (8-bit)** for journals and **Parakeet v3** for discussions as needed. Verify with `mw models list`.
5. Run `./install.sh` from the repository root to build and sign the Mac app. Keep the checkout in place.
6. In **System Settings → Privacy & Security → Full Disk Access**, add the installed app, `~/Library/Application Support/VoiceNotesPipeline.app`, so it can read Voice Memos. Allow iCloud Drive access when prompted.

> **Security:** The app runs Ruby code directly from this checkout with Full Disk Access. Changes take effect on the next run, including scheduled runs, without reinstalling. Review updates before pulling them and use a separate checkout for untrusted branches.

## Run once

Create a folder in Voice Memos and add a short test recording. Once it appears on your Mac, run this read-only query. Your terminal may need Full Disk Access.

```sh
sqlite3 -readonly -header \
  "$HOME/Library/Group Containers/group.com.apple.VoiceMemos.shared/Recordings/CloudRecordings.db" \
  'SELECT r.ZPATH AS recording, f.ZUUID AS folder_id
   FROM ZCLOUDRECORDING r JOIN ZFOLDER f ON f.Z_PK = r.ZFOLDER
   WHERE r.ZEVICTIONDATE IS NULL ORDER BY r.ZPATH DESC LIMIT 10;'
```

Find the recording by the date and time in its filename. Paste its `folder_id` below. Use a separate folder for multi-speaker discussions or leave that setting empty. **Only listed folders are imported.** Separate multiple IDs with commas.

```sh
export JOURNAL_FOLDER_UUIDS="paste-your-journal-folder-id-here"
export DISCUSSION_FOLDER_UUIDS=""
"$HOME/Library/Application Support/VoiceNotesPipeline.app/Contents/MacOS/VoiceNotesPipeline"
```

Check **iCloud Drive → VoiceNotes → journals**. If nothing appears, see `pipeline.log` and `errors.log` in `~/Library/Application Support/VoiceNotesPipeline/logs/`.

## Run automatically (optional)

The macOS scheduler (`launchd`) doesn't inherit your shell settings. In the **same terminal**, save the folder IDs and start the job:

```sh
plist="$HOME/Library/LaunchAgents/com.voicenotes.llm.pipeline.plist"
plutil -replace EnvironmentVariables.JOURNAL_FOLDER_UUIDS -string "$JOURNAL_FOLDER_UUIDS" "$plist"
plutil -replace EnvironmentVariables.DISCUSSION_FOLDER_UUIDS -string "$DISCUSSION_FOLDER_UUIDS" "$plist"
sh restart.sh
```

The pipeline runs now and every two hours from 08:00 through midnight, local time. Reinstalling resets the saved settings.

Press Ctrl+C to stop watching the log. To stop scheduled runs, use `launchctl bootout "gui/$(id -u)/com.voicenotes.llm.pipeline"`.

## Review several entries together (optional)

A **rollup** combines transcripts without calling a model. This example includes January 1 through 7:

```sh
ruby scripts/generate_rollup.rb --start-date 2026-01-01 --end-date 2026-01-07
```

By default, this saves journal transcripts and analysis instructions in `corpus_prompt.md` alongside `manifest.json` under `~/Library/Application Support/JournalAnalysis/snapshots/<id>/`.

- Use `--type discussions` or `--type both` to include discussions, or `--output PATH` for a single file.
- Use `--no-global-context` to omit `~/Library/Application Support/VoiceNotesPipeline/global_context.txt`. This optional note also gives the model background for summaries and themes.
- To redact terms from rollups, list them one per line in `sensitive_words.txt` beside the context file. [redact.rb](scripts/redact.rb) uses the same list for individual files. Review the result before sharing it.

**Cloud analysis is separate.** [launch_analysis.rb](scripts/launch_analysis.rb) lets you [ask questions about a rollup](prompts/profiles/README.md) using Pi and Nono. It sends text to xAI (Grok) or Amazon Bedrock and requires separate credentials and configuration. Its `--adhoc` mode includes unredacted global context.

## How this project was written

[VisiData AI Level 8: Bots planned, human approved](https://www.visidata.org/blog/2026/ai/#level-8%3A-bots-planned%2C-human-approved). GPT models from 5.6 onward (sol and Astra) did most of the planning and coding via [Pi harness](https://pi.dev/), with a little help from Gemini-4-neon. 

## License

[MIT](LICENSE) © 2026 Daniel Gross.
