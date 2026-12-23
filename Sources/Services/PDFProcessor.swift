import Foundation
import PDFKit
import AppKit
import ImageIO
import UniformTypeIdentifiers
import Vision

public struct PDFProcessor: Sendable {
    public static func convert(
        urls: [URL],
        toExtension ext: String,
        dpi: Double = 300.0,
        outputDirectory: URL? = nil,
        overwrite: Bool = false
    ) async throws -> [URL] {
        var results: [URL] = []
        let requested = try PathGuard.sanitizeExtension(ext)
        let targetExt = requested == "jpeg" ? "jpg" : (requested == "tif" ? "tiff" : requested)
        let clampedDPI = max(72.0, min(600.0, dpi))

        for url in urls {
            let document = try open(url)
            let baseName = PathGuard.sanitizeFilenameComponent(url.deletingPathExtension().lastPathComponent, fallback: "document")

            func save(suffix: String = "", _ produce: (URL) async throws -> Void) async throws {
                let out = try PathGuard.safeDestinationURL(
                    for: url, newExtension: targetExt, outputDirectory: outputDirectory, suffix: suffix, overwrite: true
                )
                results.append(try await SafeOutput.write(to: out, overwrite: overwrite, protecting: urls + results, produce))
            }

            switch targetExt {
            case "jpg", "png":
                for index in 0..<document.pageCount {
                    let suffix = document.pageCount > 1 ? "_page_\(index + 1)" : ""
                    try await save(suffix: suffix) { staged in
                        try writeImages([index], of: document, dpi: clampedDPI, to: staged, type: targetExt == "png" ? .png : .jpeg)
                    }
                }
            case "tiff":
                // Multi-page TIFF at the configured resolution
                try await save { staged in
                    try writeImages(Array(0..<document.pageCount), of: document, dpi: clampedDPI, to: staged, type: .tiff)
                }
            case "txt", "md", "html", "docx", "rtf", "epub":
                let pages = try pageTexts(of: document, name: url.lastPathComponent)
                try await save { staged in
                    try writeText(pages, title: baseName, format: targetExt, to: staged)
                }
            default:
                throw SafeOutput.failure("Cannot convert PDF to .\(targetExt)")
            }
        }
        return results
    }

    public static func split(
        urls: [URL],
        outputDirectory: URL? = nil,
        overwrite: Bool = false
    ) async throws -> [URL] {
        var results: [URL] = []
        for url in urls {
            let document = try open(url)
            for index in 0..<document.pageCount {
                guard let page = document.page(at: index)?.copy() as? PDFPage else {
                    throw SafeOutput.failure("Page \(index + 1) of \(url.lastPathComponent) cannot be read")
                }
                let single = PDFDocument()
                single.insert(page, at: 0)
                let out = try PathGuard.safeDestinationURL(
                    for: url, newExtension: "pdf", outputDirectory: outputDirectory, suffix: "_page_\(index + 1)", overwrite: true
                )
                results.append(try await SafeOutput.write(to: out, overwrite: overwrite, protecting: urls + results) { staged in
                    try save(single, to: staged)
                })
            }
        }
        return results
    }

    /// Recompresses the pictures inside the PDF. Text, vector drawings, links and page sizes stay as
    /// they are, and the result is never larger than the source.
    public static func compress(
        urls: [URL],
        outputDirectory: URL? = nil,
        overwrite: Bool = false
    ) async throws -> [URL] {
        var results: [URL] = []
        for url in urls {
            let document = try open(url)
            let out = try PathGuard.safeDestinationURL(
                for: url, newExtension: "pdf", outputDirectory: outputDirectory, suffix: "_compressed", overwrite: true
            )
            results.append(try await SafeOutput.write(to: out, overwrite: overwrite, protecting: urls + results) { staged in
                try save(document, to: staged, options: [.saveImagesAsJPEGOption: true, .optimizeImagesForScreenOption: true])
                if ImageProcessor.fileSize(staged) >= ImageProcessor.fileSize(url) {
                    try FileManager.default.removeItem(at: staged)
                    try FileManager.default.copyItem(at: url, to: staged)
                }
            })
        }
        return results
    }

    /// Merges PDFs and images into one PDF, in the given order. Every input has to be readable.
    public static func merge(
        urls: [URL],
        outputDirectory: URL? = nil,
        overwrite: Bool = false
    ) async throws -> [URL] {
        guard let firstURL = urls.first else { return [] }
        let merged = PDFDocument()
        for url in urls {
            let document: PDFDocument
            if url.pathExtension.lowercased() == "pdf" {
                document = try open(url)
            } else {
                let image = try ImageProcessor.SourceImage(url: url)
                guard let pages = PDFDocument(data: try ImageProcessor.pdfData(from: image, indexes: image.frameIndexes)) else {
                    throw SafeOutput.failure("\(url.lastPathComponent) cannot be added to a PDF")
                }
                document = pages
            }
            for index in 0..<document.pageCount {
                guard let page = document.page(at: index)?.copy() as? PDFPage else {
                    throw SafeOutput.failure("Page \(index + 1) of \(url.lastPathComponent) cannot be read")
                }
                merged.insert(page, at: merged.pageCount)
            }
        }
        let out = try PathGuard.safeDestinationURL(
            for: firstURL, newExtension: "pdf", outputDirectory: outputDirectory, suffix: "_merged", overwrite: true
        )
        return [try await SafeOutput.write(to: out, overwrite: overwrite, protecting: urls) { staged in
            try save(merged, to: staged)
        }]
    }

    /// Saves a copy without title, author, dates, producer and XMP metadata.
    public static func stripMetadata(
        urls: [URL],
        outputDirectory: URL? = nil,
        overwrite: Bool = false
    ) async throws -> [URL] {
        var results: [URL] = []
        for url in urls {
            let document = try open(url)
            // Pages go into a new document: the old document information and XMP packet belong to the old one.
            let clean = PDFDocument()
            for index in 0..<document.pageCount {
                guard let page = document.page(at: index)?.copy() as? PDFPage else {
                    throw SafeOutput.failure("Page \(index + 1) of \(url.lastPathComponent) cannot be read")
                }
                clean.insert(page, at: index)
            }
            clean.documentAttributes = [:]
            let out = try PathGuard.safeDestinationURL(
                for: url, newExtension: "pdf", outputDirectory: outputDirectory, suffix: "_nometa", overwrite: true
            )
            results.append(try await SafeOutput.write(to: out, overwrite: overwrite, protecting: urls + results) { staged in
                try save(clean, to: staged)
                let left = privateMetadata(in: staged)
                guard left.isEmpty else {
                    throw SafeOutput.failure("Metadata could not be removed completely (\(left.joined(separator: ", "))), so no copy was saved")
                }
            })
        }
        return results
    }

    static func privateMetadata(in url: URL) -> [String] {
        guard let document = CGPDFDocument(url as CFURL) else { return ["unreadable result"] }
        var found: [String] = []
        if let info = document.info {
            for key in ["Title", "Author", "Subject", "Keywords", "Creator"] {
                var value: CGPDFStringRef?
                if CGPDFDictionaryGetString(info, key, &value), let value,
                   let text = CGPDFStringCopyTextString(value) as String?, !text.isEmpty {
                    found.append(key)
                }
            }
        }
        var stream: CGPDFStreamRef?
        if let catalog = document.catalog, CGPDFDictionaryGetStream(catalog, "Metadata", &stream) { found.append("XMP") }
        return found
    }

    // MARK: - Reading and writing

    static func open(_ url: URL) throws -> PDFDocument {
        let name = url.lastPathComponent
        guard let document = PDFDocument(url: url) else { throw SafeOutput.failure("\(name) is damaged or not a PDF") }
        guard !document.isLocked else {
            throw SafeOutput.failure("\(name) is protected with a password. Open it in Preview and save a copy without one first.")
        }
        guard document.pageCount > 0 else { throw SafeOutput.failure("\(name) has no pages") }
        return document
    }

    static func save(_ document: PDFDocument, to url: URL, options: [PDFDocumentWriteOption: Any] = [:]) throws {
        let pages = document.pageCount
        guard document.write(to: url, withOptions: options), let written = PDFDocument(url: url), written.pageCount == pages else {
            throw SafeOutput.failure("The PDF could not be written")
        }
    }

    /// The visible part of a page, turned the way it is displayed.
    static func render(_ page: PDFPage, dpi: Double) throws -> CGImage {
        let box = page.bounds(for: .cropBox)
        let sideways = page.rotation % 180 != 0
        let scale = dpi / 72.0
        let width = max(1, Int(((sideways ? box.height : box.width) * scale).rounded()))
        let height = max(1, Int(((sideways ? box.width : box.height) * scale).rounded()))
        guard width <= 60_000, height <= 60_000, width * height <= 600_000_000 else {
            throw SafeOutput.failure("A page would become \(width) x \(height) pixels. Choose a lower resolution (DPI).")
        }
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw SafeOutput.failure("Not enough memory for a page of \(width) x \(height) pixels")
        }
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.scaleBy(x: scale, y: scale)
        page.draw(with: .cropBox, to: context)
        guard let image = context.makeImage() else { throw SafeOutput.failure("A page could not be drawn") }
        return image
    }

    private static func writeImages(_ indexes: [Int], of document: PDFDocument, dpi: Double, to staged: URL, type: UTType) throws {
        guard let destination = CGImageDestinationCreateWithURL(staged as CFURL, type.identifier as CFString, indexes.count, nil) else {
            throw SafeOutput.failure("The image could not be created")
        }
        for index in indexes {
            guard let page = document.page(at: index) else { throw SafeOutput.failure("Page \(index + 1) cannot be read") }
            let properties: [CFString: Any] = [
                kCGImagePropertyDPIWidth: dpi,
                kCGImagePropertyDPIHeight: dpi,
                kCGImageDestinationLossyCompressionQuality: 0.9
            ]
            try autoreleasepool {
                CGImageDestinationAddImage(destination, try render(page, dpi: dpi), properties as CFDictionary)
            }
        }
        guard CGImageDestinationFinalize(destination) else { throw SafeOutput.failure("The image could not be written") }
    }

    // MARK: - Text

    /// Text of every page. Pages without a text layer (scans) are read with on-device text recognition.
    static func pageTexts(of document: PDFDocument, name: String) throws -> [String] {
        var pages: [String] = []
        for index in 0..<document.pageCount {
            guard let page = document.page(at: index) else { throw SafeOutput.failure("Page \(index + 1) of \(name) cannot be read") }
            let text = page.string ?? ""
            pages.append(text.contains { !$0.isWhitespace } ? text : try recognizeText(on: page))
        }
        guard pages.contains(where: { $0.contains { !$0.isWhitespace } }) else {
            throw SafeOutput.failure("No text was found in \(name)")
        }
        return pages
    }

    private static func recognizeText(on page: PDFPage) throws -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.automaticallyDetectsLanguage = true
        try VNImageRequestHandler(cgImage: try render(page, dpi: 200)).perform([request])
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
    }

    private static func writeText(_ pages: [String], title: String, format: String, to staged: URL) throws {
        switch format {
        case "txt":
            try (pages.joined(separator: "\n\n") + "\n").write(to: staged, atomically: true, encoding: .utf8)
        case "md":
            let text = pages.enumerated().map { "## Page \($0.offset + 1)\n\n\($0.element)\n\n" }.joined()
            try text.write(to: staged, atomically: true, encoding: .utf8)
        case "html":
            var html = "<!DOCTYPE html>\n<html><head><meta charset=\"utf-8\"><title>\(escapeHTML(title))</title><style>body{font-family:-apple-system,BlinkMacSystemFont,sans-serif;max-width:800px;margin:40px auto;padding:0 20px;line-height:1.6;color:#333;}.page{background:#fff;padding:30px;border-radius:8px;box-shadow:0 2px 8px rgba(0,0,0,0.08);margin-bottom:30px;}h2{color:#FF6B00;border-bottom:1px solid #eee;padding-bottom:8px;}</style></head><body>\n"
            for (index, text) in pages.enumerated() {
                let body = escapeHTML(text).replacingOccurrences(of: "\n", with: "<br/>")
                html += "<div class=\"page\"><h2>Page \(index + 1)</h2><p>\(body)</p></div>\n"
            }
            try (html + "</body></html>").write(to: staged, atomically: true, encoding: .utf8)
        case "epub":
            try DocumentProcessor.createEPUB(title: title, text: pages.joined(separator: "\n\n"), destinationURL: staged)
        default:
            let text = NSAttributedString(string: pages.joined(separator: "\n\n"), attributes: [
                .font: NSFont.systemFont(ofSize: 12),
                .foregroundColor: NSColor.black
            ])
            let type: NSAttributedString.DocumentType = format == "docx" ? .officeOpenXML : .rtf
            try text.data(from: NSRange(location: 0, length: text.length), documentAttributes: [.documentType: type]).write(to: staged)
        }
    }

    private static func escapeHTML(_ text: String) -> String {
        return text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}
