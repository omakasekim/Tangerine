import Foundation
import AppKit

public struct HeadlessConversionOptions: Sendable {
    public var quality: Double
    public var dpi: Double
    public var outputDirectory: URL?
    public var overwrite: Bool
    public var stripMetadata: Bool

    public init(
        quality: Double = 0.88,
        dpi: Double = 300.0,
        outputDirectory: URL? = nil,
        overwrite: Bool = false,
        stripMetadata: Bool = false
    ) {
        self.quality = max(0.05, min(1.0, quality))
        self.dpi = max(72.0, min(600.0, dpi))
        self.outputDirectory = outputDirectory
        self.overwrite = overwrite
        self.stripMetadata = stripMetadata
    }
}

public struct ConversionFileResult: Codable, Equatable, Sendable {
    public let source: String
    public let category: String
    public let operation: String
    public let outputs: [String]
    public let inputBytes: Int64
    public let outputBytes: Int64
    public let durationMs: Double
    public let success: Bool
    public let error: String?

    public init(
        source: String,
        category: String,
        operation: String,
        outputs: [String],
        inputBytes: Int64,
        outputBytes: Int64,
        durationMs: Double,
        success: Bool,
        error: String? = nil
    ) {
        self.source = source
        self.category = category
        self.operation = operation
        self.outputs = outputs
        self.inputBytes = inputBytes
        self.outputBytes = outputBytes
        self.durationMs = durationMs
        self.success = success
        self.error = error
    }
}

public struct ConversionBatchReport: Codable, Equatable, Sendable {
    public let version: String
    public let operation: String
    public let totalInputFiles: Int
    public let succeededCount: Int
    public let failedCount: Int
    public let totalDurationMs: Double
    public let results: [ConversionFileResult]

    public init(
        version: String = TangerineVersion.current,
        operation: String,
        totalInputFiles: Int,
        succeededCount: Int,
        failedCount: Int,
        totalDurationMs: Double,
        results: [ConversionFileResult]
    ) {
        self.version = version
        self.operation = operation
        self.totalInputFiles = totalInputFiles
        self.succeededCount = succeededCount
        self.failedCount = failedCount
        self.totalDurationMs = totalDurationMs
        self.results = results
    }
}

public struct ConversionEngine: Sendable {
    /// Headless batch conversion with structured per-file diagnostics and no GUI side effects.
    public static func runHeadlessConvert(
        urls: [URL],
        toExtension targetExt: String,
        options: HeadlessConversionOptions = HeadlessConversionOptions()
    ) async -> ConversionBatchReport {
        let batchStart = CFAbsoluteTimeGetCurrent()
        var results: [ConversionFileResult] = []
        let normTarget = ConversionMatrix.normalizeExtension(targetExt)

        for url in urls {
            let itemStart = CFAbsoluteTimeGetCurrent()
            let stdURL = url.standardizedFileURL
            let cat = FileCategory.detect(from: [stdURL])
            let inBytes = fileByteSize(at: stdURL)
            let opName = "convert:\(normTarget)"

            guard FileManager.default.fileExists(atPath: stdURL.path) else {
                let elapsed = (CFAbsoluteTimeGetCurrent() - itemStart) * 1000.0
                results.append(ConversionFileResult(
                    source: stdURL.path,
                    category: cat.rawValue,
                    operation: opName,
                    outputs: [],
                    inputBytes: 0,
                    outputBytes: 0,
                    durationMs: elapsed,
                    success: false,
                    error: "Input file not found: \(stdURL.path)"
                ))
                continue
            }

            let srcExt = stdURL.pathExtension.lowercased()
            if !ConversionMatrix.isValid(from: srcExt, to: targetExt) {
                let elapsed = (CFAbsoluteTimeGetCurrent() - itemStart) * 1000.0
                let errMsg = "Cannot convert .\(srcExt) to .\(targetExt.lowercased()). \(ConversionMatrix.supportedDescription(for: srcExt))"
                results.append(ConversionFileResult(
                    source: stdURL.path,
                    category: cat.rawValue,
                    operation: opName,
                    outputs: [],
                    inputBytes: inBytes,
                    outputBytes: 0,
                    durationMs: elapsed,
                    success: false,
                    error: errMsg
                ))
                continue
            }

            do {
                let outputs: [URL]
                switch cat {
                case .image:
                    outputs = try await ImageProcessor.convert(
                        urls: [stdURL],
                        toExtension: targetExt,
                        quality: options.quality,
                        outputDirectory: options.outputDirectory,
                        overwrite: options.overwrite,
                        stripMetadata: options.stripMetadata
                    )
                case .video, .audio:
                    outputs = try await MediaProcessor.convert(urls: [stdURL], toExtension: targetExt)
                case .pdf:
                    outputs = try await PDFProcessor.convert(
                        urls: [stdURL],
                        toExtension: targetExt,
                        dpi: options.dpi,
                        outputDirectory: options.outputDirectory,
                        overwrite: options.overwrite
                    )
                case .document, .subtitle, .presentation, .spreadsheet, .epub, .cad:
                    outputs = try await DocumentProcessor.convert(
                        urls: [stdURL],
                        toExtension: targetExt,
                        outputDirectory: options.outputDirectory,
                        overwrite: options.overwrite
                    )
                case .archive:
                    outputs = try await ArchiveProcessor.convert(
                        urls: [stdURL],
                        toExtension: targetExt,
                        outputDirectory: options.outputDirectory,
                        overwrite: options.overwrite
                    )
                default:
                    outputs = try await DocumentProcessor.convert(
                        urls: [stdURL],
                        toExtension: targetExt,
                        outputDirectory: options.outputDirectory,
                        overwrite: options.overwrite
                    )
                }

                let elapsed = (CFAbsoluteTimeGetCurrent() - itemStart) * 1000.0
                let outBytes = outputs.reduce(Int64(0)) { $0 + fileByteSize(at: $1) }
                let succeeded = !outputs.isEmpty
                results.append(ConversionFileResult(
                    source: stdURL.path,
                    category: cat.rawValue,
                    operation: opName,
                    outputs: outputs.map(\.path),
                    inputBytes: inBytes,
                    outputBytes: outBytes,
                    durationMs: elapsed,
                    success: succeeded,
                    error: succeeded ? nil : "Conversion produced no output files"
                ))
            } catch {
                let elapsed = (CFAbsoluteTimeGetCurrent() - itemStart) * 1000.0
                results.append(ConversionFileResult(
                    source: stdURL.path,
                    category: cat.rawValue,
                    operation: opName,
                    outputs: [],
                    inputBytes: inBytes,
                    outputBytes: 0,
                    durationMs: elapsed,
                    success: false,
                    error: error.localizedDescription
                ))
            }
        }

        let totalMs = (CFAbsoluteTimeGetCurrent() - batchStart) * 1000.0
        let succ = results.filter(\.success).count
        let fail = results.count - succ
        return ConversionBatchReport(
            operation: "convert:\(normTarget)",
            totalInputFiles: urls.count,
            succeededCount: succ,
            failedCount: fail,
            totalDurationMs: totalMs,
            results: results
        )
    }

    /// Headless batch tool execution (compress, strip-metadata, crop-square, add-bg, split, merge, extract, mute, snapshot, trim).
    public static func runHeadlessTool(
        toolName: String,
        urls: [URL],
        options: HeadlessConversionOptions = HeadlessConversionOptions()
    ) async -> ConversionBatchReport {
        let batchStart = CFAbsoluteTimeGetCurrent()
        let lowerTool = toolName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let opName = "tool:\(lowerTool)"

        if lowerTool == "merge" {
            let itemStart = CFAbsoluteTimeGetCurrent()
            let stdURLs = urls.map(\.standardizedFileURL)
            let inBytes = stdURLs.reduce(Int64(0)) { $0 + fileByteSize(at: $1) }
            let joinedSources = stdURLs.map(\.path).joined(separator: ",")
            for u in stdURLs where !FileManager.default.fileExists(atPath: u.path) {
                let elapsed = (CFAbsoluteTimeGetCurrent() - itemStart) * 1000.0
                let res = ConversionFileResult(
                    source: u.path,
                    category: "PDF",
                    operation: opName,
                    outputs: [],
                    inputBytes: inBytes,
                    outputBytes: 0,
                    durationMs: elapsed,
                    success: false,
                    error: "Input file not found: \(u.path)"
                )
                return ConversionBatchReport(
                    operation: opName,
                    totalInputFiles: urls.count,
                    succeededCount: 0,
                    failedCount: 1,
                    totalDurationMs: elapsed,
                    results: [res]
                )
            }
            do {
                let outputs = try await PDFProcessor.merge(
                    urls: stdURLs,
                    outputDirectory: options.outputDirectory,
                    overwrite: options.overwrite
                )
                let elapsed = (CFAbsoluteTimeGetCurrent() - itemStart) * 1000.0
                let outBytes = outputs.reduce(Int64(0)) { $0 + fileByteSize(at: $1) }
                let ok = !outputs.isEmpty
                let res = ConversionFileResult(
                    source: joinedSources,
                    category: "PDF",
                    operation: opName,
                    outputs: outputs.map(\.path),
                    inputBytes: inBytes,
                    outputBytes: outBytes,
                    durationMs: elapsed,
                    success: ok,
                    error: ok ? nil : "Merge produced no output"
                )
                return ConversionBatchReport(
                    operation: opName,
                    totalInputFiles: urls.count,
                    succeededCount: ok ? 1 : 0,
                    failedCount: ok ? 0 : 1,
                    totalDurationMs: elapsed,
                    results: [res]
                )
            } catch {
                let elapsed = (CFAbsoluteTimeGetCurrent() - itemStart) * 1000.0
                let res = ConversionFileResult(
                    source: joinedSources,
                    category: "PDF",
                    operation: opName,
                    outputs: [],
                    inputBytes: inBytes,
                    outputBytes: 0,
                    durationMs: elapsed,
                    success: false,
                    error: error.localizedDescription
                )
                return ConversionBatchReport(
                    operation: opName,
                    totalInputFiles: urls.count,
                    succeededCount: 0,
                    failedCount: 1,
                    totalDurationMs: elapsed,
                    results: [res]
                )
            }
        }

        var results: [ConversionFileResult] = []
        for url in urls {
            let itemStart = CFAbsoluteTimeGetCurrent()
            let stdURL = url.standardizedFileURL
            let cat = FileCategory.detect(from: [stdURL])
            let inBytes = fileByteSize(at: stdURL)

            guard FileManager.default.fileExists(atPath: stdURL.path) else {
                let elapsed = (CFAbsoluteTimeGetCurrent() - itemStart) * 1000.0
                results.append(ConversionFileResult(
                    source: stdURL.path,
                    category: cat.rawValue,
                    operation: opName,
                    outputs: [],
                    inputBytes: 0,
                    outputBytes: 0,
                    durationMs: elapsed,
                    success: false,
                    error: "Input file not found: \(stdURL.path)"
                ))
                continue
            }

            do {
                let outputs: [URL]
                switch lowerTool {
                case "compress":
                    switch cat {
                    case .image:
                        outputs = try await ImageProcessor.compress(
                            urls: [stdURL],
                            quality: options.quality,
                            outputDirectory: options.outputDirectory,
                            overwrite: options.overwrite
                        )
                    case .video:
                        outputs = try await MediaProcessor.compress(urls: [stdURL])
                    case .pdf:
                        outputs = try await PDFProcessor.compress(
                            urls: [stdURL],
                            outputDirectory: options.outputDirectory,
                            overwrite: options.overwrite
                        )
                    default:
                        outputs = try await ArchiveProcessor.convert(
                            urls: [stdURL],
                            toExtension: "zip",
                            outputDirectory: options.outputDirectory,
                            overwrite: options.overwrite
                        )
                    }

                case "strip-metadata", "nometa", "metadata-strip":
                    outputs = try await ImageProcessor.stripMetadata(
                        urls: [stdURL],
                        outputDirectory: options.outputDirectory,
                        overwrite: options.overwrite
                    )

                case "crop-square", "crop":
                    outputs = try await ImageProcessor.cropSquare(
                        urls: [stdURL],
                        outputDirectory: options.outputDirectory,
                        overwrite: options.overwrite
                    )

                case "add-bg", "addbg":
                    outputs = try await ImageProcessor.addBackground(
                        urls: [stdURL],
                        outputDirectory: options.outputDirectory,
                        overwrite: options.overwrite
                    )

                case "split":
                    if cat == .pdf {
                        outputs = try await PDFProcessor.split(
                            urls: [stdURL],
                            outputDirectory: options.outputDirectory,
                            overwrite: options.overwrite
                        )
                    } else {
                        throw NSError(domain: "Tangerine.Tool", code: 30, userInfo: [NSLocalizedDescriptionKey: "Split tool requires a PDF input file"])
                    }

                case "extract":
                    outputs = try await ArchiveProcessor.extract(
                        urls: [stdURL],
                        outputDirectory: options.outputDirectory,
                        overwrite: options.overwrite
                    )

                case "mute":
                    outputs = try await MediaProcessor.mute(urls: [stdURL])

                case "snapshot":
                    outputs = try await MediaProcessor.snapshot(urls: [stdURL])

                case "trim":
                    outputs = try await MediaProcessor.trim(urls: [stdURL], startTime: 0, endTime: 10)

                default:
                    throw NSError(domain: "Tangerine.Tool", code: 31, userInfo: [NSLocalizedDescriptionKey: "Unsupported headless tool: \(toolName)"])
                }

                let elapsed = (CFAbsoluteTimeGetCurrent() - itemStart) * 1000.0
                let outBytes = outputs.reduce(Int64(0)) { $0 + fileByteSize(at: $1) }
                let ok = !outputs.isEmpty
                results.append(ConversionFileResult(
                    source: stdURL.path,
                    category: cat.rawValue,
                    operation: opName,
                    outputs: outputs.map(\.path),
                    inputBytes: inBytes,
                    outputBytes: outBytes,
                    durationMs: elapsed,
                    success: ok,
                    error: ok ? nil : "Tool '\(lowerTool)' produced no output files"
                ))
            } catch {
                let elapsed = (CFAbsoluteTimeGetCurrent() - itemStart) * 1000.0
                results.append(ConversionFileResult(
                    source: stdURL.path,
                    category: cat.rawValue,
                    operation: opName,
                    outputs: [],
                    inputBytes: inBytes,
                    outputBytes: 0,
                    durationMs: elapsed,
                    success: false,
                    error: error.localizedDescription
                ))
            }
        }

        let totalMs = (CFAbsoluteTimeGetCurrent() - batchStart) * 1000.0
        let succ = results.filter(\.success).count
        let fail = results.count - succ
        return ConversionBatchReport(
            operation: opName,
            totalInputFiles: urls.count,
            succeededCount: succ,
            failedCount: fail,
            totalDurationMs: totalMs,
            results: results
        )
    }

    private static func fileByteSize(at url: URL) -> Int64 {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return 0 }
        if !isDir.boolValue {
            return (try? fm.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
        }
        var total: Int64 = 0
        if let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey]) {
            for case let fileURL as URL in enumerator {
                if let sz = try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                    total += Int64(sz)
                }
            }
        }
        return total
    }

    public static func execute(slice: RadialSlice, urls: [URL], category: FileCategory) async {
        guard !urls.isEmpty else { return }

        let (quality, dpi, configuredOutputDir) = await MainActor.run { () -> (Double, Double, URL?) in
            SoundManager.shared.playDrop()
            let store = SettingsStore.shared
            let outDir: URL?
            if !store.saveBesideOriginal && !store.customOutputDirectory.isEmpty {
                outDir = URL(fileURLWithPath: store.customOutputDirectory)
            } else {
                outDir = nil
            }
            return (store.jpegQuality, store.pdfDPI, outDir)
        }

        switch slice.actionKind {
        case .convert(let targetExt):
            for url in urls {
                let srcExt = url.pathExtension.lowercased()
                if !ConversionMatrix.isValid(from: srcExt, to: targetExt) {
                    let errorMsg = "Cannot convert .\(srcExt) to .\(targetExt.lowercased()). \(ConversionMatrix.supportedDescription(for: srcExt))"
                    await MainActor.run {
                        ProgressHUDManager.shared.failJob(error: errorMsg)
                    }
                    return
                }
            }

            await MainActor.run {
                ProgressHUDManager.shared.startJob(
                    title: "Converting...",
                    detail: "\(urls.count) file(s) to \(targetExt.uppercased())"
                )
            }

            do {
                let outputs: [URL]
                switch category {
                case .image:
                    outputs = try await ImageProcessor.convert(
                        urls: urls,
                        toExtension: targetExt,
                        quality: quality,
                        outputDirectory: configuredOutputDir
                    )
                case .video, .audio:
                    outputs = try await MediaProcessor.convert(urls: urls, toExtension: targetExt)
                case .pdf:
                    outputs = try await PDFProcessor.convert(
                        urls: urls,
                        toExtension: targetExt,
                        dpi: dpi,
                        outputDirectory: configuredOutputDir
                    )
                case .document, .subtitle, .presentation, .spreadsheet, .epub, .cad:
                    outputs = try await DocumentProcessor.convert(
                        urls: urls,
                        toExtension: targetExt,
                        outputDirectory: configuredOutputDir
                    )
                case .archive:
                    outputs = try await ArchiveProcessor.convert(
                        urls: urls,
                        toExtension: targetExt,
                        outputDirectory: configuredOutputDir
                    )
                default:
                    outputs = try await DocumentProcessor.convert(
                        urls: urls,
                        toExtension: targetExt,
                        outputDirectory: configuredOutputDir
                    )
                }

                await MainActor.run {
                    ProgressHUDManager.shared.finishJob(outputURLs: outputs)
                    ConversionHistoryManager.shared.record(
                        sources: urls,
                        outputs: outputs,
                        format: targetExt,
                        success: true
                    )
                }
            } catch {
                await MainActor.run {
                    ProgressHUDManager.shared.failJob(error: error.localizedDescription)
                    ConversionHistoryManager.shared.record(
                        sources: urls,
                        outputs: [],
                        format: targetExt,
                        success: false,
                        error: error.localizedDescription
                    )
                }
            }

        case .tool(let toolName):
            guard let firstURL = urls.first else { return }

            switch toolName.lowercased() {
            case "crop":
                await MainActor.run {
                    ToolWindowManager.shared.openImageEditor(for: firstURL, mode: .crop)
                }
                return

            case "annotate":
                await MainActor.run {
                    ToolWindowManager.shared.openImageEditor(for: firstURL, mode: .annotate)
                }
                return

            case "edit":
                await MainActor.run {
                    ToolWindowManager.shared.openImageEditor(for: firstURL, mode: .adjust)
                }
                return

            case "addbg":
                await MainActor.run {
                    ToolWindowManager.shared.openImageEditor(for: firstURL, mode: .background)
                }
                return

            case "redact":
                await MainActor.run {
                    ToolWindowManager.shared.openImageEditor(for: firstURL, mode: .annotate)
                }
                return

            case "metadata":
                await MainActor.run {
                    ToolWindowManager.shared.openMetadataEditor(for: firstURL)
                }
                return

            default:
                break
            }

            await MainActor.run {
                ProgressHUDManager.shared.startJob(
                    title: "\(slice.title)...",
                    detail: "Processing \(urls.count) file(s)"
                )
            }

            do {
                let outputs: [URL]
                switch toolName.lowercased() {
                case "compress":
                    switch category {
                    case .image:
                        outputs = try await ImageProcessor.compress(urls: urls, outputDirectory: configuredOutputDir)
                    case .video:
                        outputs = try await MediaProcessor.compress(urls: urls)
                    case .pdf:
                        outputs = try await PDFProcessor.compress(urls: urls, outputDirectory: configuredOutputDir)
                    default:
                        outputs = try await ArchiveProcessor.convert(urls: urls, toExtension: "zip", outputDirectory: configuredOutputDir)
                    }

                case "mute":
                    outputs = try await MediaProcessor.mute(urls: urls)

                case "snapshot":
                    outputs = try await MediaProcessor.snapshot(urls: urls)

                case "split":
                    if category == .pdf {
                        outputs = try await PDFProcessor.split(urls: urls, outputDirectory: configuredOutputDir)
                    } else {
                        outputs = []
                    }

                case "merge":
                    if category == .pdf || category == .image {
                        outputs = try await PDFProcessor.merge(urls: urls, outputDirectory: configuredOutputDir)
                    } else {
                        outputs = []
                    }

                case "trim":
                    outputs = try await MediaProcessor.trim(urls: urls, startTime: 0, endTime: 10)

                case "extract":
                    outputs = try await ArchiveProcessor.extract(urls: urls, outputDirectory: configuredOutputDir)

                default:
                    outputs = []
                }

                await MainActor.run {
                    ProgressHUDManager.shared.finishJob(outputURLs: outputs)
                    ConversionHistoryManager.shared.record(
                        sources: urls,
                        outputs: outputs,
                        format: toolName,
                        success: true
                    )
                }
            } catch {
                await MainActor.run {
                    ProgressHUDManager.shared.failJob(error: error.localizedDescription)
                    ConversionHistoryManager.shared.record(
                        sources: urls,
                        outputs: [],
                        format: toolName,
                        success: false,
                        error: error.localizedDescription
                    )
                }
            }

        case .fileAction(let actionType):
            await MainActor.run {
                FileActionsProcessor.handle(action: actionType, urls: urls)
            }
        }
    }
}
