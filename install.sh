#!/bin/zsh
# Installation script for Voice Notes Pipeline

set -euo pipefail

SCRIPT_DIR="${0:A:h}"
APP_NAME="VoiceNotesPipeline.app"
PLIST_NAME="com.voicenotes.llm.pipeline.plist"

echo "=== Voice Notes Pipeline Installer ==="
echo

# 1. Build + sign app bundle (Zig Mach-O launcher)
echo "1. Building + signing app bundle..."
if ! command -v codesign >/dev/null 2>&1; then
    echo "   ERROR: codesign not found (expected on macOS)"
    exit 1
fi

if ! command -v zig >/dev/null 2>&1; then
    echo "   ERROR: zig not found (install Zig to build the launcher)"
    exit 1
fi

if [[ ! -x "${HOME}/.rubies/ruby-current/bin/ruby" ]]; then
    echo "   ERROR: expected ruby at ${HOME}/.rubies/ruby-current/bin/ruby (symlink to current ruby)"
    exit 1
fi

# Build into a temporary staging directory so we don't modify the repo's app bundle.
BUILD_ROOT="$(mktemp -d)"
trap 'rm -rf "$BUILD_ROOT"' EXIT

APP_BUILD_PATH="${BUILD_ROOT}/${APP_NAME}"
cp -R "${SCRIPT_DIR}/${APP_NAME}" "${APP_BUILD_PATH}"

# Compile the Zig launcher into the app bundle executable path.
LAUNCHER_OUT="${APP_BUILD_PATH}/Contents/MacOS/VoiceNotesPipeline"
zig build-exe "${SCRIPT_DIR}/zig/voicenotes_launcher.zig" \
    -O ReleaseSafe \
    -femit-bin="${LAUNCHER_OUT}"
chmod +x "${LAUNCHER_OUT}"

# Ad-hoc sign (-) so the bundle has a stable code signature for TCC.
# --deep is used since the bundle contains scripts/binaries.
codesign --force --deep --sign - --timestamp=none "${APP_BUILD_PATH}"
codesign --verify --deep --strict "${APP_BUILD_PATH}"
echo "   Done."

# 2. Copy app bundle to ${HOME}/Library/Application Support
echo "2. Installing app bundle to ${HOME}/Library/Application Support..."
if [[ -d "${HOME}/Library/Application Support/${APP_NAME}" ]]; then
    echo "   Removing existing installation..."
    rm -rf "${HOME}/Library/Application Support/${APP_NAME}"
fi
cp -R "${APP_BUILD_PATH}" "${HOME}/Library/Application Support/"
echo "   Done."

# 3. Install LaunchAgent
echo "3. Installing LaunchAgent..."
LAUNCH_AGENTS_DIR="${HOME}/Library/LaunchAgents"
mkdir -p "$LAUNCH_AGENTS_DIR"

# launchd plists do NOT expand $HOME or ~ in paths. Treat the repo plist as a
# template and materialize an expanded plist into ~/Library/LaunchAgents/.
perl -pe 's#__HOME__#'"${HOME}"'#g' \
  "${SCRIPT_DIR}/${PLIST_NAME}" > "${LAUNCH_AGENTS_DIR}/${PLIST_NAME}"
echo "   Done."

# 4. Create workspace directories
echo "4. Creating workspace directories..."
WORKSPACE="${HOME}/Library/Application Support/VoiceNotesPipeline"
mkdir -p "${WORKSPACE}/inbox"
mkdir -p "${WORKSPACE}/state"
mkdir -p "${WORKSPACE}/logs"
mkdir -p "${WORKSPACE}/tmp"

# Optional, private LLM context (not stored in repo)
GLOBAL_CONTEXT_FILE="${WORKSPACE}/global_context.txt"
if [[ ! -f "${GLOBAL_CONTEXT_FILE}" ]]; then
    cat > "${GLOBAL_CONTEXT_FILE}" <<'EOF'
# Optional private global context for summarization (NOT checked into git).
#
# Add stable background details about the journaler to help the LLM interpret references.
# Keep it short; update as your life changes.
#
# Example:
# Name: ...
# Location: ...
# Family: ...
# Job: ...
EOF
fi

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

if [[ ! -f "${HOME}/.local/share/whisper/ggml-large-v3.bin" ]]; then
    missing+=("Whisper model (~/.local/share/whisper/ggml-large-v3.bin)")
fi

# VAD model (Silero) for --vad
WHISPER_SHARE_DIR="${HOME}/.local/share/whisper"
VAD_MODEL_V62="${WHISPER_SHARE_DIR}/ggml-silero-v6.2.0.bin"

if [[ ! -f "${VAD_MODEL_V62}" ]]; then
    echo "   VAD model missing; downloading Silero VAD (ggml-silero-v6.2.0.bin)..."
    mkdir -p "${WHISPER_SHARE_DIR}"
    TMP_VAD="$(mktemp)"
    if command -v curl >/dev/null 2>&1 && \
       curl -L --fail --retry 3 --retry-delay 1 \
         -o "${TMP_VAD}" \
         "https://huggingface.co/ggml-org/whisper-vad/resolve/main/ggml-silero-v6.2.0.bin?download=true"; then
        mv "${TMP_VAD}" "${VAD_MODEL_V62}"
        echo "   Downloaded: ${VAD_MODEL_V62}"
    else
        rm -f "${TMP_VAD}" || true
        missing+=("VAD model (~/.local/share/whisper/ggml-silero-v6.2.0.bin) for --vad (download failed)")
    fi
fi

# Optional: tinydiarize model for diarization support
if [[ ! -f "${HOME}/.local/share/whisper/ggml-small.en-tdrz.bin" ]]; then
    missing+=("Diarization model (~/.local/share/whisper/ggml-small.en-tdrz.bin) for --tinydiarize")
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
echo "   launchctl bootstrap \"gui/$(id -u)\" \"$HOME/Library/LaunchAgents/${PLIST_NAME}\""
echo
echo "5. To test manually:"
echo "   ${HOME}/Library/Application Support/VoiceNotesPipeline.app/Contents/MacOS/VoiceNotesPipeline"
echo
echo "6. To run just the Ruby pipeline (for testing):"
echo "   ${SCRIPT_DIR}/pipeline.rb"
echo
