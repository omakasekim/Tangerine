import XCTest
@testable import TangerineKit

@MainActor
final class WatchFolderTests: XCTestCase {
    private var folder: URL!
    private var trashed: [URL] = []

    override func setUp() async throws { folder = try Fixtures.folder() }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }

    private func rule(_ format: String) -> WatchRule {
        WatchRule(folderPath: folder.path, targetFormat: format, moveOriginals: true)
    }

    private func convert(_ file: URL, to format: String) async -> ConversionFileResult {
        await FolderWatcherService.convert(file, rule: rule(format), options: .init()) { trashed.append($0) }
    }

    func testOriginalStaysWhenTheConversionFails() async throws {
        let broken = folder.appendingPathComponent("only-copy.jpg")
        try Data("not an image".utf8).write(to: broken)
        let result = await convert(broken, to: "PNG")
        XCTAssertFalse(result.success)
        XCTAssertEqual(trashed, [], "the only copy went to the Trash after a failed conversion")
    }

    func testOriginalMovesAfterASavedResult() async throws {
        let photo = folder.appendingPathComponent("photo.png")
        try Fixtures.write([Fixtures.picture()], to: photo, type: .png)
        let result = await convert(photo, to: "JPG")
        XCTAssertTrue(result.success, result.error ?? "")
        XCTAssertEqual(trashed, [photo])
    }

    func testFilesAreTakenOnceSettledAndAgainWhenReplaced() throws {
        let watcher = FolderWatcherService()
        let file = folder.appendingPathComponent("a.png")
        try Data("one".utf8).write(to: file)
        try Data("x".utf8).write(to: folder.appendingPathComponent("b.png.crdownload"))
        try Data("x".utf8).write(to: folder.appendingPathComponent("done.jpeg"))
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("sub"), withIntermediateDirectories: true)
        let looks = (0..<5).map { _ in watcher.settledFiles(for: rule("JPG")).map(\.lastPathComponent) }
        XCTAssertEqual(looks, [[], [], ["a.png"], [], []])
        try Data("another".utf8).write(to: file)
        XCTAssertEqual((0..<3).flatMap { _ in watcher.settledFiles(for: rule("JPG")) }.map(\.lastPathComponent), ["a.png"])
    }

    func testMoveNeverReplacesAFile() throws {
        let source = folder.appendingPathComponent("a.txt"), target = folder.appendingPathComponent("target")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try Data("new".utf8).write(to: source)
        try Data("old".utf8).write(to: target.appendingPathComponent("a.txt"))
        let result = FileActionsProcessor.moveFiles([source], to: target)
        XCTAssertEqual(result.moved, [])
        XCTAssertEqual(result.failures.count, 1)
        XCTAssertEqual(try String(contentsOf: target.appendingPathComponent("a.txt"), encoding: .utf8), "old")
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
    }

    func testMarkedAreaFollowsTheShownPicture() {
        let size = CGSize(width: 600, height: 200)
        XCTAssertEqual(RedactionBox.normalized(from: CGPoint(x: 300, y: 100), to: CGPoint(x: 150, y: 50), in: size),
                       CGRect(x: 0.25, y: 0.25, width: 0.25, height: 0.25))
        XCTAssertEqual(RedactionBox.normalized(from: CGPoint(x: -50, y: 100), to: CGPoint(x: 900, y: 400), in: size),
                       CGRect(x: 0, y: 0.5, width: 1, height: 0.5))
        XCTAssertNil(RedactionBox.normalized(from: CGPoint(x: 700, y: 10), to: CGPoint(x: 900, y: 40), in: size))
    }

    func testMarkedAreaFollowsTheCrop() {
        let picture = CGSize(width: 400, height: 200)
        let box = RedactionBox(rect: CGRect(x: 0.5, y: 0.5, width: 0.25, height: 0.25), isRedaction: true)
        // Pixels 200 to 300 across and 100 to 150 down. Bitmaps are measured from the bottom.
        XCTAssertEqual(box.placed(in: picture, crop: CGRect(origin: .zero, size: picture), padding: 0), CGRect(x: 200, y: 50, width: 100, height: 50))
        XCTAssertEqual(box.placed(in: picture, crop: CGRect(x: 150, y: 80, width: 100, height: 100), padding: 0), CGRect(x: 50, y: 30, width: 50, height: 50))
        XCTAssertEqual(box.placed(in: picture, crop: CGRect(origin: .zero, size: picture), padding: 30), CGRect(x: 230, y: 80, width: 100, height: 50))
        XCTAssertNil(box.placed(in: picture, crop: CGRect(x: 0, y: 0, width: 100, height: 100), padding: 0))
    }

    func testRemoteContentIsNotLoadedFromHTML() {
        let html = "<img src=\"https://t.example/p.gif\"><img src='local.png'><script>x</script><link href=//t.example/a.css><p style=\"background:url(http://t.example/b.png)\">Text</p><a href=\"https://example.com\">link</a>"
        let clean = DocumentProcessor.withoutRemoteContent(html)
        XCTAssertFalse(clean.contains("t.example"), clean)
        XCTAssertTrue(clean.contains("local.png") && clean.contains("Text") && clean.contains("https://example.com"), clean)
    }

    func testYAMLReaderHandlesCommonFilesAndRefusesTheRest() throws {
        let yaml = """
        # comment
        name: "Demo"   # trailing
        version: 007
        list:
        - one
        - two: 2
          three: [a, "b, c", {d: 4}]
        text: |
          line 1
            line 2
        folded: >-
          a
          b
        url: http://example.com:80/#x
        """
        let value = try YAMLText.read(yaml) as? NSDictionary
        XCTAssertEqual(value, [
            "name": "Demo", "version": "007",
            "list": ["one", ["two": 2, "three": ["a", "b, c", ["d": 4]]]] as [Any],
            "text": "line 1\n  line 2\n", "folded": "a b", "url": "http://example.com:80/#x"
        ] as NSDictionary)
        for bad in ["a: &x 1\nb: *x", "a: 1\na: 2", "a: 1\n---\nb: 2", "a: \"open", "a: 1\n  b: 2", "- a\nb: 1"] {
            XCTAssertThrowsError(try YAMLText.read(bad), bad)
        }
    }
}

final class SafeOutputTests: XCTestCase {
    func testCancelledWorkLeavesNothing() async throws {
        let folder = try Fixtures.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let target = folder.appendingPathComponent("a.txt")
        let task = Task {
            try await SafeOutput.write(to: target) { staged in
                try Data("half".utf8).write(to: staged)
                try await Task.sleep(nanoseconds: 10_000_000_000)
            }
        }
        try await Task.sleep(nanoseconds: 100_000_000)
        task.cancel()
        let result = await task.result
        XCTAssertThrowsError(try result.get())
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
    }
}
