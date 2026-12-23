import Foundation
import AppKit
import TangerineKit

struct FormatCategoryEntry: Codable, Sendable {
    let category: String
    let targets: [String]
}

struct FormatsReport: Codable, Sendable {
    let version: String
    let categories: [FormatCategoryEntry]
    /// Formats that cannot be written on this Mac, with the reason.
    let unavailable: [String: String]
    /// Helpers that are present but do not start.
    let helperProblems: [String]
}

struct FileInspectionEntry: Codable, Sendable {
    let path: String
    let exists: Bool
    let category: String
    let `extension`: String
    let validTargets: [String]
    let title: String
    let author: String
    let copyright: String
    let description: String
    let metadata: [FileMetadataItem]
    let archiveSafe: Bool?
    let archiveValidationError: String?
}

struct InspectionReport: Codable, Sendable {
    let version: String
    let files: [FileInspectionEntry]
}

struct ArchiveValidationEntry: Codable, Sendable {
    let path: String
    let valid: Bool
    let error: String?
}

struct ArchiveValidationReport: Codable, Sendable {
    let version: String
    let totalArchives: Int
    let validCount: Int
    let invalidCount: Int
    let archives: [ArchiveValidationEntry]
}

struct VersionReport: Codable, Sendable {
    let name: String
    let version: String
}

func emitJSON<T: Encodable>(_ value: T) {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    if let data = try? encoder.encode(value),
       let text = String(data: data, encoding: .utf8) {
        print(text)
    }
}

@MainActor
func printHelp() {
    print("""
    Tangerine CLI v\(TangerineVersion.current) - Native macOS File Converter & Tool Suite

    USAGE:
      tangerine-cli <command> [options]

    COMMANDS:
      convert <files...> --to <format>   Convert one or more files to target format
      tool <name> <files...>             Run a file tool (compress, strip-metadata, crop-square,
                                         add-bg, split, merge, extract, mute, snapshot, trim)
      inspect <files...>                 Inspect file category, valid targets, and metadata
      validate <archives...>             Validate archives against path traversal and symlink escapes
      watch <folder> --to <format>       Watch a folder and automatically convert incoming files
      formats                            List all supported categories and target formats
      version                            Print version information
      help                               Show this help message

    OPTIONS:
      --quality <1-100>                  Image compression quality (default: 88)
      --dpi <72-600>                     PDF rasterization resolution DPI (default: 300)
      -o, --output <dir>                 Output directory for converted/processed files
      --overwrite                        Overwrite existing destination files
      --strip-metadata                   Strip EXIF/GPS/XMP metadata during image conversion
      --move-originals                   Move source files to Trash after watch conversion
      --start <seconds>                  Start of the part kept by the trim tool (default: 0)
      --end <seconds>                    End of the part kept by the trim tool (default: 10)
      --json                             Emit machine-readable JSON output
      --                                 Treat everything after it as file names

    EXAMPLES:
      tangerine-cli convert photo.heic --to jpg --quality 85 --strip-metadata
      tangerine-cli convert doc.pdf --to tiff --dpi 300 -o ./out --json
      tangerine-cli tool split multi.pdf -o ./pages --json
      tangerine-cli tool merge page1.pdf page2.pdf -o ./merged
      tangerine-cli inspect sample.png --json
      tangerine-cli validate bundle.zip --json
      tangerine-cli formats --json
    """)
}

@MainActor
func runVersion(jsonMode: Bool) {
    if jsonMode {
        emitJSON(VersionReport(name: "tangerine-cli", version: TangerineVersion.current))
    } else {
        print("tangerine-cli \(TangerineVersion.current)")
    }
}

@MainActor
func runFormats(jsonMode: Bool) {
    let entries = FileCategory.allCases.map { category in
        FormatCategoryEntry(
            category: category.rawValue,
            targets: ConversionMatrix.validTargets(for: category)
        )
    }
    let unavailable = HelperTools.unavailableFormats
    if jsonMode {
        emitJSON(FormatsReport(version: TangerineVersion.current, categories: entries,
                               unavailable: Dictionary(uniqueKeysWithValues: unavailable.map { ($0.format, $0.reason) }),
                               helperProblems: HelperTools.problems))
    } else {
        print("Supported Formats by Category (v\(TangerineVersion.current)):")
        print("---------------------------------------------")
        for entry in entries {
            print("* \(entry.category): \(entry.targets.joined(separator: ", "))")
        }
        if !unavailable.isEmpty {
            print("\nNot available on this Mac:")
            unavailable.forEach { print("* \($0.format): \($0.reason)") }
        }
        if !HelperTools.problems.isEmpty {
            print("\nHelpers that do not start:")
            HelperTools.problems.forEach { print("* \($0)") }
        }
    }
}

struct ParsedCLIOptions {
    var targetFormat: String?
    var filePaths: [String] = []
    var engine = HeadlessConversionOptions()
    var moveOriginals: Bool = false
    var jsonMode: Bool = false
}

func usageError(_ message: String) -> Never {
    fputs("Error: \(message)\n", stderr)
    exit(1)
}

/// Unknown options and unusable values stop the command: ignoring them would convert files with
/// settings nobody asked for, or skip a file whose name starts with a dash without a word.
func parseCommonOptions(args: [String], startIndex: Int) -> ParsedCLIOptions {
    var opts = ParsedCLIOptions()
    var i = startIndex
    var onlyFiles = false

    func value(_ option: String) -> String {
        i += 1
        guard i < args.count else { usageError("\(option) needs a value") }
        return args[i]
    }
    func number(_ option: String, _ range: ClosedRange<Double>) -> Double {
        let text = value(option)
        guard let parsed = Double(text), range.contains(parsed) else {
            usageError("\(option) must be a number from \(Int(range.lowerBound)) to \(Int(range.upperBound)), not '\(text)'")
        }
        return parsed
    }

    while i < args.count {
        let arg = args[i]
        if onlyFiles || !arg.hasPrefix("-") || arg == "-" {
            opts.filePaths.append(arg)
        } else {
            switch arg {
            case "--": onlyFiles = true
            case "--to": opts.targetFormat = value(arg).lowercased()
            case "--quality": opts.engine.quality = max(0.05, number(arg, 1...100) / 100.0)
            case "--dpi": opts.engine.dpi = number(arg, 72...600)
            case "--start": opts.engine.trimStart = number(arg, 0...1_000_000)
            case "--end": opts.engine.trimEnd = number(arg, 0...1_000_000)
            case "-o", "--output":
                opts.engine.outputDirectory = URL(fileURLWithPath: (value(arg) as NSString).expandingTildeInPath)
            case "--overwrite": opts.engine.overwrite = true
            case "--strip-metadata": opts.engine.stripMetadata = true
            case "--move-originals": opts.moveOriginals = true
            case "--json": opts.jsonMode = true
            default: usageError("Unknown option '\(arg)'. Put -- before file names that start with a dash.")
            }
        }
        i += 1
    }
    return opts
}

@MainActor
func runConvert(args: [String]) async {
    let opts = parseCommonOptions(args: args, startIndex: 1)

    guard let targetExt = opts.targetFormat, !targetExt.isEmpty else {
        fputs("Error: Missing target format. Usage: tangerine-cli convert <files...> --to <format>\n", stderr)
        exit(1)
    }

    guard !opts.filePaths.isEmpty else {
        fputs("Error: No input files specified.\n", stderr)
        exit(1)
    }

    let urls = opts.filePaths.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }

    if !opts.jsonMode {
        print("Converting \(urls.count) file(s) to \(targetExt.uppercased())...")
    }

    let report = await ConversionEngine.runHeadlessConvert(
        urls: urls,
        toExtension: targetExt,
        options: opts.engine
    )

    if opts.jsonMode {
        emitJSON(report)
    } else {
        for item in report.results {
            if item.success {
                print("  [OK] \(item.source) -> \(item.outputs.joined(separator: ", "))")
            } else {
                fputs("  [FAIL] \(item.source): \(item.error ?? "Unknown error")\n", stderr)
            }
        }
        print("Completed: \(report.succeededCount)/\(report.totalInputFiles) succeeded (\(String(format: "%.1f", report.totalDurationMs)) ms).")
    }

    if report.failedCount > 0 {
        exit(1)
    }
}

@MainActor
func runTool(args: [String]) async {
    guard args.count >= 2 else {
        fputs("Error: Missing tool name. Usage: tangerine-cli tool <name> <files...> [options]\n", stderr)
        exit(1)
    }
    let toolName = args[1].lowercased()
    let opts = parseCommonOptions(args: args, startIndex: 2)

    guard !opts.filePaths.isEmpty else {
        fputs("Error: No input files specified for tool '\(toolName)'.\n", stderr)
        exit(1)
    }

    let urls = opts.filePaths.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }

    if !opts.jsonMode {
        print("Running tool '\(toolName)' on \(urls.count) file(s)...")
    }

    let report = await ConversionEngine.runHeadlessTool(
        toolName: toolName,
        urls: urls,
        options: opts.engine
    )

    if opts.jsonMode {
        emitJSON(report)
    } else {
        for item in report.results {
            if item.success {
                print("  [OK] \(item.source) -> \(item.outputs.joined(separator: ", "))")
            } else {
                fputs("  [FAIL] \(item.source): \(item.error ?? "Unknown error")\n", stderr)
            }
        }
        print("Completed: \(report.succeededCount) succeeded, \(report.failedCount) failed (\(String(format: "%.1f", report.totalDurationMs)) ms).")
    }

    if report.failedCount > 0 {
        exit(1)
    }
}

@MainActor
func runInspect(args: [String]) {
    let opts = parseCommonOptions(args: args, startIndex: 1)
    guard !opts.filePaths.isEmpty else {
        fputs("Error: No files specified for inspect.\n", stderr)
        exit(1)
    }

    var entries: [FileInspectionEntry] = []
    var anyMissing = false

    for rawPath in opts.filePaths {
        let url = URL(fileURLWithPath: (rawPath as NSString).expandingTildeInPath).standardizedFileURL
        let exists = FileManager.default.fileExists(atPath: url.path)
        if !exists { anyMissing = true }
        let ext = url.pathExtension.lowercased()
        let cat = FileCategory.detect(from: [url])
        let validTargets = ConversionMatrix.validTargets(for: cat, currentExtension: ext)
        let record = exists ? MetadataReader.readMetadata(for: url) : FileMetadataRecord(url: url)

        var archiveSafe: Bool? = nil
        var archiveErr: String? = nil
        if exists && cat == .archive {
            do {
                try PathGuard.validateArchive(at: url)
                archiveSafe = true
            } catch {
                archiveSafe = false
                archiveErr = error.localizedDescription
            }
        }

        entries.append(FileInspectionEntry(
            path: url.path,
            exists: exists,
            category: cat.rawValue,
            extension: ext,
            validTargets: validTargets,
            title: record.title,
            author: record.author,
            copyright: record.copyright,
            description: record.description,
            metadata: record.items,
            archiveSafe: archiveSafe,
            archiveValidationError: archiveErr
        ))
    }

    if opts.jsonMode {
        emitJSON(InspectionReport(version: TangerineVersion.current, files: entries))
    } else {
        for entry in entries {
            print("File: \(entry.path)")
            print("  Exists: \(entry.exists)")
            print("  Category: \(entry.category) (.\(entry.extension))")
            print("  Valid Targets: \(entry.validTargets.joined(separator: ", "))")
            if let safe = entry.archiveSafe {
                print("  Archive Security Preflight: \(safe ? "SAFE" : "UNSAFE (\(entry.archiveValidationError ?? ""))")")
            }
            for item in entry.metadata {
                print("  [\(item.category)] \(item.key): \(item.value)")
            }
        }
    }

    if anyMissing {
        exit(1)
    }
}

@MainActor
func runValidate(args: [String]) {
    let opts = parseCommonOptions(args: args, startIndex: 1)
    guard !opts.filePaths.isEmpty else {
        fputs("Error: No archive files specified for validate.\n", stderr)
        exit(1)
    }

    var results: [ArchiveValidationEntry] = []
    for rawPath in opts.filePaths {
        let url = URL(fileURLWithPath: (rawPath as NSString).expandingTildeInPath).standardizedFileURL
        guard FileManager.default.fileExists(atPath: url.path) else {
            results.append(ArchiveValidationEntry(path: url.path, valid: false, error: "File not found"))
            continue
        }
        do {
            try PathGuard.validateArchive(at: url)
            results.append(ArchiveValidationEntry(path: url.path, valid: true, error: nil))
        } catch {
            results.append(ArchiveValidationEntry(path: url.path, valid: false, error: error.localizedDescription))
        }
    }

    let validCount = results.filter(\.valid).count
    let invalidCount = results.count - validCount
    let report = ArchiveValidationReport(
        version: TangerineVersion.current,
        totalArchives: results.count,
        validCount: validCount,
        invalidCount: invalidCount,
        archives: results
    )

    if opts.jsonMode {
        emitJSON(report)
    } else {
        for item in results {
            if item.valid {
                print("[SAFE] \(item.path)")
            } else {
                fputs("[UNSAFE] \(item.path): \(item.error ?? "Validation failed")\n", stderr)
            }
        }
    }

    if invalidCount > 0 {
        exit(1)
    }
}

@MainActor
func runWatch(args: [String]) {
    let opts = parseCommonOptions(args: args, startIndex: 1)
    guard let target = opts.targetFormat, !target.isEmpty else {
        usageError("Missing target format. Usage: tangerine-cli watch <folder> --to <format>")
    }
    guard opts.filePaths.count == 1 else {
        usageError("Name exactly one folder to watch.")
    }
    let folderURL = URL(fileURLWithPath: (opts.filePaths[0] as NSString).expandingTildeInPath).standardizedFileURL
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: folderURL.path, isDirectory: &isDirectory), isDirectory.boolValue else {
        usageError("Folder not found: \(folderURL.path)")
    }
    guard ConversionMatrix.isKnownTarget(target) else {
        usageError("'\(target)' is not a format Tangerine can create.")
    }

    print("Watching folder: \(folderURL.path) -> \(target.uppercased()) (Move originals: \(opts.moveOriginals))")
    print("Press Ctrl+C to stop watching.")
    fflush(stdout)
    let rule = WatchRule(folderPath: folderURL.path, targetFormat: target, moveOriginals: opts.moveOriginals)
    FolderWatcherService.shared.start(rule: rule, options: opts.engine) { result in
        if opts.jsonMode {
            emitJSON(result)
        } else if result.success {
            print("  [OK] \(result.source) -> \(result.outputs.joined(separator: ", "))")
        } else {
            fputs("  [FAIL] \(result.source): \(result.error ?? "Unknown error")\n", stderr)
        }
        fflush(stdout)
    }
}

@MainActor
func main() async {
    let args = Array(CommandLine.arguments.dropFirst())
    guard let command = args.first else {
        printHelp()
        return
    }

    let jsonMode = args.contains("--json")

    switch command.lowercased() {
    case "convert":
        await runConvert(args: args)
    case "tool":
        await runTool(args: args)
    case "inspect":
        runInspect(args: args)
    case "validate":
        runValidate(args: args)
    case "watch":
        runWatch(args: args)
        // The app's own run loop keeps the timer going until Ctrl+C.
        while true { try? await Task.sleep(nanoseconds: 3_600_000_000_000) }
    case "formats":
        runFormats(jsonMode: jsonMode)
    case "version", "-v", "--version":
        runVersion(jsonMode: jsonMode)
    case "help", "-h", "--help":
        printHelp()
    default:
        fputs("Error: Unknown command: \(command)\n", stderr)
        printHelp()
        exit(1)
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
Task { @MainActor in
    await main()
    exit(0)
}
app.run()
