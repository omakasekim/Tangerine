# Tangerine for macOS

**Tangerine** converts and processes files right where you are in Finder—no extra windows, no web uploads, 100% private and on-device.

---

## Features

* **Instant Radial Wheel**: Hold a modifier key while dragging files in Finder to summon an interactive radial wheel around your mouse cursor.
  * **`Shift`**: **Format Conversions** (PNG, JPG, WebP, HEIC, AVIF, TIFF, PDF, MP4, MP3, ICO, ICNS, CSV, TSV, JSON, JSONL, YAML, SVG, etc.)
  * **`Command`**: **File Tools** (Compress, Strip Metadata, Crop, Mute, Trim, Snapshot, Split, Merge, Extract)
  * **`Control`**: **File Actions** (AirDrop, Floating Shelf, Copy, Move, Copy Path, Terminal)
* **Two-Sided Donut (Flip Side)**: Press `Tab` or use mouse scroll wheel to flip the radial wheel between Side 1 (primary formats) and Side 2 (tools and actions) on the fly.
* **Watch Folders**: Automatically convert incoming files in designated directories with settling detection (ignores incomplete downloads, `.crdownload`, and Finder copying sentinels).
* **Recent Conversions & Undo**: Track completed conversion history in the Drop Zone window with one-click "Undo" that safely moves output files to the macOS Trash.
* **Direct Web Drag**: Drag images and URLs directly out of Chrome, Safari, Firefox, and Edge into Tangerine to automatically fetch and convert them.
* **Command-Line Interface (`tangerine-cli`)**: Full headless CLI built-in (`convert`, `tool`, `inspect`, `validate`, `watch`, `formats`, `version`) with structured `--json` output.
* **Tangerine Citrus Aesthetics**: Frosted glassmorphic wedges with Tangerine orange glow and polar hit-testing.
* **Tangerine Menu Bar Icon**: Custom menu bar icon styled after the citrus wheel with support for both vibrant orange and monochrome template modes.
* **Drop Zone / Simulator Window**: Test and use the radial wheel directly from the menu bar anytime, or manage Watch Folders and Recent Conversions.
* **Floating Shelf**: Pin a drawer to the screen edge to collect files and drag them into other apps.
* **Floating Progress HUD**: Notification card indicating conversion status with one-click "Reveal in Finder".

---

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

# Run headless file tools (compress, strip-metadata, crop-square, add-bg, split, merge, extract)
swift run tangerine-cli tool compress photo.png -o ./out --json
swift run tangerine-cli tool split document.pdf -o ./out --json
swift run tangerine-cli tool merge page1.pdf page2.pdf -o ./out --json

# Validate archives against Zip-Slip / Tar-Slip path traversal before extraction
swift run tangerine-cli validate archive.zip --json

# Watch a folder and automatically convert incoming files
swift run tangerine-cli watch ~/Downloads/Incoming --to pdf
```

---

## Building & Testing

### Build and test with Swift Package Manager
```bash
swift build
swift test
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test
python3 Scripts/verify_pipeline.py
```

### Build and package the macOS application bundle
```bash
./Scripts/build_app.sh
```

---

## Permissions

To enable global drag & modifier key monitoring while in Finder, grant **Accessibility** permission:
1. Open **System Settings > Privacy & Security > Accessibility**.
2. Enable **Tangerine**.
*(Alternatively, use the built-in **Drop Zone** window or `tangerine-cli` without Accessibility permissions).*
