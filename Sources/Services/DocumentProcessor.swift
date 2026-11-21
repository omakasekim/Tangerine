import Foundation
import AppKit
import CoreGraphics
import CoreText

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
                overwrite: overwrite
            )

            // 1. Subtitle conversions (SRT, VTT, ASS, SSA -> VTT, SRT, TXT)
            if srcExt == "srt" || srcExt == "vtt" || srcExt == "ass" || srcExt == "ssa" {
                let content = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
                if targetExt == "vtt" {
                    let vtt = convertSubtitleToVTT(content, sourceExtension: srcExt)
                    try vtt.write(to: outputURL, atomically: true, encoding: .utf8)
                    results.append(outputURL)
                } else if targetExt == "txt" {
                    let plain = stripSubtitlesToPlain(content, sourceExtension: srcExt)
                    try plain.write(to: outputURL, atomically: true, encoding: .utf8)
                    results.append(outputURL)
                } else if targetExt == "srt" {
                    let srt = convertSubtitleToSRT(content, sourceExtension: srcExt)
                    try srt.write(to: outputURL, atomically: true, encoding: .utf8)
                    results.append(outputURL)
                }
                continue
            }

            // 2. Structured data & spreadsheet conversions (JSON, JSONL, YAML, YML, CSV, TSV)
            let structuredSources: Set<String> = ["json", "jsonl", "yaml", "yml", "csv", "tsv"]
            let structuredTargets: Set<String> = ["json", "jsonl", "yaml", "csv", "tsv"]
            if structuredSources.contains(srcExt) && structuredTargets.contains(targetExt) {
                if let text = try? String(contentsOf: url, encoding: .utf8),
                   let converted = try? convertStructuredData(text: text, from: srcExt, to: targetExt) {
                    try converted.write(to: outputURL, atomically: true, encoding: .utf8)
                    results.append(outputURL)
                    continue
                }
            }

            // 3. CAD: DXF to SVG / PDF
            if srcExt == "dxf" && (targetExt == "svg" || targetExt == "pdf") {
                if let content = try? String(contentsOf: url, encoding: .utf8) {
                    if targetExt == "svg" {
                        let svg = dxfToSVG(content)
                        try svg.write(to: outputURL, atomically: true, encoding: .utf8)
                        results.append(outputURL)
                    } else {
                        let pdfData = dxfToPDF(content)
                        try pdfData.write(to: outputURL)
                        results.append(outputURL)
                    }
                    continue
                }
            }

            // 4. Standard document conversion pipeline
            let attr = attributedStringFrom(url: url, srcExt: srcExt)

            if targetExt == "pdf" {
                let pdfData = renderAttributedStringToPDF(attr)
                try pdfData.write(to: outputURL)
                results.append(outputURL)
            } else if targetExt == "docx" {
                if let docxData = try? attr.data(from: NSRange(location: 0, length: attr.length), documentAttributes: [.documentType: NSAttributedString.DocumentType.officeOpenXML]) {
                    try docxData.write(to: outputURL)
                    results.append(outputURL)
                }
            } else if targetExt == "rtf" {
                if let rtfData = try? attr.data(from: NSRange(location: 0, length: attr.length), documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf]) {
                    try rtfData.write(to: outputURL)
                    results.append(outputURL)
                }
            } else if targetExt == "html" {
                if srcExt == "md" || srcExt == "markdown" || srcExt == "txt" {
                    let text = (try? String(contentsOf: url, encoding: .utf8)) ?? attr.string
                    let html = markdownToHTML(text, title: url.deletingPathExtension().lastPathComponent)
                    try html.write(to: outputURL, atomically: true, encoding: .utf8)
                    results.append(outputURL)
                } else if let htmlData = try? attr.data(from: NSRange(location: 0, length: attr.length), documentAttributes: [.documentType: NSAttributedString.DocumentType.html]) {
                    try htmlData.write(to: outputURL)
                    results.append(outputURL)
                }
            } else if targetExt == "epub" {
                let text = plainTextFrom(url: url, srcExt: srcExt)
                try createEPUB(title: url.deletingPathExtension().lastPathComponent, text: text, destinationURL: outputURL)
                results.append(outputURL)
            } else if targetExt == "txt" || targetExt == "md" {
                let text = plainTextFrom(url: url, srcExt: srcExt)
                try text.write(to: outputURL, atomically: true, encoding: .utf8)
                results.append(outputURL)
            }
        }

        return results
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
                let rawText = parts[9]
                    .replacingOccurrences(of: #"\{[^}]*\}"#, with: "", options: .regularExpression)
                    .replacingOccurrences(of: "\\N", with: "\n")
                    .replacingOccurrences(of: "\\n", with: "\n")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !rawText.isEmpty {
                    cues.append(SubtitleCue(startMillis: startMs, endMillis: endMs, text: rawText))
                }
            }
            if !cues.isEmpty { return cues }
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
        guard let secs = Int(secParts[0]) else { return nil }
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
        let cues = parseSubtitleCues(content, sourceExtension: sourceExtension)
        if !cues.isEmpty {
            var out = "WEBVTT\n\n"
            for (idx, cue) in cues.enumerated() {
                out += "\(idx + 1)\n"
                out += "\(formatTimestamp(cue.startMillis, separator: ".")) --> \(formatTimestamp(cue.endMillis, separator: "."))\n"
                out += "\(cue.text)\n\n"
            }
            return out
        }
        // Fallback line-based conversion
        let lines = content.components(separatedBy: .newlines)
        var result = "WEBVTT\n\n"
        for line in lines {
            if line.contains("-->") {
                result += line.replacingOccurrences(of: ",", with: ".") + "\n"
            } else {
                result += line + "\n"
            }
        }
        return result
    }

    private static func convertSubtitleToSRT(_ content: String, sourceExtension: String) -> String {
        let cues = parseSubtitleCues(content, sourceExtension: sourceExtension)
        if !cues.isEmpty {
            var out = ""
            for (idx, cue) in cues.enumerated() {
                out += "\(idx + 1)\n"
                out += "\(formatTimestamp(cue.startMillis, separator: ",")) --> \(formatTimestamp(cue.endMillis, separator: ","))\n"
                out += "\(cue.text)\n\n"
            }
            return out
        }
        let lines = content.components(separatedBy: .newlines)
        var result = ""
        var count = 1
        for line in lines {
            if line.trimmingCharacters(in: .whitespaces) == "WEBVTT" { continue }
            if line.contains("-->") {
                result += "\(count)\n"
                count += 1
                result += line.replacingOccurrences(of: ".", with: ",") + "\n"
            } else {
                result += line + "\n"
            }
        }
        return result
    }

    private static func stripSubtitlesToPlain(_ content: String, sourceExtension: String) -> String {
        let cues = parseSubtitleCues(content, sourceExtension: sourceExtension)
        if !cues.isEmpty {
            return cues.map(\.text).joined(separator: "\n") + "\n"
        }
        let lines = content.components(separatedBy: .newlines)
        var result = ""
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed == "WEBVTT" { continue }
            if Int(trimmed) != nil { continue }
            if trimmed.contains("-->") { continue }
            result += trimmed + "\n"
        }
        return result
    }

    // MARK: - Structured Data & Tabular Processing (CSV, TSV, JSON, JSONL, YAML)

    public static func convertStructuredData(text: String, from srcExt: String, to targetExt: String) throws -> String {
        let normSrc = ConversionMatrix.normalizeExtension(srcExt)
        let normTarget = ConversionMatrix.normalizeExtension(targetExt)

        let parsed = try parseStructuredInput(text: text, format: normSrc)

        switch normTarget {
        case "json":
            let data = try JSONSerialization.data(withJSONObject: parsed.rootObject, options: [.prettyPrinted, .sortedKeys])
            return (String(data: data, encoding: .utf8) ?? "[]") + "\n"

        case "jsonl":
            var lines: [String] = []
            for record in parsed.records {
                let data = try JSONSerialization.data(withJSONObject: record, options: [.sortedKeys])
                if let line = String(data: data, encoding: .utf8) {
                    lines.append(line)
                }
            }
            return lines.joined(separator: "\n") + (lines.isEmpty ? "" : "\n")

        case "yaml":
            return jsonToYAML(parsed.rootObject, indent: 0)

        case "csv":
            return serializeDelimitedTable(headers: parsed.headers, rows: parsed.records, separator: ",")

        case "tsv":
            return serializeDelimitedTable(headers: parsed.headers, rows: parsed.records, separator: "\t")

        default:
            throw NSError(domain: "Tangerine.Document", code: 20, userInfo: [NSLocalizedDescriptionKey: "Unsupported structured target format: \(targetExt)"])
        }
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
            let obj = parseYAML(text)
            return normalizeJSONRoot(obj)

        default:
            throw NSError(domain: "Tangerine.Document", code: 22, userInfo: [NSLocalizedDescriptionKey: "Unsupported structured source format: \(format)"])
        }
    }

    private static func parseJSONL(_ text: String) throws -> ParsedStructuredData {
        var records: [[String: Any]] = []
        var headerSet: Set<String> = []
        var orderedHeaders: [String] = []

        for rawLine in text.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            guard let data = trimmed.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) else {
                throw NSError(domain: "Tangerine.Document", code: 23, userInfo: [NSLocalizedDescriptionKey: "Invalid JSONL line"])
            }
            if let dict = obj as? [String: Any] {
                records.append(dict)
                for k in dict.keys.sorted() where !headerSet.contains(k) {
                    headerSet.insert(k)
                    orderedHeaders.append(k)
                }
            }
        }
        return ParsedStructuredData(rootObject: records, records: records, headers: orderedHeaders.sorted())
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
            let wrapped = arr.enumerated().map { ["index": $0.offset, "value": "\($0.element)"] as [String: Any] }
            return ParsedStructuredData(rootObject: arr, records: wrapped, headers: ["index", "value"])
        }
        return ParsedStructuredData(rootObject: [obj], records: [["value": "\(obj)"]], headers: ["value"])
    }

    /// RFC 4180 compliant delimited table parser supporting quoted fields, embedded delimiters,
    /// escaped quotes (""), and multi-line quoted values.
    public static func parseDelimitedTable(_ text: String, separator: Character) -> (headers: [String], rows: [[String: String]]) {
        var rawRows: [[String]] = []
        var currentRow: [String] = []
        var currentField = ""
        var inQuotes = false

        let chars = Array(text)
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if inQuotes {
                if ch == "\"" {
                    if i + 1 < chars.count && chars[i + 1] == "\"" {
                        currentField.append("\"")
                        i += 2
                        continue
                    } else {
                        inQuotes = false
                        i += 1
                        continue
                    }
                } else {
                    currentField.append(ch)
                    i += 1
                    continue
                }
            } else {
                if ch == "\"" && currentField.isEmpty {
                    inQuotes = true
                    i += 1
                    continue
                } else if ch == separator {
                    currentRow.append(currentField)
                    currentField = ""
                    i += 1
                    continue
                } else if ch == "\r" || ch == "\n" {
                    if ch == "\r" && i + 1 < chars.count && chars[i + 1] == "\n" {
                        i += 1
                    }
                    currentRow.append(currentField)
                    currentField = ""
                    if !(currentRow.count == 1 && currentRow[0].isEmpty) {
                        rawRows.append(currentRow)
                    }
                    currentRow = []
                    i += 1
                    continue
                } else {
                    currentField.append(ch)
                    i += 1
                    continue
                }
            }
        }

        if !currentField.isEmpty || !currentRow.isEmpty {
            currentRow.append(currentField)
            if !(currentRow.count == 1 && currentRow[0].isEmpty) {
                rawRows.append(currentRow)
            }
        }

        guard let firstRow = rawRows.first else {
            return ([], [])
        }
        let headers = firstRow.map { $0.trimmingCharacters(in: .whitespaces) }
        var records: [[String: String]] = []
        for row in rawRows.dropFirst() {
            var dict: [String: String] = [:]
            for (idx, header) in headers.enumerated() where !header.isEmpty {
                dict[header] = idx < row.count ? row[idx] : ""
            }
            records.append(dict)
        }
        return (headers, records)
    }

    /// RFC 4180 compliant delimited table serializer.
    public static func serializeDelimitedTable(headers: [String], rows: [[String: Any]], separator: String) -> String {
        guard !headers.isEmpty else { return "" }
        let headerLine = headers.map { escapeDelimitedField($0, separator: separator) }.joined(separator: separator)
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
                } else {
                    str = "\(val)"
                }
                return escapeDelimitedField(str, separator: separator)
            }
            lines.append(fields.joined(separator: separator))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private static func escapeDelimitedField(_ value: String, separator: String) -> String {
        let needsQuotes = value.contains(separator) || value.contains("\"") || value.contains("\n") || value.contains("\r")
        if needsQuotes {
            let escaped = value.replacingOccurrences(of: "\"", with: "\"\"")
            return "\"\(escaped)\""
        }
        return value
    }

    private static func jsonToYAML(_ object: Any, indent: Int) -> String {
        let pad = String(repeating: "  ", count: indent)
        if let dict = object as? [String: Any] {
            if dict.isEmpty { return "\(pad){}\n" }
            var out = ""
            for (key, val) in dict.sorted(by: { $0.key < $1.key }) {
                if let subDict = val as? [String: Any] {
                    out += "\(pad)\(key):\n" + jsonToYAML(subDict, indent: indent + 1)
                } else if let subArr = val as? [Any] {
                    out += "\(pad)\(key):\n" + jsonToYAML(subArr, indent: indent + 1)
                } else {
                    out += "\(pad)\(key): \(formatYAMLScalar(val))\n"
                }
            }
            return out
        } else if let arr = object as? [Any] {
            if arr.isEmpty { return "\(pad)[]\n" }
            var out = ""
            for val in arr {
                if let sub = val as? [String: Any] {
                    let sorted = sub.sorted(by: { $0.key < $1.key })
                    if let first = sorted.first {
                        if let nestedDict = first.value as? [String: Any] {
                            out += "\(pad)- \(first.key):\n" + jsonToYAML(nestedDict, indent: indent + 2)
                        } else if let nestedArr = first.value as? [Any] {
                            out += "\(pad)- \(first.key):\n" + jsonToYAML(nestedArr, indent: indent + 2)
                        } else {
                            out += "\(pad)- \(first.key): \(formatYAMLScalar(first.value))\n"
                        }
                        let itemPad = String(repeating: "  ", count: indent + 1)
                        for pair in sorted.dropFirst() {
                            if let nestedDict = pair.value as? [String: Any] {
                                out += "\(itemPad)\(pair.key):\n" + jsonToYAML(nestedDict, indent: indent + 2)
                            } else if let nestedArr = pair.value as? [Any] {
                                out += "\(itemPad)\(pair.key):\n" + jsonToYAML(nestedArr, indent: indent + 2)
                            } else {
                                out += "\(itemPad)\(pair.key): \(formatYAMLScalar(pair.value))\n"
                            }
                        }
                    } else {
                        out += "\(pad)- {}\n"
                    }
                } else {
                    out += "\(pad)- \(formatYAMLScalar(val))\n"
                }
            }
            return out
        }
        return "\(pad)\(formatYAMLScalar(object))\n"
    }

    private static func formatYAMLScalar(_ value: Any) -> String {
        if value is NSNull { return "null" }
        if let b = value as? Bool { return b ? "true" : "false" }
        if let n = value as? NSNumber {
            if CFGetTypeID(n) == CFBooleanGetTypeID() {
                return n.boolValue ? "true" : "false"
            }
            return "\(n)"
        }
        let s = "\(value)"
        if s.isEmpty { return "\"\"" }
        let needsQuotes = s.contains(":") || s.contains("#") || s.contains("\n") || s.contains("\"") || s.hasPrefix(" ") || s.hasSuffix(" ") || s.hasPrefix("-")
        if needsQuotes {
            let escaped = s
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
                .replacingOccurrences(of: "\n", with: "\\n")
            return "\"\(escaped)\""
        }
        return s
    }

    /// Parses common YAML mappings and sequences of mappings into Foundation types.
    public static func parseYAML(_ yaml: String) -> Any {
        let rawLines = yaml
            .replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")

        var lines: [(indent: Int, text: String)] = []
        for raw in rawLines {
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") || trimmed == "---" || trimmed == "..." {
                continue
            }
            let indent = raw.prefix(while: { $0 == " " }).count
            lines.append((indent, trimmed))
        }

        guard let first = lines.first else { return [String: Any]() }

        if first.text.hasPrefix("-") {
            var list: [[String: Any]] = []
            var currentItem: [String: Any]? = nil

            for (_, text) in lines {
                if text.hasPrefix("-") {
                    if let existing = currentItem {
                        list.append(existing)
                    }
                    currentItem = [:]
                    let afterDash = String(text.dropFirst()).trimmingCharacters(in: .whitespaces)
                    if !afterDash.isEmpty, let (k, v) = splitYAMLKeyValue(afterDash) {
                        currentItem?[k] = parseYAMLScalar(v)
                    }
                } else if let (k, v) = splitYAMLKeyValue(text) {
                    if currentItem == nil { currentItem = [:] }
                    currentItem?[k] = parseYAMLScalar(v)
                }
            }
            if let existing = currentItem {
                list.append(existing)
            }
            return list
        } else {
            var idx = 0
            return parseYAMLMapping(lines: lines, index: &idx, baseIndent: first.indent)
        }
    }

    private static func parseYAMLMapping(lines: [(indent: Int, text: String)], index: inout Int, baseIndent: Int) -> [String: Any] {
        var result: [String: Any] = [:]
        while index < lines.count {
            let (indent, text) = lines[index]
            if indent < baseIndent { break }
            if text.hasPrefix("-") { break }

            guard let (key, valStr) = splitYAMLKeyValue(text) else {
                index += 1
                continue
            }
            index += 1
            if valStr.isEmpty {
                if index < lines.count && lines[index].indent > indent {
                    let nextIndent = lines[index].indent
                    if lines[index].text.hasPrefix("-") {
                        var arr: [Any] = []
                        while index < lines.count && lines[index].indent >= nextIndent && lines[index].text.hasPrefix("-") {
                            let itemText = String(lines[index].text.dropFirst()).trimmingCharacters(in: .whitespaces)
                            index += 1
                            if let (ik, iv) = splitYAMLKeyValue(itemText) {
                                var itemDict: [String: Any] = [ik: parseYAMLScalar(iv)]
                                while index < lines.count && lines[index].indent > nextIndent && !lines[index].text.hasPrefix("-") {
                                    if let (subK, subV) = splitYAMLKeyValue(lines[index].text) {
                                        itemDict[subK] = parseYAMLScalar(subV)
                                    }
                                    index += 1
                                }
                                arr.append(itemDict)
                            } else if !itemText.isEmpty {
                                arr.append(parseYAMLScalar(itemText))
                            }
                        }
                        result[key] = arr
                    } else {
                        result[key] = parseYAMLMapping(lines: lines, index: &index, baseIndent: nextIndent)
                    }
                } else {
                    result[key] = ""
                }
            } else {
                result[key] = parseYAMLScalar(valStr)
            }
        }
        return result
    }

    private static func splitYAMLKeyValue(_ line: String) -> (String, String)? {
        guard let colonIdx = line.firstIndex(of: ":") else { return nil }
        let key = String(line[..<colonIdx]).trimmingCharacters(in: .whitespaces)
        guard !key.isEmpty else { return nil }
        let value = String(line[line.index(after: colonIdx)...]).trimmingCharacters(in: .whitespaces)
        return (unquoteYAMLScalar(key), value)
    }

    private static func parseYAMLScalar(_ raw: String) -> Any {
        if raw == "{}" { return [String: Any]() }
        if raw == "[]" { return [Any]() }
        if raw.hasPrefix("\"") && raw.hasSuffix("\"") && raw.count >= 2 {
            return unquoteYAMLScalar(raw)
        }
        if raw.hasPrefix("'") && raw.hasSuffix("'") && raw.count >= 2 {
            return unquoteYAMLScalar(raw)
        }
        return raw
    }

    private static func unquoteYAMLScalar(_ raw: String) -> String {
        if (raw.hasPrefix("\"") && raw.hasSuffix("\"")) || (raw.hasPrefix("'") && raw.hasSuffix("'")), raw.count >= 2 {
            let inner = String(raw.dropFirst().dropLast())
            return inner
                .replacingOccurrences(of: "\\n", with: "\n")
                .replacingOccurrences(of: "\\\"", with: "\"")
                .replacingOccurrences(of: "\\\\", with: "\\")
        }
        return raw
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

    public static func parseDXFEntities(_ dxf: String) -> [DXFEntity] {
        let rawLines = dxf
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")

        var pairs: [(code: Int, value: String)] = []
        var i = 0
        while i + 1 < rawLines.count {
            let codeStr = rawLines[i].trimmingCharacters(in: .whitespaces)
            let valStr = rawLines[i + 1].trimmingCharacters(in: .whitespaces)
            if let code = Int(codeStr) {
                pairs.append((code, valStr))
                i += 2
            } else {
                i += 1
            }
        }

        let entityTypes: Set<String> = ["LINE", "CIRCLE", "ARC", "LWPOLYLINE", "TEXT", "MTEXT"]
        var entities: [DXFEntity] = []
        var idx = 0

        while idx < pairs.count {
            let pair = pairs[idx]
            guard pair.code == 0, entityTypes.contains(pair.value.uppercased()) else {
                idx += 1
                continue
            }
            let kind = pair.value.uppercased()
            idx += 1

            var x1: Double = 0, y1: Double = 0, x2: Double = 0, y2: Double = 0
            var radius: Double = 0, startAng: Double = 0, endAng: Double = 360
            var flags: Int = 0
            var textVal: String = ""
            var heightVal: Double = 12.0
            var polyPoints: [(Double, Double)] = []
            var pendingX: Double? = nil

            while idx < pairs.count && pairs[idx].code != 0 {
                let c = pairs[idx].code
                let v = pairs[idx].value
                switch c {
                case 10:
                    let d = Double(v) ?? 0
                    x1 = d
                    if kind == "LWPOLYLINE" {
                        pendingX = d
                    }
                case 20:
                    let d = Double(v) ?? 0
                    y1 = d
                    if kind == "LWPOLYLINE", let px = pendingX {
                        polyPoints.append((px, d))
                        pendingX = nil
                    }
                case 11:
                    x2 = Double(v) ?? 0
                case 21:
                    y2 = Double(v) ?? 0
                case 40:
                    let d = Double(v) ?? 0
                    radius = d
                    if d > 0 { heightVal = d }
                case 50:
                    startAng = Double(v) ?? 0
                case 51:
                    endAng = Double(v) ?? 360
                case 70:
                    flags = Int(v) ?? 0
                case 1:
                    textVal = v
                default:
                    break
                }
                idx += 1
            }

            switch kind {
            case "LINE":
                entities.append(.line(x1: x1, y1: y1, x2: x2, y2: y2))
            case "CIRCLE":
                if radius > 0 {
                    entities.append(.circle(cx: x1, cy: y1, r: radius))
                }
            case "ARC":
                if radius > 0 {
                    entities.append(.arc(cx: x1, cy: y1, r: radius, startAngleDeg: startAng, endAngleDeg: endAng))
                }
            case "LWPOLYLINE":
                if polyPoints.count >= 2 {
                    entities.append(.polyline(points: polyPoints, closed: (flags & 1) != 0))
                }
            case "TEXT", "MTEXT":
                if !textVal.isEmpty {
                    entities.append(.text(x: x1, y: y1, height: heightVal, content: textVal))
                }
            default:
                break
            }
        }

        return entities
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
        if entities.isEmpty {
            return """
            <?xml version="1.0" encoding="UTF-8"?>
            <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1000 1000" stroke="#222222" stroke-width="2" fill="none">
              <rect x="50" y="50" width="900" height="900" stroke="#FF6B00" stroke-width="4" rx="20" fill="#FFF9F0"/>
              <text x="500" y="500" text-anchor="middle" font-family="system-ui" font-size="28" fill="#FF6B00">Tangerine CAD Render</text>
            </svg>
            """
        }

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

        if entities.isEmpty {
            let attr = NSAttributedString(string: "Tangerine CAD Render", attributes: [
                .font: NSFont.boldSystemFont(ofSize: 20),
                .foregroundColor: NSColor.black
            ])
            let line = CTLineCreateWithAttributedString(attr)
            context.textPosition = CGPoint(x: 200, y: 396)
            CTLineDraw(line, context)
        } else {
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

    public static func attributedStringFrom(url: URL, srcExt: String) -> NSAttributedString {
        if srcExt == "rtf" || srcExt == "rtfd" || srcExt == "docx" || srcExt == "doc" || srcExt == "html" || srcExt == "htm" {
            if let attr = try? NSAttributedString(url: url, options: [:], documentAttributes: nil) {
                return attr
            }
        }

        let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        if srcExt == "md" || srcExt == "markdown" {
            let html = markdownToHTML(text, title: url.deletingPathExtension().lastPathComponent)
            if let data = html.data(using: .utf8),
               let attr = try? NSAttributedString(data: data, options: [.documentType: NSAttributedString.DocumentType.html, .characterEncoding: String.Encoding.utf8.rawValue], documentAttributes: nil) {
                return attr
            }
        }

        return NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: 12),
            .foregroundColor: NSColor.black
        ])
    }

    public static func plainTextFrom(url: URL, srcExt: String) -> String {
        if srcExt == "rtf" || srcExt == "rtfd" || srcExt == "docx" || srcExt == "doc" || srcExt == "html" || srcExt == "htm" {
            if let attr = try? NSAttributedString(url: url, options: [:], documentAttributes: nil) {
                return attr.string
            }
        }
        return (try? String(contentsOf: url, encoding: .utf8)) ?? ""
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
        let lines = md.components(separatedBy: .newlines)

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
        var result = escapeHTML(text)
        result = result.replacingOccurrences(of: #"\*\*(.+?)\*\*"#, with: "<strong>$1</strong>", options: .regularExpression)
        result = result.replacingOccurrences(of: #"\*(.+?)\*"#, with: "<em>$1</em>", options: .regularExpression)
        result = result.replacingOccurrences(of: #"`(.+?)`"#, with: "<code>$1</code>", options: .regularExpression)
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
        let bodyHTML = text.components(separatedBy: .newlines).map { "<p>\(escapeHTML($0))</p>" }.joined(separator: "\n")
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

        let bookId = UUID().uuidString
        let contentOPF = """
        <?xml version="1.0" encoding="UTF-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" unique-identifier="BookId" version="3.0">
            <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                <dc:title>\(safeTitle)</dc:title>
                <dc:identifier id="BookId">urn:uuid:\(bookId)</dc:identifier>
                <dc:language>en</dc:language>
            </metadata>
            <manifest>
                <item id="chapter1" href="chapter1.xhtml" media-type="application/xhtml+xml"/>
            </manifest>
            <spine>
                <itemref idref="chapter1"/>
            </spine>
        </package>
        """
        try contentOPF.write(to: oebps.appendingPathComponent("content.opf"), atomically: true, encoding: .utf8)

        try? fm.removeItem(at: destinationURL)
        let zipProcess = Process()
        zipProcess.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zipProcess.currentDirectoryURL = tempDir
        zipProcess.arguments = ["-q", "-r", destinationURL.path, "mimetype", "META-INF", "OEBPS"]
        try zipProcess.run()
        zipProcess.waitUntilExit()
        try? fm.removeItem(at: tempDir)
    }
}
