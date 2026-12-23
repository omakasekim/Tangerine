import Foundation
import ImageIO
import AppKit
import AVFoundation
import PDFKit

public struct FileMetadataItem: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let category: String
    public let key: String
    public var value: String

    public init(category: String, key: String, value: String) {
        self.id = "\(category)_\(key)"
        self.category = category
        self.key = key
        self.value = value
    }
}

public struct FileMetadataRecord: Codable, Equatable, Sendable {
    public let url: URL
    public var title: String
    public var author: String
    public var copyright: String
    public var description: String
    public var items: [FileMetadataItem]

    public init(url: URL, title: String = "", author: String = "", copyright: String = "", description: String = "", items: [FileMetadataItem] = []) {
        self.url = url
        self.title = title
        self.author = author
        self.copyright = copyright
        self.description = description
        self.items = items
    }
}

private struct ExifToolResponse: Codable {
    let fields: [ExifToolField]?
}

private struct ExifToolField: Codable {
    let key: String?
    let value: String?
    let scope: String?
    let editable: Bool?
    let original: String?
}

public struct MetadataReader: Sendable {
    public static func readMetadata(for url: URL) -> FileMetadataRecord {
        var items: [FileMetadataItem] = []
        var title = ""
        var author = ""
        var copyright = ""
        var desc = ""

        // 1. Try ExifTool Perl script if available
        if let perlURL = findExifToolScript() {
            do {
                let data = try ToolRunner.run("/usr/bin/perl", [perlURL.path, "read", url.path]).output
                if let response = try? JSONDecoder().decode(ExifToolResponse.self, from: data),
                   let fields = response.fields, !fields.isEmpty {
                    for f in fields {
                        guard let k = f.key else { continue }
                        let v = f.value ?? f.original ?? ""
                        if v.isEmpty || v == "[Binary data]" { continue }
                        let scope = f.scope ?? "Metadata"

                        items.append(FileMetadataItem(category: scope, key: k, value: v))

                        // Match common editable keys
                        let lowerK = k.lowercased()
                        if lowerK == "title" || lowerK == "objectname" { title = v }
                        else if lowerK == "author" || lowerK == "byline" || lowerK == "artist" { author = v }
                        else if lowerK == "copyright" || lowerK == "copyrightnotice" { copyright = v }
                        else if lowerK == "description" || lowerK == "caption-abstract" { desc = v }
                    }
                }
            } catch {
                print("ExifTool execution error: \(error)")
            }
        }

        // 2. Add native macOS fallback / file system attributes if items is empty
        if items.isEmpty {
            let fallback = readNativeMetadata(for: url)
            items = fallback.items
            if title.isEmpty { title = fallback.title }
            if author.isEmpty { author = fallback.author }
            if copyright.isEmpty { copyright = fallback.copyright }
            if desc.isEmpty { desc = fallback.description }
        } else if [.video, .audio].contains(FileCategory.detect(from: [url])) {
            // The bundled ExifTool reads little of video and audio; AVFoundation knows their tags.
            let media = readNativeMetadata(for: url)
            items += media.items
            if title.isEmpty { title = media.title }
            if author.isEmpty { author = media.author }
            if copyright.isEmpty { copyright = media.copyright }
            if desc.isEmpty { desc = media.description }
        }

        // Always ensure basic file attributes exist
        if !items.contains(where: { $0.category == "File" && $0.key == "File Size" }) {
            if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) {
                if let size = attrs[.size] as? Int64 {
                    let bcf = ByteCountFormatter()
                    bcf.countStyle = .file
                    items.insert(FileMetadataItem(category: "File", key: "File Size", value: bcf.string(fromByteCount: size)), at: 0)
                }
                if let date = attrs[.creationDate] as? Date {
                    items.append(FileMetadataItem(category: "File", key: "Created", value: date.formatted(date: .abbreviated, time: .shortened)))
                }
            }
        }

        return FileMetadataRecord(
            url: url,
            title: title,
            author: author,
            copyright: copyright,
            description: desc,
            items: items
        )
    }

    private static func findExifToolScript() -> URL? {
        if let script = Bundle.main.url(forResource: "tangerine_metadata", withExtension: "pl", subdirectory: "ExifTool") {
            return script
        }
        // Running from a source checkout: next to this package, never from the current folder of the
        // caller, which could hold somebody else's script.
        let package = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let local = package.appendingPathComponent("Resources/ExifTool/tangerine_metadata.pl")
        return FileManager.default.fileExists(atPath: local.path) ? local : nil
    }

    /// Removes all metadata with the bundled ExifTool bridge, which leaves the encoded picture
    /// untouched and verifies that. Returns false when it does not support the file.
    static func removeAllLosslessly(from source: URL, to destination: URL) -> Bool {
        guard let script = findExifToolScript() else { return false }
        let plan = destination.deletingLastPathComponent().appendingPathComponent("plan.json")
        defer { try? FileManager.default.removeItem(at: plan) }
        guard (try? Data(#"{"removeAll":true}"#.utf8).write(to: plan)) != nil,
              let result = try? ToolRunner.run("/usr/bin/perl", [script.path, "write", source.path, destination.path, plan.path]) else {
            return false
        }
        return result.status == 0 && FileManager.default.fileExists(atPath: destination.path)
    }

    /// Saves a copy without metadata, whatever the kind of file. Throws when the format is not
    /// supported or anything personal would be left.
    public static func stripAll(urls: [URL], outputDirectory: URL? = nil, overwrite: Bool = false) async throws -> [URL] {
        var results: [URL] = []
        for url in urls {
            switch FileCategory.detect(from: [url]) {
            case .image:
                results += try await ImageProcessor.stripMetadata(urls: [url], outputDirectory: outputDirectory, overwrite: overwrite)
            case .pdf:
                results += try await PDFProcessor.stripMetadata(urls: [url], outputDirectory: outputDirectory, overwrite: overwrite)
            case .video, .audio:
                results += try await MediaProcessor.stripMetadata(urls: [url], outputDirectory: outputDirectory, overwrite: overwrite)
            default:
                throw SafeOutput.failure("Removing metadata is supported for images, PDF, video and audio, not for .\(url.pathExtension)")
            }
        }
        return results
    }

    private static func readNativeMetadata(for url: URL) -> FileMetadataRecord {
        let cat = FileCategory.detect(from: [url])

        var items: [FileMetadataItem] = []
        var title = ""
        var author = ""
        var copyright = ""
        var desc = ""

        if cat == .image {
            if let source = CGImageSourceCreateWithURL(url as CFURL, nil),
               let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {

                if let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int {
                    items.append(FileMetadataItem(category: "Image", key: "Dimensions", value: "\(w) × \(h) px"))
                }
                if let cs = props[kCGImagePropertyColorModel] as? String {
                    items.append(FileMetadataItem(category: "Image", key: "Color Model", value: cs))
                }

                if let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
                    if let make = tiff[kCGImagePropertyTIFFMake] as? String {
                        items.append(FileMetadataItem(category: "Camera", key: "Camera Make", value: make))
                    }
                    if let model = tiff[kCGImagePropertyTIFFModel] as? String {
                        items.append(FileMetadataItem(category: "Camera", key: "Camera Model", value: model))
                    }
                    if let cr = tiff[kCGImagePropertyTIFFCopyright] as? String {
                        copyright = cr
                        items.append(FileMetadataItem(category: "Attribution", key: "Copyright", value: cr))
                    }
                }

                if let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] {
                    if let lens = exif[kCGImagePropertyExifLensModel] as? String {
                        items.append(FileMetadataItem(category: "Camera", key: "Lens", value: lens))
                    }
                    if let iso = (exif[kCGImagePropertyExifISOSpeedRatings] as? [Int])?.first {
                        items.append(FileMetadataItem(category: "Exposure", key: "ISO", value: "\(iso)"))
                    }
                    if let f = exif[kCGImagePropertyExifFNumber] as? Double {
                        items.append(FileMetadataItem(category: "Exposure", key: "Aperture", value: String(format: "ƒ/%.1f", f)))
                    }
                    if let dt = exif[kCGImagePropertyExifDateTimeOriginal] as? String {
                        items.append(FileMetadataItem(category: "Camera", key: "Date Taken", value: dt))
                    }
                }

                if let iptc = props[kCGImagePropertyIPTCDictionary] as? [CFString: Any] {
                    if let t = iptc[kCGImagePropertyIPTCObjectName] as? String { title = t }
                    if let by = iptc[kCGImagePropertyIPTCByline] as? String { author = by }
                    if let d = iptc[kCGImagePropertyIPTCCaptionAbstract] as? String { desc = d }
                }

                if let gps = props[kCGImagePropertyGPSDictionary] as? [CFString: Any] {
                    if let lat = gps[kCGImagePropertyGPSLatitude] as? Double,
                       let lon = gps[kCGImagePropertyGPSLongitude] as? Double {
                        items.append(FileMetadataItem(category: "Location", key: "GPS Coordinates", value: String(format: "%.4f, %.4f", lat, lon)))
                    }
                }
            }
        } else if cat == .pdf {
            if let doc = PDFDocument(url: url) {
                items.append(FileMetadataItem(category: "PDF", key: "Page Count", value: "\(doc.pageCount)"))
                if let attrs = doc.documentAttributes {
                    if let t = attrs[PDFDocumentAttribute.titleAttribute] as? String { title = t }
                    if let a = attrs[PDFDocumentAttribute.authorAttribute] as? String { author = a }
                    if let s = attrs[PDFDocumentAttribute.subjectAttribute] as? String { desc = s }
                }
            }
        } else if cat == .video || cat == .audio {
            items = readMediaMetadata(for: url)
            func value(_ key: String) -> String { items.first { $0.key == key }?.value ?? "" }
            title = value("title")
            author = value("artist")
            copyright = value("copyrights")
            desc = value("description")
        }

        return FileMetadataRecord(
            url: url,
            title: title,
            author: author,
            copyright: copyright,
            description: desc,
            items: items
        )
    }

    private final class MediaItems: @unchecked Sendable { var items: [FileMetadataItem] = [] }

    /// Length, picture size and every readable tag, the location included.
    private static func readMediaMetadata(for url: URL) -> [FileMetadataItem] {
        let result = MediaItems()
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            defer { done.signal() }
            let asset = AVURLAsset(url: url)
            guard let duration = try? await asset.load(.duration).seconds, duration.isFinite else { return }
            var items = [FileMetadataItem(category: "Media", key: "Duration", value: String(format: "%.2f s", duration))]
            if let track = try? await asset.loadTracks(withMediaType: .video).first,
               let (size, transform) = try? await track.load(.naturalSize, .preferredTransform) {
                let shown = size.applying(transform)
                items.append(FileMetadataItem(category: "Media", key: "Dimensions", value: "\(Int(abs(shown.width))) × \(Int(abs(shown.height))) px"))
            }
            for item in (try? await asset.load(.metadata)) ?? [] {
                guard let key = item.commonKey?.rawValue ?? item.identifier?.rawValue,
                      let text = try? await item.load(.stringValue), !text.isEmpty else { continue }
                let entry = FileMetadataItem(category: key == "location" ? "Location" : "Tags", key: key, value: text)
                if !items.contains(where: { $0.id == entry.id }) { items.append(entry) }
            }
            result.items = items
        }
        done.wait()
        return result.items
    }

    /// Saves a copy with the four editable fields changed. An empty field is removed from the copy.
    /// The picture or the pages themselves are not re-encoded. Returns where the copy was saved.
    @discardableResult
    public static func saveMetadata(record: FileMetadataRecord, outputURL: URL) throws -> URL {
        let url = record.url
        switch FileCategory.detect(from: [url]) {
        case .image:
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), let utType = CGImageSourceGetType(source) else {
                throw SafeOutput.failure("\(url.lastPathComponent) is not a readable image")
            }
            let metadata = CGImageSourceCopyMetadataAtIndex(source, CGImageSourceGetPrimaryImageIndex(source), nil)
                .flatMap { CGImageMetadataCreateMutableCopy($0) } ?? CGImageMetadataCreateMutable()
            func set(_ value: String, _ path: String, _ dictionary: CFString, _ key: CFString) {
                CGImageMetadataRemoveTagWithPath(metadata, nil, path as CFString)
                if !value.isEmpty {
                    CGImageMetadataSetValueMatchingImageProperty(metadata, dictionary, key, value as CFString)
                }
            }
            set(record.title, "dc:title", kCGImagePropertyIPTCDictionary, kCGImagePropertyIPTCObjectName)
            set(record.author, "dc:creator", kCGImagePropertyIPTCDictionary, kCGImagePropertyIPTCByline)
            set(record.description, "dc:description", kCGImagePropertyIPTCDictionary, kCGImagePropertyIPTCCaptionAbstract)
            set(record.copyright, "dc:rights", kCGImagePropertyIPTCDictionary, kCGImagePropertyIPTCCopyrightNotice)

            return try SafeOutput.writeSync(to: outputURL, protecting: [url]) { staged in
                guard let destination = CGImageDestinationCreateWithURL(staged as CFURL, utType, CGImageSourceGetCount(source), nil) else {
                    throw SafeOutput.failure("Metadata of .\(url.pathExtension) files cannot be edited")
                }
                var error: Unmanaged<CFError>?
                let options = [kCGImageDestinationMetadata: metadata] as CFDictionary
                guard CGImageDestinationCopyImageSource(destination, source, options, &error) else {
                    let reason = (error?.takeRetainedValue()).map { CFErrorCopyDescription($0) as String } ?? "unsupported format"
                    throw SafeOutput.failure("Metadata of this .\(url.pathExtension) file cannot be edited: \(reason)")
                }
            }

        case .pdf:
            let document = try PDFProcessor.open(url)
            var attributes = document.documentAttributes ?? [:]
            func set(_ value: String, _ key: PDFDocumentAttribute) {
                attributes[key] = value.isEmpty ? nil : value
            }
            set(record.title, .titleAttribute)
            set(record.author, .authorAttribute)
            set(record.description, .subjectAttribute)
            document.documentAttributes = attributes
            return try SafeOutput.writeSync(to: outputURL, protecting: [url]) { staged in
                try PDFProcessor.save(document, to: staged)
            }

        default:
            throw SafeOutput.failure("Only the metadata of images and PDF files can be edited")
        }
    }
}
