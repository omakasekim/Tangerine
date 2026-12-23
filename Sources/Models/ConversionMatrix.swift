import Foundation

public struct ConversionMatrix: Sendable {
    public static func normalizeExtension(_ ext: String) -> String {
        var lower = ext.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.hasPrefix(".") {
            lower = String(lower.dropFirst())
        }
        switch lower {
        case "jpeg": return "jpg"
        case "gz", "tgz": return "gzip"
        case "yml": return "yaml"
        case "markdown": return "md"
        case "tif": return "tiff"
        case "aif": return "aiff"
        case "heif": return "heic"
        case "htm": return "html"
        default: return lower
        }
    }

    public static func validTargets(for category: FileCategory, currentExtension ext: String = "") -> [String] {
        let normExt = normalizeExtension(ext)
        switch category {
        case .image:
            var list = ["JPG", "PNG", "WEBP", "HEIC", "TIFF", "AVIF", "BMP", "PDF", "ICO", "ICNS"]
            list.removeAll { $0 == normExt.uppercased() }
            return list

        case .video:
            var list = ["MP4", "MOV", "MKV", "WEBM", "AVI", "WMV", "GIF", "MP3"]
            list.removeAll { $0 == normExt.uppercased() }
            return list

        case .audio:
            var list = ["M4A", "WAV", "FLAC", "OGG", "OPUS", "AIFF", "WMA", "MP3", "AAC"]
            list.removeAll { $0 == normExt.uppercased() }
            return list

        case .pdf:
            return ["DOCX", "JPG", "PNG", "EPUB", "TXT", "MD", "HTML", "TIFF"]

        case .document:
            guard ext.isEmpty || DocumentProcessor.readableDocuments.contains(ext.lowercased()) else { return ["ZIP"] }
            // Strictly NO JPG/PNG for documents! Only genuine working targets.
            var list = ["PDF", "DOCX", "HTML", "TXT", "MD", "EPUB", "RTF"]
            list.removeAll { $0 == normExt.uppercased() }
            return list

        case .epub:
            guard normExt.isEmpty || normExt == "epub" else { return ["ZIP"] }
            return ["PDF", "DOCX", "TXT", "MD", "HTML", "RTF"]

        case .spreadsheet:
            if ["toml", "xml", "vcf", "ics", "har"].contains(normExt) { return ["PDF", "ZIP"] }
            guard normExt.isEmpty || ["csv", "tsv", "json", "jsonl", "yaml"].contains(normExt) else { return ["ZIP"] }
            var list = ["CSV", "TSV", "JSON", "JSONL", "YAML", "PDF"]
            list.removeAll { $0 == normExt.uppercased() }
            return list

        case .presentation:
            // Nothing here can lay out slides, so the honest offer is to pack the file.
            return ["ZIP"]

        case .subtitle:
            guard normExt.isEmpty || ["srt", "vtt", "ass", "ssa"].contains(normExt) else { return ["ZIP"] }
            var list = ["VTT", "TXT", "SRT"]
            list.removeAll { $0 == normExt.uppercased() }
            return list

        case .archive:
            guard ext.isEmpty || ArchiveProcessor.readableExtensions.contains(ext.lowercased()) else { return ["ZIP"] }
            var list = ["ZIP", "TAR", "GZIP"]
            list.removeAll { $0 == normExt.uppercased() }
            return list

        case .vector:
            return normExt.isEmpty || normExt == "svg" ? ["PDF", "PNG"] : ["ZIP"]

        case .cad:
            return normExt.isEmpty || normExt == "dxf" ? ["PDF", "SVG", "PNG"] : ["ZIP"]

        case .font, .model3D, .geo:
            return ["ZIP"]

        case .generic:
            return ["PDF", "ZIP", "TXT"]
        }
    }

    public static func validTargets(for sourceExtension: String) -> [String] {
        // Folders and files without an extension can still be packed or read as text.
        let safeSrc = sourceExtension.isEmpty ? "" : ((try? PathGuard.sanitizeExtension(sourceExtension)) ?? "")
        if safeSrc.isEmpty { return validTargets(for: .generic) }
        let cat = FileCategory.detect(from: [URL(fileURLWithPath: "test.\(safeSrc)")])
        return validTargets(for: cat, currentExtension: safeSrc)
    }

    public static func isValid(from sourceExtension: String, to targetExtension: String) -> Bool {
        guard let safeTarget = try? PathGuard.sanitizeExtension(targetExtension) else {
            return false
        }
        let targets = validTargets(for: sourceExtension).map { $0.lowercased() }
        let normTarget = normalizeExtension(safeTarget)
        return targets.contains(normTarget)
    }

    public static func isKnownTarget(_ ext: String) -> Bool {
        let name = normalizeExtension(ext).uppercased()
        return FileCategory.allCases.contains { validTargets(for: $0).contains(name) }
    }

    public static func supportedDescription(for sourceExtension: String) -> String {
        let targets = validTargets(for: sourceExtension)
        if targets.isEmpty {
            return "No conversions available for .\(sourceExtension)"
        }
        return "Allowed targets for .\(sourceExtension): " + targets.joined(separator: ", ")
    }
}
