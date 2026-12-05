#!/bin/bash

# Install the GarageBand pre-edit runtime (including GarageBandPreEdit.app)
# outside ~/Documents so macOS TCC does not block Shortcuts, and build/sign
# "Pre-Edit GarageBand.shortcut".
#
# Usage: ./build-shortcut.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
INSTALL_DIR="$HOME/.local/share/process_audio"
TARGET_SCRIPT="$INSTALL_DIR/pre-edit-garageband.sh"
OUTPUT_SHORTCUT="$SCRIPT_DIR/Pre-Edit GarageBand.shortcut"
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/pre-edit-gb-shortcut.XXXXXX")"
UNSIGNED_SHORTCUT="$WORK_DIR/unsigned.shortcut"

cleanup() {
    rm -rf "$WORK_DIR"
}
trap cleanup EXIT

# Build GarageBandPreEdit.app in INSTALL_DIR
UI_APP="$INSTALL_DIR/GarageBandPreEdit.app"
UI_BIN="$UI_APP/Contents/MacOS/GarageBandPreEdit"
# Install scripts outside ~/Documents BEFORE compiling so the binary is newer than the source
mkdir -p "$UI_APP/Contents/MacOS"
cp "$SCRIPT_DIR/pre-edit.sh" "$INSTALL_DIR/pre-edit.sh"
cp "$SCRIPT_DIR/pre-edit-garageband.sh" "$INSTALL_DIR/pre-edit-garageband.sh"
cp "$SCRIPT_DIR/garageband-ui.swift" "$INSTALL_DIR/garageband-ui.swift"
rm -f "$INSTALL_DIR/.garageband-ui"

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
    "$SCRIPT_DIR/garageband-ui.swift" -o "$UI_BIN"
codesign --force --deep --sign - "$UI_APP" >/dev/null 2>&1 || true
chmod +x "$INSTALL_DIR/pre-edit.sh" "$INSTALL_DIR/pre-edit-garageband.sh" "$UI_BIN"

python3 - "$TARGET_SCRIPT" "$UNSIGNED_SHORTCUT" <<'PYEOF'
import plistlib
import shlex
import sys
import uuid

target_script = sys.argv[1]
output_path = sys.argv[2]

run_uuid = str(uuid.uuid4()).upper()
notify_uuid = str(uuid.uuid4()).upper()

workflow = {
    "WFWorkflowMinimumClientVersionString": "900",
    "WFWorkflowMinimumClientVersion": 900,
    "WFWorkflowClientVersion": "2700.0.4",
    "WFWorkflowName": "Pre-Edit GarageBand",
    "WFWorkflowIcon": {
        "WFWorkflowIconStartColor": 4282601983,  # Purple
        "WFWorkflowIconGlyphNumber": 59746,      # Waveform / audio glyph
    },
    "WFWorkflowImportQuestions": [],
    "WFWorkflowTypes": ["MenuBar", "QuickActions"],
    "WFWorkflowInputContentItemClasses": [],
    "WFWorkflowActions": [
        {
            "WFWorkflowActionIdentifier": "is.workflow.actions.runshellscript",
            "WFWorkflowActionParameters": {
                "Script": shlex.quote(target_script),
                "Shell": "/bin/bash",
                "InputMode": "to stdin",
                "UUID": run_uuid,
            },
        },
        {
            "WFWorkflowActionIdentifier": "is.workflow.actions.notification",
            "WFWorkflowActionParameters": {
                "WFNotificationActionTitle": "Pre-Edit GarageBand",
                "WFNotificationActionBody": {
                    "Value": {
                        "attachmentsByRange": {
                            "{0, 1}": {
                                "OutputName": "Shell Script Result",
                                "OutputUUID": run_uuid,
                                "Type": "ActionOutput",
                            }
                        },
                        "string": "\ufffc",
                    },
                    "WFSerializationType": "WFTextTokenString",
                },
                "UUID": notify_uuid,
            },
        },
    ],
}

with open(output_path, "wb") as f:
    plistlib.dump(workflow, f, fmt=plistlib.FMT_BINARY)
PYEOF

shortcuts sign --mode anyone --input "$UNSIGNED_SHORTCUT" --output "$OUTPUT_SHORTCUT"
echo "Installed runtime to:    $INSTALL_DIR"
echo "Installed helper app:    $UI_APP"
echo "Created signed shortcut: $OUTPUT_SHORTCUT"
