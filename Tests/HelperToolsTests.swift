import XCTest
import AVFoundation
import ImageIO
import UniformTypeIdentifiers
@testable import TangerineKit

/// The bundled ffmpeg and cwebp, and what happens when a helper cannot start.
@MainActor
final class HelperToolsTests: XCTestCase {
    private var folder: URL!
    private let resources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Resources/Tools")

    override func setUp() async throws { folder = try Fixtures.folder() }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }

    private func file(_ name: String) -> URL { folder.appendingPathComponent(name) }

    private func convert(_ url: URL, to format: String, _ options: HeadlessConversionOptions = .init()) async throws -> URL {
        let report = await ConversionEngine.runHeadlessConvert(urls: [url], toExtension: format, options: options)
        XCTAssertNil(report.results.first?.error, format)
        return URL(fileURLWithPath: try XCTUnwrap(report.results.first?.outputs.first, format))
    }

    func testCommittedHelpersStartAndNeedNothingInstalled() throws {
        #if arch(arm64)
        for name in ["ffmpeg", "cwebp"] {
            let path = resources.appendingPathComponent(name).path
            let found = HelperTools.find(name, in: [path])
            XCTAssertEqual(found.problems, [])
            XCTAssertEqual(found.tools.map(\.path), [path])
            for line in try Fixtures.run("/usr/bin/otool", ["-L", path]).split(separator: "\n").dropFirst() {
                let library = line.trimmingCharacters(in: .whitespaces)
                XCTAssertTrue(library.hasPrefix("/usr/lib/") || library.hasPrefix("/System/"), library)
            }
        }
        #else
        throw XCTSkip("The bundled helpers are for Apple silicon")
        #endif
    }

    func testHelperThatCannotStartIsReported() throws {
        let broken = file("ffmpeg")
        try Data("#!/bin/sh\nkill -TRAP $$\n".utf8).write(to: broken)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: broken.path)
        let notRunnable = file("other")
        try Data("text".utf8).write(to: notRunnable)
        let found = HelperTools.find("ffmpeg", in: [broken.path, notRunnable.path, file("missing").path])
        XCTAssertTrue(found.tools.isEmpty)
        XCTAssertEqual(found.problems.count, 2)
        XCTAssertEqual(found.problems.first, "\(broken.path) does not start (signal 5)")
        let text = HelperTools.explain("ffmpeg", ["libmp3lame"], found.problems, install: "ffmpeg")
        XCTAssertTrue(text.contains("libmp3lame") && text.contains("signal 5") && text.contains("brew install ffmpeg"), text)
    }

    /// Helpers are signed for what the app really is, checked on copies in a temporary folder.
    func testHelperThatNeverAnswersIsReportedInsteadOfWaitedFor() throws {
        let stuck = file("ffmpeg")
        try "#!/bin/sh\nexec /bin/sleep 60\n".write(to: stuck, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stuck.path)
        let start = Date()
        let lookup = HelperTools.find("ffmpeg", in: [stuck.path], timeLimit: 1)
        XCTAssertLessThan(Date().timeIntervalSince(start), 20)
        XCTAssertTrue(lookup.tools.isEmpty)
        XCTAssertTrue(lookup.problems.first?.contains("no answer within 1 seconds") == true, "\(lookup.problems)")
    }

    func testSigningFollowsTheSandboxOfTheApp() throws {
        #if arch(arm64)
        let script = resources.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Scripts/sign_app.sh").path
        let sandbox = file("app.entitlements")
        try PropertyListSerialization.data(fromPropertyList: ["com.apple.security.app-sandbox": true], format: .xml, options: 0).write(to: sandbox)
        for sandboxed in [false, true] {
            let app = file(sandboxed ? "Boxed.app" : "Plain.app")
            let tools = app.appendingPathComponent("Contents/Resources/Tools")
            try FileManager.default.createDirectory(at: tools, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
            for name in ["ffmpeg", "cwebp"] {
                try FileManager.default.copyItem(at: resources.appendingPathComponent(name), to: tools.appendingPathComponent(name))
            }
            try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: app.appendingPathComponent("Contents/MacOS/Sample").path)
            // The real app carries a second program, which must not get the requirement of the app.
            if sandboxed { try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: app.appendingPathComponent("Contents/MacOS/tangerine-cli").path) }
            try PropertyListSerialization.data(fromPropertyList: ["CFBundleExecutable": "Sample", "CFBundleIdentifier": "com.tangerine.app"],
                                               format: .xml, options: 0).write(to: app.appendingPathComponent("Contents/Info.plist"))
            let result = try ToolRunner.run("/bin/bash", [script, app.path] + (sandboxed ? [sandbox.path] : []))
            XCTAssertEqual(result.status, 0, result.errorText)
            for name in ["ffmpeg", "cwebp"] {
                let helper = tools.appendingPathComponent(name).path
                let entitlements = try Fixtures.run("/usr/bin/codesign", ["-d", "--entitlements", "-", "--xml", helper])
                XCTAssertEqual(entitlements.contains("com.apple.security.inherit"), sandboxed, name)
                XCTAssertEqual(HelperTools.find(name, in: [helper]).problems.isEmpty, !sandboxed, name)
            }
        }
        #else
        throw XCTSkip("The bundled helpers are for Apple silicon")
        #endif
    }

    func testWebPKeepsColourMetadataAndTransparency() async throws {
        try Fixtures.photo(at: file("photo.jpg"))
        let photo = try await convert(file("photo.jpg"), to: "webp")
        let details = try Fixtures.properties(photo)
        XCTAssertEqual(CGImageSourceGetType(try XCTUnwrap(CGImageSourceCreateWithURL(photo as CFURL, nil))) as String?, UTType.webP.identifier)
        XCTAssertEqual(details[kCGImagePropertyPixelWidth] as? Int, 40)
        XCTAssertEqual(details[kCGImagePropertyPixelHeight] as? Int, 80)
        XCTAssertEqual(details[kCGImagePropertyProfileName] as? String, "Display P3")
        XCTAssertEqual((details[kCGImagePropertyExifDictionary] as? [CFString: Any])?[kCGImagePropertyExifDateTimeOriginal] as? String, "2024:05:06 07:08:09")
        let latitude = (details[kCGImagePropertyGPSDictionary] as? [CFString: Any])?[kCGImagePropertyGPSLatitude] as? Double
        XCTAssertEqual(latitude ?? 0, 37.5665, accuracy: 0.001)

        let private_ = try await convert(file("photo.jpg"), to: "webp", .init(stripMetadata: true))
        let cleaned = try Fixtures.properties(private_)
        XCTAssertNil(cleaned[kCGImagePropertyGPSDictionary])
        XCTAssertEqual(cleaned[kCGImagePropertyProfileName] as? String, "Display P3")

        for quality in [0.9, 1.0] {
            try Fixtures.write([Fixtures.picture(space: CGColorSpace(name: CGColorSpace.displayP3)!, transparent: true)], to: file("clear.png"), type: .png)
            let clear = try Fixtures.image(try await convert(file("clear.png"), to: "webp", .init(quality: quality)))
            XCTAssertEqual(Fixtures.pixel(clear, 0.75, 0.75)[3], 0, "quality \(quality)")
            XCTAssertTrue(Fixtures.isRed(Fixtures.pixel(clear, 0.25, 0.25)), "quality \(quality)")
        }
    }

    /// Every sound and video format in the README, with the codec it must hold.
    func testEveryMediaFormatIsWrittenOrExplained() async throws {
        try Fixtures.wav(at: file("tone.wav"))
        try await Fixtures.video(at: file("clip.mov"))
        let codecs: [(String, String, [String])] = [
            ("tone.wav", "mp3", ["Audio: mp3"]), ("tone.wav", "ogg", ["Audio: vorbis", "Audio: opus"]), ("tone.wav", "opus", ["Audio: opus"]),
            ("tone.wav", "wma", ["Audio: wmav2"]), ("tone.wav", "m4a", ["Audio: aac"]), ("tone.wav", "aac", ["Audio: aac"]),
            ("tone.wav", "flac", ["Audio: flac"]), ("tone.wav", "aiff", ["Audio: pcm_s16be"]), ("tone.flac", "wav", ["Audio: pcm_s16le"]),
            ("clip.mov", "mp3", ["Audio: mp3"]), ("clip.mov", "mp4", ["Video: h264"]), ("clip.mov", "mkv", ["Video: h264"]),
            ("clip.mov", "avi", ["Video: mpeg4"]), ("clip.mov", "wmv", ["Video: wmv2"]), ("clip.mov", "gif", ["Video: gif"]),
            ("clip.mov", "webm", ["Video: vp9"]),
        ]
        let ffmpeg = try XCTUnwrap(HelperTools.ffmpeg()?.path, HelperTools.ffmpeg.problems.joined())
        for (source, format, expected) in codecs {
            if let reason = HelperTools.reasonUnavailable(format) {
                XCTAssertEqual(format, "webm", reason)
                XCTAssertTrue(reason.contains("libvpx-vp9"), reason)
                let report = await ConversionEngine.runHeadlessConvert(urls: [file(source)], toExtension: format)
                XCTAssertTrue(report.results.first?.error?.contains("libvpx-vp9") == true)
                continue
            }
            let result = try await convert(file(source), to: format)
            let found = try ToolRunner.run(ffmpeg, ["-hide_banner", "-i", result.path]).errorText
            XCTAssertTrue(expected.contains { found.contains($0) }, "\(format): \(found)")
        }
        // Files macOS cannot open are read by ffmpeg.
        let back = try await convert(file("clip.avi"), to: "mp4")
        let tracks = try await AVURLAsset(url: back).loadTracks(withMediaType: .video)
        XCTAssertEqual(tracks.count, 1)
        let animation = try await convert(file("clip.wmv"), to: "gif")
        XCTAssertGreaterThan(Fixtures.frameCount(animation), 1)
    }

    func testOpusKeepsTitlesAndRefusesToDropChannels() async throws {
        try Fixtures.wav(at: file("tone.wav"))
        let ffmpeg = try XCTUnwrap(HelperTools.ffmpeg()?.path)
        try ToolRunner.check(ffmpeg, ["-v", "error", "-i", file("tone.wav").path, "-metadata", "title=Song", file("song.flac").path])
        for format in ["opus", "ogg"] {
            let kept = try ToolRunner.run(ffmpeg, ["-hide_banner", "-i", try await convert(file("song.flac"), to: format).path]).errorText
            XCTAssertTrue(kept.lowercased().contains("song"), kept)
        }
        let again = try await convert(file("song.ogg"), to: "opus")
        XCTAssertTrue(try ToolRunner.run(ffmpeg, ["-hide_banner", "-i", again.path]).errorText.contains("Song"))
        let bare = try await convert(file("song.flac"), to: "opus", .init(stripMetadata: true))
        XCTAssertFalse(try ToolRunner.run(ffmpeg, ["-hide_banner", "-i", bare.path]).errorText.contains(": Song"))

        try Fixtures.wav(at: file("six.wav"), channels: 6)
        let report = await ConversionEngine.runHeadlessConvert(urls: [file("six.wav")], toExtension: "opus")
        if let made = report.results.first?.outputs.first {
            XCTAssertTrue(try ToolRunner.run(ffmpeg, ["-hide_banner", "-i", made]).errorText.contains("5.1"))
        } else {
            XCTAssertTrue(report.results.first?.error?.contains("libopus") == true, report.results.first?.error ?? "")
        }
    }

    func testWriteProtectedArchiveFoldersLeaveNothingBehind() async throws {
        let content = file("content")
        try FileManager.default.createDirectory(at: content.appendingPathComponent("inner"), withIntermediateDirectories: true)
        try Data("text".utf8).write(to: content.appendingPathComponent("inner/a.txt"))
        try Fixtures.run("/usr/bin/tar", ["--format", "iso9660", "-cf", file("disc.iso").path, "content"], in: folder)
        _ = try await convert(file("disc.iso"), to: "zip")
        let left = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        XCTAssertEqual(left, ["content", "disc.iso", "disc.zip"])
    }
}
