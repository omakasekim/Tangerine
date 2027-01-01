import XCTest
@testable import TangerineKit

/// Links are followed one after the other once an archive is unpacked, and a Mac disk does not tell
/// `D/L` from `d/l`. A link that looks contained by itself can still leave the folder that way.
final class ArchiveLinkChainTests: XCTestCase {
    private typealias Member = (path: String, linkTarget: String?, isHardLink: Bool)

    private func file(_ path: String) -> Member { (path, nil, false) }
    private func link(_ path: String, _ target: String) -> Member { (path, target, false) }
    private func hardLink(_ path: String, _ target: String) -> Member { (path, target, true) }

    private func assertRefused(_ members: [Member], file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try PathGuard.validateArchiveEntryPaths(members), file: file, line: line) {
            XCTAssertTrue($0 is PathGuardError, "\($0)", file: file, line: line)
        }
    }

    func testLinkThroughAnotherLinkCannotLeaveTheFolder() {
        // `a/b/c/u` is the folder itself, so two more steps up leave it although the path is long enough.
        assertRefused([link("a/b/c/u", "../../.."), link("evil", "a/b/c/u/../../../etc/passwd")])
        assertRefused([link("evil", "a/b/c/u/../../../etc/passwd"), link("a/b/c/u", "../../..")])
        // The same in two steps.
        assertRefused([link("x/y/top", "../.."), link("x/y/z/again", "../top"), link("evil", "x/y/z/again/../out")])
    }

    func testNamesAreComparedLikeAMacDiskDoes() {
        assertRefused([link("d/l", ".."), link("D/L/x", "../..")])
        assertRefused([link("d/l", ".."), file("D/L/file.txt")])
        assertRefused([link("caf\u{E9}", "."), file("cafe\u{301}/file.txt")])
        assertRefused([link("a/b/Up", "../.."), link("evil", "A/B/UP/../secret")])
        // Two things in one place: which one stays depends on the unpacker.
        assertRefused([link("x", "a"), link("X", "a/b/c")])
        assertRefused([link("x", "a/b"), file("X/"), link("y", "x/../..")])
    }

    func testHardLinkToALinkIsCheckedWhereItStands() {
        // In `a/b` the link stays inside; the hard link puts the same link at the top.
        assertRefused([link("a/b/l", "../../secret.txt"), hardLink("h", "a/b/l")])
        assertRefused([link("a/b/l", "../../secret.txt"), hardLink("a/b/h", "a/b/l"), hardLink("h", "a/b/h")])
        XCTAssertNoThrow(try PathGuard.validateArchiveEntryPaths([link("a/b/l", "../../data.txt"), hardLink("a/b/h", "a/b/l")]))
    }

    func testLinksInACircleAreRefused() {
        assertRefused([link("a", "b"), link("b", "a")])
    }

    func testOrdinaryArchivesStillPass() throws {
        // A macOS framework, versioned libraries and a link to the top folder.
        try PathGuard.validateArchiveEntryPaths([
            file("F.framework/"), file("F.framework/Versions/A/Headers/f.h"), link("F.framework/Versions/Current", "A"),
            link("F.framework/Headers", "Versions/Current/Headers"), link("F.framework/F", "Versions/Current/F"),
            file("lib/libz.1.2.dylib"), link("lib/libz.1.dylib", "libz.1.2.dylib"), link("lib/libz.dylib", "libz.1.dylib"),
            link("lib/top", ".."), link("share/lib", "../lib/top/lib")
        ])
        try PathGuard.validateArchiveEntryPaths([file("README"), file("readme"), hardLink("copy", "README")])
    }
}
