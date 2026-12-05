#!/bin/bash

# Pre-Edit GarageBand Audio Script
# Usage: ./pre-edit-garageband.sh
#
# Automates pre-editing the audio in the currently open GarageBand project:
#   1. Saves the open GarageBand project and locates its .band bundle.
#   2. Reads the recorded audio file from <project>.band/Media/Audio Files/
#      (preserving mono/stereo, sample rate, and bit depth).
#   3. Converts AIFF/CAF to WAV if needed and runs pre-edit.sh.
#   4. Saves <project>-stripped.wav next to the .band project.
#   5. Deletes the original audio region in GarageBand, drops the stripped WAV
#      onto Track 1 at bar 1, and saves the project.

set -o pipefail

# Apple Shortcuts runs shell scripts with a minimal PATH that omits Homebrew.
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PRE_EDIT_SCRIPT="$SCRIPT_DIR/pre-edit.sh"
UI_SOURCE="$SCRIPT_DIR/garageband-ui.swift"
UI_APP="$SCRIPT_DIR/GarageBandPreEdit.app"
UI_BIN="$UI_APP/Contents/MacOS/GarageBandPreEdit"

if [ ! -x "$PRE_EDIT_SCRIPT" ]; then
    echo "Error: pre-edit.sh not found or not executable at '$PRE_EDIT_SCRIPT'." >&2
    exit 1
fi

for cmd in ffmpeg ffprobe; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "Error: '$cmd' not found in PATH ($PATH)." >&2
        exit 1
    fi
done

# Build GarageBandPreEdit.app only if missing (rebuilding changes the ad-hoc
# code signature and invalidates macOS Device Control permission; use
# build-shortcut.sh to intentionally rebuild).
if [ ! -x "$UI_BIN" ]; then
    if ! command -v swiftc >/dev/null 2>&1; then
        echo "Error: swiftc is required to build GarageBandPreEdit.app." >&2
        exit 1
    fi
    mkdir -p "$UI_APP/Contents/MacOS"
    cat > "$UI_APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>GarageBandPreEdit</string>
    <key>CFBundleIdentifier</key>
    <string>org.processaudio.GarageBandPreEdit</string>
    <key>CFBundleName</key>
    <string>GarageBandPreEdit</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSUIElement</key>
    <true/>
</dict>
</plist>
PLIST
    swiftc -O -module-cache-path "${TMPDIR:-/tmp}/swift-module-cache" \
        -framework AppKit -framework ApplicationServices \
        "$UI_SOURCE" -o "$UI_BIN"
    if [ $? -ne 0 ]; then
        echo "Error: Failed to compile '$UI_SOURCE'." >&2
        exit 1
    fi
    codesign --force --deep --sign - "$UI_APP" >/dev/null 2>&1 || true
fi

# Temporary working directory (cleaned up on exit)
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/gb-preedit.XXXXXX")"
PRE_EDIT_LOG="$WORK_DIR/pre-edit.log"
cleanup() {
    rm -rf "$WORK_DIR"
}
trap cleanup EXIT

# Launch GarageBandPreEdit.app through LaunchServices (`open -W -n`) so macOS
# attributes Device Control / Accessibility permission to GarageBandPreEdit.app
# rather than opaque Shortcuts background daemons.
run_ui() {
    local out_file="$WORK_DIR/ui.out"
    local err_file="$WORK_DIR/ui.err"
    local status_file="$WORK_DIR/ui.status"
    rm -f "$out_file" "$err_file" "$status_file"

    open -W -n "$UI_APP" --args --out "$out_file" --err "$err_file" --status "$status_file" "$@" 2>/dev/null || true

    # If `open -W` returned early ("Unable to block on application"), wait briefly for status_file
    local waited=0
    while [ ! -f "$status_file" ] && [ "$waited" -lt 100 ]; do
        sleep 0.1
        waited=$((waited + 1))
    done

    if [ -s "$err_file" ]; then
        cat "$err_file" >&2
    fi
    if [ -s "$out_file" ]; then
        cat "$out_file"
    fi

    local rc="1"
    if [ -f "$status_file" ]; then
        rc="$(tr -d '[:space:]' < "$status_file")"
    fi
    return "${rc:-1}"
}

# Step 1: Save the open GarageBand project and get its .band path
PROJECT_PATH="$(run_ui project-path)"
if [ $? -ne 0 ] || [ -z "$PROJECT_PATH" ]; then
    exit 1
fi

PROJECT_DIR="$(dirname -- "$PROJECT_PATH")"
PROJECT_BASE="$(basename -- "$PROJECT_PATH")"
PROJECT_NAME="${PROJECT_BASE%.band}"
AUDIO_DIR="$PROJECT_PATH/Media/Audio Files"

if [ ! -d "$AUDIO_DIR" ]; then
    echo "Error: Audio folder not found at '$AUDIO_DIR'." >&2
    echo "Make sure you recorded audio and saved the project in GarageBand." >&2
    exit 1
fi

# Step 2: Find the newest non-stripped recorded audio file in Media/Audio Files
SOURCE_AUDIO=""
NEWEST_MTIME=-1
for candidate in "$AUDIO_DIR"/*; do
    [ -f "$candidate" ] || continue
    base="$(basename -- "$candidate")"
    case "$base" in
        .*) continue ;;
    esac
    base_lower="$(printf '%s' "$base" | tr '[:upper:]' '[:lower:]')"
    case "$base_lower" in
        *-stripped.wav|*-stripped.aif|*-stripped.aiff|*-stripped.caf)
            continue
            ;;
        *.wav|*.aif|*.aiff|*.caf)
            mtime="$(stat -f '%m' "$candidate" 2>/dev/null || echo 0)"
            if [ "$mtime" -gt "$NEWEST_MTIME" ]; then
                NEWEST_MTIME="$mtime"
                SOURCE_AUDIO="$candidate"
            fi
            ;;
    esac
done

if [ -z "$SOURCE_AUDIO" ]; then
    echo "Error: No recorded audio file found in '$AUDIO_DIR'." >&2
    exit 1
fi

STAGED_WAV="$WORK_DIR/${PROJECT_NAME}.wav"
SOURCE_LOWER="$(printf '%s' "$SOURCE_AUDIO" | tr '[:upper:]' '[:lower:]')"

# Step 3: Stage as WAV preserving original codec/bit depth, sample rate, and channels
case "$SOURCE_LOWER" in
    *.wav)
        cp "$SOURCE_AUDIO" "$STAGED_WAV"
        ;;
    *)
        SRC_CODEC="$(ffprobe -v error -select_streams a:0 -show_entries stream=codec_name -of default=nw=1:nk=1 "$SOURCE_AUDIO")"
        SRC_RATE="$(ffprobe -v error -select_streams a:0 -show_entries stream=sample_rate -of default=nw=1:nk=1 "$SOURCE_AUDIO")"
        SRC_CHANNELS="$(ffprobe -v error -select_streams a:0 -show_entries stream=channels -of default=nw=1:nk=1 "$SOURCE_AUDIO")"
        SRC_LAYOUT="$(ffprobe -v error -select_streams a:0 -show_entries stream=channel_layout -of default=nw=1:nk=1 "$SOURCE_AUDIO")"

        case "$SRC_CODEC" in
            pcm_s16be) WAV_CODEC="pcm_s16le" ;;
            pcm_s24be) WAV_CODEC="pcm_s24le" ;;
            pcm_s32be) WAV_CODEC="pcm_s32le" ;;
            pcm_f32be) WAV_CODEC="pcm_f32le" ;;
            pcm_f64be) WAV_CODEC="pcm_f64le" ;;
            pcm_s8)    WAV_CODEC="pcm_u8" ;;
            pcm_*le|pcm_u8|pcm_alaw|pcm_mulaw) WAV_CODEC="$SRC_CODEC" ;;
            *)         WAV_CODEC="pcm_s24le" ;;
        esac

        if [ -n "$SRC_LAYOUT" ] && [ "$SRC_LAYOUT" != "unknown" ] && [ "$SRC_LAYOUT" != "N/A" ]; then
            CH_ARGS=(-ch_layout "$SRC_LAYOUT")
        else
            CH_ARGS=(-ac "$SRC_CHANNELS")
        fi

        ffmpeg -hide_banner -loglevel error -y -i "$SOURCE_AUDIO" \
            -ar "$SRC_RATE" "${CH_ARGS[@]}" \
            -c:a "$WAV_CODEC" -rf64 auto "$STAGED_WAV"
        if [ $? -ne 0 ]; then
            echo "Error: Failed to convert '$(basename -- "$SOURCE_AUDIO")' to WAV." >&2
            exit 1
        fi
        ;;
esac

# Step 4: Run pre-edit.sh on the staged WAV
"$PRE_EDIT_SCRIPT" "$STAGED_WAV" > "$PRE_EDIT_LOG" 2>&1
if [ $? -ne 0 ]; then
    echo "Error: pre-edit.sh failed:" >&2
    cat "$PRE_EDIT_LOG" >&2
    exit 1
fi

STRIPPED_WORK_WAV="$WORK_DIR/${PROJECT_NAME}-stripped.wav"
if [ ! -f "$STRIPPED_WORK_WAV" ]; then
    echo "Error: Expected output not found at '$STRIPPED_WORK_WAV'." >&2
    exit 1
fi

OUTPUT_WAV="$PROJECT_DIR/${PROJECT_NAME}-stripped.wav"
cp "$STRIPPED_WORK_WAV" "$OUTPUT_WAV"

# Step 5: Replace the audio in the open GarageBand project
run_ui replace-audio "$OUTPUT_WAV"
if [ $? -ne 0 ]; then
    exit 1
fi

STRIPPED_SECS="$(awk '/^Audio stripped:/ { print $3 }' "$PRE_EDIT_LOG")"
if [ -n "$STRIPPED_SECS" ]; then
    echo "Pre-edited \"${PROJECT_NAME}\" (${STRIPPED_SECS} stripped) and replaced audio in GarageBand."
else
    echo "Pre-edited \"${PROJECT_NAME}\" and replaced audio in GarageBand."
fi
