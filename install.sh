#!/bin/zsh
# Installation script for Voice Notes Pipeline

set -euo pipefail

SCRIPT_DIR="${0:A:h}"
APP_NAME="VoiceNotesPipeline.app"
PLIST_NAME="com.voicenotes.llm.pipeline.plist"

echo "=== Voice Notes Pipeline Installer ==="
echo

# 1. Sign app bundle
echo "1. Signing app bundle..."
if ! command -v codesign >/dev/null 2>&1; then
    echo "   ERROR: codesign not found (expected on macOS)"
    exit 1
fi

# Ad-hoc sign (-) so the bundle has a stable code signature for TCC.
# --deep is used since the bundle contains scripts/binaries.
codesign --force --deep --sign - --timestamp=none "${SCRIPT_DIR}/${APP_NAME}"
codesign --verify --deep --strict "${SCRIPT_DIR}/${APP_NAME}"
echo "   Done."

# 2. Copy app bundle to ${HOME}/Library/Application Support
echo "2. Installing app bundle to ${HOME}/Library/Application Support..."
if [[ -d "${HOME}/Library/Application Support/${APP_NAME}" ]]; then
    echo "   Removing existing installation..."
    rm -rf "${HOME}/Library/Application Support/${APP_NAME}"
fi
cp -R "${SCRIPT_DIR}/${APP_NAME}" "${HOME}/Library/Application Support/"
echo "   Done."

# 3. Install LaunchAgent
echo "3. Installing LaunchAgent..."
LAUNCH_AGENTS_DIR="${HOME}/Library/LaunchAgents"
mkdir -p "$LAUNCH_AGENTS_DIR"

# Unload existing agent if present
if launchctl list | grep -q "com.voicenotes.llm.pipeline"; then
    echo "   Unloading existing agent..."
    launchctl unload "${LAUNCH_AGENTS_DIR}/${PLIST_NAME}" 2>/dev/null || true
fi

cp "${SCRIPT_DIR}/${PLIST_NAME}" "${LAUNCH_AGENTS_DIR}/"
echo "   Done."

# 4. Create workspace directories
echo "4. Creating workspace directories..."
WORKSPACE="${HOME}/Library/Application Support/VoiceNotesPipeline"
mkdir -p "${WORKSPACE}/inbox"
mkdir -p "${WORKSPACE}/output/state"
mkdir -p "${WORKSPACE}/output/logs"
mkdir -p "${WORKSPACE}/tmp"

# 4b. Link pipeline source (so the app can find pipeline.rb)
echo "   Linking pipeline source..."
PIPELINE_LINK="${WORKSPACE}/pipeline"
if [[ -L "${PIPELINE_LINK}" || ! -e "${PIPELINE_LINK}" ]]; then
    ln -sfn "${SCRIPT_DIR}" "${PIPELINE_LINK}"
    echo "   Linked: ${PIPELINE_LINK} -> ${SCRIPT_DIR}"
else
    echo "   WARNING: ${PIPELINE_LINK} exists and is not a symlink; leaving it unchanged."
    echo "   (If you want, replace it with a symlink to your checkout.)"
fi
echo "   Done."

# 5. Verify dependencies
echo "5. Checking dependencies..."
missing=()

if [[ ! -x "/opt/homebrew/bin/ffmpeg" ]]; then
    missing+=("ffmpeg (brew install ffmpeg)")
fi

if [[ ! -x "/opt/homebrew/bin/whisper-cli" ]]; then
    missing+=("whisper-cli (brew install whisper-cpp)")
fi

if [[ ! -f "${HOME}/.local/share/whisper/ggml-small.en.bin" ]]; then
    missing+=("Whisper model (~/.local/share/whisper/ggml-small.en.bin)")
fi

if [[ ${#missing[@]} -gt 0 ]]; then
    echo "   Missing dependencies:"
    for dep in "${missing[@]}"; do
        echo "     - $dep"
    done
else
    echo "   All dependencies found."
fi

echo
echo "=== Installation Complete ==="
echo
echo "Next steps:"
echo
echo "1. Grant Full Disk Access to the app bundle:"
echo "   System Settings → Privacy & Security → Full Disk Access"
echo "   → Add ${HOME}/Library/Application Support/VoiceNotesPipeline.app"
echo
echo "2. Grant iCloud Drive access (should be automatic after first run)"
echo
echo "3. Ensure LM Studio is running with the Qwen model loaded"
echo "   API endpoint: http://localhost:1234/v1/chat/completions"
echo
echo "4. Load the LaunchAgent to enable scheduled runs:"
echo "   launchctl load ~/Library/LaunchAgents/${PLIST_NAME}"
echo
echo "5. To test manually:"
echo "   ${HOME}/Library/Application Support/VoiceNotesPipeline.app/Contents/MacOS/VoiceNotesPipeline"
echo
echo "6. To run just the Ruby pipeline (for testing):"
echo "   ${SCRIPT_DIR}/pipeline.rb"
echo
