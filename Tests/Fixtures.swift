import XCTest
import AVFoundation
import CoreGraphics
import ImageIO
import PDFKit
import UniformTypeIdentifiers
@testable import TangerineKit

/// Small files made on the spot, so nothing personal or licensed is in the repository.
enum Fixtures {
    static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
    static let location = "+37.5665+126.9780/"

    static func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("tangerine-tests-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Red in the top left quarter, green elsewhere (or nothing where `transparent`).
    static func picture(width: Int = 80, height: Int = 40, space: CGColorSpace = sRGB, transparent: Bool = false) -> CGImage {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        if !transparent {
            context.setFillColor(CGColor(colorSpace: space, components: [0, 1, 0, 1])!)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
        context.setFillColor(CGColor(colorSpace: space, components: [1, 0, 0, 1])!)
        context.fill(CGRect(x: 0, y: height / 2, width: width / 2, height: height / 2))
        return context.makeImage()!
    }

    static func write(_ images: [CGImage], to url: URL, type: UTType, properties: [CFString: Any] = [:]) throws {
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, images.count, nil))
        images.forEach { CGImageDestinationAddImage(destination, $0, properties as CFDictionary) }
        XCTAssertTrue(CGImageDestinationFinalize(destination))
    }

    /// A phone photo: stored sideways, wide colour, with date, camera and location.
    static func photo(at url: URL, type: UTType = .jpeg) throws {
        try write([picture(space: CGColorSpace(name: CGColorSpace.displayP3)!)], to: url, type: type, properties: [
            kCGImagePropertyOrientation: 6,
            kCGImagePropertyDPIWidth: 144, kCGImagePropertyDPIHeight: 144,
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: "2024:05:06 07:08:09"],
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "TestCam", kCGImagePropertyTIFFModel: "Model T"],
            kCGImagePropertyGPSDictionary: [
                kCGImagePropertyGPSLatitude: 37.5665, kCGImagePropertyGPSLatitudeRef: "N",
                kCGImagePropertyGPSLongitude: 126.978, kCGImagePropertyGPSLongitudeRef: "E"
            ]
        ])
    }

    static func properties(_ url: URL, _ index: Int = 0) throws -> [CFString: Any] {
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        return try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any])
    }

    static func frameCount(_ url: URL) -> Int {
        CGImageSourceCreateWithURL(url as CFURL, nil).map(CGImageSourceGetCount) ?? 0
    }

    /// Red, green, blue, alpha of the pixel at a position given as fractions from the top left.
    static func pixel(_ image: CGImage, _ x: Double, _ y: Double) -> [Int] {
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let context = CGContext(data: &bytes, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                space: sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let offset = (Int(y * Double(image.height)) * image.width + Int(x * Double(image.width))) * 4
        return bytes[offset..<offset + 4].map(Int.init)
    }

    static func image(_ url: URL, _ index: Int = 0) throws -> CGImage {
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        return try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, index, nil))
    }

    static func isRed(_ p: [Int]) -> Bool { p[0] > 200 && p[1] < 80 && p[2] < 80 && p[3] == 255 }
    static func isGreen(_ p: [Int]) -> Bool { p[0] < 120 && p[1] > 200 && p[2] < 80 && p[3] == 255 }
    static func isWhite(_ p: [Int]) -> Bool { p.allSatisfy { $0 > 245 } }

    @discardableResult
    static func run(_ tool: String, _ arguments: [String], in folder: URL? = nil) throws -> String {
        let process = Process()
        let out = Pipe()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.currentDirectoryURL = folder
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    /// A PDF with real text. `rotation` and `crop` apply to every page.
    static func pdf(at url: URL, pages: [String], size: CGSize = CGSize(width: 300, height: 200), rotation: Int = 0,
                    crop: CGRect? = nil, info: [CFString: Any] = [:]) throws {
        var box = CGRect(origin: .zero, size: size)
        let context = try XCTUnwrap(CGContext(url as CFURL, mediaBox: &box, info as CFDictionary))
        for text in pages {
            context.beginPDFPage(nil)
            context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
            context.fill(CGRect(x: 0, y: size.height / 2, width: size.width / 2, height: size.height / 2))
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 14)]))
            context.textPosition = CGPoint(x: 20, y: 30)
            CTLineDraw(line, context)
            context.endPDFPage()
        }
        context.closePDF()
        guard rotation != 0 || crop != nil else { return }
        let document = try XCTUnwrap(PDFDocument(data: try Data(contentsOf: url)))
        for index in 0..<document.pageCount {
            document.page(at: index)?.rotation = rotation
            if let crop { document.page(at: index)?.setBounds(crop, for: .cropBox) }
        }
        XCTAssertTrue(document.write(to: url))
    }

    /// 16 or 24 bit PCM with a different tone in every channel.
    static func wav(at url: URL, channels: Int = 2, seconds: Double = 1, bits: Int = 16) throws {
        let rate = 44_100, frames = Int(Double(rate) * seconds), width = bits / 8
        var body = Data(capacity: frames * channels * width)
        for frame in 0..<frames {
            for channel in 0..<channels {
                let value = sin(Double(frame) * Double(220 * (channel + 1)) * 2 * .pi / Double(rate)) * 0.3
                withUnsafeBytes(of: Int32(value * Double(1 << (bits - 1))).littleEndian) { body.append(contentsOf: $0.prefix(width)) }
            }
        }
        var data = Data("RIFF".utf8)
        func int(_ value: Int, _ size: Int) { withUnsafeBytes(of: UInt32(value).littleEndian) { data.append(contentsOf: $0.prefix(size)) } }
        int(36 + body.count, 4); data.append(Data("WAVEfmt ".utf8)); int(16, 4); int(1, 2); int(channels, 2); int(rate, 4)
        int(rate * channels * width, 4); int(channels * width, 2); int(bits, 2)
        data.append(Data("data".utf8)); int(body.count, 4); data.append(body)
        try data.write(to: url)
    }

    /// A clip held sideways, with stereo sound, a title and a location.
    static func video(at url: URL, seconds: Double = 2, audio: Bool = true, rotated: Bool = true) async throws {
        let folder = url.deletingLastPathComponent().appendingPathComponent("make-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let silent = folder.appendingPathComponent("silent.mov")
        let writer = try AVAssetWriter(outputURL: silent, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 320, AVVideoHeightKey: 240
        ])
        if rotated { input.transform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 240, ty: 0) }
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 320, kCVPixelBufferHeightKey as String: 240
        ])
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        let count = Int(seconds * 30)
        for frame in 0..<count {
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 2_000_000) }
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, 320, 240, kCVPixelFormatType_32BGRA, nil, &buffer)
            let pixels = try XCTUnwrap(buffer)
            CVPixelBufferLockBaseAddress(pixels, [])
            memset(CVPixelBufferGetBaseAddress(pixels), Int32(40 + frame * 180 / count), CVPixelBufferGetDataSize(pixels))
            CVPixelBufferUnlockBaseAddress(pixels, [])
            XCTAssertTrue(adaptor.append(pixels, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 30)))
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: CMTimeValue(count), timescale: 30))
        await writer.finishWriting()

        let result = AVMutableComposition()
        func add(_ source: URL, _ type: AVMediaType) async throws {
            let asset = AVURLAsset(url: source)
            let track = try await asset.loadTracks(withMediaType: type)[0]
            let copy = try XCTUnwrap(result.addMutableTrack(withMediaType: type, preferredTrackID: kCMPersistentTrackID_Invalid))
            try copy.insertTimeRange(CMTimeRange(start: .zero, duration: try await asset.load(.duration)), of: track, at: .zero)
            if type == .video { copy.preferredTransform = try await track.load(.preferredTransform) }
        }
        try await add(silent, .video)
        if audio {
            let wavURL = folder.appendingPathComponent("a.wav"), aac = folder.appendingPathComponent("a.m4a")
            try wav(at: wavURL, seconds: seconds)
            try run("/usr/bin/afconvert", ["-f", "m4af", "-d", "aac", wavURL.path, aac.path])
            try await add(aac, .audio)
        }
        let session = try XCTUnwrap(AVAssetExportSession(asset: result, presetName: AVAssetExportPresetPassthrough))
        session.outputURL = url
        session.outputFileType = url.pathExtension == "mov" ? .mov : .mp4
        func item(_ identifier: AVMetadataIdentifier, _ value: String) -> AVMetadataItem {
            let item = AVMutableMetadataItem()
            item.identifier = identifier
            item.value = value as NSString
            return item
        }
        session.metadata = [item(.quickTimeMetadataLocationISO6709, location), item(.commonIdentifierTitle, "Secret title")]
        await session.export()
        XCTAssertEqual(session.status, .completed, "\(String(describing: session.error))")
    }

    static func displaySize(_ url: URL) async throws -> CGSize {
        let track = try await AVURLAsset(url: url).loadTracks(withMediaType: .video)[0]
        let (size, transform) = try await track.load(.naturalSize, .preferredTransform)
        let shown = size.applying(transform)
        return CGSize(width: abs(shown.width), height: abs(shown.height))
    }

    static func duration(_ url: URL) async throws -> Double { try await AVURLAsset(url: url).load(.duration).seconds }
    static func start(_ url: URL, _ count: Int) throws -> Data { try Data(contentsOf: url).prefix(count) }
}
