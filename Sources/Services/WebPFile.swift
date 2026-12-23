import Foundation
import CoreGraphics
import Accelerate

/// Hands pictures to `cwebp` as plain pixels, which every build of it can read (PNG support is
/// optional and missing in the bundled copy), and adds colour profile, EXIF and XMP afterwards.
enum WebPFile {
    /// 8-bit pixels with straight alpha as a PAM file, and the profile they are in (nil for sRGB).
    static func pixels(of image: CGImage) throws -> (pam: Data, profile: Data?) {
        let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
        var space = image.colorSpace ?? sRGB
        if space.model != .rgb || space.copyICCData() == nil || CGColorSpaceUsesExtendedRange(space) { space = sRGB }
        guard let format = vImage_CGImageFormat(bitsPerComponent: 8, bitsPerPixel: 32, colorSpace: space,
                                                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue)) else {
            throw SafeOutput.failure("The picture could not be prepared for WebP")
        }
        let buffer = try vImage_Buffer(cgImage: image, format: format)
        defer { buffer.free() }
        var pam = Data("P7\nWIDTH \(image.width)\nHEIGHT \(image.height)\nDEPTH 4\nMAXVAL 255\nTUPLTYPE RGB_ALPHA\nENDHDR\n".utf8)
        pam.reserveCapacity(pam.count + image.width * image.height * 4)
        for row in 0..<image.height {
            pam.append(Data(bytes: buffer.data + row * buffer.rowBytes, count: image.width * 4))
        }
        return (pam, space.name == CGColorSpace.sRGB ? nil : space.copyICCData() as Data?)
    }

    /// The EXIF block and XMP packet of a PNG file.
    static func metadata(inPNG png: Data) -> (exif: Data?, xmp: Data?) {
        let bytes = Data(png)
        var exif: Data?, xmp: Data?
        var position = 8
        while position + 12 <= bytes.count {
            let length = bytes[position..<position + 4].reduce(0) { $0 << 8 | Int($1) }
            guard position + 12 + length <= bytes.count else { break }
            let body = bytes.subdata(in: position + 8..<position + 8 + length)
            switch String(decoding: bytes[position + 4..<position + 8], as: UTF8.self) {
            case "eXIf": exif = body
            case "iTXt":
                // Keyword, compression flag and method, language, translated keyword, text.
                let head = Data("XML:com.adobe.xmp\0\0\0".utf8)
                if body.starts(with: head) {
                    let parts = body.dropFirst(head.count).split(separator: 0, maxSplits: 2, omittingEmptySubsequences: false)
                    if parts.count == 3 { xmp = Data(parts[2]) }
                }
            default: break
            }
            position += 12 + length
        }
        return (exif, xmp)
    }

    /// Rebuilds the file in the extended layout with the given blocks.
    static func adding(profile: Data?, exif: Data?, xmp: Data?, to webp: Data, width: Int, height: Int) throws -> Data {
        let bytes = Data(webp)
        guard bytes.count > 20, bytes.starts(with: Data("RIFF".utf8)), bytes[8..<12] == Data("WEBP".utf8) else {
            throw SafeOutput.failure("cwebp did not write a WebP file")
        }
        guard profile != nil || exif != nil || xmp != nil else { return bytes }
        var flags: UInt8 = (profile != nil ? 0x20 : 0) | (exif != nil ? 0x08 : 0) | (xmp != nil ? 0x04 : 0)
        var picture = Data()
        var position = 12
        while position + 8 <= bytes.count {
            let name = String(decoding: bytes[position..<position + 4], as: UTF8.self)
            let length = bytes[position + 4..<position + 8].reversed().reduce(0) { $0 << 8 | Int($1) }
            let end = position + 8 + length
            guard end <= bytes.count else { throw SafeOutput.failure("cwebp wrote an incomplete file") }
            switch name {
            case "VP8X": flags |= bytes[position + 8] & 0x10
            case "VP8L", "VP8 ", "ALPH":
                // A lossless picture states in its own header whether it has transparency.
                if name == "VP8L", length > 4, bytes[position + 12] & 0x10 != 0 { flags |= 0x10 }
                picture.append(chunk(name, bytes.subdata(in: position + 8..<end)))
            default: break
            }
            position = end + length % 2
        }
        func small(_ value: Int, _ count: Int) -> Data { Data((0..<count).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }) }
        var body = Data("WEBP".utf8)
        body.append(chunk("VP8X", Data([flags, 0, 0, 0]) + small(width - 1, 3) + small(height - 1, 3)))
        if let profile { body.append(chunk("ICCP", profile)) }
        body.append(picture)
        if let exif { body.append(chunk("EXIF", exif)) }
        if let xmp { body.append(chunk("XMP ", xmp)) }
        return Data("RIFF".utf8) + small(body.count, 4) + body
    }

    private static func chunk(_ name: String, _ body: Data) -> Data {
        var result = Data(name.utf8)
        result.append(Data((0..<4).map { UInt8(truncatingIfNeeded: body.count >> (8 * $0)) }))
        result.append(body)
        if body.count % 2 == 1 { result.append(0) }
        return result
    }
}
