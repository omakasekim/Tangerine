import Foundation
import AppKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import PDFKit

public struct ImageProcessor: Sendable {
    // MARK: - Public operations

    public static func convert(
        urls: [URL],
        toExtension ext: String,
        quality: Double = 0.88,
        outputDirectory: URL? = nil,
        overwrite: Bool = false,
        stripMetadata: Bool = false
    ) async throws -> [URL] {
        var results: [URL] = []
        let targetExt = try PathGuard.sanitizeExtension(ext)
        try requireWritable(targetExt)

        for url in urls {
            let image = try SourceImage(url: url)
            let keepsAllFrames = ["pdf", "tiff", "tif", "gif"].contains(targetExt)
            // A multi-page TIFF becomes one file per page in formats that hold a single image.
            let separatePages = image.isPaged && !keepsAllFrames
            let groups = separatePages ? image.frameIndexes.map { [$0] } : [keepsAllFrames ? image.frameIndexes : [image.mainIndex]]

            for (position, indexes) in groups.enumerated() {
                let outputURL = try PathGuard.safeDestinationURL(
                    for: url,
                    newExtension: targetExt,
                    outputDirectory: outputDirectory,
                    suffix: groups.count > 1 ? "_page_\(position + 1)" : "",
                    overwrite: true
                )
                results.append(try await SafeOutput.write(to: outputURL, overwrite: overwrite, protecting: urls + results) { staged in
                    if targetExt == "pdf" {
                        try pdfData(from: image, indexes: indexes).write(to: staged)
                    } else {
                        try encode(image, indexes: indexes, to: staged, format: targetExt, quality: quality, stripMetadata: stripMetadata)
                    }
                })
            }
        }
        return results
    }

    public static func compress(
        urls: [URL],
        quality: Double = 0.65,
        outputDirectory: URL? = nil,
        overwrite: Bool = false
    ) async throws -> [URL] {
        try await rewrite(urls, suffix: "_compressed", outputDirectory: outputDirectory, overwrite: overwrite) { image, staged, format in
            try encode(image, indexes: image.frameIndexes, to: staged, format: format, quality: quality)
            // Lossless formats and already compressed photos can grow; the result is never larger than the source.
            if format == image.url.pathExtension.lowercased(), fileSize(staged) >= fileSize(image.url) {
                try FileManager.default.removeItem(at: staged)
                try FileManager.default.copyItem(at: image.url, to: staged)
            }
        }
    }

    /// Removes metadata without touching the encoded picture where the format allows it, and checks
    /// the result before it is saved. The rotation of a photo and its colour profile are kept.
    public static func stripMetadata(
        urls: [URL],
        outputDirectory: URL? = nil,
        overwrite: Bool = false
    ) async throws -> [URL] {
        try await rewrite(urls, suffix: "_nometa", outputDirectory: outputDirectory, overwrite: overwrite) { image, staged, format in
            if format == image.url.pathExtension.lowercased(), MetadataReader.removeAllLosslessly(from: image.url, to: staged),
               privateMetadata(in: staged).isEmpty {
                return
            }
            try? FileManager.default.removeItem(at: staged)
            try encode(image, indexes: image.frameIndexes, to: staged, format: format, quality: 0.95, stripMetadata: true)
            let left = privateMetadata(in: staged)
            guard left.isEmpty else {
                throw SafeOutput.failure("Metadata could not be removed completely (\(left.joined(separator: ", "))), so no copy was saved")
            }
        }
    }

    public static func cropSquare(
        urls: [URL],
        outputDirectory: URL? = nil,
        overwrite: Bool = false
    ) async throws -> [URL] {
        try await rewrite(urls, suffix: "_cropped", outputDirectory: outputDirectory, overwrite: overwrite) { image, staged, format in
            try encode(image, indexes: [image.mainIndex], to: staged, format: format, quality: 0.9) { cgImage in
                let side = min(cgImage.width, cgImage.height)
                let rect = CGRect(x: (cgImage.width - side) / 2, y: (cgImage.height - side) / 2, width: side, height: side)
                guard let cropped = cgImage.cropping(to: rect) else { throw SafeOutput.failure("The image could not be cropped") }
                return cropped
            }
        }
    }

    public static func addBackground(
        urls: [URL],
        bgColor: NSColor = .white,
        outputDirectory: URL? = nil,
        overwrite: Bool = false
    ) async throws -> [URL] {
        try await rewrite(urls, suffix: "_with_bg", outputDirectory: outputDirectory, overwrite: overwrite) { image, staged, format in
            try encode(image, indexes: [image.mainIndex], to: staged, format: format, quality: 0.9) { cgImage in
                try redraw(cgImage, background: bgColor.cgColor)
            }
        }
    }

    private static func rewrite(
        _ urls: [URL],
        suffix: String,
        outputDirectory: URL?,
        overwrite: Bool,
        _ body: (SourceImage, URL, String) async throws -> Void
    ) async throws -> [URL] {
        var results: [URL] = []
        for url in urls {
            let image = try SourceImage(url: url)
            let ext = url.pathExtension.lowercased()
            // PSD, RAW and similar can be read but not written, so the copy is a PNG and is named so.
            let format = type(for: ext) != nil && HelperTools.reasonUnavailable(ext) == nil ? ext : "png"
            let outputURL = try PathGuard.safeDestinationURL(
                for: url, newExtension: format, outputDirectory: outputDirectory, suffix: suffix, overwrite: true
            )
            results.append(try await SafeOutput.write(to: outputURL, overwrite: overwrite, protecting: urls + results) { staged in
                try await body(image, staged, format)
            })
        }
        return results
    }

    // MARK: - Reading

    struct SourceImage {
        let url: URL
        let source: CGImageSource
        let count: Int
        let typeIdentifier: String

        init(url: URL) throws {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(source) > 0 else {
                throw SafeOutput.failure("\(url.lastPathComponent) is not a readable image")
            }
            guard !ImageProcessor.isCutOff(url) else {
                throw SafeOutput.failure("\(url.lastPathComponent) is damaged or incomplete, so it was not converted")
            }
            self.url = url
            self.source = source
            self.count = CGImageSourceGetCount(source)
            self.typeIdentifier = (CGImageSourceGetType(source) as String?) ?? ""
        }

        var isPaged: Bool { count > 1 && typeIdentifier == UTType.tiff.identifier }
        var isAnimated: Bool {
            count > 1 && [UTType.gif.identifier, UTType.png.identifier, UTType.webP.identifier].contains(typeIdentifier)
        }
        /// Pages or animation frames. Thumbnails and the sizes inside an icon are not frames.
        var frameIndexes: [Int] { isPaged || isAnimated ? Array(0..<count) : [mainIndex] }

        /// The picture to use when only one is wanted: the largest size of an icon, else the primary image.
        var mainIndex: Int {
            guard [UTType.ico.identifier, UTType.icns.identifier].contains(typeIdentifier) else {
                return CGImageSourceGetPrimaryImageIndex(source)
            }
            return (0..<count).max { width(at: $0) < width(at: $1) } ?? 0
        }

        func properties(at index: Int) -> [CFString: Any] {
            (CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]) ?? [:]
        }

        private func width(at index: Int) -> Int { properties(at: index)[kCGImagePropertyPixelWidth] as? Int ?? 0 }

        /// The picture as it is meant to be seen: rotation and mirroring applied to the pixels.
        func uprightImage(at index: Int) throws -> CGImage {
            let name = url.lastPathComponent
            guard let image = CGImageSourceCreateImageAtIndex(source, index, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) else {
                throw SafeOutput.failure("\(name) is damaged or not a supported image")
            }
            // ImageIO fills the missing part of a cut off file with grey instead of failing. Its status is
            // wrong for JPEG, which `isCutOff` has checked already.
            let status = CGImageSourceGetStatusAtIndex(source, index)
            guard status == .statusComplete || typeIdentifier == UTType.jpeg.identifier else {
                throw SafeOutput.failure("\(name) is damaged or incomplete, so it was not converted")
            }
            let orientation = properties(at: index)[kCGImagePropertyOrientation] as? UInt32 ?? 1
            return orientation == 1 ? image : try ImageProcessor.redraw(image, orientation: orientation)
        }
    }

    /// Whether a PNG, JPEG, BMP or GIF ends before its picture does. ImageIO is no help here: it reports cut
    /// off files of these kinds as complete, and intact JPEGs with full colour resolution as incomplete.
    static func isCutOff(_ url: URL) -> Bool {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return false }
        return data.withUnsafeBytes { bytes in
            if bytes.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) { return !reachesEndOfPNG(bytes) }
            if bytes.starts(with: [0xFF, 0xD8, 0xFF]) { return !reachesEndOfJPEG(bytes) }
            if bytes.starts(with: Array("BM".utf8)) { return !holdsAllRowsOfBMP(bytes) }
            if bytes.starts(with: Array("GIF8".utf8)) { return !reachesEndOfGIF(bytes) }
            return false
        }
    }

    private static func reachesEndOfPNG(_ bytes: UnsafeRawBufferPointer) -> Bool {
        var position = 8
        // Each chunk: length (4), name (4), content, checksum (4).
        while position + 12 <= bytes.count {
            let length = bytes[position..<position + 4].reduce(0) { $0 << 8 | Int($1) }
            guard length <= bytes.count - position - 12 else { return false }
            if bytes[position + 4..<position + 8].elementsEqual("IEND".utf8) { return true }
            position += 12 + length
        }
        return false
    }

    private static func reachesEndOfJPEG(_ bytes: UnsafeRawBufferPointer) -> Bool {
        var position = 2
        while position + 1 < bytes.count {
            // Picture data runs up to the next FF that is not followed by 00 (a stuffed byte).
            guard bytes[position] == 0xFF else { position += 1; continue }
            switch bytes[position + 1] {
            case 0xD9: return true
            case 0xFF: position += 1
            case 0x00, 0x01, 0xD0...0xD8: position += 2
            default:
                // A segment with its own length, such as a table or the camera data with its thumbnail.
                guard position + 3 < bytes.count else { return false }
                position += 2 + max(2, Int(bytes[position + 2]) << 8 | Int(bytes[position + 3]))
            }
        }
        return false
    }

    private static func reachesEndOfGIF(_ bytes: UnsafeRawBufferPointer) -> Bool {
        guard bytes.count >= 13 else { return false }
        func colours(_ flags: UInt8) -> Int { flags & 0x80 == 0 ? 0 : 3 << (Int(flags & 7) + 1) }
        var position = 13 + colours(bytes[10])
        while position < bytes.count {
            switch bytes[position] {
            case 0x3B: return true
            case 0x21: position += 2
            case 0x2C:
                guard position + 9 < bytes.count else { return false }
                position += 11 + colours(bytes[position + 9])
            default: return true // not a block GIF knows: left to ImageIO
            }
            // Content in pieces of up to 255 bytes, closed by an empty one.
            while true {
                guard position < bytes.count else { return false }
                let length = Int(bytes[position])
                position += 1 + length
                if length == 0 { break }
            }
        }
        // Some programs leave out the closing mark, which costs no picture.
        return position == bytes.count
    }

    private static func holdsAllRowsOfBMP(_ bytes: UnsafeRawBufferPointer) -> Bool {
        guard bytes.count >= 54 else { return false }
        func number(_ at: Int, _ size: Int) -> Int { (0..<size).reduce(0) { $0 | Int(bytes[at + $1]) << (8 * $1) } }
        // Sizes of compressed pictures, and those in the oldest header, cannot be worked out this way.
        guard number(14, 4) >= 40, [0, 3, 6].contains(number(30, 4)) else { return true }
        let width = Int(Int32(truncatingIfNeeded: number(18, 4))), height = Int(Int32(truncatingIfNeeded: number(22, 4)))
        let row = (width.magnitude * UInt(number(28, 2)) + 31) / 32 * 4
        let (size, overflow) = row.multipliedReportingOverflow(by: height.magnitude)
        return !overflow && size <= UInt(max(0, bytes.count - number(10, 4)))
    }

    // MARK: - Drawing

    /// Draws an image into a new bitmap in its own colour space and depth, turning it upright
    /// and/or placing it on a background.
    static func redraw(_ image: CGImage, orientation: UInt32 = 1, background: CGColor? = nil, forceSRGB: Bool = false) throws -> CGImage {
        let swapped = orientation >= 5 && orientation <= 8
        let width = swapped ? image.height : image.width
        let height = swapped ? image.width : image.height
        let opaque = background != nil || !hasAlpha(image)

        guard let context = makeContext(like: image, width: width, height: height, opaque: opaque, forceSRGB: forceSRGB) else {
            throw SafeOutput.failure("Not enough memory to process an image of \(width) x \(height) pixels")
        }
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        if let background {
            context.setFillColor(background)
            context.fill(bounds)
        }
        let w = CGFloat(width), h = CGFloat(height)
        switch orientation {
        case 2: context.concatenate(CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: w, ty: 0))
        case 3: context.concatenate(CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: w, ty: h))
        case 4: context.concatenate(CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: h))
        case 5: context.concatenate(CGAffineTransform(a: 0, b: -1, c: -1, d: 0, tx: w, ty: h))
        case 6: context.concatenate(CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: h))
        case 7: context.concatenate(CGAffineTransform(a: 0, b: 1, c: 1, d: 0, tx: 0, ty: 0))
        case 8: context.concatenate(CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: w, ty: 0))
        default: break
        }
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard let result = context.makeImage() else { throw SafeOutput.failure("The image could not be drawn") }
        return result
    }

    static func hasAlpha(_ image: CGImage) -> Bool {
        ![.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo)
    }

    static func makeContext(like image: CGImage, width: Int, height: Int, opaque: Bool, forceSRGB: Bool = false) -> CGContext? {
        let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
        let own = image.colorSpace.flatMap { $0.model == .rgb && $0.supportsOutput && !forceSRGB ? $0 : nil }
        let gray = image.colorSpace.flatMap { $0.model == .monochrome && $0.supportsOutput && opaque && !forceSRGB ? $0 : nil }
        let deep = image.bitsPerComponent > 8
        var attempts: [(Int, CGColorSpace, UInt32)] = []
        if let gray {
            if deep { attempts.append((16, gray, CGImageAlphaInfo.none.rawValue)) }
            attempts.append((8, gray, CGImageAlphaInfo.none.rawValue))
        }
        let alpha = (opaque ? CGImageAlphaInfo.noneSkipLast : .premultipliedLast).rawValue
        for space in [own, sRGB].compactMap({ $0 }) {
            if deep { attempts.append((16, space, alpha)) }
            attempts.append((8, space, alpha))
        }
        for (bits, space, info) in attempts {
            if let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: bits,
                                       bytesPerRow: 0, space: space, bitmapInfo: info) {
                return context
            }
        }
        return nil
    }

    // MARK: - Writing

    static func type(for format: String) -> UTType? {
        switch format.lowercased() {
        case "png": return .png
        case "jpg", "jpeg": return .jpeg
        case "webp": return .webP
        case "heic": return .heic
        case "tiff", "tif": return .tiff
        case "bmp": return .bmp
        case "avif": return UTType("public.avif")
        case "ico": return .ico
        case "icns": return .icns
        case "gif": return .gif
        default: return nil
        }
    }

    private static func requireWritable(_ format: String) throws {
        if format == "pdf" { return }
        guard type(for: format) != nil else { throw SafeOutput.failure("Cannot write .\(format) images") }
        if let reason = HelperTools.reasonUnavailable(format) { throw SafeOutput.failure(reason) }
    }

    private static func encode(
        _ image: SourceImage,
        indexes: [Int],
        to staged: URL,
        format: String,
        quality: Double,
        stripMetadata: Bool = false,
        transform: ((CGImage) throws -> CGImage)? = nil
    ) throws {
        let frames = try indexes.map { index -> (CGImage, Int) in
            let upright = try image.uprightImage(at: index)
            return (try transform?(upright) ?? upright, index)
        }
        if format == "webp" {
            guard let picture = frames.first?.0, frames.count == 1 else {
                throw SafeOutput.failure("Animated images cannot be written as WebP")
            }
            guard let tool = HelperTools.cwebp.tools.first else { return try requireWritable(format) }
            let folder = staged.deletingLastPathComponent()
            var details: (exif: Data?, xmp: Data?)
            if !stripMetadata {
                // ImageIO turns the metadata into EXIF and XMP blocks when it writes a PNG.
                let png = folder.appendingPathComponent("metadata.png")
                try write(frames, of: image, to: png, format: "png", quality: 1, stripMetadata: false)
                details = WebPFile.metadata(inPNG: try Data(contentsOf: png, options: .mappedIfSafe))
            }
            let input = folder.appendingPathComponent("input.pam")
            let (pam, profile) = try WebPFile.pixels(of: picture)
            try pam.write(to: input)
            var arguments = ["-quiet", "-metadata", "none", "-q", String(Int(quality * 100))]
            if quality >= 1 { arguments.append("-lossless") }
            try ToolRunner.check(tool.path, arguments + [input.path, "-o", staged.path])
            try WebPFile.adding(profile: profile, exif: details.exif, xmp: details.xmp, to: try Data(contentsOf: staged),
                                width: picture.width, height: picture.height).write(to: staged)
            return
        }
        try write(frames, of: image, to: staged, format: format, quality: quality, stripMetadata: stripMetadata)
    }

    private static func write(
        _ frames: [(CGImage, Int)],
        of image: SourceImage,
        to staged: URL,
        format: String,
        quality: Double,
        stripMetadata: Bool
    ) throws {
        guard let utType = type(for: format) else { throw SafeOutput.failure("Cannot write .\(format) images") }
        if format == "ico" || format == "icns" {
            guard let first = frames.first else { throw SafeOutput.failure("The image is empty") }
            try writeIcon(first.0, to: staged, type: utType)
            return
        }
        guard let destination = CGImageDestinationCreateWithURL(staged as CFURL, utType.identifier as CFString, frames.count, nil) else {
            throw SafeOutput.failure("This version of macOS cannot write .\(format) images")
        }
        if format == "gif", image.isAnimated {
            CGImageDestinationSetProperties(destination, gifLoopProperties(of: image) as CFDictionary)
        }
        for (frame, index) in frames {
            var picture = frame
            let isRGBOnly = !["jpg", "jpeg", "tiff", "tif"].contains(format)
            if ["jpg", "jpeg", "bmp"].contains(format), hasAlpha(picture) {
                // These formats have no transparency; without this it would turn black.
                picture = try redraw(picture, background: CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            } else if isRGBOnly, let model = picture.colorSpace?.model, model != .rgb, model != .monochrome, model != .indexed {
                picture = try redraw(picture, forceSRGB: true)
            }
            var options = stripMetadata ? [:] : carriedProperties(image.properties(at: index), picture: picture)
            options[kCGImageDestinationLossyCompressionQuality] = max(0.05, min(1.0, quality))
            if format == "gif" {
                options[kCGImagePropertyGIFDictionary] = [kCGImagePropertyGIFDelayTime: frameDelay(image.properties(at: index))]
            }
            if format == "png", frames.count > 1 {
                options[kCGImagePropertyPNGDictionary] = [kCGImagePropertyAPNGDelayTime: frameDelay(image.properties(at: index))]
            }
            let xmp = stripMetadata ? nil : carriedXMP(from: image.source, index: index)
            if let xmp {
                CGImageDestinationAddImageAndMetadata(destination, picture, xmp, options as CFDictionary)
            } else {
                CGImageDestinationAddImage(destination, picture, options as CFDictionary)
            }
        }
        guard CGImageDestinationFinalize(destination) else {
            throw SafeOutput.failure("The .\(format) image could not be written")
        }
    }

    /// Dates, camera data, location, captions and resolution of the source, minus everything that
    /// described the old pixels.
    private static func carriedProperties(_ source: [CFString: Any], picture: CGImage) -> [CFString: Any] {
        var result: [CFString: Any] = [kCGImagePropertyOrientation: 1]
        for key in [kCGImagePropertyGPSDictionary, kCGImagePropertyIPTCDictionary, kCGImagePropertyExifAuxDictionary,
                    kCGImagePropertyDPIWidth, kCGImagePropertyDPIHeight] {
            if let value = source[key] { result[key] = value }
        }
        if var exif = source[kCGImagePropertyExifDictionary] as? [CFString: Any] {
            exif[kCGImagePropertyExifPixelXDimension] = picture.width
            exif[kCGImagePropertyExifPixelYDimension] = picture.height
            result[kCGImagePropertyExifDictionary] = exif
        }
        if var tiff = source[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
            tiff[kCGImagePropertyTIFFOrientation] = 1
            tiff[kCGImagePropertyTIFFCompression] = nil
            tiff[kCGImagePropertyTIFFPhotometricInterpretation] = nil
            result[kCGImagePropertyTIFFDictionary] = tiff
        }
        return result
    }

    private static func carriedXMP(from source: CGImageSource, index: Int) -> CGImageMetadata? {
        guard let metadata = CGImageSourceCopyMetadataAtIndex(source, index, nil),
              let copy = CGImageMetadataCreateMutableCopy(metadata) else { return nil }
        CGImageMetadataSetValueWithPath(copy, nil, "tiff:Orientation" as CFString, "1" as CFString)
        return copy
    }

    private static func gifLoopProperties(of image: SourceImage) -> [CFString: Any] {
        let container = CGImageSourceCopyProperties(image.source, nil) as? [CFString: Any]
        let gif = container?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
        return [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: gif?[kCGImagePropertyGIFLoopCount] ?? 0]]
    }

    private static func frameDelay(_ properties: [CFString: Any]) -> Double {
        let gif = properties[kCGImagePropertyGIFDictionary] as? [CFString: Any]
        let png = properties[kCGImagePropertyPNGDictionary] as? [CFString: Any]
        let webp = properties[kCGImagePropertyWebPDictionary] as? [CFString: Any]
        return gif?[kCGImagePropertyGIFUnclampedDelayTime] as? Double
            ?? png?[kCGImagePropertyAPNGUnclampedDelayTime] as? Double
            ?? webp?[kCGImagePropertyWebPUnclampedDelayTime] as? Double
            ?? 0.1
    }

    /// Icons hold fixed square sizes: the picture is fitted onto a transparent square and every
    /// size up to its own resolution is included.
    private static func writeIcon(_ image: CGImage, to staged: URL, type: UTType) throws {
        let all = type == .ico ? [16, 32, 48, 128, 256] : [16, 32, 128, 256, 512, 1024]
        let largest = max(image.width, image.height)
        let sizes = all.filter { $0 <= largest }.isEmpty ? [all[0]] : all.filter { $0 <= largest }
        guard let destination = CGImageDestinationCreateWithURL(staged as CFURL, type.identifier as CFString, sizes.count, nil) else {
            throw SafeOutput.failure("The icon could not be created")
        }
        for size in sizes {
            guard let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
                throw SafeOutput.failure("The icon could not be drawn")
            }
            let scale = CGFloat(size) / CGFloat(largest)
            let w = CGFloat(image.width) * scale, h = CGFloat(image.height) * scale
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: (CGFloat(size) - w) / 2, y: (CGFloat(size) - h) / 2, width: w, height: h))
            guard let icon = context.makeImage() else { throw SafeOutput.failure("The icon could not be drawn") }
            CGImageDestinationAddImage(destination, icon, nil)
        }
        guard CGImageDestinationFinalize(destination) else { throw SafeOutput.failure("The icon could not be written") }
    }

    /// Saves an edited picture under a new name in the format of its file extension.
    static func saveEdited(_ picture: CGImage, of url: URL, suffix: String) async throws -> URL {
        let edited = try await rewrite([url], suffix: suffix, outputDirectory: nil, overwrite: false) { image, staged, format in
            try encode(image, indexes: [image.mainIndex], to: staged, format: format, quality: 0.95) { _ in picture }
        }
        return edited[0]
    }

    // MARK: - PDF

    /// One page per frame, as large as the picture at its own resolution (72 dpi when it has none).
    static func pdfData(from image: SourceImage, indexes: [Int]) throws -> Data {
        let data = NSMutableData()
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let context = CGContext(consumer: consumer, mediaBox: nil, nil) else {
            throw SafeOutput.failure("The PDF could not be created")
        }
        for index in indexes {
            let picture = try image.uprightImage(at: index)
            let properties = image.properties(at: index)
            func dpi(_ key: CFString) -> CGFloat {
                let value = (properties[key] as? NSNumber)?.doubleValue ?? 72
                return value >= 10 ? CGFloat(value) : 72
            }
            let swapped = (properties[kCGImagePropertyOrientation] as? UInt32 ?? 1) >= 5
            let dpiX = dpi(swapped ? kCGImagePropertyDPIHeight : kCGImagePropertyDPIWidth)
            let dpiY = dpi(swapped ? kCGImagePropertyDPIWidth : kCGImagePropertyDPIHeight)
            var page = CGRect(x: 0, y: 0, width: CGFloat(picture.width) * 72 / dpiX, height: CGFloat(picture.height) * 72 / dpiY)
            context.beginPage(mediaBox: &page)
            context.draw(picture, in: page)
            context.endPage()
        }
        context.closePDF()
        return data as Data
    }

    // MARK: - Checks

    static func fileSize(_ url: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.int64Value ?? 0
    }

    /// Names of personal metadata still present in a file.
    static func privateMetadata(in url: URL) -> [String] {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return ["unreadable result"] }
        var found: Set<String> = []
        for index in 0..<CGImageSourceGetCount(source) {
            let properties = (CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]) ?? [:]
            if properties[kCGImagePropertyGPSDictionary] != nil { found.insert("location") }
            if properties[kCGImagePropertyIPTCDictionary] != nil { found.insert("IPTC") }
            for (key, value) in properties where (key as String).hasPrefix("{Maker") && value is [CFString: Any] { found.insert("maker notes") }
            let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
            for key in [kCGImagePropertyTIFFMake, kCGImagePropertyTIFFModel, kCGImagePropertyTIFFArtist, kCGImagePropertyTIFFCopyright,
                        kCGImagePropertyTIFFDateTime, kCGImagePropertyTIFFSoftware, kCGImagePropertyTIFFImageDescription] where tiff[key] != nil {
                found.insert(key as String)
            }
            let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
            for key in [kCGImagePropertyExifDateTimeOriginal, kCGImagePropertyExifDateTimeDigitized, kCGImagePropertyExifUserComment,
                        kCGImagePropertyExifLensModel, kCGImagePropertyExifBodySerialNumber, kCGImagePropertyExifCameraOwnerName] where exif[key] != nil {
                found.insert(key as String)
            }
        }
        return found.sorted()
    }

    public static func destinationURL(
        for sourceURL: URL,
        newExtension: String,
        outputDirectory: URL? = nil,
        overwrite: Bool = false
    ) -> URL {
        if let safe = try? PathGuard.safeDestinationURL(
            for: sourceURL,
            newExtension: newExtension,
            outputDirectory: outputDirectory,
            overwrite: overwrite
        ) {
            return safe
        }
        let folder = outputDirectory ?? sourceURL.deletingLastPathComponent()
        let name = PathGuard.sanitizeFilenameComponent(sourceURL.deletingPathExtension().lastPathComponent, fallback: "converted")
        var target = folder.appendingPathComponent("\(name).\(newExtension)")
        if !overwrite {
            var counter = 1
            while FileManager.default.fileExists(atPath: target.path) {
                target = folder.appendingPathComponent("\(name)_\(counter).\(newExtension)")
                counter += 1
            }
        }
        return target
    }
}
