#!/bin/bash

# Audio Compression and Loudness Normalization Script
# Usage: ./compress-audio.sh input.wav output.mp3 [target_lufs]
#
# Applies dynamic range compression (acompressor) followed by loudness
# normalization. Loudness is measured with the loudnorm analysis pass. When
# loudnorm would use linear mode, the same gain is applied with volume.
# Otherwise the second loudnorm pass runs.

# Check arguments
if [ $# -lt 2 ]; then
    echo "Usage: $0 <input_file> <output_file> [target_lufs]"
    echo "Example: ./compress-audio.sh input.wav output.mp3 -19"
    exit 1
fi

INPUT_FILE="$1"
OUTPUT_FILE="$2"
TARGET_LUFS="${3:--19}"  # Default to -19 LUFS if not specified
COVER_IMAGE="amerikapodden2-2000.jpg"
TARGET_TP="-1.5"
TARGET_LRA="11"
COMPRESSOR="acompressor=threshold=-21dB:ratio=3:attack=10:release=100"

# Ask for the episode title before any audio analysis
read -r -p "Episode title: " EPISODE_TITLE
EPISODE_YEAR="$(date +%Y)"

if [ -z "$EPISODE_TITLE" ]; then
    echo "Error: Episode title is required."
    exit 1
fi

# Check if input file exists
if [ ! -f "$INPUT_FILE" ]; then
    echo "Error: Input file '$INPUT_FILE' not found!"
    exit 1
fi

# Original audio format (sample rate and channels/layout).
# The loudnorm filter upsamples to 192 kHz when it uses dynamic mode, so the
# sample rate and channel configuration are preserved explicitly.
SAMPLE_RATE="$(ffprobe -v error -select_streams a:0 -show_entries stream=sample_rate -of default=nw=1:nk=1 "$INPUT_FILE")"
if ! [[ "$SAMPLE_RATE" =~ ^[0-9]+$ ]]; then
    echo "Error: Could not determine the sample rate of '$INPUT_FILE'."
    exit 1
fi

CHANNELS="$(ffprobe -v error -select_streams a:0 -show_entries stream=channels -of default=nw=1:nk=1 "$INPUT_FILE")"
if ! [[ "$CHANNELS" =~ ^[0-9]+$ ]] || [ "$CHANNELS" -lt 1 ]; then
    echo "Error: Could not determine the channel count of '$INPUT_FILE'."
    exit 1
fi

CHANNEL_LAYOUT="$(ffprobe -v error -select_streams a:0 -show_entries stream=channel_layout -of default=nw=1:nk=1 "$INPUT_FILE")"
if [ -n "$CHANNEL_LAYOUT" ] && [ "$CHANNEL_LAYOUT" != "unknown" ] && [ "$CHANNEL_LAYOUT" != "N/A" ]; then
    CHANNEL_ARGS=(-ch_layout "$CHANNEL_LAYOUT")
    CHANNEL_DESC="${CHANNEL_LAYOUT} (${CHANNELS} ch)"
else
    CHANNEL_ARGS=(-ac "$CHANNELS")
    case "$CHANNELS" in
        1) CHANNEL_DESC="mono (1 ch)" ;;
        2) CHANNEL_DESC="stereo (2 ch)" ;;
        *) CHANNEL_DESC="${CHANNELS} ch" ;;
    esac
fi

echo "Analyzing audio file: $INPUT_FILE"
echo "Audio format:         ${SAMPLE_RATE} Hz, ${CHANNEL_DESC}"
echo "Target loudness:      $TARGET_LUFS LUFS"
echo ""

# Temporary files. macOS mktemp replaces the X's only at the end of the
# template, so the temp WAV has no .wav suffix and ffmpeg gets "-f wav".
TEMP_OUTPUT="$(mktemp)"
TEMP_JSON="$(mktemp)"
TEMP_NORMALIZED="$(mktemp "${TMPDIR:-/tmp}/normalized.XXXXXX")"

cleanup() {
    rm -f "$TEMP_OUTPUT" "$TEMP_JSON" "$TEMP_NORMALIZED"
}
trap cleanup EXIT

# Pass 1: Compression + loudnorm analysis pass
# The measurement includes target_offset, which the second loudnorm pass needs
# in dynamic mode.
echo "Pass 1: Analyzing compressed audio properties..."
# Run FFmpeg and capture all stderr output (keep info loglevel for loudnorm JSON)
ffmpeg -hide_banner -nostats -loglevel info -i "$INPUT_FILE" \
    -af "${COMPRESSOR},loudnorm=I=${TARGET_LUFS}:TP=${TARGET_TP}:LRA=${TARGET_LRA}:print_format=json" \
    -f null - 2> "$TEMP_OUTPUT"

# Extract JSON from the output (more flexible approach)
# Look for lines starting with { and ending with }
awk '/^{/,/^}/' "$TEMP_OUTPUT" > "$TEMP_JSON"

# If that didn't work, try alternative extraction
if [ ! -s "$TEMP_JSON" ]; then
    echo "Trying alternative JSON extraction..."
    # Look for the JSON block in a different way
    sed -n '/^{$/,/^}$/p' "$TEMP_OUTPUT" > "$TEMP_JSON"
fi

# If still no JSON, try extracting from loudnorm filter output
if [ ! -s "$TEMP_JSON" ]; then
    echo "Trying loudnorm-specific extraction..."
    grep -A 20 "loudnorm" "$TEMP_OUTPUT" | sed -n '/^{$/,/^}$/p' > "$TEMP_JSON"
fi

# Check if we got valid JSON
if [ ! -s "$TEMP_JSON" ]; then
    echo "Error: Could not extract JSON from FFmpeg output"
    echo "FFmpeg output:"
    cat "$TEMP_OUTPUT"
    exit 1
fi

# Extract values from JSON
json_value() {
    grep "\"$1\"" "$TEMP_JSON" | sed "s/.*\"$1\"[[:space:]]*:[[:space:]]*\"\([^\"]*\)\".*/\1/"
}
INPUT_I="$(json_value input_i)"
INPUT_LRA="$(json_value input_lra)"
INPUT_TP="$(json_value input_tp)"
INPUT_THRESH="$(json_value input_thresh)"
TARGET_OFFSET="$(json_value target_offset)"

# Validate extracted values
NUMBER_RE='^-?[0-9]+([.][0-9]+)?$'
if ! [[ "$INPUT_I" =~ $NUMBER_RE && "$INPUT_LRA" =~ $NUMBER_RE && "$INPUT_TP" =~ $NUMBER_RE && "$INPUT_THRESH" =~ $NUMBER_RE && "$TARGET_OFFSET" =~ $NUMBER_RE ]]; then
    echo "Error: Failed to extract all required values from JSON"
    echo "Extracted values:"
    echo "  INPUT_I: '$INPUT_I'"
    echo "  INPUT_LRA: '$INPUT_LRA'"
    echo "  INPUT_TP: '$INPUT_TP'"
    echo "  INPUT_THRESH: '$INPUT_THRESH'"
    echo "  TARGET_OFFSET: '$TARGET_OFFSET'"
    exit 1
fi

# loudnorm uses linear mode (one gain for the whole file) when the gain does not
# push the true peak above TARGET_TP and the loudness range is within
# TARGET_LRA. Otherwise it uses dynamic mode.
GAIN="$(awk -v i="$INPUT_I" -v t="$TARGET_LUFS" 'BEGIN { printf "%.2f", t - i }')"
LINEAR="$(awk -v g="$GAIN" -v tp="$INPUT_TP" -v lra="$INPUT_LRA" -v ttp="$TARGET_TP" -v tlra="$TARGET_LRA" \
    'BEGIN { print (tp + g <= ttp && lra <= tlra) ? 1 : 0 }')"

echo "Measured: I=${INPUT_I} LUFS, LRA=${INPUT_LRA} LU, TP=${INPUT_TP} dBTP"

# Pass 2: Compression and loudness normalization
if [ "$LINEAR" = "1" ]; then
    # Linear mode is one gain change. volume applies it at the input sample
    # rate, without loudnorm's resampling to 192 kHz.
    echo "Pass 2: Applying compression and linear loudness normalization (${GAIN} dB)..."
    ffmpeg -hide_banner -loglevel error -y -i "$INPUT_FILE" \
        -af "${COMPRESSOR},volume=${GAIN}dB" \
        -ar "$SAMPLE_RATE" "${CHANNEL_ARGS[@]}" \
        -c:a pcm_f32le -rf64 auto -f wav "$TEMP_NORMALIZED"
else
    echo "Pass 2: Applying compression and dynamic loudness normalization (loudnorm)..."
    ffmpeg -hide_banner -loglevel error -y -i "$INPUT_FILE" \
        -af "${COMPRESSOR},loudnorm=I=${TARGET_LUFS}:TP=${TARGET_TP}:LRA=${TARGET_LRA}:measured_I=${INPUT_I}:measured_LRA=${INPUT_LRA}:measured_TP=${INPUT_TP}:measured_thresh=${INPUT_THRESH}:offset=${TARGET_OFFSET}" \
        -ar "$SAMPLE_RATE" "${CHANNEL_ARGS[@]}" \
        -c:a pcm_f32le -rf64 auto -f wav "$TEMP_NORMALIZED"
fi

# Check if compression and normalization were successful
if [ $? -eq 0 ]; then
    echo ""
    echo "✓ Compression and normalization complete!"
    echo "Target loudness: $TARGET_LUFS LUFS"
else
    echo "✗ Error: Compression or normalization failed"
    exit 1
fi

# Pass 3: Encode MP3 with metadata and cover art
if [ ! -f "$COVER_IMAGE" ]; then
    echo "Error: Cover image '$COVER_IMAGE' not found!"
    exit 1
fi

echo "Pass 3: Encoding MP3 with metadata..."
ffmpeg -hide_banner -loglevel error -y -i "$TEMP_NORMALIZED" -i "$COVER_IMAGE" \
    -map 0:a -map 1:v \
    -c:a libmp3lame -b:a 128k \
    -id3v2_version 3 \
    -metadata title="$EPISODE_TITLE" \
    -metadata artist="Amerikapodden" \
    -metadata date="$EPISODE_YEAR" \
    -metadata:s:v title="Album cover" \
    -metadata:s:v comment="Cover (front)" \
    "$OUTPUT_FILE"

if [ $? -eq 0 ]; then
    echo "✓ MP3 encoding complete!"
    echo "Output file: $OUTPUT_FILE"
else
    echo "✗ Error: MP3 encoding failed"
    exit 1
fi
