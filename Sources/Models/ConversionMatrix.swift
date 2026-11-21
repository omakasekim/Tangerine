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
            // Strictly NO JPG/PNG for documents! Only genuine working targets.
            var list = ["PDF", "DOCX", "HTML", "TXT", "MD", "EPUB", "RTF"]
            list.removeAll { $0 == normExt.uppercased() }
            return list

        case .epub:
            return ["PDF", "DOCX", "TXT", "MD", "HTML", "RTF"]

        case .spreadsheet:
            var list = ["CSV", "TSV", "JSON", "JSONL", "YAML", "PDF"]
            list.removeAll { $0 == normExt.uppercased() }
            return list

        case .presentation:
            return ["PDF", "JPG", "PNG"]

        case .subtitle:
            var list = ["VTT", "TXT", "SRT"]
            list.removeAll { $0 == normExt.uppercased() }
            return list

        case .archive:
            var list = ["ZIP", "TAR", "GZIP"]
            list.removeAll { $0 == normExt.uppercased() }
            return list

        case .vector:
            var list = ["PDF", "PNG", "SVG", "SVGZ", "EPS", "EMF", "DXF"]
            list.removeAll { $0 == normExt.uppercased() }
            return list

        case .cad:
            var list = ["PDF", "SVG", "PNG", "DXF"]
            list.removeAll { $0 == normExt.uppercased() }
            return list

        case .font:
            var list = ["TTF", "OTF", "WOFF", "WOFF2"]
            list.removeAll { $0 == normExt.uppercased() }
            return list

        case .model3D:
            var list = ["PNG", "STL", "OBJ", "GLB"]
            list.removeAll { $0 == normExt.uppercased() }
            return list

        case .geo:
            var list = ["GEOJSON", "KML", "KMZ", "GPX", "CSV", "JSON"]
            list.removeAll { $0 == normExt.uppercased() }
            return list

        case .generic:
            return ["PDF", "ZIP", "TXT"]
        }
    }

    public static func validTargets(for sourceExtension: String) -> [String] {
        guard let safeSrc = try? PathGuard.sanitizeExtension(sourceExtension) else {
            return []
        }
        let cat = FileCategory.detect(from: [URL(fileURLWithPath: "test.\(safeSrc)")])
        return validTargets(for: cat, currentExtension: safeSrc)
    }

    public static func isValid(from sourceExtension: String, to targetExtension: String) -> Bool {
        guard let safeSrc = try? PathGuard.sanitizeExtension(sourceExtension),
              let safeTarget = try? PathGuard.sanitizeExtension(targetExtension) else {
            return false
        }
        let targets = validTargets(for: safeSrc).map { $0.lowercased() }
        let normTarget = normalizeExtension(safeTarget)
        return targets.contains(normTarget)
    }

    public static func supportedDescription(for sourceExtension: String) -> String {
        let targets = validTargets(for: sourceExtension)
        if targets.isEmpty {
            return "No conversions available for .\(sourceExtension)"
        }
        return "Allowed targets for .\(sourceExtension): " + targets.joined(separator: ", ")
    }
}
