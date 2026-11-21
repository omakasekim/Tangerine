import Foundation
import PDFKit
import AppKit
import ImageIO
import UniformTypeIdentifiers

public struct PDFProcessor: Sendable {
    public static func convert(
        urls: [URL],
        toExtension ext: String,
        dpi: Double = 300.0,
        outputDirectory: URL? = nil,
        overwrite: Bool = false
    ) async throws -> [URL] {
        var results: [URL] = []
        let targetExt = try PathGuard.sanitizeExtension(ext)
        let clampedDPI = max(72.0, min(600.0, dpi))

        for url in urls {
            guard let document = PDFDocument(url: url) else { continue }
            let rawBaseName = url.deletingPathExtension().lastPathComponent
            let baseName = PathGuard.sanitizeFilenameComponent(rawBaseName, fallback: "document")

            if targetExt == "jpg" || targetExt == "jpeg" || targetExt == "png" {
                let normalizedExt = targetExt == "jpeg" ? "jpg" : targetExt
                let pageCount = document.pageCount
                for i in 0..<pageCount {
                    guard let page = document.page(at: i) else { continue }
                    let pageRect = page.bounds(for: .mediaBox)
                    let scale = clampedDPI / 72.0
                    let pixelSize = NSSize(width: pageRect.width * scale, height: pageRect.height * scale)

                    let image = NSImage(size: pixelSize, flipped: false) { rect in
                        guard let context = NSGraphicsContext.current?.cgContext else { return false }
                        context.setFillColor(NSColor.white.cgColor)
                        context.fill(rect)
                        context.saveGState()
                        context.scaleBy(x: scale, y: scale)
                        page.draw(with: .mediaBox, to: context)
                        context.restoreGState()
                        return true
                    }

                    let suffix = pageCount > 1 ? "_page_\(i + 1)" : ""
                    let pageURL = try PathGuard.safeDestinationURL(
                        for: url,
                        newExtension: normalizedExt,
                        outputDirectory: outputDirectory,
                        suffix: suffix,
                        overwrite: overwrite
                    )

                    if let tiff = image.tiffRepresentation,
                       let rep = NSBitmapImageRep(data: tiff) {
                        let fileType: NSBitmapImageRep.FileType = normalizedExt == "png" ? .png : .jpeg
                        let data = rep.representation(using: fileType, properties: [.compressionFactor: 0.9])
                        try data?.write(to: pageURL)
                        results.append(pageURL)
                    }
                }
            } else if targetExt == "tiff" || targetExt == "tif" {
                // Multi-page TIFF export at configured DPI
                let pageCount = document.pageCount
                guard pageCount > 0 else { continue }
                let tiffURL = try PathGuard.safeDestinationURL(
                    for: url,
                    newExtension: "tiff",
                    outputDirectory: outputDirectory,
                    overwrite: overwrite
                )
                guard let destination = CGImageDestinationCreateWithURL(
                    tiffURL as CFURL,
                    UTType.tiff.identifier as CFString,
                    pageCount,
                    nil
                ) else {
                    throw NSError(domain: "Tangerine.PDF", code: 10, userInfo: [NSLocalizedDescriptionKey: "Failed to create TIFF destination"])
                }
                let scale = clampedDPI / 72.0
                for i in 0..<pageCount {
                    guard let page = document.page(at: i) else { continue }
                    let pageRect = page.bounds(for: .mediaBox)
                    let width = max(1, Int((pageRect.width * scale).rounded()))
                    let height = max(1, Int((pageRect.height * scale).rounded()))
                    let colorSpace = CGColorSpaceCreateDeviceRGB()
                    if let ctx = CGContext(
                        data: nil,
                        width: width,
                        height: height,
                        bitsPerComponent: 8,
                        bytesPerRow: 0,
                        space: colorSpace,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                    ) {
                        ctx.setFillColor(NSColor.white.cgColor)
                        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
                        ctx.scaleBy(x: scale, y: scale)
                        page.draw(with: .mediaBox, to: ctx)
                        if let cgImage = ctx.makeImage() {
                            let props: [CFString: Any] = [
                                kCGImagePropertyDPIWidth: clampedDPI,
                                kCGImagePropertyDPIHeight: clampedDPI
                            ]
                            CGImageDestinationAddImage(destination, cgImage, props as CFDictionary)
                        }
                    }
                }
                if !CGImageDestinationFinalize(destination) {
                    throw NSError(domain: "Tangerine.PDF", code: 11, userInfo: [NSLocalizedDescriptionKey: "Failed to finalize TIFF destination"])
                }
                results.append(tiffURL)
            } else if targetExt == "txt" || targetExt == "md" {
                var fullText = ""
                for i in 0..<document.pageCount {
                    if let page = document.page(at: i), let pageString = page.string {
                        if targetExt == "md" {
                            fullText += "## Page \(i + 1)\n\n\(pageString)\n\n"
                        } else {
                            fullText += pageString + "\n\n"
                        }
                    }
                }
                let outputURL = try PathGuard.safeDestinationURL(
                    for: url,
                    newExtension: targetExt,
                    outputDirectory: outputDirectory,
                    overwrite: overwrite
                )
                try fullText.write(to: outputURL, atomically: true, encoding: .utf8)
                results.append(outputURL)
            } else if targetExt == "docx" || targetExt == "rtf" {
                let fullText = (0..<document.pageCount).compactMap { document.page(at: $0)?.string }.joined(separator: "\n\n")
                let attr = NSAttributedString(string: fullText, attributes: [
                    .font: NSFont.systemFont(ofSize: 12),
                    .foregroundColor: NSColor.black
                ])
                let docType: NSAttributedString.DocumentType = targetExt == "docx" ? .officeOpenXML : .rtf
                let outputURL = try PathGuard.safeDestinationURL(
                    for: url,
                    newExtension: targetExt,
                    outputDirectory: outputDirectory,
                    overwrite: overwrite
                )
                if let docData = try? attr.data(from: NSRange(location: 0, length: attr.length), documentAttributes: [.documentType: docType]) {
                    try docData.write(to: outputURL)
                    results.append(outputURL)
                }
            } else if targetExt == "html" {
                let escapedTitle = escapeHTML(baseName)
                var html = "<!DOCTYPE html>\n<html><head><meta charset=\"utf-8\"><title>\(escapedTitle)</title><style>body{font-family:-apple-system,BlinkMacSystemFont,sans-serif;max-width:800px;margin:40px auto;padding:0 20px;line-height:1.6;color:#333;}.page{background:#fff;padding:30px;border-radius:8px;box-shadow:0 2px 8px rgba(0,0,0,0.08);margin-bottom:30px;}h2{color:#FF6B00;border-bottom:1px solid #eee;padding-bottom:8px;}</style></head><body>\n"
                for i in 0..<document.pageCount {
                    if let page = document.page(at: i), let pageString = page.string {
                        let safeBody = escapeHTML(pageString).replacingOccurrences(of: "\n", with: "<br/>")
                        html += "<div class=\"page\"><h2>Page \(i + 1)</h2><p>\(safeBody)</p></div>\n"
                    }
                }
                html += "</body></html>"
                let outputURL = try PathGuard.safeDestinationURL(
                    for: url,
                    newExtension: "html",
                    outputDirectory: outputDirectory,
                    overwrite: overwrite
                )
                try html.write(to: outputURL, atomically: true, encoding: .utf8)
                results.append(outputURL)
            } else if targetExt == "epub" {
                let fullText = (0..<document.pageCount).compactMap { document.page(at: $0)?.string }.joined(separator: "\n\n")
                let outputURL = try PathGuard.safeDestinationURL(
                    for: url,
                    newExtension: "epub",
                    outputDirectory: outputDirectory,
                    overwrite: overwrite
                )
                try DocumentProcessor.createEPUB(title: baseName, text: fullText, destinationURL: outputURL)
                results.append(outputURL)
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
            guard let document = PDFDocument(url: url) else { continue }

            for i in 0..<document.pageCount {
                guard let page = document.page(at: i) else { continue }
                let newDoc = PDFDocument()
                newDoc.insert(page, at: 0)

                let pageURL = try PathGuard.safeDestinationURL(
                    for: url,
                    newExtension: "pdf",
                    outputDirectory: outputDirectory,
                    suffix: "_page_\(i + 1)",
                    overwrite: overwrite
                )
                newDoc.write(to: pageURL)
                results.append(pageURL)
            }
        }
        return results
    }

    public static func compress(
        urls: [URL],
        outputDirectory: URL? = nil,
        overwrite: Bool = false
    ) async throws -> [URL] {
        var results: [URL] = []
        for url in urls {
            guard let document = PDFDocument(url: url) else { continue }
            let outputURL = try PathGuard.safeDestinationURL(
                for: url,
                newExtension: "pdf",
                outputDirectory: outputDirectory,
                suffix: "_compressed",
                overwrite: overwrite
            )

            // Resample pages into a clean compressed document
            let compressedDoc = PDFDocument()
            for i in 0..<document.pageCount {
                guard let page = document.page(at: i) else { continue }
                let pageRect = page.bounds(for: .mediaBox)
                let image = NSImage(size: pageRect.size, flipped: false) { rect in
                    guard let context = NSGraphicsContext.current?.cgContext else { return false }
                    context.setFillColor(NSColor.white.cgColor)
                    context.fill(rect)
                    page.draw(with: .mediaBox, to: context)
                    return true
                }
                if let newPage = PDFPage(image: image) {
                    compressedDoc.insert(newPage, at: i)
                }
            }

            compressedDoc.write(to: outputURL)
            results.append(outputURL)
        }
        return results
    }

    /// Merges multiple PDFs or image files into a single unified PDF
    public static func merge(
        urls: [URL],
        outputDirectory: URL? = nil,
        overwrite: Bool = false
    ) async throws -> [URL] {
        guard !urls.isEmpty else { return [] }
        let mergedDoc = PDFDocument()
        var pageIndex = 0

        for url in urls {
            if url.pathExtension.lowercased() == "pdf", let doc = PDFDocument(url: url) {
                for i in 0..<doc.pageCount {
                    if let page = doc.page(at: i) {
                        mergedDoc.insert(page, at: pageIndex)
                        pageIndex += 1
                    }
                }
            } else if let image = NSImage(contentsOf: url), let page = PDFPage(image: image) {
                mergedDoc.insert(page, at: pageIndex)
                pageIndex += 1
            }
        }

        let firstURL = urls[0]
        let outputURL = try PathGuard.safeDestinationURL(
            for: firstURL,
            newExtension: "pdf",
            outputDirectory: outputDirectory,
            suffix: "_merged",
            overwrite: overwrite
        )
        mergedDoc.write(to: outputURL)
        return [outputURL]
    }

    private static func escapeHTML(_ text: String) -> String {
        return text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}
