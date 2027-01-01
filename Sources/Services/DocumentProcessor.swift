import Foundation
import AppKit
import CoreGraphics
import CoreText
import ImageIO

public struct DocumentProcessor: Sendable {
    public static func convert(
        urls: [URL],
        toExtension ext: String,
        outputDirectory: URL? = nil,
        overwrite: Bool = false
    ) async throws -> [URL] {
        var results: [URL] = []
        let rawTargetExt = try PathGuard.sanitizeExtension(ext)
        let targetExt = ConversionMatrix.normalizeExtension(rawTargetExt)
        // Preserve caller's requested extension for file naming (e.g., yml vs yaml)
        let fileExt = (rawTargetExt == "yml" || rawTargetExt == "yaml") ? rawTargetExt : targetExt

        for url in urls {
            let srcExt = url.pathExtension.lowercased()
            let outputURL = try PathGuard.safeDestinationURL(
                for: url,
                newExtension: fileExt,
                outputDirectory: outputDirectory,
                overwrite: true
            )
            results.append(try await SafeOutput.write(to: outputURL, overwrite: overwrite, protecting: urls + results) { staged in
                try await MainActor.run { try render(url, srcExt: srcExt, targetExt: targetExt, to: staged) }
            })
        }

        return results
    }

    private static let subtitleSources: Set<String> = ["srt", "vtt", "ass", "ssa"]
    private static let structuredFormats: Set<String> = ["json", "jsonl", "yaml", "yml", "csv", "tsv"]
    /// Formats the system text importer reads, with their styling.
    private static let richSources: Set<String> = ["rtf", "rtfd", "docx", "doc", "odt", "html", "htm"]
    private static let plainSources: Set<String> = ["txt", "log", "md", "markdown", "rst", "tex", "org", "adoc", "typ"]
    static let readableDocuments = richSources.union(plainSources)

    /// Runs on the main thread, which the system HTML importer requires.
    @MainActor
    private static func render(_ url: URL, srcExt: String, targetExt: String, to staged: URL) throws {
        let name = url.lastPathComponent
        func write(_ text: String) throws {
            try text.write(to: staged, atomically: true, encoding: .utf8)
        }

        // 1. Subtitle conversions (SRT, VTT, ASS, SSA -> VTT, SRT, TXT)
        if subtitleSources.contains(srcExt) {
            let content = try readText(url)
            guard !parseSubtitleCues(content, sourceExtension: srcExt).isEmpty else {
                throw SafeOutput.failure("No subtitles were found in \(name)")
            }
            switch targetExt {
            case "vtt": try write(convertSubtitleToVTT(content, sourceExtension: srcExt))
            case "txt": try write(stripSubtitlesToPlain(content, sourceExtension: srcExt))
            case "srt": try write(convertSubtitleToSRT(content, sourceExtension: srcExt))
            default: throw SafeOutput.failure("Cannot convert .\(srcExt) to .\(targetExt)")
            }
            return
        }

        // 2. Structured data (JSON, JSONL, YAML, YML, CSV, TSV)
        if structuredFormats.contains(srcExt) && structuredFormats.contains(targetExt) {
            try write(try convertStructuredData(text: try readText(url), from: srcExt, to: targetExt))
            return
        }

        // 3. Drawings: DXF and SVG
        if srcExt == "dxf" {
            let content = try readText(url)
            guard !parseDXFEntities(content).isEmpty else {
                throw SafeOutput.failure("\(name) holds no lines, circles, arcs, polylines or text that can be drawn")
            }
            switch targetExt {
            case "svg": try write(dxfToSVG(content))
            case "pdf": try dxfToPDF(content).write(to: staged)
            case "png": try writePNG(pdf: dxfToPDF(content), to: staged)
            default: throw SafeOutput.failure("Cannot convert .dxf to .\(targetExt)")
            }
            return
        }
        if srcExt == "svg" {
            let pdf = try svgToPDF(url)
            switch targetExt {
            case "pdf": try pdf.write(to: staged)
            case "png": try writePNG(pdf: pdf, to: staged)
            default: throw SafeOutput.failure("Cannot convert .svg to .\(targetExt)")
            }
            return
        }

        // 4. Standard document conversion pipeline
        let attr = try attributedStringFrom(url: url, srcExt: srcExt)
        guard attr.string.contains(where: { !$0.isWhitespace }) else {
            throw SafeOutput.failure("No text was found in \(name)")
        }
        let all = NSRange(location: 0, length: attr.length)
        switch targetExt {
        case "pdf":
            try renderAttributedStringToPDF(attr).write(to: staged)
        case "docx":
            try attr.data(from: all, documentAttributes: [.documentType: NSAttributedString.DocumentType.officeOpenXML]).write(to: staged)
        case "rtf":
            try attr.data(from: all, documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf]).write(to: staged)
        case "html":
            if srcExt == "md" || srcExt == "markdown" || srcExt == "txt" {
                try write(markdownToHTML(try readText(url), title: url.deletingPathExtension().lastPathComponent))
            } else {
                try attr.data(from: all, documentAttributes: [.documentType: NSAttributedString.DocumentType.html]).write(to: staged)
            }
        case "epub":
            try createEPUB(title: url.deletingPathExtension().lastPathComponent, text: try plainTextFrom(url: url, srcExt: srcExt), destinationURL: staged)
        case "txt", "md":
            try write(try plainTextFrom(url: url, srcExt: srcExt))
        default:
            throw SafeOutput.failure("Cannot convert .\(srcExt) to .\(targetExt)")
        }
    }

    /// Text in whatever encoding the file uses (UTF-8, UTF-16, Korean, Japanese, Western and so on).
    /// Throws for binary files instead of returning nothing.
    static func readText(_ url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        var text: String?
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
            text = String(data: data, encoding: .utf16)
        } else if let utf8 = String(data: data, encoding: .utf8) {
            text = utf8
        } else {
            var converted: NSString?
            let encoding = NSString.stringEncoding(
                for: data,
                encodingOptions: [.allowLossyKey: false],
                convertedString: &converted,
                usedLossyConversion: nil
            )
            if encoding != 0 { text = converted as String? }
        }
        guard var text, !text.unicodeScalars.contains(where: { $0.value == 0 }) else {
            throw SafeOutput.failure("\(url.lastPathComponent) is not a text file, or its encoding is unknown")
        }
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        return text
    }

    @MainActor
    private static func svgToPDF(_ url: URL) throws -> Data {
        guard let image = NSImage(contentsOf: url), image.size.width > 0, image.size.height > 0 else {
            throw SafeOutput.failure("\(url.lastPathComponent) is not a readable SVG")
        }
        let data = NSMutableData()
        var box = CGRect(origin: .zero, size: image.size)
        guard let consumer = CGDataConsumer(data: data as CFMutableData), let context = CGContext(consumer: consumer, mediaBox: &box, nil) else {
            throw SafeOutput.failure("The PDF could not be created")
        }
        context.beginPDFPage(nil)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        image.draw(in: box)
        NSGraphicsContext.restoreGraphicsState()
        context.endPDFPage()
        context.closePDF()
        return data as Data
    }

    /// Draws a one page drawing at twice its size, keeping the background transparent.
    private static func writePNG(pdf: Data, to staged: URL) throws {
        guard let provider = CGDataProvider(data: pdf as CFData), let page = CGPDFDocument(provider)?.page(at: 1) else {
            throw SafeOutput.failure("The drawing could not be read")
        }
        let box = page.getBoxRect(.mediaBox)
        let scale = min(2, 16_000 / max(box.width, box.height))
        guard let context = CGContext(data: nil, width: max(1, Int((box.width * scale).rounded())), height: max(1, Int((box.height * scale).rounded())),
                                      bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw SafeOutput.failure("The drawing is too large")
        }
        context.scaleBy(x: scale, y: scale)
        context.drawPDFPage(page)
        guard let image = context.makeImage(),
              let destination = CGImageDestinationCreateWithURL(staged as CFURL, "public.png" as CFString, 1, nil) else {
            throw SafeOutput.failure("The PNG could not be created")
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw SafeOutput.failure("The PNG could not be written") }
    }

    // MARK: - Subtitle Processing (SRT, VTT, ASS, SSA)

    public struct SubtitleCue: Equatable, Sendable {
        public let startMillis: Int
        public let endMillis: Int
        public let text: String
    }

    public static func parseSubtitleCues(_ content: String, sourceExtension: String) -> [SubtitleCue] {
        let ext = sourceExtension.lowercased()
        let normalized = content.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")

        if ext == "ass" || ext == "ssa" || normalized.contains("\nDialogue:") || normalized.hasPrefix("Dialogue:") {
            var cues: [SubtitleCue] = []
            for line in normalized.components(separatedBy: "\n") {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard trimmed.hasPrefix("Dialogue:") else { continue }
                let payload = String(trimmed.dropFirst("Dialogue:".count)).trimmingCharacters(in: .whitespaces)
                // Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
                var parts: [String] = []
                var current = ""
                var commas = 0
                for ch in payload {
                    if ch == "," && commas < 9 {
                        parts.append(current)
                        current = ""
                        commas += 1
                    } else {
                        current.append(ch)
                    }
                }
                parts.append(current)
                guard parts.count >= 10,
                      let startMs = parseTimestampMillis(parts[1]),
                      let endMs = parseTimestampMillis(parts[2]) else {
                    continue
                }
                let rawText = withoutASSOverrides(parts[9])
                    .replacingOccurrences(of: "\\N", with: "\n")
                    .replacingOccurrences(of: "\\n", with: "\n")
                    .replacingOccurrences(of: "\\h", with: "\u{A0}")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !rawText.isEmpty {
                    cues.append(SubtitleCue(startMillis: startMs, endMillis: endMs, text: rawText))
                }
            }
            // ASS lines may stand in any order; the other formats are read from top to bottom.
            if !cues.isEmpty {
                return cues.enumerated()
                    .sorted { ($0.element.startMillis, $0.offset) < ($1.element.startMillis, $1.offset) }
                    .map(\.element)
            }
        }

        // SRT / VTT parser
        var cues: [SubtitleCue] = []
        let lines = normalized.components(separatedBy: "\n")
        var i = 0
        while i < lines.count {
            let line = lines[i].trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line == "WEBVTT" || line.hasPrefix("WEBVTT ") || line.hasPrefix("NOTE") {
                i += 1
                continue
            }
            if line.contains("-->") {
                let arrowParts = line.components(separatedBy: "-->")
                if arrowParts.count == 2 {
                    let startToken = arrowParts[0].trimmingCharacters(in: .whitespaces)
                    let endTokens = arrowParts[1].trimmingCharacters(in: .whitespaces).split(separator: " ")
                    let endToken = endTokens.first.map(String.init) ?? ""
                    if let startMs = parseTimestampMillis(startToken),
                       let endMs = parseTimestampMillis(endToken) {
                        i += 1
                        var textLines: [String] = []
                        while i < lines.count && !lines[i].trimmingCharacters(in: .whitespaces).isEmpty {
                            textLines.append(lines[i])
                            i += 1
                        }
                        let text = textLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                        if !text.isEmpty {
                            cues.append(SubtitleCue(startMillis: startMs, endMillis: endMs, text: text))
                        }
                        continue
                    }
                }
            }
            i += 1
        }
        return cues
    }

    /// Removes `{...}` blocks, and the shapes that are drawn while `\p1` or higher is switched on.
    private static func withoutASSOverrides(_ text: String) -> String {
        var out = ""
        var rest = text[...]
        var isDrawing = false
        while let open = rest.firstIndex(of: "{"), let close = rest[open...].firstIndex(of: "}") {
            if !isDrawing { out += rest[..<open] }
            for tag in rest[rest.index(after: open)..<close].split(separator: "\\") where tag.first == "p" {
                if let level = Int(tag.dropFirst().trimmingCharacters(in: .whitespaces)) { isDrawing = level > 0 }
            }
            rest = rest[rest.index(after: close)...]
        }
        return isDrawing ? out : out + rest
    }

    private enum SubtitleStyle { case vtt, srt, plain }

    /// Cue texts as the target format writes them, without cues that hold nothing to read. WebVTT
    /// stores `&`, `<` and `>` as entities and has tags that SRT lacks; SRT has no escapes at all.
    private static func cues(_ content: String, from srcExt: String, for style: SubtitleStyle) -> [SubtitleCue] {
        let isVTT = srcExt.lowercased() == "vtt"
        if isVTT && style == .vtt { return parseSubtitleCues(content, sourceExtension: srcExt) }
        return parseSubtitleCues(content, sourceExtension: srcExt).compactMap { cue in
            var out = ""
            func add(_ text: Substring) {
                switch (isVTT, style) {
                case (true, _): out += decodingEntities(String(text))
                case (false, .vtt): out += escapingForVTT(String(text))
                default: out += text
                }
            }
            // Only known tags count in SRT, because "I <3 you" is ordinary text there.
            let pattern = isVTT ? #"</?[^<>]*>"# : #"(?i)</?(?:[biu]|font(?:\s[^<>]*)?)\s*>|\{\\[^{}]*\}"#
            var rest = cue.text[...]
            while let tag = rest.range(of: pattern, options: .regularExpression) {
                add(rest[..<tag.lowerBound])
                let name = rest[tag].lowercased().drop { "</".contains($0) }.prefix { $0.isLetter }
                if style != .plain, ["b", "i", "u"].contains(name) {
                    out += rest[tag].hasPrefix("</") ? "</\(name)>" : "<\(name)>"
                }
                rest = rest[tag.upperBound...]
            }
            add(rest)
            out = out.trimmingCharacters(in: .whitespacesAndNewlines)
            return out.isEmpty ? nil : SubtitleCue(startMillis: cue.startMillis, endMillis: cue.endMillis, text: out)
        }
    }

    /// Entities that are already there stay, since many SRT files carry them by mistake.
    private static func escapingForVTT(_ text: String) -> String {
        text.replacingOccurrences(of: #"&(?!(?:amp|lt|gt|nbsp|lrm|rlm);)"#, with: "&amp;", options: .regularExpression)
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    private static func decodingEntities(_ text: String) -> String {
        [("&lt;", "<"), ("&gt;", ">"), ("&nbsp;", "\u{A0}"), ("&lrm;", "\u{200E}"), ("&rlm;", "\u{200F}"),
         ("&quot;", "\""), ("&#39;", "'"), ("&amp;", "&")]
            .reduce(text) { $0.replacingOccurrences(of: $1.0, with: $1.1) }
    }

    private static func parseTimestampMillis(_ raw: String) -> Int? {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        let normalized = trimmed.replacingOccurrences(of: ",", with: ".")
        let hmsParts = normalized.split(separator: ":")
        guard hmsParts.count == 3 || hmsParts.count == 2 else { return nil }

        let hours: Int
        let minutes: Int
        let secSub: String
        if hmsParts.count == 3 {
            guard let h = Int(hmsParts[0]), let m = Int(hmsParts[1]) else { return nil }
            hours = h
            minutes = m
            secSub = String(hmsParts[2])
        } else {
            guard let m = Int(hmsParts[0]) else { return nil }
            hours = 0
            minutes = m
            secSub = String(hmsParts[1])
        }

        let secParts = secSub.split(separator: ".")
        guard let secs = secParts.first.flatMap({ Int($0) }) else { return nil }
        // Far beyond any film, and small enough to count in milliseconds.
        guard [hours, minutes, secs].allSatisfy({ (0...1_000_000).contains($0) }) else { return nil }
        var millis = 0
        if secParts.count > 1 {
            let frac = String(secParts[1])
            if frac.count == 1 {
                millis = (Int(frac) ?? 0) * 100
            } else if frac.count == 2 {
                millis = (Int(frac) ?? 0) * 10
            } else {
                millis = Int(frac.prefix(3)) ?? 0
            }
        }
        return ((hours * 3600 + minutes * 60 + secs) * 1000) + millis
    }

    private static func formatTimestamp(_ millis: Int, separator: String) -> String {
        let clamped = max(0, millis)
        let totalSeconds = clamped / 1000
        let ms = clamped % 1000
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let seconds = totalSeconds % 60
        return String(format: "%02d:%02d:%02d%@%03d", hours, minutes, seconds, separator, ms)
    }

    private static func convertSubtitleToVTT(_ content: String, sourceExtension: String) -> String {
        let cues = cues(content, from: sourceExtension, for: .vtt)
        if !cues.isEmpty {
            var out = "WEBVTT\n\n"
            for (idx, cue) in cues.enumerated() {
                out += "\(idx + 1)\n"
                out += "\(formatTimestamp(cue.startMillis, separator: ".")) --> \(formatTimestamp(cue.endMillis, separator: "."))\n"
                out += "\(cue.text)\n\n"
            }
            return out
        }
        return "WEBVTT\n"
    }

    private static func convertSubtitleToSRT(_ content: String, sourceExtension: String) -> String {
        let cues = cues(content, from: sourceExtension, for: .srt)
        if !cues.isEmpty {
            var out = ""
            for (idx, cue) in cues.enumerated() {
                out += "\(idx + 1)\n"
                out += "\(formatTimestamp(cue.startMillis, separator: ",")) --> \(formatTimestamp(cue.endMillis, separator: ","))\n"
                out += "\(cue.text)\n\n"
            }
            return out
        }
        return ""
    }

    private static func stripSubtitlesToPlain(_ content: String, sourceExtension: String) -> String {
        let cues = cues(content, from: sourceExtension, for: .plain)
        if !cues.isEmpty {
            return cues.map(\.text).joined(separator: "\n") + "\n"
        }
        return ""
    }

    // MARK: - Structured Data & Tabular Processing (CSV, TSV, JSON, JSONL, YAML)

    public static func convertStructuredData(text: String, from srcExt: String, to targetExt: String) throws -> String {
        let normSrc = ConversionMatrix.normalizeExtension(srcExt)
        let normTarget = ConversionMatrix.normalizeExtension(targetExt)

        let parsed = try parseStructuredInput(text: text, format: normSrc)

        switch normTarget {
        case "json":
            let data = try JSONSerialization.data(withJSONObject: shortNumbers(parsed.rootObject), options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed])
            return (String(data: data, encoding: .utf8) ?? "[]") + "\n"

        case "jsonl":
            var lines: [String] = []
            for record in (parsed.rootObject as? [Any]) ?? [parsed.rootObject] {
                let data = try JSONSerialization.data(withJSONObject: shortNumbers(record), options: [.sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed])
                if let line = String(data: data, encoding: .utf8) {
                    lines.append(line)
                }
            }
            return lines.joined(separator: "\n") + (lines.isEmpty ? "" : "\n")

        case "yaml":
            return YAMLText.write(parsed.rootObject)

        case "csv", "tsv":
            let separator = normTarget == "csv" ? "," : "\t"
            // Table to table: every cell is carried over as it is, whatever the header looks like.
            if normSrc == "csv" || normSrc == "tsv" {
                let rows = delimitedRows(text, separator: normSrc == "csv" ? "," : "\t")
                return rows.map { delimitedLine($0, separator: separator) + "\n" }.joined()
            }
            guard !parsed.headers.isEmpty else {
                throw SafeOutput.failure("The input holds no records that fit into a table")
            }
            return serializeDelimitedTable(headers: parsed.headers, rows: parsed.records, separator: separator)

        default:
            throw NSError(domain: "Tangerine.Document", code: 20, userInfo: [NSLocalizedDescriptionKey: "Unsupported structured target format: \(targetExt)"])
        }
    }

    /// JSONSerialization would write 0.1 as 0.10000000000000001; decimals keep the short form.
    private static func shortNumbers(_ value: Any) -> Any {
        if let map = value as? [String: Any] { return map.mapValues(shortNumbers) }
        if let list = value as? [Any] { return list.map(shortNumbers) }
        if let number = value as? NSNumber, !(number is NSDecimalNumber), CFNumberIsFloatType(number), number.doubleValue.isFinite {
            let decimal = NSDecimalNumber(string: "\(number.doubleValue)", locale: Locale(identifier: "en_US_POSIX"))
            return decimal.doubleValue == number.doubleValue ? decimal : number
        }
        return value
    }

    private struct ParsedStructuredData {
        let rootObject: Any
        let records: [[String: Any]]
        let headers: [String]
    }

    private static func parseStructuredInput(text: String, format: String) throws -> ParsedStructuredData {
        switch format {
        case "csv":
            let table = parseDelimitedTable(text, separator: ",")
            return ParsedStructuredData(rootObject: table.rows, records: table.rows, headers: table.headers)

        case "tsv":
            let table = parseDelimitedTable(text, separator: "\t")
            return ParsedStructuredData(rootObject: table.rows, records: table.rows, headers: table.headers)

        case "json":
            guard let data = text.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) else {
                // Fallback: try JSONL if a .json file contains newline-delimited objects
                if let jsonl = try? parseJSONL(text), !jsonl.records.isEmpty {
                    return jsonl
                }
                throw NSError(domain: "Tangerine.Document", code: 21, userInfo: [NSLocalizedDescriptionKey: "Invalid JSON input"])
            }
            return normalizeJSONRoot(obj)

        case "jsonl":
            return try parseJSONL(text)

        case "yaml":
            let obj = try YAMLText.read(text)
            return normalizeJSONRoot(obj)

        default:
            throw NSError(domain: "Tangerine.Document", code: 22, userInfo: [NSLocalizedDescriptionKey: "Unsupported structured source format: \(format)"])
        }
    }

    private static func parseJSONL(_ text: String) throws -> ParsedStructuredData {
        var values: [Any] = []
        for (number, line) in text.components(separatedBy: "\n").enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            guard let value = try? JSONSerialization.jsonObject(with: Data(trimmed.utf8), options: [.fragmentsAllowed]) else {
                throw NSError(domain: "Tangerine.Document", code: 23, userInfo: [NSLocalizedDescriptionKey: "Line \(number + 1) is not valid JSON"])
            }
            values.append(value)
        }
        return normalizeJSONRoot(values)
    }

    private static func normalizeJSONRoot(_ obj: Any) -> ParsedStructuredData {
        if let list = obj as? [[String: Any]] {
            var headerSet: Set<String> = []
            for row in list {
                for k in row.keys { headerSet.insert(k) }
            }
            return ParsedStructuredData(rootObject: list, records: list, headers: headerSet.sorted())
        } else if let dict = obj as? [String: Any] {
            return ParsedStructuredData(rootObject: dict, records: [dict], headers: dict.keys.sorted())
        } else if let arr = obj as? [Any] {
            let wrapped = arr.enumerated().map { ["index": $0.offset, "value": $0.element] as [String: Any] }
            return ParsedStructuredData(rootObject: arr, records: wrapped, headers: ["index", "value"])
        }
        return ParsedStructuredData(rootObject: obj, records: [["value": obj]], headers: ["value"])
    }

    /// RFC 4180 compliant delimited table parser supporting quoted fields, embedded delimiters,
    /// escaped quotes (""), and multi-line quoted values.
    public static func parseDelimitedTable(_ text: String, separator: Character) -> (headers: [String], rows: [[String: String]]) {
        let rawRows = delimitedRows(text, separator: separator)
        guard let firstRow = rawRows.first else { return ([], []) }

        // Every column keeps a name of its own: records are keyed by header, so a repeated or
        // empty header would otherwise drop a whole column.
        var headers: [String] = []
        for index in 0..<(rawRows.map(\.count).max() ?? 0) {
            var name = index < firstRow.count ? firstRow[index].trimmingCharacters(in: .whitespaces) : ""
            if name.isEmpty { name = "column_\(index + 1)" }
            let base = name
            var counter = 2
            while headers.contains(name) {
                name = "\(base)_\(counter)"
                counter += 1
            }
            headers.append(name)
        }
        let records = rawRows.dropFirst().map { row in
            Dictionary(uniqueKeysWithValues: headers.enumerated().map { ($0.element, $0.offset < row.count ? row[$0.offset] : "") })
        }
        return (headers, records)
    }

    /// Rows and cells exactly as stored. Works on Unicode scalars because Swift treats the
    /// Windows line ending CR LF as one single character.
    static func delimitedRows(_ text: String, separator: Character) -> [[String]] {
        var rows: [[String]] = []
        var row: [String] = []
        var field = String.UnicodeScalarView()
        var inQuotes = false
        var wasQuoted = false
        let split = separator.unicodeScalars.first!
        let scalars = Array(text.unicodeScalars)

        func endRow() {
            row.append(String(field))
            field = String.UnicodeScalarView()
            // An empty line is no row, but a line with "" is a row whose only cell is empty.
            if row != [""] || wasQuoted { rows.append(row) }
            row = []
            wasQuoted = false
        }

        var i = 0
        while i < scalars.count {
            let scalar = scalars[i]
            let next = i + 1 < scalars.count ? scalars[i + 1] : nil
            if inQuotes {
                if scalar == "\"" {
                    if next == "\"" { field.append("\""); i += 1 } else { inQuotes = false }
                } else {
                    field.append(scalar)
                }
            } else if scalar == "\"" && field.isEmpty {
                inQuotes = true
                wasQuoted = true
            } else if scalar == split {
                row.append(String(field))
                field = String.UnicodeScalarView()
            } else if scalar == "\r" || scalar == "\n" {
                if scalar == "\r" && next == "\n" { i += 1 }
                endRow()
            } else {
                field.append(scalar)
            }
            i += 1
        }
        if !field.isEmpty || !row.isEmpty || wasQuoted { endRow() }
        return rows
    }

    /// RFC 4180 compliant delimited table serializer.
    public static func serializeDelimitedTable(headers: [String], rows: [[String: Any]], separator: String) -> String {
        guard !headers.isEmpty else { return "" }
        let headerLine = delimitedLine(headers, separator: separator)
        var lines: [String] = [headerLine]

        for row in rows {
            let fields = headers.map { key -> String in
                guard let val = row[key], !(val is NSNull) else { return "" }
                let str: String
                if let s = val as? String {
                    str = s
                } else if let dict = val as? [String: Any],
                          let data = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]),
                          let jsonStr = String(data: data, encoding: .utf8) {
                    str = jsonStr
                } else if let arr = val as? [Any],
                          let data = try? JSONSerialization.data(withJSONObject: arr, options: [.sortedKeys]),
                          let jsonStr = String(data: data, encoding: .utf8) {
                    str = jsonStr
                } else if let number = val as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() {
                    str = number.boolValue ? "true" : "false"
                } else {
                    str = "\(val)"
                }
                return str
            }
            lines.append(delimitedLine(fields, separator: separator))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private static func delimitedLine(_ cells: [String], separator: String) -> String {
        // Written as an empty line, a row with one empty cell would be skipped by every reader.
        if cells == [""] { return "\"\"" }
        return cells.map { escapeDelimitedField($0, separator: separator) }.joined(separator: separator)
    }

    private static func escapeDelimitedField(_ value: String, separator: String) -> String {
        let needsQuotes = value.contains(separator) || value.contains("\"") || value.unicodeScalars.contains { $0 == "\n" || $0 == "\r" }
        if needsQuotes {
            let escaped = value.replacingOccurrences(of: "\"", with: "\"\"")
            return "\"\(escaped)\""
        }
        return value
    }

    /// Parses YAML into Foundation types; an empty dictionary when the text cannot be read.
    public static func parseYAML(_ yaml: String) -> Any {
        (try? YAMLText.read(yaml)) ?? [String: Any]()
    }

    // MARK: - CAD DXF Parser and Vector Renderer (SVG & PDF)

    public enum DXFEntity: Equatable, Sendable {
        case line(x1: Double, y1: Double, x2: Double, y2: Double)
        case circle(cx: Double, cy: Double, r: Double)
        case arc(cx: Double, cy: Double, r: Double, startAngleDeg: Double, endAngleDeg: Double)
        case polyline(points: [(Double, Double)], closed: Bool)
        case text(x: Double, y: Double, height: Double, content: String)

        public static func == (lhs: DXFEntity, rhs: DXFEntity) -> Bool {
            switch (lhs, rhs) {
            case let (.line(ax1, ay1, ax2, ay2), .line(bx1, by1, bx2, by2)):
                return ax1 == bx1 && ay1 == by1 && ax2 == bx2 && ay2 == by2
            case let (.circle(acx, acy, ar), .circle(bcx, bcy, br)):
                return acx == bcx && acy == bcy && ar == br
            case let (.arc(acx, acy, ar, asA, aeA), .arc(bcx, bcy, br, bsA, beA)):
                return acx == bcx && acy == bcy && ar == br && asA == bsA && aeA == beA
            case let (.polyline(ap, ac), .polyline(bp, bc)):
                guard ac == bc && ap.count == bp.count else { return false }
                for (a, b) in zip(ap, bp) where a.0 != b.0 || a.1 != b.1 { return false }
                return true
            case let (.text(ax, ay, ah, at), .text(bx, by, bh, bt)):
                return ax == bx && ay == by && ah == bh && at == bt
            default:
                return false
            }
        }
    }

    /// Reads what the drawing shows: the entities themselves and the blocks that they place. A block
    /// is only a template, so its definition is not drawn at the spot where it was defined.
    public static func parseDXFEntities(_ dxf: String) -> [DXFEntity] {
        let rawLines = dxf
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")

        var records: [DXFRecord] = []
        var i = 0
        while i + 1 < rawLines.count {
            guard let code = Int(rawLines[i].trimmingCharacters(in: .whitespaces)) else {
                i += 1
                continue
            }
            let value = rawLines[i + 1]
            if code == 0 {
                records.append(DXFRecord(kind: value.trimmingCharacters(in: .whitespaces).uppercased()))
            } else if !records.isEmpty {
                records[records.count - 1].pairs.append((code, value))
            }
            i += 2
        }

        var blocks: [String: DXFBlock] = [:]
        var drawn: [DXFRecord] = []
        var section = ""
        var block: (name: String, content: DXFBlock)?
        for record in records {
            switch record.kind {
            case "SECTION":
                section = record.text(2).uppercased()
            case "ENDSEC":
                section = ""
            case "BLOCK":
                block = (record.text(2).uppercased(), DXFBlock(baseX: record.number(10), baseY: record.number(20)))
            case "ENDBLK":
                if let block { blocks[block.name] = block.content }
                block = nil
            default:
                if block != nil {
                    block?.content.records.append(record)
                } else if section.isEmpty || section == "ENTITIES" {
                    drawn.append(record)
                }
            }
        }

        var entities: [DXFEntity] = []
        var budget = 1_000_000
        expandDXF(drawn, blocks: blocks, placement: DXFPlacement(), depth: 0, budget: &budget, into: &entities)
        return entities
    }

    /// One object of a DXF file with its group codes.
    private struct DXFRecord {
        let kind: String
        var pairs: [(code: Int, value: String)] = []

        func text(_ code: Int) -> String {
            (pairs.first { $0.code == code }?.value ?? "").trimmingCharacters(in: .whitespaces)
        }

        func number(_ code: Int, default fallback: Double = 0) -> Double {
            pairs.first { $0.code == code }.flatMap { DXFRecord.number($0.value) } ?? fallback
        }

        /// Nil for what is no number, or no size that a drawing can have.
        static func number(_ text: String) -> Double? {
            Double(text.trimmingCharacters(in: .whitespaces)).flatMap { abs($0) < 1e15 ? $0 : nil }
        }

        var isClosed: Bool { (Int(text(70)) ?? 0) & 1 != 0 }

        /// Seen from behind: the object stores its x values with the opposite sign.
        var isMirrored: Bool { number(230, default: 1) < 0 }
    }

    private struct DXFBlock {
        let baseX: Double
        let baseY: Double
        var records: [DXFRecord] = []
    }

    /// Where the objects of a block land in the drawing: scaled, turned, then moved.
    private struct DXFPlacement {
        var a = 1.0, b = 0.0, c = 0.0, d = 1.0, x = 0.0, y = 0.0

        func point(_ px: Double, _ py: Double) -> (Double, Double) {
            (a * px + c * py + x, b * px + d * py + y)
        }

        /// This placement after `inner`.
        func after(_ inner: DXFPlacement) -> DXFPlacement {
            let origin = point(inner.x, inner.y)
            return DXFPlacement(a: a * inner.a + c * inner.b, b: b * inner.a + d * inner.b,
                                c: a * inner.c + c * inner.d, d: b * inner.c + d * inner.d, x: origin.0, y: origin.1)
        }

        static let mirror = DXFPlacement(a: -1)

        /// Size factor when circles stay circles and keep their direction, otherwise nil.
        var evenScale: Double? {
            let size = (a * a + b * b).squareRoot()
            return size > 0 && abs(a - d) <= size * 1e-9 && abs(b + c) <= size * 1e-9 ? size : nil
        }
    }

    private static func expandDXF(_ records: [DXFRecord], blocks: [String: DXFBlock], placement: DXFPlacement,
                                  depth: Int, budget: inout Int, into entities: inout [DXFEntity]) {
        for record in records {
            // Blocks can place each other, so a small file could ask for billions of objects.
            budget -= 1
            guard budget > 0 else { return }
            let own = record.isMirrored ? placement.after(.mirror) : placement
            let x = record.number(10), y = record.number(20)

            switch record.kind {
            case "LINE":
                let start = placement.point(x, y), end = placement.point(record.number(11), record.number(21))
                entities.append(.line(x1: start.0, y1: start.1, x2: end.0, y2: end.1))

            case "CIRCLE", "ARC":
                let radius = record.number(40)
                guard radius > 0 else { continue }
                let start = record.kind == "ARC" ? record.number(50) : 0
                var sweep = record.kind == "ARC" ? (record.number(51, default: 360) - start).truncatingRemainder(dividingBy: 360) : 360
                if sweep <= 0 { sweep += 360 }
                let isFull = sweep >= 360 - 1e-9
                if let scale = own.evenScale {
                    let center = own.point(x, y)
                    let turn = atan2(own.b, own.a) * 180 / .pi
                    if isFull {
                        entities.append(.circle(cx: center.0, cy: center.1, r: radius * scale))
                    } else {
                        let from = start + turn
                        entities.append(.arc(cx: center.0, cy: center.1, r: radius * scale, startAngleDeg: from,
                                             endAngleDeg: turn == 0 ? record.number(51, default: 360) : from + sweep))
                    }
                } else {
                    // Mirrored or stretched: drawn as a fine line along the curve.
                    let steps = max(2, Int((sweep / 5).rounded(.up)))
                    let points = (0...steps).map { step -> (Double, Double) in
                        let angle = (start + sweep * Double(step) / Double(steps)) * .pi / 180
                        return own.point(x + radius * cos(angle), y + radius * sin(angle))
                    }
                    entities.append(.polyline(points: isFull ? Array(points.dropLast()) : points, closed: isFull))
                }

            case "LWPOLYLINE":
                let points = dxfPolyline(record).map { own.point($0.0, $0.1) }
                if points.count >= 2 {
                    entities.append(.polyline(points: points, closed: record.isClosed))
                }

            case "TEXT", "MTEXT":
                let isMText = record.kind == "MTEXT"
                let stored = record.number(40)
                let height = stored > 0 ? stored : 12
                // Long MTEXT is stored in pieces of 250 characters, the last one under code 1.
                let text = record.pairs.filter { $0.code == 1 || (isMText && $0.code == 3) }.map(\.value).joined()
                let size = (own.c * own.c + own.d * own.d).squareRoot()
                for (index, line) in dxfTextLines(text, isMText: isMText).enumerated() where !line.isEmpty {
                    let spot = own.point(x, y - Double(index) * height * 5 / 3)
                    entities.append(.text(x: spot.0, y: spot.1, height: height * size, content: line))
                }

            case "INSERT", "DIMENSION":
                // The picture of a dimension is a block too, already stored in its place.
                guard depth < 16, let block = blocks[record.text(2).uppercased()] else { continue }
                var inner = DXFPlacement()
                if record.kind == "INSERT" {
                    let angle = record.number(50) * .pi / 180
                    let scaleX = record.number(41, default: 1), scaleY = record.number(42, default: 1)
                    inner = DXFPlacement(a: cos(angle) * scaleX, b: sin(angle) * scaleX, c: -sin(angle) * scaleY, d: cos(angle) * scaleY)
                    let base = inner.point(block.baseX, block.baseY)
                    inner.x = x - base.0
                    inner.y = y - base.1
                }
                expandDXF(block.records, blocks: blocks, placement: (record.kind == "INSERT" ? own : placement).after(inner),
                          depth: depth + 1, budget: &budget, into: &entities)

            default:
                break
            }
        }
    }

    /// The corners of a light polyline. A corner with a bulge (code 42) starts an arc to the next
    /// one: the bulge is the tangent of a quarter of its angle.
    private static func dxfPolyline(_ record: DXFRecord) -> [(Double, Double)] {
        var corners: [(x: Double, y: Double, bulge: Double)] = []
        var pendingX: Double?
        for (code, value) in record.pairs {
            let number = DXFRecord.number(value) ?? 0
            switch code {
            case 10:
                pendingX = number
            case 20:
                if let x = pendingX { corners.append((x, number, 0)) }
                pendingX = nil
            case 42:
                if !corners.isEmpty { corners[corners.count - 1].bulge = number }
            default:
                break
            }
        }
        let isClosed = record.isClosed
        var points: [(Double, Double)] = []
        for (index, corner) in corners.enumerated() {
            points.append((corner.x, corner.y))
            guard corner.bulge != 0, isClosed || index + 1 < corners.count else { continue }
            let next = corners[(index + 1) % corners.count]
            let dx = next.x - corner.x, dy = next.y - corner.y
            guard dx != 0 || dy != 0 else { continue }
            let angle = 4 * atan(corner.bulge)
            // Center of the arc, measured from the middle of the two corners.
            let offset = (1 - corner.bulge * corner.bulge) / (4 * corner.bulge)
            let centerX = (corner.x + next.x) / 2 - dy * offset
            let centerY = (corner.y + next.y) / 2 + dx * offset
            let steps = max(2, Int((abs(angle) * 36 / .pi).rounded(.up)))
            for step in 1..<steps {
                let turn = angle * Double(step) / Double(steps)
                let fromX = corner.x - centerX, fromY = corner.y - centerY
                points.append((centerX + fromX * cos(turn) - fromY * sin(turn), centerY + fromX * sin(turn) + fromY * cos(turn)))
            }
        }
        return points
    }

    /// Readable text of TEXT and MTEXT, without the formatting codes.
    private static func dxfTextLines(_ raw: String, isMText: Bool) -> [String] {
        let source = raw
            .replacingOccurrences(of: "%%c", with: "Ø", options: .caseInsensitive)
            .replacingOccurrences(of: "%%d", with: "°", options: .caseInsensitive)
            .replacingOccurrences(of: "%%p", with: "±", options: .caseInsensitive)
            .replacingOccurrences(of: "%%[uo]", with: "", options: [.regularExpression, .caseInsensitive])
        guard isMText else { return [source.trimmingCharacters(in: .whitespaces)] }

        var out = ""
        var rest = source[...]
        while let ch = rest.popFirst() {
            if ch == "{" || ch == "}" { continue }
            guard ch == "\\", let code = rest.popFirst() else { out.append(ch); continue }
            switch code {
            case "P", "N", "X":
                out.append("\n")
            case "~":
                out.append("\u{A0}")
            case "\\", "{", "}":
                out.append(code)
            case "L", "l", "O", "o", "K", "k":
                break
            case "S", "A", "C", "c", "F", "f", "H", "Q", "T", "W", "p":
                // These run to the next semicolon. Stacked fractions are written as 1/2.
                let end = rest.firstIndex(of: ";") ?? rest.endIndex
                if code == "S" {
                    out += rest[..<end].map { "^#".contains($0) ? "/" : String($0) }.joined()
                }
                rest = end == rest.endIndex ? "" : rest[rest.index(after: end)...]
            case "U":
                if rest.first == "+", let value = UInt32(rest.dropFirst().prefix(4), radix: 16), let scalar = Unicode.Scalar(value) {
                    out.unicodeScalars.append(scalar)
                    rest = rest.dropFirst(5)
                } else {
                    out += "\\U"
                }
            default:
                out += "\\\(code)"
            }
        }
        return out.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
    }

    private static func computeDXFBounds(_ entities: [DXFEntity]) -> (minX: Double, minY: Double, maxX: Double, maxY: Double) {
        guard !entities.isEmpty else {
            return (0, 0, 1000, 1000)
        }
        var minX = Double.greatestFiniteMagnitude
        var minY = Double.greatestFiniteMagnitude
        var maxX = -Double.greatestFiniteMagnitude
        var maxY = -Double.greatestFiniteMagnitude

        func include(_ x: Double, _ y: Double) {
            if x < minX { minX = x }
            if y < minY { minY = y }
            if x > maxX { maxX = x }
            if y > maxY { maxY = y }
        }

        for entity in entities {
            switch entity {
            case let .line(x1, y1, x2, y2):
                include(x1, y1)
                include(x2, y2)
            case let .circle(cx, cy, r), let .arc(cx, cy, r, _, _):
                include(cx - r, cy - r)
                include(cx + r, cy + r)
            case let .polyline(points, _):
                for (px, py) in points { include(px, py) }
            case let .text(x, y, h, content):
                include(x, y)
                include(x + Double(max(1, content.count)) * h * 0.6, y + h)
            }
        }

        if minX > maxX || minY > maxY {
            return (0, 0, 1000, 1000)
        }
        let spanX = max(10.0, maxX - minX)
        let spanY = max(10.0, maxY - minY)
        let padX = spanX * 0.1
        let padY = spanY * 0.1
        return (minX - padX, minY - padY, maxX + padX, maxY + padY)
    }

    public static func dxfToSVG(_ dxf: String) -> String {
        let entities = parseDXFEntities(dxf)
        let b = computeDXFBounds(entities)
        let width = max(1.0, b.maxX - b.minX)
        let height = max(1.0, b.maxY - b.minY)
        let strokeW = max(0.5, min(width, height) * 0.004)
        func flipY(_ y: Double) -> Double {
            return b.maxY - (y - b.minY)
        }

        var svg = String(
            format: "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"%.3f %.3f %.3f %.3f\" stroke=\"#1F2328\" stroke-width=\"%.3f\" fill=\"none\">\n",
            b.minX, b.minY, width, height, strokeW
        )

        for entity in entities {
            switch entity {
            case let .line(x1, y1, x2, y2):
                svg += String(format: "  <line x1=\"%.3f\" y1=\"%.3f\" x2=\"%.3f\" y2=\"%.3f\"/>\n", x1, flipY(y1), x2, flipY(y2))
            case let .circle(cx, cy, r):
                svg += String(format: "  <circle cx=\"%.3f\" cy=\"%.3f\" r=\"%.3f\"/>\n", cx, flipY(cy), r)
            case let .arc(cx, cy, r, startDeg, endDeg):
                let sRad = startDeg * .pi / 180.0
                let eRad = endDeg * .pi / 180.0
                let sx = cx + r * cos(sRad)
                let sy = flipY(cy + r * sin(sRad))
                let ex = cx + r * cos(eRad)
                let ey = flipY(cy + r * sin(eRad))
                var sweep = endDeg - startDeg
                if sweep < 0 { sweep += 360.0 }
                let largeArc = sweep > 180.0 ? 1 : 0
                svg += String(format: "  <path d=\"M %.3f %.3f A %.3f %.3f 0 %d 0 %.3f %.3f\"/>\n", sx, sy, r, r, largeArc, ex, ey)
            case let .polyline(points, closed):
                let pts = points.map { String(format: "%.3f,%.3f", $0.0, flipY($0.1)) }.joined(separator: " ")
                let tag = closed ? "polygon" : "polyline"
                svg += "  <\(tag) points=\"\(pts)\"/>\n"
            case let .text(x, y, h, content):
                let safe = escapeHTML(content)
                svg += String(format: "  <text x=\"%.3f\" y=\"%.3f\" font-family=\"system-ui, sans-serif\" font-size=\"%.3f\" fill=\"#1F2328\" stroke=\"none\">%@</text>\n", x, flipY(y), max(1.0, h), safe)
            }
        }

        svg += "</svg>\n"
        return svg
    }

    public static func dxfToPDF(_ dxf: String) -> Data {
        let entities = parseDXFEntities(dxf)
        var mediaBox = CGRect(x: 0, y: 0, width: 612, height: 792)
        let pdfData = NSMutableData()
        guard let consumer = CGDataConsumer(data: pdfData as CFMutableData),
              let context = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            return Data()
        }

        context.beginPDFPage(nil)
        context.setFillColor(NSColor.white.cgColor)
        context.fill(mediaBox)

        let b = computeDXFBounds(entities)
        let dxfW = max(1.0, b.maxX - b.minX)
        let dxfH = max(1.0, b.maxY - b.minY)
        let margin: Double = 48.0
        let availW = Double(mediaBox.width) - margin * 2.0
        let availH = Double(mediaBox.height) - margin * 2.0
        let scale = min(availW / dxfW, availH / dxfH)

        func mapPoint(_ x: Double, _ y: Double) -> CGPoint {
            let px = margin + (x - b.minX) * scale
            let py = margin + (y - b.minY) * scale
            return CGPoint(x: px, y: py)
        }

        context.setStrokeColor(NSColor.black.cgColor)
        context.setLineWidth(1.5)

            for entity in entities {
                switch entity {
                case let .line(x1, y1, x2, y2):
                    context.move(to: mapPoint(x1, y1))
                    context.addLine(to: mapPoint(x2, y2))
                    context.strokePath()
                case let .circle(cx, cy, r):
                    let c = mapPoint(cx, cy)
                    let sr = CGFloat(r * scale)
                    context.strokeEllipse(in: CGRect(x: c.x - sr, y: c.y - sr, width: sr * 2, height: sr * 2))
                case let .arc(cx, cy, r, startDeg, endDeg):
                    let c = mapPoint(cx, cy)
                    let sr = CGFloat(r * scale)
                    context.addArc(center: c, radius: sr, startAngle: CGFloat(startDeg * .pi / 180.0), endAngle: CGFloat(endDeg * .pi / 180.0), clockwise: false)
                    context.strokePath()
                case let .polyline(points, closed):
                    if let first = points.first {
                        context.move(to: mapPoint(first.0, first.1))
                        for pt in points.dropFirst() {
                            context.addLine(to: mapPoint(pt.0, pt.1))
                        }
                        if closed { context.closePath() }
                        context.strokePath()
                    }
                case let .text(x, y, h, content):
                    let pt = mapPoint(x, y)
                    let fontSize = max(8.0, min(36.0, CGFloat(h * scale)))
                    let attr = NSAttributedString(string: content, attributes: [
                        .font: NSFont.systemFont(ofSize: fontSize),
                        .foregroundColor: NSColor.black
                    ])
                    let line = CTLineCreateWithAttributedString(attr)
                    context.textPosition = pt
                    CTLineDraw(line, context)
                }
            }

        context.endPDFPage()
        context.closePDF()
        return pdfData as Data
    }

    // MARK: - CoreText & Attributed Document Rendering

    public static func renderAttributedStringToPDF(_ attr: NSAttributedString) -> Data {
        let framesetter = CTFramesetterCreateWithAttributedString(attr as CFAttributedString)
        var mediaBox = CGRect(x: 0, y: 0, width: 612, height: 792)
        let pdfData = NSMutableData()
        guard let consumer = CGDataConsumer(data: pdfData as CFMutableData),
              let context = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            return Data()
        }

        let margin: CGFloat = 54
        let printableRect = CGRect(x: margin, y: margin, width: 612 - margin * 2, height: 792 - margin * 2)

        if attr.length == 0 {
            context.beginPDFPage(nil)
            context.endPDFPage()
            context.closePDF()
            return pdfData as Data
        }

        var textIndex = 0
        while textIndex < attr.length {
            context.beginPDFPage(nil)
            let path = CGPath(rect: printableRect, transform: nil)
            let frame = CTFramesetterCreateFrame(framesetter, CFRangeMake(textIndex, 0), path, nil)
            CTFrameDraw(frame, context)
            let frameRange = CTFrameGetVisibleStringRange(frame)
            if frameRange.length == 0 {
                context.endPDFPage()
                break
            }
            textIndex += frameRange.length
            context.endPDFPage()
        }
        context.closePDF()
        return pdfData as Data
    }

    @MainActor
    public static func attributedStringFrom(url: URL, srcExt: String) throws -> NSAttributedString {
        if srcExt == "html" || srcExt == "htm" {
            return try importHTML(try readText(url), baseURL: url.deletingLastPathComponent())
        }
        if richSources.contains(srcExt) {
            return try NSAttributedString(url: url, options: [:], documentAttributes: nil)
        }
        if srcExt == "epub" {
            let result = NSMutableAttributedString()
            for (html, folder) in try epubChapters(url) {
                result.append(try importHTML(html, baseURL: folder))
                result.append(NSAttributedString(string: "\n"))
            }
            return result
        }
        let text = try readText(url)
        if srcExt == "md" || srcExt == "markdown" {
            return try importHTML(markdownToHTML(text, title: url.deletingPathExtension().lastPathComponent), baseURL: nil)
        }
        return NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: 12),
            .foregroundColor: NSColor.black
        ])
    }

    @MainActor
    public static func plainTextFrom(url: URL, srcExt: String) throws -> String {
        if richSources.contains(srcExt) || srcExt == "epub" {
            return try attributedStringFrom(url: url, srcExt: srcExt).string
        }
        return try readText(url)
    }

    /// The system importer would download pictures, styles and frames named in the page, which
    /// tells their servers that the file was opened. Everything remote is removed first.
    @MainActor
    private static func importHTML(_ html: String, baseURL: URL?) throws -> NSAttributedString {
        var options: [NSAttributedString.DocumentReadingOptionKey: Any] = [
            .documentType: NSAttributedString.DocumentType.html,
            .characterEncoding: String.Encoding.utf8.rawValue
        ]
        if let baseURL { options[.baseURL] = baseURL }
        return try NSAttributedString(data: Data(withoutRemoteContent(html).utf8), options: options, documentAttributes: nil)
    }

    static func withoutRemoteContent(_ html: String) -> String {
        let rules = [
            #"(?is)<script\b.*?</script\s*>"#,
            #"(?is)<(?:iframe|frame|object|embed|base|script|video|audio|source|applet)\b[^>]*>"#,
            #"(?is)<meta\b[^>]*http-equiv\s*=\s*["']?refresh[^>]*>"#,
            #"(?is)<(?:img|link|input|image|use)\b[^>]*(?:https?:|ftp:|["'=\s]//)[^>]*>"#,
            #"(?is)\bbackground\s*=\s*["']?\s*(?:https?:|ftp:|//)[^"'\s>]*["']?"#,
            #"(?is)@import[^;<]*;?"#,
            #"(?is)url\(\s*["']?\s*(?:https?:|ftp:|//)[^)]*\)"#
        ]
        return rules.reduce(html) { $0.replacingOccurrences(of: $1, with: "", options: .regularExpression) }
    }

    /// The chapters of an EPUB in reading order.
    private static func epubChapters(_ url: URL) throws -> [(html: String, folder: URL?)] {
        func member(_ path: String) throws -> Data {
            var pattern = ""
            for ch in path { pattern += "[*?".contains(ch) ? "[\(ch)]" : String(ch) }
            return try ToolRunner.check("/usr/bin/unzip", ["-p", "--", url.path, pattern]).output
        }
        func nodes(_ data: Data, _ path: String) throws -> [XMLElement] {
            try XMLDocument(data: data, options: [.nodeLoadExternalEntitiesNever]).nodes(forXPath: path).compactMap { $0 as? XMLElement }
        }
        let unreadable = SafeOutput.failure("\(url.lastPathComponent) is not a readable EPUB")
        guard let packagePath = try nodes(try member("META-INF/container.xml"), "//*[local-name()='rootfile']").first?
            .attribute(forName: "full-path")?.stringValue else { throw unreadable }
        let package = try member(packagePath)
        var files: [String: String] = [:]
        for item in try nodes(package, "//*[local-name()='manifest']/*[local-name()='item']") {
            if let id = item.attribute(forName: "id")?.stringValue, let href = item.attribute(forName: "href")?.stringValue {
                files[id] = href.removingPercentEncoding ?? href
            }
        }
        let folder = (packagePath as NSString).deletingLastPathComponent
        let chapters = try nodes(package, "//*[local-name()='spine']/*[local-name()='itemref']").map { item -> (html: String, folder: URL?) in
            guard let id = item.attribute(forName: "idref")?.stringValue, let href = files[id] else { throw unreadable }
            let path = ((folder as NSString).appendingPathComponent(href) as NSString).standardizingPath
            return (String(decoding: try member(path), as: UTF8.self), nil)
        }
        guard !chapters.isEmpty else { throw unreadable }
        return chapters
    }

    public static func markdownToHTML(_ md: String, title: String = "Document") -> String {
        let safeTitle = escapeHTML(title)
        var html = """
        <!DOCTYPE html>
        <html>
        <head>
        <meta charset=\"utf-8\">
        <title>\(safeTitle)</title>
        <style>
        body { font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Helvetica, Arial, sans-serif; font-size: 13pt; line-height: 1.6; color: #24292f; max-width: 800px; margin: 40px auto; padding: 0 24px; }
        h1 { font-size: 22pt; color: #FF6B00; border-bottom: 2px solid #FF6B00; padding-bottom: 8px; margin-top: 24px; }
        h2 { font-size: 16pt; color: #333; border-bottom: 1px solid #eaecef; padding-bottom: 6px; margin-top: 20px; }
        h3 { font-size: 14pt; color: #444; margin-top: 16px; }
        p { margin: 10px 0; }
        code { font-family: ui-monospace, Menlo, Monaco, monospace; font-size: 11pt; background: #f6f8fa; padding: 2px 5px; border-radius: 4px; border: 1px solid #e1e4e8; }
        pre { background: #f6f8fa; padding: 14px; border-radius: 6px; overflow-x: auto; border: 1px solid #e1e4e8; line-height: 1.45; }
        pre code { background: none; padding: 0; border: none; }
        blockquote { border-left: 4px solid #FF6B00; margin: 12px 0; padding: 4px 16px; color: #57606a; background: #fff8f0; border-radius: 0 4px 4px 0; }
        ul, ol { padding-left: 24px; margin: 8px 0; }
        li { margin: 4px 0; }
        hr { border: none; border-top: 1px solid #d0d7de; margin: 24px 0; }
        </style>
        </head>
        <body>
        """

        var inPre = false
        var inList = false
        let lines = md.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: .newlines)

        for rawLine in lines {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("```") {
                if inPre {
                    html += "</code></pre>\n"
                    inPre = false
                } else {
                    if inList { html += "</ul>\n"; inList = false }
                    html += "<pre><code>"
                    inPre = true
                }
                continue
            }
            if inPre {
                html += escapeHTML(rawLine) + "\n"
                continue
            }
            if line.isEmpty {
                if inList { html += "</ul>\n"; inList = false }
                continue
            }
            if line.hasPrefix("# ") {
                if inList { html += "</ul>\n"; inList = false }
                html += "<h1>\(formatInline(String(line.dropFirst(2))))</h1>\n"
            } else if line.hasPrefix("## ") {
                if inList { html += "</ul>\n"; inList = false }
                html += "<h2>\(formatInline(String(line.dropFirst(3))))</h2>\n"
            } else if line.hasPrefix("### ") {
                if inList { html += "</ul>\n"; inList = false }
                html += "<h3>\(formatInline(String(line.dropFirst(4))))</h3>\n"
            } else if line.hasPrefix("> ") {
                if inList { html += "</ul>\n"; inList = false }
                html += "<blockquote><p>\(formatInline(String(line.dropFirst(2))))</p></blockquote>\n"
            } else if line.hasPrefix("- ") || line.hasPrefix("* ") {
                if !inList {
                    html += "<ul>\n"
                    inList = true
                }
                html += "<li>\(formatInline(String(line.dropFirst(2))))</li>\n"
            } else if line == "---" || line == "***" {
                if inList { html += "</ul>\n"; inList = false }
                html += "<hr/>\n"
            } else {
                if inList { html += "</ul>\n"; inList = false }
                html += "<p>\(formatInline(rawLine))</p>\n"
            }
        }
        if inPre { html += "</code></pre>\n" }
        if inList { html += "</ul>\n" }
        html += "</body></html>"
        return html
    }

    private static func formatInline(_ text: String) -> String {
        // Code is set aside first: a star inside it is a star. The marker cannot occur in the text.
        var result = escapeHTML(text.replacingOccurrences(of: "\u{1A}", with: ""))
        var code: [String] = []
        while let span = result.range(of: #"`[^`]+`"#, options: .regularExpression) {
            code.append("<code>\(result[span].dropFirst().dropLast())</code>")
            result.replaceSubrange(span, with: "\u{1A}\(code.count - 1)\u{1A}")
        }
        // Stars with spaces on the inside, as in 5 * 3 * 2, are not emphasis.
        result = result.replacingOccurrences(of: #"\*\*(?=\S)(.+?)(?<=\S)\*\*"#, with: "<strong>$1</strong>", options: .regularExpression)
        result = result.replacingOccurrences(of: #"(?<!\*)\*(?=[^\s*])(.+?)(?<=[^\s*])\*(?!\*)"#, with: "<em>$1</em>", options: .regularExpression)
        for (index, span) in code.enumerated() {
            result = result.replacingOccurrences(of: "\u{1A}\(index)\u{1A}", with: span)
        }
        return result
    }

    private static func escapeHTML(_ text: String) -> String {
        return text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    public static func createEPUB(title: String, text: String, destinationURL: URL) throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("epub_\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tempDir) }
        let metaInf = tempDir.appendingPathComponent("META-INF")
        let oebps = tempDir.appendingPathComponent("OEBPS")
        try fm.createDirectory(at: metaInf, withIntermediateDirectories: true)
        try fm.createDirectory(at: oebps, withIntermediateDirectories: true)

        let mimetypeURL = tempDir.appendingPathComponent("mimetype")
        try "application/epub+zip".write(to: mimetypeURL, atomically: true, encoding: .ascii)

        let containerXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
            <rootfiles>
                <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
            </rootfiles>
        </container>
        """
        try containerXML.write(to: metaInf.appendingPathComponent("container.xml"), atomically: true, encoding: .utf8)

        let safeTitle = escapeHTML(title)
        // XML 1.0 has no way to write control characters.
        let printable = String(String.UnicodeScalarView(text.unicodeScalars.filter { $0.value >= 0x20 || $0 == "\n" || $0 == "\t" || $0 == "\r" }))
        let bodyHTML = printable.components(separatedBy: .newlines).map { "<p>\(escapeHTML($0))</p>" }.joined(separator: "\n")
        let chapterXHTML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE html>
        <html xmlns="http://www.w3.org/1999/xhtml">
        <head><title>\(safeTitle)</title></head>
        <body>
            <h1>\(safeTitle)</h1>
            \(bodyHTML)
        </body>
        </html>
        """
        try chapterXHTML.write(to: oebps.appendingPathComponent("chapter1.xhtml"), atomically: true, encoding: .utf8)

        let navigation = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE html>
        <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
        <head><title>\(safeTitle)</title></head>
        <body><nav epub:type="toc"><ol><li><a href="chapter1.xhtml">\(safeTitle)</a></li></ol></nav></body>
        </html>
        """
        try navigation.write(to: oebps.appendingPathComponent("nav.xhtml"), atomically: true, encoding: .utf8)

        let bookId = UUID().uuidString
        let contentOPF = """
        <?xml version="1.0" encoding="UTF-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" unique-identifier="BookId" version="3.0">
            <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                <dc:title>\(safeTitle)</dc:title>
                <dc:identifier id="BookId">urn:uuid:\(bookId)</dc:identifier>
                <dc:language>und</dc:language>
                <meta property="dcterms:modified">\(ISO8601DateFormatter().string(from: Date()))</meta>
            </metadata>
            <manifest>
                <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
                <item id="chapter1" href="chapter1.xhtml" media-type="application/xhtml+xml"/>
            </manifest>
            <spine>
                <itemref idref="chapter1"/>
            </spine>
        </package>
        """
        try contentOPF.write(to: oebps.appendingPathComponent("content.opf"), atomically: true, encoding: .utf8)

        // The type marker has to come first and uncompressed, or readers reject the book.
        try? fm.removeItem(at: destinationURL)
        try ToolRunner.check("/usr/bin/zip", ["-q", "-X", "-0", destinationURL.path, "mimetype"], currentDirectory: tempDir)
        try ToolRunner.check("/usr/bin/zip", ["-q", "-X", "-r", destinationURL.path, "META-INF", "OEBPS"], currentDirectory: tempDir)
    }
}
