# Compress Audio

Compress dynamic range and normalize loudness, then encode to a 128 kbps MP3 with metadata and cover art.

## Requirements
- `ffmpeg` and `ffprobe` available in your PATH
- Cover image: `amerikapodden2-2000.jpg`. The path is relative to the current directory, so run the script from this directory.

## Usage
```
./compress-audio.sh input.wav output.mp3 [target_lufs]
```

`target_lufs` defaults to `-19`.

The script will:
- Prompt for the episode title at the start of the run
- Compress with `acompressor=threshold=-21dB:ratio=3:attack=10:release=100`
- Measure loudness of the compressed audio with the `loudnorm` analysis pass (integrated loudness, loudness range, true peak)
- Normalize to the target loudness, with a true peak limit of `-1.5 dBTP` and a loudness range target of `11 LU`, preserving the input sample rate and channels:
  - If one gain change is enough (loudnorm linear mode), apply that gain with `volume`. This skips the slow second `loudnorm` pass.
  - Otherwise run the second `loudnorm` pass in dynamic mode.
- Encode to MP3 at 128 kbps with ID3v2.3 tags:
  - title: the episode title
  - artist: `Amerikapodden`
  - date: the current year
- Embed `amerikapodden2-2000.jpg` as the cover image

## Example
```
./compress-audio.sh input.wav output.mp3 -19
```

# Pre-Edit

Strip long silences, compress, and normalize a WAV file before editing.

## Requirements
- `ffmpeg` 7.0 or newer available in your PATH

## Usage
```
./pre-edit.sh input.wav
```

The script will:
- Find silences longer than 1.2 seconds with `silencedetect`. The threshold is `-30dB`.
- Shorten each long silence to 1.2 seconds, including leading and trailing silence. Each cut in the middle of the file gets a 10 ms crossfade.
- Compress with `acompressor=threshold=-21dB:ratio=3:attack=10:release=100`
- Measure and normalize to `-19 LUFS` in the same way as `compress-audio.sh`
- Write the result next to the source file as `<name>-stripped.wav` (WAV, preserving the input audio codec, sample rate, and channels/channel layout)
- Report how many seconds of audio were removed

## Example
```
./pre-edit.sh episode.wav
```

# GarageBand Shortcut

Run `pre-edit.sh` on the audio in your currently open GarageBand project, remove the original region, and drop the processed WAV onto Track 1 at bar 1.

## Files
- `Pre-Edit GarageBand.shortcut` — signed Apple Shortcut ready to import
- `pre-edit-garageband.sh` — extracts the newest recording from `<project>.band/Media/Audio Files/`, converts AIFF/CAF to WAV if needed (preserving mono/stereo, sample rate, and bit depth), runs `pre-edit.sh`, saves `<project>-stripped.wav` next to the `.band` project, and replaces the audio in GarageBand
- `garageband-ui.swift` — macOS Accessibility and native drag-and-drop helper (compiled into `GarageBandPreEdit.app` so it gets its own clean permission entry)
- `build-shortcut.sh` — installs the runtime scripts and `GarageBandPreEdit.app` to `~/.local/share/process_audio` (outside `~/Documents` so macOS TCC doesn't block Shortcuts) and regenerates/signs `Pre-Edit GarageBand.shortcut`

## Setup
1. Double-click `Pre-Edit GarageBand.shortcut` to add it to Apple Shortcuts (if you update the scripts later, run `./build-shortcut.sh` to refresh `~/.local/share/process_audio`).
2. Run **Pre-Edit GarageBand** once with GarageBand open: macOS will prompt for **GarageBandPreEdit** and add it to **System Settings > Privacy & Security > Device Control and Data Access** *(called **Accessibility** on older macOS)*. Toggle **GarageBandPreEdit** on (or add `~/.local/share/process_audio/GarageBandPreEdit.app` manually with **`+`**).
3. If you save GarageBand `.band` projects inside `~/Documents`, `~/Desktop`, or `~/Downloads`, also enable **Shortcuts** under **System Settings > Privacy & Security > Full Disk Access**.
4. In **Shortcuts > Settings > Advanced**, enable **Allow Running Scripts** if prompted.
5. *(Optional)* Add a button for it to Control Center or the menu bar: open **Control Center** → **Edit Controls** → **Shortcuts** → **Run Shortcut** (choose **Pre-Edit GarageBand**) and drag it to the menu bar, or run it via **Spotlight** (`Cmd+Space`).

## Usage
1. Record your track in GarageBand and make sure the project has been saved at least once (`Cmd+S`).
2. Run **Pre-Edit GarageBand** from Spotlight (`Cmd+Space`), Control Center / menu bar, a keyboard shortcut, or the Shortcuts app.
3. The shortcut saves the project, processes the recorded audio, replaces the region in GarageBand at bar 1, saves again, and shows a notification with how much silence was stripped.
