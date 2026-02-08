launchctl bootout  "gui/$(id -u)/com.voicenotes.llm.pipeline" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$HOME/Library/LaunchAgents/com.voicenotes.llm.pipeline.plist"
launchctl kickstart -k "gui/$(id -u)/com.voicenotes.llm.pipeline"
tail -f "$HOME/Library/Application Support/VoiceNotesPipeline/logs/launchd.stderr.log"