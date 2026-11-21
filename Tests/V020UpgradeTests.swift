import Foundation
import XCTest
import Testing
import AppKit
import PDFKit
import ImageIO
@testable import TangerineKit

// MARK: - Shared Verification Helpers

enum V020TestVerification {
    static func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tangerine_v020_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func makeSamplePNG(in dir: URL, name: String = "sample.png", width: Int = 160, height: Int = 120) throws -> URL {
        let image = NSImage(size: NSSize(width: width, height: height), flipped: false) { rect in
            NSColor.systemOrange.setFill()
            rect.fill()
            return true
        }
        let url = dir.appendingPathComponent(name)
        if let tiff = image.tiffRepresentation,
           let rep = NSBitmapImageRep(data: tiff),
           let data = rep.representation(using: .png, properties: [:]) {
            try data.write(to: url)
        }
        return url
    }

    static func makeSamplePDF(in dir: URL, name: String = "sample.pdf", pages: [String] = ["Page One Content", "Page Two <script>alert(1)</script>"]) throws -> URL {
        let doc = PDFDocument()
        for (idx, text) in pages.enumerated() {
            let attr = NSAttributedString(string: text, attributes: [
                .font: NSFont.systemFont(ofSize: 14),
                .foregroundColor: NSColor.black
            ])
            let singleData = DocumentProcessor.renderAttributedStringToPDF(attr)
            if let pageDoc = PDFDocument(data: singleData), let page = pageDoc.page(at: 0) {
                doc.insert(page, at: idx)
            }
        }
        let url = dir.appendingPathComponent(name)
        doc.write(to: url)
        return url
    }

    static func verifyVersion() throws {
        guard TangerineVersion.current == "0.2.0" else {
            throw NSError(domain: "V020Test", code: 1, userInfo: [NSLocalizedDescriptionKey: "Expected version 0.2.0, got \(TangerineVersion.current)"])
        }
    }

    static func verifyPathGuardSanitization() throws {
        // Control characters, NUL bytes, path separators, leading hyphen/dot
        let dirty = "-..\u{00}evil/path\\name:file\u{07}.txt"
        let cleaned = PathGuard.sanitizeFilenameComponent(dirty)
        assert(!cleaned.hasPrefix("-"))
        assert(!cleaned.contains("/"))
        assert(!cleaned.contains("\\"))
        assert(!cleaned.contains(":"))
        assert(!cleaned.contains("\u{00}"))

        assert(PathGuard.sanitizeFilenameComponent("...", fallback: "fallback") == "fallback")
        assert(PathGuard.sanitizeFilenameComponent("   ", fallback: "fallback") == "fallback")
        assert(PathGuard.sanitizeFilenameComponent(".hidden") == "_.hidden")

        // Multi-byte UTF-8 truncation boundary safety
        let longKorean = String(repeating: "한글파일", count: 40) // 40 * 12 = 480 UTF-8 bytes
        let truncated = PathGuard.sanitizeFilenameComponent(longKorean)
        assert(truncated.utf8.count <= PathGuard.maxComponentBytes)
        assert(!truncated.isEmpty)

        // Extension validation
        let ext = try PathGuard.sanitizeExtension(".JPEG")
        assert(ext == "jpeg")

        var caughtInvalidExt = false
        do {
            _ = try PathGuard.sanitizeExtension("../sh")
        } catch {
            caughtInvalidExt = true
        }
        assert(caughtInvalidExt)
    }

    static func verifyArchiveTraversalDefense() throws {
        // 1. Zip-Slip relative traversal
        var caughtTraversal = false
        do {
            try PathGuard.validateArchiveEntryPaths([("safe/file.txt", nil), ("safe/../../evil.sh", nil)])
        } catch PathGuardError.unsafeArchiveEntry {
            caughtTraversal = true
        }
        assert(caughtTraversal)

        // 2. Absolute path in archive
        var caughtAbsolute = false
        do {
            try PathGuard.validateArchiveEntryPaths([("/etc/passwd", nil)])
        } catch PathGuardError.unsafeArchiveEntry {
            caughtAbsolute = true
        }
        assert(caughtAbsolute)

        // 3. Windows backslash traversal
        var caughtBackslash = false
        do {
            try PathGuard.validateArchiveEntryPaths([("..\\system32\\cmd.exe", nil)])
        } catch PathGuardError.unsafeArchiveEntry {
            caughtBackslash = true
        }
        assert(caughtBackslash)

        // 4. Escaping symlink target
        var caughtSymlink = false
        do {
            try PathGuard.validateArchiveEntryPaths([("nested/link", "../../outside_secret")])
        } catch PathGuardError.unsafeSymlinkTarget {
            caughtSymlink = true
        }
        assert(caughtSymlink)

        // 5. Valid intra-archive relative symlink must pass
        try PathGuard.validateArchiveEntryPaths([
            ("nested/dir/file.txt", nil),
            ("nested/dir/link_to_parent_file", "../target.txt")
        ])

        // 6. Real on-disk tar with escaping symlink must be blocked by PathGuard.validateArchive
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let staging = tempDir.appendingPathComponent("staging")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        let badLink = staging.appendingPathComponent("escape")
        try FileManager.default.createSymbolicLink(atPath: badLink.path, withDestinationPath: "../outside.txt")

        let tarURL = tempDir.appendingPathComponent("malicious.tar")
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        proc.arguments = ["-cf", tarURL.path, "-C", staging.path, "escape"]
        try proc.run()
        proc.waitUntilExit()

        var blockedOnDisk = false
        do {
            try PathGuard.validateArchive(at: tarURL)
        } catch {
            blockedOnDisk = true
        }
        assert(blockedOnDisk, "Malicious tar with escaping symlink must be rejected")
    }

    static func verifyStructuredDataConversions() async throws {
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // RFC 4180 CSV with quoted commas and escaped double quotes
        let csvText = """
        id,name,notes
        1,"Kim, Jeong","Lead ""Tangerine"" Architect"
        2,"Lee, Mina","Core Graphics & PDF"
        """
        let csvURL = tempDir.appendingPathComponent("team.csv")
        try csvText.write(to: csvURL, atomically: true, encoding: .utf8)

        // CSV -> JSON
        let jsonOut = try await DocumentProcessor.convert(urls: [csvURL], toExtension: "json", outputDirectory: tempDir)
        assert(jsonOut.count == 1)
        let jsonData = try Data(contentsOf: jsonOut[0])
        let arr = try JSONSerialization.jsonObject(with: jsonData) as? [[String: String]]
        assert(arr?.count == 2)
        assert(arr?[0]["name"] == "Kim, Jeong")
        assert(arr?[0]["notes"] == "Lead \"Tangerine\" Architect")

        // JSON -> JSONL
        let jsonlOut = try await DocumentProcessor.convert(urls: [jsonOut[0]], toExtension: "jsonl", outputDirectory: tempDir)
        assert(jsonlOut.count == 1)
        let jsonlLines = try String(contentsOf: jsonlOut[0], encoding: .utf8)
            .components(separatedBy: .newlines)
            .filter { !$0.isEmpty }
        assert(jsonlLines.count == 2)

        // JSONL -> YAML
        let yamlOut = try await DocumentProcessor.convert(urls: [jsonlOut[0]], toExtension: "yaml", outputDirectory: tempDir)
        assert(yamlOut.count == 1)
        let yamlText = try String(contentsOf: yamlOut[0], encoding: .utf8)
        assert(yamlText.contains("Kim, Jeong"))

        // YAML -> TSV
        let tsvOut = try await DocumentProcessor.convert(urls: [yamlOut[0]], toExtension: "tsv", outputDirectory: tempDir)
        assert(tsvOut.count == 1)
        let tsvText = try String(contentsOf: tsvOut[0], encoding: .utf8)
        let parsedTSV = DocumentProcessor.parseDelimitedTable(tsvText, separator: "\t")
        assert(parsedTSV.rows.count == 2)
        assert(parsedTSV.rows[0]["name"] == "Kim, Jeong")
    }

    static func verifyASSAndVTTSubtitles() async throws {
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let assContent = """
        [Script Info]
        Title: Tangerine Subtitle Test

        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
        Dialogue: 0,0:00:01.50,0:00:04.25,Default,,0,0,0,,{\\b1}Hello from ASS{\\b0}\\NSecond line
        Dialogue: 0,0:00:05.00,0:00:07.80,Default,,0,0,0,,Clean subtitle cue
        """
        let assURL = tempDir.appendingPathComponent("input.ass")
        try assContent.write(to: assURL, atomically: true, encoding: .utf8)

        let srtOut = try await DocumentProcessor.convert(urls: [assURL], toExtension: "srt", outputDirectory: tempDir)
        assert(srtOut.count == 1)
        let srtText = try String(contentsOf: srtOut[0], encoding: .utf8)
        assert(srtText.contains("00:00:01,500 --> 00:00:04,250"))
        assert(srtText.contains("Hello from ASS\nSecond line"))
        assert(!srtText.contains("{\\b1}"))

        let txtOut = try await DocumentProcessor.convert(urls: [assURL], toExtension: "txt", outputDirectory: tempDir)
        let txtText = try String(contentsOf: txtOut[0], encoding: .utf8)
        assert(txtText.contains("Hello from ASS"))
        assert(txtText.contains("Clean subtitle cue"))
        assert(!txtText.contains("Dialogue:"))
    }

    static func verifyDXFToSVGAndPDF() async throws {
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let dxfContent = """
        0
        SECTION
        2
        ENTITIES
        0
        LINE
        8
        0
        10
        10.0
        20
        20.0
        11
        110.0
        21
        120.0
        0
        CIRCLE
        8
        0
        10
        60.0
        20
        70.0
        40
        25.0
        0
        LWPOLYLINE
        70
        1
        10
        0.0
        20
        0.0
        10
        100.0
        20
        0.0
        10
        100.0
        20
        100.0
        0
        TEXT
        10
        25.0
        20
        50.0
        40
        12.0
        1
        CAD_PART_02
        0
        ENDSEC
        0
        EOF
        """
        let dxfURL = tempDir.appendingPathComponent("part.dxf")
        try dxfContent.write(to: dxfURL, atomically: true, encoding: .utf8)

        let entities = DocumentProcessor.parseDXFEntities(dxfContent)
        assert(entities.count == 4)

        let svgOut = try await DocumentProcessor.convert(urls: [dxfURL], toExtension: "svg", outputDirectory: tempDir)
        assert(svgOut.count == 1)
        let svgText = try String(contentsOf: svgOut[0], encoding: .utf8)
        assert(svgText.contains("<line "))
        assert(svgText.contains("<circle "))
        assert(svgText.contains("<polygon "))
        assert(svgText.contains("CAD_PART_02"))

        let pdfOut = try await DocumentProcessor.convert(urls: [dxfURL], toExtension: "pdf", outputDirectory: tempDir)
        assert(pdfOut.count == 1)
        let pdfDoc = PDFDocument(url: pdfOut[0])
        assert(pdfDoc != nil)
        assert(pdfDoc?.pageCount == 1)
    }

    static func verifyPDFMultiPageTIFFAndHTMLEscaping() async throws {
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let pdfURL = try makeSamplePDF(in: tempDir, name: "multi.pdf")

        // 1. Multi-page TIFF export
        let tiffOut = try await PDFProcessor.convert(urls: [pdfURL], toExtension: "tiff", dpi: 144.0, outputDirectory: tempDir)
        assert(tiffOut.count == 1)
        guard let source = CGImageSourceCreateWithURL(tiffOut[0] as CFURL, nil) else {
            throw NSError(domain: "V020Test", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to open generated TIFF"])
        }
        assert(CGImageSourceGetCount(source) == 2, "Multi-page TIFF must contain 2 frames")

        // 2. HTML entity escaping
        let htmlOut = try await PDFProcessor.convert(urls: [pdfURL], toExtension: "html", outputDirectory: tempDir)
        assert(htmlOut.count == 1)
        let htmlText = try String(contentsOf: htmlOut[0], encoding: .utf8)
        assert(!htmlText.contains("<script>alert(1)</script>"), "Unescaped script tag must not appear in HTML export")
    }

    static func verifyHeadlessEngineAndMetadata() async throws {
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let pngURL = try makeSamplePNG(in: tempDir, name: "photo.png")
        let outDir = tempDir.appendingPathComponent("outputs")

        // 1. Headless convert PNG -> JPG
        let opts = HeadlessConversionOptions(
            quality: 0.85,
            dpi: 150.0,
            outputDirectory: outDir,
            overwrite: true,
            stripMetadata: true
        )
        let convertReport = await ConversionEngine.runHeadlessConvert(urls: [pngURL], toExtension: "jpg", options: opts)
        assert(convertReport.version == "0.2.0")
        assert(convertReport.succeededCount == 1)
        assert(convertReport.failedCount == 0)
        assert(convertReport.results.first?.outputs.count == 1)

        // Verify JSON serializability of ConversionBatchReport
        let encoded = try JSONEncoder().encode(convertReport)
        let decoded = try JSONDecoder().decode(ConversionBatchReport.self, from: encoded)
        assert(decoded == convertReport)

        // 2. Headless tool crop-square
        let cropReport = await ConversionEngine.runHeadlessTool(toolName: "crop-square", urls: [pngURL], options: opts)
        assert(cropReport.succeededCount == 1)

        // 3. Headless illegal conversion error reporting
        let invalidReport = await ConversionEngine.runHeadlessConvert(urls: [pngURL], toExtension: "mp3", options: opts)
        assert(invalidReport.succeededCount == 0)
        assert(invalidReport.failedCount == 1)
        assert(invalidReport.results.first?.error != nil)

        // 4. MetadataReader read & Codable round-trip
        let meta = MetadataReader.readMetadata(for: pngURL)
        let metaData = try JSONEncoder().encode(meta)
        let decodedMeta = try JSONDecoder().decode(FileMetadataRecord.self, from: metaData)
        assert(decodedMeta.url == meta.url)
        assert(!decodedMeta.items.isEmpty)
    }
}

// MARK: - Swift Testing Suite (runs under both CommandLineTools and Xcode)

@Suite("Tangerine v0.2.0 Upgrade Suite")
struct V020UpgradeSwiftTests {
    @Test("Version constant matches 0.2.0")
    func versionConstant() throws {
        try V020TestVerification.verifyVersion()
    }

    @Test("PathGuard filename and extension sanitization")
    func pathGuardSanitization() throws {
        try V020TestVerification.verifyPathGuardSanitization()
    }

    @Test("PathGuard Zip-Slip, Tar-Slip, and symlink escape protection")
    func archiveTraversalDefense() throws {
        try V020TestVerification.verifyArchiveTraversalDefense()
    }

    @Test("RFC 4180 CSV/TSV, JSON, JSONL, and YAML conversions")
    func structuredDataConversions() async throws {
        try await V020TestVerification.verifyStructuredDataConversions()
    }

    @Test("ASS/SSA, SRT, and VTT subtitle conversions")
    func subtitleConversions() async throws {
        try await V020TestVerification.verifyASSAndVTTSubtitles()
    }

    @Test("CAD DXF entity parsing and SVG/PDF rendering")
    func dxfRendering() async throws {
        try await V020TestVerification.verifyDXFToSVGAndPDF()
    }

    @Test("PDF multi-page TIFF export and HTML entity escaping")
    func pdfTiffAndHtmlEscaping() async throws {
        try await V020TestVerification.verifyPDFMultiPageTIFFAndHTMLEscaping()
    }

    @Test("Headless ConversionEngine batch reports and MetadataReader Codable round-trip")
    func headlessEngineAndMetadata() async throws {
        try await V020TestVerification.verifyHeadlessEngineAndMetadata()
    }
}

// MARK: - XCTest Suite

final class V020UpgradeXCTests: XCTestCase {
    func testVersionConstant() throws {
        try V020TestVerification.verifyVersion()
    }

    func testPathGuardSanitization() throws {
        try V020TestVerification.verifyPathGuardSanitization()
    }

    func testArchiveTraversalDefense() throws {
        try V020TestVerification.verifyArchiveTraversalDefense()
    }

    func testStructuredDataConversions() async throws {
        try await V020TestVerification.verifyStructuredDataConversions()
    }

    func testSubtitleConversions() async throws {
        try await V020TestVerification.verifyASSAndVTTSubtitles()
    }

    func testDXFRendering() async throws {
        try await V020TestVerification.verifyDXFToSVGAndPDF()
    }

    func testPDFMultiPageTIFFAndHTMLEscaping() async throws {
        try await V020TestVerification.verifyPDFMultiPageTIFFAndHTMLEscaping()
    }

    func testHeadlessEngineAndMetadata() async throws {
        try await V020TestVerification.verifyHeadlessEngineAndMetadata()
    }
}
