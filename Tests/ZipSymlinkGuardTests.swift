import Foundation
import XCTest
@testable import TangerineKit

/// Regression tests: ZIP members that are symlinks must get the same escape checks as TAR members.
final class ZipSymlinkGuardTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("tangerine_zipsym_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    /// Builds a zip with `zip -y` so symlinks are stored as symlinks (as ditto later restores them).
    private func makeZip(named name: String, links: [(name: String, target: String)], files: [String] = []) throws -> URL {
        let staging = tempDir.appendingPathComponent("staging_\(name)")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        for file in files {
            let url = staging.appendingPathComponent(file)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("ok".utf8).write(to: url)
        }
        for link in links {
            let url = staging.appendingPathComponent(link.name)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(atPath: url.path, withDestinationPath: link.target)
        }
        let zipURL = tempDir.appendingPathComponent(name)
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        proc.currentDirectoryURL = staging
        proc.arguments = ["-q", "-y", "-r", zipURL.path, "."]
        try proc.run()
        proc.waitUntilExit()
        XCTAssertEqual(proc.terminationStatus, 0)
        return zipURL
    }

    func testZipWithEscapingRelativeSymlinkIsRejected() throws {
        let zip = try makeZip(named: "escape.zip", links: [("up", "../../outside")])
        XCTAssertThrowsError(try PathGuard.validateArchive(at: zip)) { error in
            guard case PathGuardError.unsafeSymlinkTarget = error else {
                return XCTFail("expected unsafeSymlinkTarget, got \(error)")
            }
        }
    }

    func testZipWithAbsoluteSymlinkIsRejected() throws {
        let zip = try makeZip(named: "absolute.zip", links: [("passwd", "/etc/passwd")])
        XCTAssertThrowsError(try PathGuard.validateArchive(at: zip))
    }

    func testZipExtractionRefusesEscapingSymlinkBeforeWritingIt() async throws {
        let zip = try makeZip(named: "extract.zip", links: [("up", "../../outside")], files: ["readme.txt"])
        let out = tempDir.appendingPathComponent("out")
        do {
            _ = try await ArchiveProcessor.extract(urls: [zip], outputDirectory: out)
            XCTFail("extraction of an escaping symlink must be refused")
        } catch {}
        let link = out.appendingPathComponent("extract/up")
        XCTAssertNil(try? FileManager.default.destinationOfSymbolicLink(atPath: link.path))
    }

    func testZipWithContainedSymlinkStillPasses() throws {
        let zip = try makeZip(
            named: "ok.zip",
            links: [("docs/latest", "v1/readme.txt"), ("docs/v1/up", "../index.txt"), ("docs/odd [x]*?", "index.txt")],
            files: ["docs/v1/readme.txt", "docs/index.txt", "name with [brackets] *star?.txt"]
        )
        XCTAssertNoThrow(try PathGuard.validateArchive(at: zip))
    }

    func testEntryNestedUnderSymlinkIsRejected() {
        // `d/l -> ..` resolves to the root, so `d/l/x -> ..` would point outside it.
        XCTAssertThrowsError(try PathGuard.validateArchiveEntryPaths([
            ("d/l", ".."),
            ("d/l/x", "..")
        ]))
    }
}
