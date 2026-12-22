# Changelog

All notable changes to Tangerine are documented in this file.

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
