# Changelog

All notable changes to Tangerine are documented in this file.

## [0.5.1] - 2027-01-02

### Security
- `PathGuard` checked every archive link by itself. A link that goes through another link of the archive (`a/b/c/u -> ../../..`, then `evil -> a/b/c/u/../../../etc/passwd`) could point outside the extraction folder. Links are now followed through each other, as the system does after extraction.
- Names that differ only in case or in the way an accent is stored are one file on a Mac disk, but were compared as different ones: `d/l -> ..` followed by `D/L/x -> ../..` was accepted. They are now compared as the disk does, and an archive that puts something else in the place of a link is refused.
- A TAR hard link to a symbolic link puts that link into another folder, where its target can leave the extraction folder. It is now checked there as well.
- Redaction boxes were placed by the size of the saved picture. When the picture was also cropped or got a background, the box missed the marked area. It now covers what was marked.

### Fixed: crashes
- Subtitles: a time without seconds (`00:00:.`) or with a huge number ended the app. Such lines are skipped.
- YAML: thousands of nested brackets or dashes ended the app. More than 256 levels are refused with the line number.
- YAML: numbers beyond 1e127, such as `1e200`, became `NaN`, which JSON cannot hold.

### Fixed: wrong results
- SRT and ASS to VTT: `&`, `<` and `>` are escaped, since players drop what looks like a tag (`I <3 you`). `<font>` and `{\an8}` are removed there and in TXT.
- VTT to SRT and TXT: voice and class tags are removed, and `&amp;` becomes `&`.
- ASS: drawing commands no longer appear as text, `\h` is a space, and cues are written in the order of their times.
- CSV and TSV: a row whose only cell is empty was dropped.
- YAML: an empty line inside a plain text is a line break. A long inline list took time with the square of its length: 20,000 entries needed over a minute and now take under a second.
- Markdown: stars inside `code` stay, and `5 * 3 * 2` is no longer emphasis.
- DXF: blocks were drawn once at the place of their definition instead of where the drawing puts them, with their scale and rotation. Mirrored objects, rounded polyline corners, full-circle arcs and long MTEXT are drawn too, and MTEXT no longer shows its formatting codes.

## [0.5.0] - 2026-12-24

### Fixed: lost or damaged files
- Watch folders with "move originals" put the original in the Trash even when its conversion had failed. It now moves only after every result was saved.
- Results are written to a hidden folder and moved into place in one step. A failed or cancelled conversion no longer leaves a partial file or destroys an earlier result, and `--overwrite` can no longer replace an original or another result of the same batch. A snapshot no longer replaces an existing `_snapshot.png`.
- Redaction boxes were saved upside down and, on rotated photos, in the wrong place, so the marked area stayed readable.
- Failures were shown as success: damaged and cut off images, locked PDFs, unreadable documents (blank PDF), unreadable merge inputs (crash), empty drawings (a placeholder picture), and tools that did nothing.

### Fixed: wrong or degraded results
- Cut off PNG, JPG, BMP and GIF files are recognised by their own structure. macOS reports many of them as complete, and some intact JPGs with full colour resolution (4:4:4) as damaged.
- Photos lost their rotation, date, camera data and location; transparency turned black in JPG; multi-page TIFFs lost all pages but the first; large images were cut off in PDFs; ICO and ICNS failed for most sizes; PSD and similar were saved as PNG under the wrong extension.
- Strip Metadata did nothing for PDF, video and audio, and lost the rotation of photos. It now covers all of them and checks images and PDFs.
- MP3, WAV, FLAC, OGG, Opus, AIFF, WMA, AAC, MKV, WebM, AVI and WMV files were MP4 data under another name. They are now real. Surround channels and 24-bit sound are kept, MOV and MP4 are repacked without quality loss, muted videos keep their rotation, compressed videos keep their size, and GIFs play at the right speed.
- PDF: compressing turned text into 72 dpi pictures; rotated and cropped pages were drawn wrongly.
- CSV files with Windows line endings became a single row, and repeated, unnamed or extra columns were dropped. JSON, JSONL and YAML lost nested lists, types and lines that are not objects. Text in Korean, UTF-16 and other encodings became empty.
- Converting an archive packed the archive itself instead of its contents. File names starting with `@`, and non-English names in TAR files when started from Finder, now work. New EPUB files follow the format, and EPUB files can be read.
- An output folder that did not exist yet was refused below `/private`, `/tmp` and `/var`.
- Converting an ISO image, or any archive with write-protected folders, left a hidden folder behind.
- Media tools ignored the output folder. The command line changed the settings and watch rules of the app, and skipped unknown options and files starting with a dash without a word.

### Fixed: bundled helpers
- The bundled `ffmpeg` and `cwebp` stopped at launch (signal 5): they were signed for a sandboxed app, which Tangerine is not. They are signed without those entitlements now, and the build signs them for what the app is and checks that they start. MP3, WMA, OGG, Opus, MKV, AVI, WMV and WebP work without Homebrew.
- WebP works with a `cwebp` built without PNG support, such as the bundled one. OGG failed with an `ffmpeg` without libvorbis. MKV, WebM and WMV videos can become GIFs.
- A helper that cannot start is reported with its path and signal instead of being skipped silently, and one that does not answer within 30 seconds no longer holds up the app.
- `build_app.sh` could produce an app with an invalid signature: the command line tool inside carried the requirement of the app. It is signed separately now, and the script checks the result.

### Security
- A TAR link whose name contains ` -> ` could hide a target outside the folder, and archive listings that were not UTF-8 counted as empty and safe. HTML files no longer load remote content.

### Added
- Text recognition for scanned PDFs, SVG to PDF and PNG, DXF to PNG, extraction of 7Z, RAR, ISO, CAB and single GZ and BZ2 files, `--start` and `--end` for trim, `-o` for watch, and tags, length and location of video and audio in the inspector.

### Changed
- Tools and formats that never worked are gone from the menus: speed, split, crop and redact for video; normalize, visualize, channels and bleep; organize; and conversions of fonts, 3D models, maps, slides and Excel files, which can be packed as ZIP.
- WebM needs an installed `ffmpeg` (`brew install ffmpeg`); the bundled one has no VP9 encoder. `.ogg` files hold Opus when no `ffmpeg` with libvorbis is installed.
- `tangerine-cli formats` and Settings > Formats & Quality list what is not available on this Mac and why.

### Tests
- The suites no longer show the wheel, play a sound or clear the conversion history of the person running them.

## [0.4.0] - 2026-12-22

### Security
- `PathGuard` resolved TAR hard link targets from the hard link's own directory, like a symlink. A hard link target is another member path, and `tar` resolves it from the archive root, so `a/b/h link to ../secret.txt` (outside the root) and `a/b/c/h link to a/../../etc/passwd` passed validation. `tar` itself then refused the `..` member, but only after extracting the members before it. Hard link targets are now resolved from the archive root with the same checks (no absolute paths, backslashes, control bytes, or climbing above the root), and a hard link whose target passes through another link member (`d/up -> ..`, then `h link to d/up/x`) is rejected. A hard link to a symlink member itself is still allowed.
- `PathGuard.validateArchiveEntryPaths` gained an overload taking `(path, linkTarget, isHardLink)`; the existing `(path, linkTarget)` form treats every link as a symlink, as before.

### Tests
- `TarHardlinkGuardTests` (7 XCTest cases) builds hostile hard links with a small ustar writer, plus a real `tar -c` archive with a deep hard link that must pass and extract. 3 of the 6 archive cases failed on 0.3.2. 67 -> 74 XCTest, 8 Swift Testing.
- App bundle version `0.4.0` (build 6).

## [0.3.2] - 2026-12-22

### Fixed
- The 0.3.1 fix was based on a wrong diagnosis: the Swift Testing plugin directory does exist on Xcode 26.6, and `swift test` still failed there with `error: unexpected input file` after compiling the tests. `Package.swift` now adds its Xcode plugin and framework search flags only when `DEVELOPER_DIR` is not set, the Command Line Tools case they exist for. With `DEVELOPER_DIR` pointing at Xcode the package builds with no extra flags. CI sets `DEVELOPER_DIR`. Verified locally both ways: Xcode (`DEVELOPER_DIR` set) and Command Line Tools (unset).
- App bundle version `0.3.2` (build 5).

## [0.3.1] - 2026-12-22

### Fixed
- `swift test` failed on Xcode installs without a separate `usr/lib/swift/host/plugins/testing` directory (for example Xcode 26.6 on GitHub's macOS runners) with `error: unexpected input file`, because `Package.swift` always passed that path to `-plugin-path`. The flag is now added only when the directory exists.
- App bundle version `0.3.1` (build 4).

## [0.3.0] - 2026-12-22

### Security
- `PathGuard.validateArchive` never looked at symlink members in ZIP archives (only their names), while `ditto -x -k` restores them as real symlinks. A ZIP holding `up -> ../../outside` or `passwd -> /etc/passwd` passed validation and the escaping link was written into the extraction folder. ZIP symlink members are now identified from `zipinfo -s` and their stored targets read back with `unzip -p`, then checked like TAR links. Inspection fails closed if symlinks are present but cannot be matched to member names or read.
- `PathGuard.validateArchiveEntryPaths` now rejects any member nested beneath a link member, closing a link-chaining bypass (`d/l -> ..`, then `d/l/x -> ..`).

### Changed
- CI now builds the Swift package and runs the test suites on macOS.
- Marked the bundled ExifTool distribution (`Resources/ExifTool`) as vendored so GitHub reports the repository language as Swift instead of Perl.
- App bundle version `0.3.0` (build 3) in `Scripts/build_app.sh`.

### Tests
- Added `ZipSymlinkGuardTests` (5 tests: escaping and absolute ZIP symlinks rejected, extraction refused before writing, contained ZIP symlinks with wildcard characters in names still allowed, link chaining rejected). 67 XCTest + 8 Swift Testing tests pass.

## [0.2.0] - 2026-11-20

### Added
- `PathGuard` security module (`Sources/Utils/PathGuard.swift`): filename component sanitization (stripping NUL/control bytes, neutralizing path separators and leading hyphens/dots, bounding UTF-8 byte length), strict output directory containment verification, and pre-extraction archive member inspection blocking Zip-Slip, Tar-Slip, absolute paths, and escaping symlinks.
- Headless batch execution engine (`ConversionEngine.runHeadlessConvert` and `ConversionEngine.runHeadlessTool`) producing `Codable` `ConversionBatchReport` and `ConversionFileResult` telemetry (per-file input/output byte counts, duration in milliseconds, output paths, and structured error diagnostics).
- Expanded `tangerine-cli` subcommands (`tool`, `inspect`, `validate`, `version`) and `--json`, `--overwrite`, `--strip-metadata` flags across headless operations.
- Multi-page PDF to multi-page TIFF export at configurable DPI (`72..600`) and HTML entity escaping in `PDFProcessor`.
- RFC 4180 compliant CSV/TSV delimited table parser and serializer with bidirectional conversions across `CSV`, `TSV`, `JSON`, `JSONL`, and `YAML` in `DocumentProcessor`.
- Advanced subtitle cue parser supporting `ASS`/`SSA` (`Dialogue:` events and override tag stripping), `SRT`, and `VTT` (including cue setting stripping) in `DocumentProcessor`.
- Native CAD `DXF` entity parser (`LINE`, `CIRCLE`, `ARC`, `LWPOLYLINE`, `TEXT`, `MTEXT`) with vector `SVG` and `PDF` rendering in `DocumentProcessor`.
- Automated `V020UpgradeTests` covering `PathGuard` traversal defenses, structured data round-trips, subtitle parsing, DXF rendering, multi-page TIFF export, and headless batch execution under both `XCTest` and Swift `Testing`.

### Changed
- Bumped version constant `TangerineVersion.current` and bundle metadata to `0.2.0`.
- Updated `ArchiveProcessor`, `ImageProcessor`, `PDFProcessor`, and `DocumentProcessor` to support explicit `outputDirectory` and `overwrite` parameters while preserving existing public method signatures.
- Made `FileMetadataItem` and `FileMetadataRecord` conform to `Codable` and `Equatable` for JSON serialization.
- Updated `Package.swift` to automatically configure macOS platform plugin and framework search paths when Xcode is installed alongside Command Line Tools.

## [0.1.0] - 2026-11-04

### Added
- Initial release of Tangerine for macOS with interactive radial conversion wheel, file tools, file actions, watch folders, conversion history with undo, and `tangerine-cli`.
