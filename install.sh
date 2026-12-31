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

if ! xcrun --find clang >/dev/null 2>&1; then
    echo "   ERROR: Apple Clang not found (install the Xcode Command Line Tools with xcode-select --install)"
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

# Let Apple's linker resolve libSystem from the active SDK. Zig 0.15's
# linker misses symbols in recent macOS SDKs on Apple silicon.
LAUNCHER_OBJ="${BUILD_ROOT}/launcher.o"
LAUNCHER_OUT="${APP_BUILD_PATH}/Contents/MacOS/VoiceNotesPipeline"
zig build-obj "${SCRIPT_DIR}/zig/voicenotes_launcher.zig" \
    -O ReleaseSafe \
    -femit-bin="${LAUNCHER_OBJ}"
xcrun clang "${LAUNCHER_OBJ}" -o "${LAUNCHER_OUT}"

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

if [[ ! -x "/opt/homebrew/bin/ffmpeg" || ! -x "/opt/homebrew/bin/ffprobe" ]]; then
    missing+=("ffmpeg and ffprobe (brew install ffmpeg)")
fi

if [[ ! -x "/usr/local/bin/mw" ]]; then
    missing+=("MacWhisper CLI (/usr/local/bin/mw; install from MacWhisper → Settings → Advanced)")
fi

if [[ ! -x "/opt/homebrew/bin/llama-server" ]]; then
    missing+=("llama-server (/opt/homebrew/bin/llama-server; install llama.cpp)")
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
echo "   The app runs Ruby code from ${SCRIPT_DIR} with Full Disk Access."
echo "   Review changes before the next manual or scheduled run."
echo
echo "2. Grant iCloud Drive access (should be automatic after first run)"
echo
echo "3. Set up MacWhisper CLI:"
echo "   - In MacWhisper → Settings → Advanced, install the Command-Line Tool"
echo "   - Verify: /usr/local/bin/mw version"
echo "   - Download Cohere Transcribe 2 (8-bit) for journals and Parakeet v3 for discussions, as needed"
echo "   - Verify installed model IDs with: /usr/local/bin/mw models list"
echo "   - To override, set MACWHISPER_JOURNAL_MODEL or MACWHISPER_DISCUSSION_MODEL to an installed model ID"
echo
echo "4. Load the pipeline LaunchAgent to enable scheduled runs:"
echo "   launchctl bootstrap \"gui/$(id -u)\" \"$HOME/Library/LaunchAgents/${PLIST_NAME}\""
echo
echo "5. To test manually:"
echo "   ${HOME}/Library/Application Support/VoiceNotesPipeline.app/Contents/MacOS/VoiceNotesPipeline"
echo
echo "6. To run just the Ruby pipeline (for testing):"
echo "   ${SCRIPT_DIR}/pipeline.rb"
echo
