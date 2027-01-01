# Tangerine for macOS

**Tangerine** converts and processes files right where you are in Finder—no extra windows, no web uploads, 100% private and on-device.

---

## Features

* **Instant Radial Wheel**: Hold a modifier key while dragging files in Finder to summon an interactive radial wheel around your mouse cursor.
  * **`Shift`**: **Format Conversions** (PNG, JPG, HEIC, AVIF, TIFF, PDF, MP4, ICO, ICNS, CSV, TSV, JSON, JSONL, YAML, WebP, MP3, SVG, etc.; see [Formats](#formats))
  * **`Command`**: **File Tools** (Compress, Metadata, Crop, Annotate, Redact, Mute, Trim, Snapshot, Split, Merge, Extract)
  * **`Control`**: **File Actions** (AirDrop, Floating Shelf, Copy, Move, Copy Path, Terminal)
* **Two-Sided Donut (Flip Side)**: Press `Tab` or use mouse scroll wheel to flip the radial wheel between Side 1 (primary formats) and Side 2 (tools and actions) on the fly.
* **Your originals stay safe**: Every result is finished in a hidden folder first and then moved to its name in one step. See [What happens to your files](#what-happens-to-your-files).
* **Watch Folders**: Automatically convert incoming files in designated directories with settling detection (ignores incomplete downloads, `.crdownload`, and Finder copying sentinels). Originals move to the Trash only if you ask for it, and only after the result was saved.
* **Recent Conversions & Undo**: Track completed conversion history in the Drop Zone window with one-click "Undo" that safely moves output files to the macOS Trash.
* **Direct Web Drag**: Drag images and URLs directly out of Chrome, Safari, Firefox, and Edge into Tangerine to automatically fetch and convert them.
* **Command-Line Interface (`tangerine-cli`)**: Full headless CLI built-in (`convert`, `tool`, `inspect`, `validate`, `watch`, `formats`, `version`) with structured `--json` output.
* **Tangerine Citrus Aesthetics**: Frosted glassmorphic wedges with Tangerine orange glow and polar hit-testing.
* **Tangerine Menu Bar Icon**: Custom menu bar icon styled after the citrus wheel with support for both vibrant orange and monochrome template modes.
* **Drop Zone / Simulator Window**: Test and use the radial wheel directly from the menu bar anytime, or manage Watch Folders and Recent Conversions.
* **Floating Shelf**: Pin a drawer to the screen edge to collect files and drag them into other apps.
* **Floating Progress HUD**: Notification card indicating conversion status with one-click "Reveal in Finder".

---

## What happens to your files

* An original is never changed, replaced or deleted. This holds with `--overwrite` too, which only replaces results of earlier runs.
* A name that is already taken gets a number (`photo_1.jpg`). Two inputs with the same name never replace each other's result.
* A conversion that fails, is cancelled or gives an empty file leaves nothing behind and is reported as failed. Damaged, cut off and password protected files are failures, not blank results.
* **Photos** are turned upright and keep their colour profile, resolution, date, camera data and location. Transparency becomes white in JPG and BMP, which cannot store it. A TIFF with several pages becomes one file per page, or one PDF. Animations become a still picture, except in GIF, TIFF and PDF.
* **Strip Metadata** covers images, PDF, video and audio. It removes location, dates, camera and author data, checks images and PDFs before saving, and leaves the picture or sound itself untouched where the format allows it. Bookmarks of a PDF are not carried over. Other kinds of files are refused.
* **Compress** never gives a larger file: if nothing can be saved, the copy holds the original data. PDF text stays text, and video keeps its dimensions (HEVC).
* **Trim** in the wheel keeps the first 10 seconds; use `--start` and `--end` on the command line for other parts. Cuts do not re-encode, so they can be off by a moment.
* **Web pages** (`.html`) are converted without loading remote pictures, styles or scripts.

## Formats

| From | To |
| --- | --- |
| Images (also PSD, RAW, JPEG 2000 and others macOS reads) | JPG, PNG, HEIC, TIFF, AVIF, BMP, PDF, ICO, ICNS, WebP |
| Video | MP4, MOV, GIF (up to 800 px, 10 frames per second), MKV, AVI, WMV, MP3, WebM (1) |
| Audio | M4A, WAV, FLAC, AIFF, AAC, MP3, WMA, OGG (2), Opus |
| PDF | JPG, PNG, TIFF as displayed; DOCX, EPUB, TXT, MD, HTML as text only (scans are read with on-device text recognition) |
| TXT, MD, HTML, RTF, DOCX, DOC, ODT, EPUB | PDF, DOCX, HTML, TXT, MD, EPUB, RTF |
| CSV, TSV, JSON, JSONL, YAML | each other, and PDF as plain text |
| SRT, VTT, ASS, SSA | SRT, VTT, TXT |
| SVG | PDF, PNG |
| DXF (lines, circles, arcs, light polylines, text, dimensions and placed blocks; other entities are not drawn) | SVG, PDF, PNG |
| ZIP, TAR, GZ, BZ2, XZ, 7Z, RAR, ISO, CAB | ZIP, TAR, TAR.GZ (archives are repacked) |
| Folders and everything else | ZIP |

1. WebM needs an `ffmpeg` with VP9, which the bundled copy does not have: `brew install ffmpeg`.
2. `.ogg` files hold Vorbis if an installed `ffmpeg` has libvorbis, and Opus otherwise. Opus with more than two channels needs an `ffmpeg` with libopus (`brew install ffmpeg`).

Tangerine brings its own `ffmpeg` and `cwebp` for the formats macOS cannot write or read. They run on Apple silicon; on an Intel Mac install them with `brew install ffmpeg webp`. The wheel hides formats that are not available. **Settings > Formats & Quality** and `tangerine-cli formats` list them with the reason, including a helper that does not start.

YAML with anchors, tags or several documents is refused instead of being read incompletely.

---

## What's New in 0.5.1

* **Archive links**: a link that left the extraction folder by going through a second link, or through a name that differs only in upper and lower case, was accepted. Such archives are now refused.
* **Redaction**: on a picture that was also cropped or given a background, the black box landed beside the marked area and left it readable.
* **No crashes**: a damaged time in a subtitle file, deeply nested YAML and very large YAML numbers ended the app.
* **Correct results**: subtitles keep `&` and `<`, tables keep rows with an empty cell, and DXF drawings show blocks where they are placed and rounded corners round.

## What's New in 0.5.0

* **No lost files**: watch folders moved an original to the Trash even when its conversion had failed. Results are now saved in one step, and an original only moves after that.
* **Damaged files are refused**: cut off PNG, JPG, BMP and GIF files, locked PDFs and unreadable documents used to count as converted.
* **Real formats**: MP3, WAV, FLAC, OGG, MKV and other targets were MP4 data under another name. The bundled `ffmpeg` and `cwebp` start again, so most formats work without Homebrew.
* **Redaction and metadata**: redaction boxes cover the marked area, and Strip Metadata works for PDF, video and audio.

## What's New in 0.4.0

* **TAR hard link check from the archive root**: a hard link's target names another member, and `tar` resolves it from the archive root. `PathGuard` used to resolve it from the hard link's own folder, so `a/b/h link to ../secret.txt` passed. Hard link targets are now resolved from the root with the same escape checks, and a hard link that reaches through another link member is rejected.

## What's New in 0.3.2

* **Builds on more Xcode versions**: `swift test` works with `DEVELOPER_DIR` pointing at any full Xcode (including Xcode 26.6, where it used to fail with `unexpected input file`) as well as with the Command Line Tools selected.

## What's New in 0.3.0

* **ZIP symlink escape fix**: `PathGuard.validateArchive` only checked symlink targets for TAR archives. ZIP members were checked by name only, so `ditto -x -k` would restore a ZIP symlink such as `up -> ../../outside` or `passwd -> /etc/passwd` into the extraction folder. ZIP symlink members are now read back (`zipinfo -s` plus the stored target) and get the same escape checks as TAR links; extraction is refused before anything is written.
* **Links under links**: an archive member nested beneath another link member (for example `d/l -> ..` followed by `d/l/x -> ..`) is now rejected for both ZIP and TAR.
* **CI**: the pipeline now builds the package and runs the XCTest and Swift Testing suites on macOS.

## What's New in 0.2.0

* **Headless CLI & Structured JSON Output (`--json`)**:
  * Added `tool`, `inspect`, `validate`, and `version` subcommands to `tangerine-cli`, plus `--json`, `--overwrite`, and `--strip-metadata` flags.
  * Added `ConversionEngine.runHeadlessConvert` and `ConversionEngine.runHeadlessTool` returning `Codable` `ConversionBatchReport` payloads with per-file input/output byte counts and execution duration.
* **Archive & Path Security Hardening (`PathGuard`)**:
  * Pre-extraction inspection for ZIP, TAR, and `.tar.gz` archives blocks Zip-Slip (`../`), Tar-Slip, absolute paths, symlink targets escaping the extraction root (resolved from the link's folder), and TAR hard link targets escaping it (resolved from the archive root).
  * Filename component sanitization strips NUL/control characters, neutralizes leading hyphens and path separators, enforces UTF-8 byte limits, and verifies destination directory containment.
* **Expanded Format & Engine Support**:
  * **Structured Data**: RFC 4180 CSV/TSV parser and serializer supporting quoted delimiters and escaped quotes with cross-conversion between `CSV`, `TSV`, `JSON`, `JSONL`, and `YAML`.
  * **Subtitles**: Full cue parser and converter across `ASS`/`SSA` (with override tag stripping), `SRT`, `VTT`, and plain `TXT`.
  * **CAD (`DXF`)**: Native parser for `LINE`, `CIRCLE`, `ARC`, `LWPOLYLINE`, and `TEXT`/`MTEXT` entities rendering vector `SVG` and `PDF` output.
  * **Multi-Page TIFF & Safe HTML Export**: `PDFProcessor` exports multi-page TIFF images at configurable DPI (`72..600`) and escapes HTML entities during PDF-to-HTML conversion.

---

## Command-Line Interface (`tangerine-cli`)

Tangerine includes a native CLI (`tangerine-cli`, linked as `~/.local/bin/tangerine` when installed via `Scripts/build_app.sh`):

```bash
# Check CLI version in JSON format
swift run tangerine-cli version --json

# List all supported categories and target formats
swift run tangerine-cli formats
swift run tangerine-cli formats --json

# Inspect file category, valid conversion targets, and metadata
swift run tangerine-cli inspect Resources/MenuBarIcon.png --json

# Convert files with quality, metadata stripping, output directory, and JSON report
swift run tangerine-cli convert photo.png --to jpg --quality 85 --strip-metadata -o ./out --json
swift run tangerine-cli convert document.pdf --to tiff --dpi 300 -o ./out --json

# Run headless file tools (compress, strip-metadata, crop-square, add-bg, split, merge, extract, mute, snapshot, trim)
swift run tangerine-cli tool compress photo.png -o ./out --json
swift run tangerine-cli tool split document.pdf -o ./out --json
swift run tangerine-cli tool trim clip.mp4 --start 5 --end 20 -o ./out
swift run tangerine-cli tool merge page1.pdf page2.pdf -o ./out --json

# Validate archives against Zip-Slip / Tar-Slip path traversal before extraction
swift run tangerine-cli validate archive.zip --json

# Watch a folder and automatically convert incoming files
swift run tangerine-cli watch ~/Downloads/Incoming --to pdf -o ./out

# File names that start with a dash go after --
swift run tangerine-cli convert --to jpg -- -photo.png
```

Unknown options and unusable values are errors, and the command line never changes the settings of the app.

---

## Building & Testing

### Build and test with Swift Package Manager
```bash
swift build
# Runs all tests. With only the Command Line Tools selected, `swift test` skips the XCTest suites without saying so.
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test
python3 Scripts/verify_pipeline.py
```

### Build and package the macOS application bundle
```bash
./Scripts/build_app.sh
```

The build is not sandboxed. `Scripts/sign_app.sh` signs the bundled `ffmpeg` and `cwebp` to match and checks that they start. For a sandboxed build, set `APP_ENTITLEMENTS` to the entitlements file of the app; the helpers then get the entitlements a sandboxed app needs.

---

## Permissions

To enable global drag & modifier key monitoring while in Finder, grant **Accessibility** permission:
1. Open **System Settings > Privacy & Security > Accessibility**.
2. Enable **Tangerine**.
*(Alternatively, use the built-in **Drop Zone** window or `tangerine-cli` without Accessibility permissions).*
