import Foundation
import XCTest
@testable import TangerineKit

/// Regression tests: a TAR hard link's target is another member path, so `tar` resolves it from
/// the archive root, not from the hard link's own directory. PathGuard must check it the same way.
final class TarHardlinkGuardTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("tangerine_hardlink_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    private enum Member {
        case dir(String)
        case file(String, String)
        case symlink(String, String)
        case hardlink(String, String)
    }

    /// Minimal ustar writer, so hostile link names that `tar -c` would never produce can be built.
    private func makeTar(named name: String, _ members: [Member]) throws -> URL {
        func header(name: String, type: UInt8, size: Int, linkName: String = "") -> Data {
            var h = [UInt8](repeating: 0, count: 512)
            func put(_ s: String, _ offset: Int, _ len: Int) {
                let bytes = Array(s.utf8.prefix(len))
                h.replaceSubrange(offset..<offset + bytes.count, with: bytes)
            }
            func octal(_ v: Int, _ offset: Int, _ len: Int) {
                put(String(String(v, radix: 8).suffix(len - 1)).leftPadded(to: len - 1), offset, len - 1)
            }
            put(name, 0, 100)
            octal(type == UInt8(ascii: "5") ? 0o755 : 0o644, 100, 8)
            octal(0, 108, 8)
            octal(0, 116, 8)
            octal(size, 124, 12)
            octal(0, 136, 12)
            h[156] = type
            put(linkName, 157, 100)
            put("ustar", 257, 6)
            put("00", 263, 2)
            for i in 148..<156 { h[i] = UInt8(ascii: " ") }
            let sum = h.reduce(0) { $0 + Int($1) }
            put(String(String(sum, radix: 8)).leftPadded(to: 6), 148, 6)
            h[154] = 0
            h[155] = UInt8(ascii: " ")
            return Data(h)
        }
        var data = Data()
        for m in members {
            switch m {
            case .dir(let path):
                data += header(name: path, type: UInt8(ascii: "5"), size: 0)
            case .file(let path, let content):
                let body = Data(content.utf8)
                data += header(name: path, type: UInt8(ascii: "0"), size: body.count)
                data += body
                data += Data(count: (512 - body.count % 512) % 512)
            case .symlink(let path, let target):
                data += header(name: path, type: UInt8(ascii: "2"), size: 0, linkName: target)
            case .hardlink(let path, let target):
                data += header(name: path, type: UInt8(ascii: "1"), size: 0, linkName: target)
            }
        }
        data += Data(count: 1024)
        let url = tempDir.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    private func assertUnsafeLink(_ url: URL, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try PathGuard.validateArchive(at: url), file: file, line: line) { error in
            guard case PathGuardError.unsafeSymlinkTarget = error else {
                return XCTFail("expected unsafeSymlinkTarget, got \(error)", file: file, line: line)
            }
        }
    }

    func testTarWriterProducesArchivesTarCanList() throws {
        let tar = try makeTar(named: "probe.tar", [.dir("a/"), .file("a/data.txt", "hi"), .hardlink("a/h", "a/data.txt")])
        let proc = Process()
        let out = Pipe()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        proc.arguments = ["-tvf", tar.path]
        proc.standardOutput = out
        try proc.run()
        let listing = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        proc.waitUntilExit()
        XCTAssertEqual(proc.terminationStatus, 0)
        XCTAssertTrue(listing.contains("a/h link to a/data.txt"), listing)
    }

    /// `a/b/h link to ../secret.txt`: from `a/b` that stays inside, but tar resolves it from the root.
    func testHardlinkTargetEscapingFromRootIsRejected() throws {
        let tar = try makeTar(named: "escape.tar", [.dir("a/"), .dir("a/b/"), .hardlink("a/b/h", "../secret.txt")])
        assertUnsafeLink(tar)
    }

    func testDeepHardlinkTargetEscapingFromRootIsRejected() throws {
        let tar = try makeTar(named: "deep.tar", [.dir("a/b/c/"), .hardlink("a/b/c/h", "a/../../etc/passwd")])
        assertUnsafeLink(tar)
    }

    func testHardlinkThroughSymlinkMemberIsRejected() throws {
        // `d/up -> ..` points at the root (allowed), but a hard link reaching through it is not checked by path alone.
        let tar = try makeTar(named: "through.tar", [.dir("d/"), .symlink("d/up", ".."), .hardlink("h", "d/up/x")])
        assertUnsafeLink(tar)
    }

    func testAbsoluteHardlinkTargetIsRejected() throws {
        let tar = try makeTar(named: "abs.tar", [.hardlink("h", "/etc/passwd")])
        assertUnsafeLink(tar)
    }

    func testContainedHardlinksPassAndExtract() async throws {
        // Real `tar -c` output: a hard link in a deeper directory names its target from the root.
        let staging = tempDir.appendingPathComponent("staging")
        let sub = staging.appendingPathComponent("dir/sub/deeper")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let data = staging.appendingPathComponent("dir/data.txt")
        try Data("payload".utf8).write(to: data)
        try FileManager.default.linkItem(at: data, to: sub.appendingPathComponent("h"))
        let tar = tempDir.appendingPathComponent("real.tar")
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        proc.arguments = ["-cf", tar.path, "-C", staging.path, "dir"]
        try proc.run()
        proc.waitUntilExit()
        XCTAssertEqual(proc.terminationStatus, 0)

        XCTAssertNoThrow(try PathGuard.validateArchive(at: tar))
        let out = tempDir.appendingPathComponent("out")
        let folders = try await ArchiveProcessor.extract(urls: [tar], outputDirectory: out)
        let linked = folders[0].appendingPathComponent("dir/sub/deeper/h")
        XCTAssertEqual(try String(contentsOf: linked, encoding: .utf8), "payload")

        // A hard link to a symlink member itself (not through it) is fine too.
        let viaLink = try makeTar(named: "tolink.tar", [.file("data.txt", "x"), .symlink("latest", "data.txt"), .hardlink("a/h", "latest")])
        XCTAssertNoThrow(try PathGuard.validateArchive(at: viaLink))
    }

    func testEntryListOverloadResolvesHardlinksFromRootAndSymlinksFromTheirDirectory() {
        // Same target string, different meaning.
        XCTAssertNoThrow(try PathGuard.validateArchiveEntryPaths([(path: "a/b/s", linkTarget: "../x", isHardLink: false)]))
        XCTAssertThrowsError(try PathGuard.validateArchiveEntryPaths([(path: "a/b/h", linkTarget: "../x", isHardLink: true)]))
        XCTAssertNoThrow(try PathGuard.validateArchiveEntryPaths([(path: "h", linkTarget: "a/b/c/x", isHardLink: true)]))
    }
}

private extension String {
    func leftPadded(to width: Int) -> String {
        count >= width ? self : String(repeating: "0", count: width - count) + self
    }
}
