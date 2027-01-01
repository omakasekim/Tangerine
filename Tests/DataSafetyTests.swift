import XCTest
import AVFoundation
import ImageIO
import PDFKit
import UniformTypeIdentifiers
@testable import TangerineKit

/// People drop their only copy of a file here. These tests use nothing but the batch interface that
/// the app, the watcher and the command line share.
final class DataSafetyTests: XCTestCase {
    var folder: URL!

    override func setUpWithError() throws { folder = try Fixtures.folder() }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: folder) }

    private func file(_ name: String) -> URL { folder.appendingPathComponent(name) }

    private func text(_ name: String, _ content: String) throws -> URL {
        try Data(content.utf8).write(to: file(name))
        return file(name)
    }

    private func convert(_ urls: URL..., to ext: String, _ options: HeadlessConversionOptions = .init()) async -> ConversionBatchReport {
        await ConversionEngine.runHeadlessConvert(urls: urls, toExtension: ext, options: options)
    }

    private func tool(_ name: String, _ urls: URL..., options: HeadlessConversionOptions = .init()) async -> ConversionBatchReport {
        await ConversionEngine.runHeadlessTool(toolName: name, urls: urls, options: options)
    }

    private func output(_ report: ConversionBatchReport, file: StaticString = #filePath, line: UInt = #line) throws -> URL {
        XCTAssertNil(report.results.first?.error, file: file, line: line)
        return URL(fileURLWithPath: try XCTUnwrap(report.results.first?.outputs.first, "no output", file: file, line: line))
    }

    private func assertFails(_ report: ConversionBatchReport, file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(report.succeededCount, 0, "must not report success", file: file, line: line)
        XCTAssertFalse((report.results.first?.error ?? "").isEmpty, file: file, line: line)
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        let sources = Set(report.results.flatMap { $0.source.components(separatedBy: ",") }.map { ($0 as NSString).lastPathComponent })
        XCTAssertEqual(Set(names).subtracting(sources).filter { !$0.hasPrefix("keep") }, [], "nothing may be left behind", file: file, line: line)
    }

    // MARK: Overwriting

    func testBatchWithEqualNamesKeepsBothResults() async throws {
        let a = file("a"), b = file("b"), out = file("out")
        for (dir, red) in [(a, true), (b, false)] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let image = Fixtures.picture()
            try Fixtures.write([red ? image : image.cropping(to: CGRect(x: 40, y: 0, width: 40, height: 40))!], to: dir.appendingPathComponent("photo.png"), type: .png)
        }
        let report = await convert(a.appendingPathComponent("photo.png"), b.appendingPathComponent("photo.png"), to: "jpg",
                                   .init(outputDirectory: out, overwrite: true))
        XCTAssertEqual(report.succeededCount, 2)
        XCTAssertEqual(Set(report.results.flatMap(\.outputs)).count, 2, "the second photo replaced the first")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: out.path).count, 2)
    }

    func testSnapshotAndMuteNeverReplaceExistingFiles() async throws {
        let clip = file("clip.mov")
        try await Fixtures.video(at: clip)
        for (name, taken) in [("snapshot", "clip_snapshot.png"), ("mute", "clip_muted.mov"), ("compress", "clip_compressed.mov"), ("trim", "clip_trimmed.mov")] {
            let precious = try text(taken, "precious")
            let result = try output(await tool(name, clip))
            XCTAssertNotEqual(result.lastPathComponent, taken)
            XCTAssertEqual(try String(contentsOf: precious, encoding: .utf8), "precious", "\(name) replaced a file")
        }
    }

    func testFailedOverwriteKeepsThePreviousResult() async throws {
        let photo = file("photo.jpg")
        var noise = SystemRandomNumberGenerator()
        let pixels = Data((0..<600 * 600 * 4).map { _ in UInt8.random(in: 0...255, using: &noise) })
        let picture = CGImage(width: 600, height: 600, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 2400, space: Fixtures.sRGB,
                              bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                              provider: CGDataProvider(data: pixels as CFData)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
        try Fixtures.write([picture], to: photo, type: .jpeg)
        let bytes = try Data(contentsOf: photo)
        try bytes.prefix(bytes.count / 2).write(to: photo)
        _ = try text("photo.png", "earlier result")
        let report = await convert(photo, to: "png", .init(overwrite: true))
        XCTAssertEqual(report.succeededCount, 0, "a cut off photo must not count as converted")
        XCTAssertEqual(try String(contentsOf: file("photo.png"), encoding: .utf8), "earlier result")
    }

    func testCutOffPicturesAreNeverConverted() async throws {
        for (type, ext, target) in [(UTType.png, "png", "jpg"), (UTType.jpeg, "jpg", "png"), (UTType.bmp, "bmp", "png"), (UTType.gif, "gif", "png")] {
            let whole = file("whole.\(ext)")
            try Fixtures.write([Fixtures.picture()], to: whole, type: type)
            let bytes = try Data(contentsOf: whole)
            for missing in [2, 12, 13, bytes.count / 4] {
                let cut = file("cut\(missing)-\(ext).\(ext)")
                try bytes.prefix(bytes.count - missing).write(to: cut)
                let report = await convert(cut, to: target)
                XCTAssertEqual(report.succeededCount, 0, "\(ext): \(missing) missing bytes were not noticed")
                XCTAssertFalse(FileManager.default.fileExists(atPath: file("cut\(missing)-\(ext).\(target)").path))
            }
            // Some phones append data after the picture.
            let longer = file("longer-\(ext).\(ext)")
            try (bytes + Data("more".utf8)).write(to: longer)
            for good in [whole, longer] {
                let report = await convert(good, to: target)
                XCTAssertEqual(report.succeededCount, 1, report.results[0].error ?? "")
            }
        }
    }

    func testJPEGWithFullColourResolutionIsNotTakenForDamaged() async throws {
        // ImageIO reports "unexpected end of file" for this intact 4:4:4 photo written by ffmpeg.
        let photo = file("full.jpg")
        let bytes = Data(base64Encoded: """
            /9j/4AAQSkZJRgABAgAAAQABAAD/2wBDAAgQEBMQExYWFhYWFhoYGhsbGxoaGhobGxsdHR0iIiIdHR0bGx0dICAiIiUmJSMjIiMmJigoKDAwLi44ODpFRVP/\
            xACKAAACAwEBAAAAAAAAAAAAAAAABQYEBwIDAQACAwEBAQAAAAAAAAAAAAAGAAUEBwECAxAAAQMCAgkFAQEAAAAAAAAAARICEQMAIRRRBDFBE2EyBTMjIoFx\
            sVJDEQABAwEHAQcEAwEBAAAAAAABAhEAA0ExEgQhE3EigVFhwTIUUqEVBTTCQpHhI//AABEIACAAMAMBEgACEgADEgD/2gAMAwEAAhEDEQA/AMuJrvquZT3B\
            R6QAAJJLnYAcybb0iHZumlbncFwpzBqNplTwDpTox0CzTPZ5WXWsbgCWbTW+ZIvF/wCKnLJdzfJxZqFSkp7oS5pt6sG1IDC6Wsz3BaFYpXspJTEqVCU85jdb\
            VTMrl0ep18CSpHFWif6Ru6uV/I0ssQVNeT9ZSZW9uP0/JvKY79rRjbb1d79L++H+JHttlhuP6H8flO3937nTMOrRgCPZRIIO8EMgj6uhWKRqzBFN7XOdBPjU\
            8FqidA2zjpFqMnlSQQm0W+M+9MOpZOoJDWPI1WNGh7pfqFk0kjpUl3F7TPKTa1ZyWYkAuPSAANpJMADmTcj1ZyxrtNya1R72PS0xxhTqF1RBAG0YiMY2C9fV\
            +Tq0UDFUADCx4E10kKyyw6UIBxG9n8LZAopFaukavJmkXTVSepSmYXPPRevLROKV/wCaURKl9KecxuuRqZlMuj1PJl1FSOKtCtqkbuvlZB9zOHFuaca/5AHC\
            v3W+52/m38ZOe4zTYcX9W+k9ONrA3U13/ZTqdx7hSMOqRIBHtpEEHYQQ0gj6viuUjVWNik9rnuS4zw1vBYonQMTOOkWZozJqB0qg7RDqrrPUlTMbn7LJjlT8\
            bRQo4qZck2wzzCmTQQGStOJxez+Mh+s+V3x+CzWfK74/Bful6BGl6BDLP/sVOPKOf/YqceU9LL8xmYaveb5y3tjOy6lo5nbRzJ6Mh1lntg4jYOJXnIzsupp3\
            Cdk9Z2Rs7IysurGA5vPMbTzP/9k=
            """)!
        try bytes.write(to: photo)
        let report = await convert(photo, to: "png")
        XCTAssertEqual(report.succeededCount, 1, report.results[0].error ?? "")
    }

    func testNewOutputFolderBehindALinkIsAccepted() async throws {
        let photo = file("photo.png")
        try Fixtures.write([Fixtures.picture()], to: photo, type: .png)
        // The path starts with /private, which macOS shortens only once the folder exists.
        let real = URL(fileURLWithPath: try Fixtures.run("/bin/realpath", [folder.path]).trimmingCharacters(in: .newlines))
        let report = await convert(photo, to: "jpg", .init(outputDirectory: real.appendingPathComponent("new/folder")))
        XCTAssertEqual(report.succeededCount, 1, report.results[0].error ?? "")
    }

    // MARK: Pictures

    func testConvertedPhotoIsUprightWithProfileDateAndResolution() async throws {
        let photo = file("photo.jpg")
        try Fixtures.photo(at: photo)
        for format in ["png", "jpg", "heic", "tiff", "bmp", "avif"] {
            let source = format == "jpg" ? file("photo.heic") : photo
            if format == "jpg" { try Fixtures.photo(at: source, type: .heic) }
            let result = try output(await convert(source, to: format))
            let image = try Fixtures.image(result)
            // Stored 80 x 40 and to be shown turned right: 40 x 80 with red at the top right.
            XCTAssertEqual([image.width, image.height], [40, 80], format)
            XCTAssertTrue(Fixtures.isRed(Fixtures.pixel(image, 0.75, 0.2)), "\(format) \(Fixtures.pixel(image, 0.75, 0.2))")
            XCTAssertTrue(Fixtures.isGreen(Fixtures.pixel(image, 0.25, 0.2)), format)
            let properties = try Fixtures.properties(result)
            XCTAssertEqual(properties[kCGImagePropertyOrientation] as? Int ?? 1, 1, format)
            if format == "bmp" { continue }
            XCTAssertEqual(properties[kCGImagePropertyProfileName] as? String, "Display P3", format)
            let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any]
            XCTAssertEqual(exif?[kCGImagePropertyExifDateTimeOriginal] as? String, "2024:05:06 07:08:09", format)
        }
    }

    func testStripMetadataRemovesLocationAndKeepsRotation() async throws {
        for (type, ext) in [(UTType.jpeg, "jpg"), (.heic, "heic"), (.png, "png"), (.tiff, "tiff")] {
            let photo = file("photo.\(ext)")
            try Fixtures.photo(at: photo, type: type)
            XCTAssertNotNil(try Fixtures.properties(photo)[kCGImagePropertyGPSDictionary], ext)
            let result = try output(await tool("strip-metadata", photo))
            let properties = try Fixtures.properties(result)
            XCTAssertNil(properties[kCGImagePropertyGPSDictionary], ext)
            XCTAssertNil((properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any])?[kCGImagePropertyTIFFMake], ext)
            XCTAssertNil((properties[kCGImagePropertyExifDictionary] as? [CFString: Any])?[kCGImagePropertyExifDateTimeOriginal], ext)
            XCTAssertNil(try Data(contentsOf: result).range(of: Data("TestCam".utf8)), ext)
            XCTAssertEqual(properties[kCGImagePropertyProfileName] as? String, "Display P3", ext)
            let sideways = (properties[kCGImagePropertyOrientation] as? Int ?? 1) == 6
            let image = try Fixtures.image(result)
            XCTAssertEqual(sideways ? [image.height, image.width] : [image.width, image.height], [40, 80], "\(ext) lost its rotation")
        }
    }

    func testConvertWithStripFlagRemovesLocation() async throws {
        let photo = file("photo.heic")
        try Fixtures.photo(at: photo, type: .heic)
        let result = try output(await convert(photo, to: "jpg", .init(stripMetadata: true)))
        let properties = try Fixtures.properties(result)
        XCTAssertNil(properties[kCGImagePropertyGPSDictionary])
        XCTAssertNil(try Data(contentsOf: result).range(of: Data("TestCam".utf8)))
        XCTAssertEqual(try Fixtures.image(result).height, 80)
    }

    func testTransparencyBecomesWhiteWhereItCannotBeKept() async throws {
        try Fixtures.write([Fixtures.picture(transparent: true)], to: file("logo.png"), type: .png)
        for format in ["jpg", "bmp"] {
            let image = try Fixtures.image(try output(await convert(file("logo.png"), to: format)))
            XCTAssertTrue(Fixtures.isWhite(Fixtures.pixel(image, 0.75, 0.75)), "\(format) \(Fixtures.pixel(image, 0.75, 0.75))")
        }
        for format in ["heic", "tiff", "icns", "ico"] {
            let image = try Fixtures.image(try output(await convert(file("logo.png"), to: format)))
            XCTAssertEqual(Fixtures.pixel(image, 0.75, 0.75)[3], 0, "\(format) lost its transparency")
        }
    }

    func testIconsWorkForAnyPictureShape() async throws {
        try Fixtures.write([Fixtures.picture(width: 700, height: 300)], to: file("wide.png"), type: .png)
        for format in ["ico", "icns"] {
            let result = try output(await convert(file("wide.png"), to: format))
            let source = try XCTUnwrap(CGImageSourceCreateWithURL(result as CFURL, nil))
            XCTAssertEqual(CGImageSourceGetType(source) as String?, format == "ico" ? "com.microsoft.ico" : "com.apple.icns")
            for index in 0..<CGImageSourceGetCount(source) {
                let image = try Fixtures.image(result, index)
                XCTAssertEqual(image.width, image.height)
            }
        }
    }

    func testEveryPageOfATIFFIsConverted() async throws {
        try Fixtures.write([Fixtures.picture(), Fixtures.picture(width: 60), Fixtures.picture(width: 50)], to: file("scan.tiff"), type: .tiff)
        let pages = await convert(file("scan.tiff"), to: "png")
        XCTAssertEqual(pages.results[0].outputs.count, 3)
        let made1 = try output(await convert(file("scan.tiff"), to: "pdf"))
        XCTAssertEqual(PDFDocument(url: made1)?.pageCount, 3)
        let made2 = try output(await tool("strip-metadata", file("scan.tiff")))
        XCTAssertEqual(Fixtures.frameCount(made2), 3)
        let made3 = try output(await tool("compress", file("scan.tiff")))
        XCTAssertEqual(Fixtures.frameCount(made3), 3)
    }

    func testImageToPDFShowsTheWholePicture() async throws {
        try Fixtures.write([Fixtures.picture(width: 2000, height: 1500)], to: file("big.png"), type: .png)
        let made4 = try output(await convert(file("big.png"), to: "pdf"))
        let page = try XCTUnwrap(PDFDocument(url: made4)?.page(at: 0))
        XCTAssertEqual(page.bounds(for: .mediaBox).size, CGSize(width: 2000, height: 1500))
        try Fixtures.photo(at: file("photo.jpg"))
        let made5 = try output(await convert(file("photo.jpg"), to: "pdf"))
        let photo = try XCTUnwrap(PDFDocument(url: made5)?.page(at: 0))
        XCTAssertEqual(photo.bounds(for: .mediaBox).size, CGSize(width: 20, height: 40), "144 dpi, upright")
    }

    func testCompressNeverGrowsAFile() async throws {
        try Fixtures.write([Fixtures.picture(width: 400, height: 400)], to: file("a.jpg"), type: .jpeg, properties: [kCGImageDestinationLossyCompressionQuality: 0.05])
        let result = try output(await tool("compress", file("a.jpg"), options: .init(quality: 1)))
        XCTAssertLessThanOrEqual(try Data(contentsOf: result).count, try Data(contentsOf: file("a.jpg")).count)
    }

    func testExtensionAlwaysMatchesTheContent() async throws {
        try Fixtures.write([Fixtures.picture()], to: file("layers.psd"), type: UTType("com.adobe.photoshop-image")!)
        for name in ["compress", "strip-metadata", "crop-square", "add-bg"] {
            let result = try output(await tool(name, file("layers.psd")))
            let type = CGImageSourceCreateWithURL(result as CFURL, nil).flatMap(CGImageSourceGetType) as String?
            XCTAssertEqual(type, UTType(filenameExtension: result.pathExtension)?.identifier, name)
        }
    }

    func testDamagedImageFails() async throws {
        try assertFails(await convert(try text("broken.jpg", "not an image"), to: "png"))
    }

    // MARK: PDF

    func testCompressedPDFKeepsTextAndPageSize() async throws {
        try Fixtures.pdf(at: file("doc.pdf"), pages: ["Readable words", "Second page"])
        let made6 = try output(await tool("compress", file("doc.pdf")))
        let result = try XCTUnwrap(PDFDocument(url: made6))
        XCTAssertTrue(result.string?.contains("Readable words") == true, "the text was turned into a picture")
        XCTAssertEqual(result.pageCount, 2)
        XCTAssertEqual(result.page(at: 0)?.bounds(for: .mediaBox).size, CGSize(width: 300, height: 200))
    }

    func testRotatedAndCroppedPagesRenderAsShown() async throws {
        try Fixtures.pdf(at: file("doc.pdf"), pages: ["x"], rotation: 90)
        for format in ["png", "tiff"] {
            let image = try Fixtures.image(try output(await convert(file("doc.pdf"), to: format, .init(dpi: 72))))
            XCTAssertEqual([image.width, image.height], [200, 300], format)
            XCTAssertTrue(Fixtures.isRed(Fixtures.pixel(image, 0.75, 0.25)), format)
            XCTAssertTrue(Fixtures.isWhite(Fixtures.pixel(image, 0.25, 0.25)), format)
        }
        try Fixtures.pdf(at: file("crop.pdf"), pages: ["x"], crop: CGRect(x: 100, y: 50, width: 100, height: 100))
        let image = try Fixtures.image(try output(await convert(file("crop.pdf"), to: "png", .init(dpi: 72))))
        XCTAssertEqual([image.width, image.height], [100, 100], "hidden margins became visible")
        XCTAssertTrue(Fixtures.isRed(Fixtures.pixel(image, 0.25, 0.25)))
    }

    func testRenderedPageHasTheRequestedResolution() async throws {
        try Fixtures.pdf(at: file("doc.pdf"), pages: ["x"])
        let properties = try Fixtures.properties(try output(await convert(file("doc.pdf"), to: "png", .init(dpi: 144))))
        XCTAssertEqual(properties[kCGImagePropertyPixelWidth] as? Int, 600)
        XCTAssertEqual((properties[kCGImagePropertyDPIWidth] as? Double ?? 0).rounded(), 144)
    }

    func testPasswordProtectedPDFFails() async throws {
        try Fixtures.pdf(at: file("keep.pdf"), pages: ["Secret"])
        let source = try XCTUnwrap(PDFDocument(url: file("keep.pdf")))
        XCTAssertTrue(source.write(to: file("locked.pdf"), withOptions: [.userPasswordOption: "pw", .ownerPasswordOption: "pw"]))
        for format in ["txt", "png", "docx"] { try assertFails(await convert(file("locked.pdf"), to: format)) }
        for name in ["compress", "split", "merge"] { try assertFails(await tool(name, file("locked.pdf"))) }
    }

    func testMergeRefusesUnreadableInput() async throws {
        try Fixtures.pdf(at: file("a.pdf"), pages: ["A"])
        let broken = try text("b.pdf", "not a pdf")
        try assertFails(await tool("merge", file("a.pdf"), broken))
    }

    func testStripMetadataWorksForPDF() async throws {
        try Fixtures.pdf(at: file("doc.pdf"), pages: ["Body"], info: [kCGPDFContextTitle: "Secret plan", kCGPDFContextAuthor: "Jane Roe"])
        let result = try output(await tool("strip-metadata", file("doc.pdf")))
        let document = try XCTUnwrap(PDFDocument(url: result))
        XCTAssertNil(document.documentAttributes?[PDFDocumentAttribute.titleAttribute])
        XCTAssertNil(document.documentAttributes?[PDFDocumentAttribute.authorAttribute])
        XCTAssertNil(try Data(contentsOf: result).range(of: Data("Jane Roe".utf8)))
        XCTAssertTrue(document.string?.contains("Body") == true)
    }

    // MARK: Video and audio

    func testVideoIsRepackedWithRotationSoundAndLength() async throws {
        try await Fixtures.video(at: file("clip.mov"))
        let result = try output(await convert(file("clip.mov"), to: "mp4"))
        let size = try await Fixtures.displaySize(result)
        XCTAssertEqual(size, CGSize(width: 240, height: 320))
        let length = try await Fixtures.duration(result)
        XCTAssertEqual(length, 2, accuracy: 0.15)
        let sound = try await AVURLAsset(url: result).loadTracks(withMediaType: .audio).count
        XCTAssertEqual(sound, 1)
    }

    func testMuteKeepsRotation() async throws {
        try await Fixtures.video(at: file("clip.mov"))
        let result = try output(await tool("mute", file("clip.mov")))
        let size = try await Fixtures.displaySize(result)
        XCTAssertEqual(size, CGSize(width: 240, height: 320))
        let sound = try await AVURLAsset(url: result).loadTracks(withMediaType: .audio).count
        XCTAssertEqual(sound, 0)
    }

    func testCompressKeepsVideoDimensions() async throws {
        try await Fixtures.video(at: file("clip.mp4"))
        let result = try output(await tool("compress", file("clip.mp4")))
        let size = try await Fixtures.displaySize(result)
        XCTAssertEqual(size, CGSize(width: 240, height: 320))
        XCTAssertLessThanOrEqual(try Data(contentsOf: result).count, try Data(contentsOf: file("clip.mp4")).count)
    }

    func testStripMetadataRemovesVideoLocation() async throws {
        for name in ["first.mov", "second.mp4"] {
            try await Fixtures.video(at: file(name))
            let marker = Data("+37.5665".utf8)
            // AVFoundation stores the location only in MOV; the title is in both.
            XCTAssertNotNil(try Data(contentsOf: file(name)).range(of: name.hasSuffix("mov") ? marker : Data("Secret title".utf8)), name)
            for result in [try output(await tool("strip-metadata", file(name))),
                           try output(await convert(file(name), to: name.hasSuffix("mov") ? "mp4" : "mov", .init(stripMetadata: true)))] {
                XCTAssertNil(try Data(contentsOf: result).range(of: marker), result.lastPathComponent)
                XCTAssertNil(try Data(contentsOf: result).range(of: Data("Secret title".utf8)))
                let size = try await Fixtures.displaySize(result)
                XCTAssertEqual(size, CGSize(width: 240, height: 320))
            }
        }
    }

    func testInspectorShowsTheLocationOfAVideo() async throws {
        try await Fixtures.video(at: file("clip.mov"))
        let record = MetadataReader.readMetadata(for: file("clip.mov"))
        XCTAssertEqual(record.title, "Secret title")
        XCTAssertTrue(record.items.contains { $0.category == "Location" && $0.value == Fixtures.location }, "\(record.items)")
    }

    func testGIFPlaysAsLongAsTheVideo() async throws {
        try await Fixtures.video(at: file("clip.mov"), seconds: 6)
        let result = try output(await convert(file("clip.mov"), to: "gif"))
        var total = 0.0
        for index in 0..<Fixtures.frameCount(result) {
            let gif = try Fixtures.properties(result, index)[kCGImagePropertyGIFDictionary] as? [CFString: Any]
            total += gif?[kCGImagePropertyGIFUnclampedDelayTime] as? Double ?? 0
        }
        XCTAssertEqual(total, 6, accuracy: 0.4)
    }

    func testMediaHonoursTheOutputFolder() async throws {
        try await Fixtures.video(at: file("clip.mov"))
        let result = try output(await tool("mute", file("clip.mov"), options: .init(outputDirectory: file("out"))))
        XCTAssertEqual(result.deletingLastPathComponent().lastPathComponent, "out")
    }

    func testAudioFilesAreWhatTheirNameSays() async throws {
        try Fixtures.wav(at: file("tone.wav"))
        let magic: [(String, [String])] = [
            ("flac", ["fLaC"]), ("aiff", ["FORM"]), ("ogg", ["OggS"]), ("opus", ["OggS"]), ("mp3", ["ID3", "\u{FF}"]), ("wma", ["0&"])
        ]
        for (format, starts) in magic {
            let report = await convert(file("tone.wav"), to: format)
            let head = try Fixtures.start(try output(report), 4)
            XCTAssertTrue(starts.contains { head.starts(with: $0 == "\u{FF}" ? Data([0xFF]) : Data($0.utf8)) }, "\(format) starts with \(Array(head))")
        }
        let made7 = try output(await convert(file("tone.wav"), to: "aac"))
        XCTAssertEqual(try Fixtures.start(made7, 1), Data([0xFF]))
        try await Fixtures.video(at: file("clip.mov"))
        let made8 = try output(await convert(file("tone.flac"), to: "wav"))
        XCTAssertEqual(try Fixtures.start(made8, 4), Data("RIFF".utf8))
    }

    func testSurroundSoundKeepsItsChannels() async throws {
        try Fixtures.wav(at: file("six.wav"), channels: 6)
        for format in ["flac", "m4a", "aiff"] {
            let result = try AVAudioFile(forReading: try output(await convert(file("six.wav"), to: format)))
            XCTAssertEqual(result.fileFormat.channelCount, 6, format)
        }
    }

    func testDeepAudioIsNotReducedSilently() async throws {
        try Fixtures.wav(at: file("deep.wav"), bits: 24)
        let aiff = try AVAudioFile(forReading: try output(await convert(file("deep.wav"), to: "aiff")))
        XCTAssertEqual(aiff.fileFormat.settings[AVLinearPCMBitDepthKey] as? Int, 24)
    }

    func testVideoWithoutSoundCannotBecomeAudio() async throws {
        try await Fixtures.video(at: file("silent.mov"), audio: false)
        try assertFails(await convert(file("silent.mov"), to: "mp3"))
    }

    // MARK: Text, tables and drawings

    func testUnreadableDocumentsFailInsteadOfBecomingEmpty() async throws {
        let archive = Data([0x50, 0x4B, 3, 4] + [UInt8](repeating: 0, count: 60) + [0xFF, 0xFE, 0x81])
        for (name, target) in [("a.docx", "pdf"), ("a.pages", "pdf"), ("a.pptx", "pdf"), ("a.hwp", "txt"), ("a.epub", "txt"), ("a.xlsx", "pdf"), ("a.txt", "pdf")] {
            try archive.write(to: file(name))
            try assertFails(await convert(file(name), to: target))
            try FileManager.default.removeItem(at: file(name))
        }
        try assertFails(await convert(try text("bad.json", "{oops"), to: "yaml"))
    }

    func testOtherTextEncodingsAreRead() async throws {
        let korean = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.dosKorean.rawValue)))
        let cue = "1\r\n00:00:01,000 --> 00:00:02,000\r\n안녕하세요 여러분, 오늘은 날씨가 좋습니다\r\n"
        try XCTUnwrap(cue.data(using: korean)).write(to: file("a.srt"))
        try XCTUnwrap(cue.data(using: .utf16)).write(to: file("b.srt"))
        for name in ["a.srt", "b.srt"] {
            let vtt = try String(contentsOf: try output(await convert(file(name), to: "vtt")), encoding: .utf8)
            XCTAssertTrue(vtt.contains("안녕하세요 여러분"), "\(name): \(vtt)")
        }
    }

    func testWindowsCSVKeepsItsRowsAndColumns() async throws {
        let source = try text("t.csv", "\u{FEFF}id,name,name,\r\n1,Kim,Lee,x\r\n2,\"a\r\nb\",\"q\"\"q\",y,extra\r\n")
        let tsv = try String(contentsOf: try output(await convert(source, to: "tsv")), encoding: .utf8)
        XCTAssertEqual(tsv, "id\tname\tname\t\n1\tKim\tLee\tx\n2\t\"a\r\nb\"\t\"q\"\"q\"\ty\textra\n")
        let data = try Data(contentsOf: try output(await convert(source, to: "json")))
        let rows = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: String]])
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows.last, ["id": "2", "name": "a\r\nb", "name_2": "q\"q", "column_4": "y", "column_5": "extra"])
    }

    func testJSONSurvivesARoundTripThroughYAML() async throws {
        let json = ##"{"a":[1,2.5,true,null,"true","007","- x","a: b","#c","","line\nbreak","한글","1e3",[1,[2]],{}],"b":{"c":[{"d":[1,{"e":"f"}],"g":[]}],"key: odd":"~"},"n":9007199254740993,"path":"C:\\x \"q\""}"##
        let yaml = try output(await convert(try text("in.json", json), to: "yaml"))
        try FileManager.default.moveItem(at: yaml, to: file("back.yaml"))
        let back = try output(await convert(file("back.yaml"), to: "json"))
        let before = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? NSDictionary
        let after = try JSONSerialization.jsonObject(with: Data(contentsOf: back)) as? NSDictionary
        XCTAssertEqual(before, after)
    }

    func testDecimalsKeepTheirShortForm() async throws {
        let result = try output(await convert(try text("in.jsonl", "{\"a\":0.1,\"b\":\"x/y\"}\n"), to: "json"))
        let json = try String(contentsOf: result, encoding: .utf8)
        XCTAssertTrue(json.contains("0.1\n") || json.contains("0.1,"), json)
        XCTAssertTrue(json.contains("x/y"), json)
    }

    func testJSONLKeepsLinesThatAreNotObjects() async throws {
        let result = try output(await convert(try text("in.jsonl", "{\"a\":1}\n[1,2]\n\"x\"\n"), to: "json"))
        XCTAssertEqual((try JSONSerialization.jsonObject(with: Data(contentsOf: result)) as? [Any])?.count, 3)
    }

    func testEmptyDrawingIsNotReplacedByAPlaceholder() async throws {
        for target in ["svg", "pdf"] {
            try assertFails(await convert(try text("part.dxf", "0\nSECTION\n2\nENTITIES\n0\nENDSEC\n0\nEOF\n"), to: target))
        }
    }

    func testOfferedVectorTargetsWork() async throws {
        let svg = try text("logo.svg", "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"100\" height=\"50\"><rect width=\"50\" height=\"50\" fill=\"#f00\"/></svg>")
        let made9 = try output(await convert(svg, to: "pdf"))
        XCTAssertEqual(PDFDocument(url: made9)?.page(at: 0)?.bounds(for: .mediaBox).size, CGSize(width: 100, height: 50))
        let image = try Fixtures.image(try output(await convert(svg, to: "png")))
        XCTAssertTrue(Fixtures.isRed(Fixtures.pixel(image, 0.25, 0.5)))
        XCTAssertEqual(Fixtures.pixel(image, 0.75, 0.5)[3], 0)
    }

    func testEPUBCanBeWrittenAndReadBack() async throws {
        let book = try output(await convert(try text("book.txt", "First line\nSecond & last"), to: "epub"))
        XCTAssertEqual(try Data(contentsOf: book)[30..<58], Data("mimetypeapplication/epub+zip".utf8), "the type marker must be first and uncompressed")
        try FileManager.default.moveItem(at: book, to: file("read.epub"))
        let back = try String(contentsOf: try output(await convert(file("read.epub"), to: "txt")), encoding: .utf8)
        XCTAssertTrue(back.contains("First line") && back.contains("Second & last"), back)
    }

    /// Every target offered for a format has to give a file.
    func testEveryOfferedDocumentTargetProducesContent() async throws {
        let samples = [("a.txt", "Hello words"), ("a.md", "# Hello words"), ("a.html", "<p>Hello words</p>"), ("a.srt", "1\n00:00:01,000 --> 00:00:02,000\nHello words\n"),
                       ("a.csv", "Hello,words\n1,2\n"), ("a.json", "[{\"Hello\":\"words\"}]"), ("a.yaml", "Hello: words\n"), ("a.xml", "<Hello>words</Hello>")]
        for (name, content) in samples {
            let source = try text(name, content)
            for target in ConversionMatrix.validTargets(for: source.pathExtension) {
                let report = await convert(source, to: target.lowercased(), .init(outputDirectory: file("out")))
                XCTAssertEqual(report.succeededCount, 1, "\(name) to \(target): \(report.results[0].error ?? "")")
                XCTAssertGreaterThan(report.results[0].outputBytes, 0, "\(name) to \(target)")
            }
        }
    }

    // MARK: Archives and names

    func testArchiveIsRepackedNotWrapped() async throws {
        let inner = file("folder.v1")
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        try "data".write(to: inner.appendingPathComponent("한글 file.txt"), atomically: true, encoding: .utf8)
        let zip = try output(await convert(inner, to: "zip"))
        XCTAssertEqual(zip.lastPathComponent, "folder.v1.zip")
        let tar = try output(await convert(zip, to: "gzip"))
        let list = try Fixtures.run("/usr/bin/tar", ["-tf", tar.path])
        XCTAssertFalse(list.contains(".zip"), list)
        let extracted = try output(await tool("extract", tar))
        XCTAssertEqual(try String(contentsOf: extracted.appendingPathComponent("folder.v1/한글 file.txt"), encoding: .utf8), "data")
    }

    func testOtherArchiveKindsAreExtracted() async throws {
        _ = try text("inside.txt", "hello")
        for (format, ext) in [("7zip", "7z"), ("iso9660", "iso"), ("ustar", "tar")] {
            try Fixtures.run("/usr/bin/tar", ["-c", "--format", format, "-f", "a.\(ext)", "inside.txt"], in: folder)
            let extracted = try output(await tool("extract", file("a.\(ext)")))
            let names = try FileManager.default.contentsOfDirectory(atPath: extracted.path).map { $0.lowercased() }
            XCTAssertEqual(names, ["inside.txt"], ext)
        }
    }

    func testExtractingAgainMergesOnlyWithOverwrite() async throws {
        _ = try text("a.txt", "new")
        try Fixtures.run("/usr/bin/tar", ["-cf", "set.tar", "a.txt"], in: folder)
        let first = try output(await tool("extract", file("set.tar")))
        try "mine".write(to: first.appendingPathComponent("own.txt"), atomically: true, encoding: .utf8)
        try "old".write(to: first.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        let second = try output(await tool("extract", file("set.tar")))
        XCTAssertEqual(second.lastPathComponent, "set_1")
        let merged = try output(await tool("extract", file("set.tar"), options: .init(overwrite: true)))
        XCTAssertEqual(merged.lastPathComponent, "set")
        XCTAssertEqual(try String(contentsOf: merged.appendingPathComponent("own.txt"), encoding: .utf8), "mine")
        XCTAssertEqual(try String(contentsOf: merged.appendingPathComponent("a.txt"), encoding: .utf8), "new")
    }

    func testAwkwardFileNames() async throws {
        for name in ["-rf.txt", "@list.txt", "a b 'c' \"d\".txt", "two\nlines.txt", "$(touch x);.txt"] {
            let source = try text(name, "payload")
            for target in ["tar", "gzip", "zip"] {
                let out = file("out-\(target)")
                let report = await ConversionEngine.runHeadlessTool(toolName: "compress", urls: [source], options: .init(outputDirectory: file("zip")))
                XCTAssertEqual(report.succeededCount, 1, name)
                let made = try await ArchiveProcessor.convert(urls: [source], toExtension: target, outputDirectory: out, overwrite: false)
                if name.contains("\n") { continue }
                let folder = try await ArchiveProcessor.extract(urls: made, outputDirectory: out, overwrite: false)[0]
                XCTAssertEqual(try? String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8), "payload", "\(name) in \(target)")
            }
            XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), "payload")
        }
    }

    func testFailedExtractionLeavesNothing() async throws {
        let source = try text("keep.txt", String(repeating: "random \(UUID())", count: 5000))
        try Fixtures.run("/usr/bin/tar", ["-czf", "bad.tgz", "keep.txt"], in: folder)
        let bytes = try Data(contentsOf: file("bad.tgz"))
        try bytes.prefix(bytes.count / 2).write(to: file("bad.tgz"))
        try assertFails(await tool("extract", file("bad.tgz")))
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
    }

    func testLinkTargetCannotHideBehindAnArrowInItsName() throws {
        try FileManager.default.createSymbolicLink(atPath: file("x -> y").path, withDestinationPath: "/etc")
        try Fixtures.run("/usr/bin/tar", ["-cf", "links.tar", "x -> y"], in: folder)
        XCTAssertThrowsError(try PathGuard.validateArchive(at: file("links.tar")))
    }

    func testSingleCompressedFileIsExtracted() async throws {
        _ = try text("notes.txt", "hello")
        try Fixtures.run("/usr/bin/gzip", ["notes.txt"], in: folder)
        let extracted = try output(await tool("extract", file("notes.txt.gz")))
        XCTAssertEqual(try String(contentsOf: extracted.appendingPathComponent("notes.txt"), encoding: .utf8), "hello")
    }

    // MARK: Metadata editor and redaction

    func testSavingMetadataKeepsThePictureAndCanClearAField() throws {
        try Fixtures.photo(at: file("photo.jpg"))
        var record = FileMetadataRecord(url: file("photo.jpg"), title: "New title", author: "Me", copyright: "", description: "")
        try MetadataReader.saveMetadata(record: record, outputURL: file("one.jpg"))
        XCTAssertEqual(Fixtures.pixel(try Fixtures.image(file("one.jpg")), 0.25, 0.25), Fixtures.pixel(try Fixtures.image(file("photo.jpg")), 0.25, 0.25))
        XCTAssertNotNil(try Fixtures.properties(file("one.jpg"))[kCGImagePropertyGPSDictionary])
        XCTAssertEqual(MetadataReader.readMetadata(for: file("one.jpg")).title, "New title")
        record = FileMetadataRecord(url: file("one.jpg"), title: "", author: "Me", copyright: "", description: "")
        try MetadataReader.saveMetadata(record: record, outputURL: file("two.jpg"))
        XCTAssertEqual(MetadataReader.readMetadata(for: file("two.jpg")).title, "", "a cleared title stayed in the file")
        XCTAssertNil(try Data(contentsOf: file("two.jpg")).range(of: Data("New title".utf8)))
    }

    func testSavingMetadataOfOtherFilesDoesNotPretend() throws {
        let source = try text("a.docx", "x")
        XCTAssertThrowsError(try MetadataReader.saveMetadata(record: FileMetadataRecord(url: source, title: "T"), outputURL: file("b.docx")))
    }

    @MainActor
    func testRedactionCoversWhatWasMarked() async throws {
        try Fixtures.photo(at: file("photo.jpg"))
        let editor = ImageEditorViewModel(url: file("photo.jpg"), initialMode: .annotate)
        // As shown, the photo is 40 x 80 with red at the top right. Mark exactly that.
        editor.redactions = [RedactionBox(rect: CGRect(x: 0.5, y: 0, width: 0.5, height: 0.5), isRedaction: true)]
        let saved = await editor.executeSave()
        let image = try Fixtures.image(try XCTUnwrap(saved))
        XCTAssertEqual([image.width, image.height], [40, 80])
        XCTAssertLessThan(Fixtures.pixel(image, 0.75, 0.2)[0], 30, "the marked area is still readable")
        XCTAssertTrue(Fixtures.isGreen(Fixtures.pixel(image, 0.75, 0.8)), "something else was covered")
    }

    @MainActor
    func testRedactionCoversWhatWasMarkedInACroppedPicture() async throws {
        try Fixtures.photo(at: file("photo.jpg"))
        let editor = ImageEditorViewModel(url: file("photo.jpg"), initialMode: .annotate)
        // Keeps the upper half, 40 x 40, where the whole right side is red and marked.
        editor.cropHeightPx = 40
        editor.cropOffsetYPx = 0
        editor.redactions = [RedactionBox(rect: CGRect(x: 0.5, y: 0, width: 0.5, height: 0.5), isRedaction: true)]
        let saved = await editor.executeSave()
        let image = try Fixtures.image(try XCTUnwrap(saved))
        XCTAssertEqual([image.width, image.height], [40, 40])
        for y in [0.1, 0.5, 0.9] {
            XCTAssertLessThan(Fixtures.pixel(image, 0.75, y)[0], 30, "the marked area is still readable")
        }
    }
}
