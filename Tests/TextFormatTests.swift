import XCTest
@testable import TangerineKit

/// Subtitles, tables, YAML, Markdown and DXF drawings, converted from file to file.
final class TextFormatTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("tangerine_text_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func convert(_ text: String, _ source: String, to target: String) async throws -> String {
        let url = folder.appendingPathComponent("in.\(source)")
        try Data(text.utf8).write(to: url)
        let out = try await DocumentProcessor.convert(urls: [url], toExtension: target, overwrite: true)
        return try String(contentsOf: try XCTUnwrap(out.first), encoding: .utf8)
    }

    // MARK: Subtitles

    func testDamagedTimesAreSkippedInsteadOfCrashing() {
        for time in ["00:00:.", "00:00:,", "9999999999999999:00:01,000", "00:9223372036854775807:00", "-1:00:00,000"] {
            let text = "1\n\(time) --> 00:00:02,000\nlost\n\n2\n00:00:03,000 --> 00:00:04,000\nkept\n"
            XCTAssertEqual(DocumentProcessor.parseSubtitleCues(text, sourceExtension: "srt"),
                           [.init(startMillis: 3000, endMillis: 4000, text: "kept")], time)
        }
    }

    func testSRTTextIsEscapedForWebVTT() async throws {
        let srt = "1\n00:00:01,000 --> 00:00:02,000\n{\\an8}<font color=\"#fff\">I <3 you</font> & <i>me</i> -->\n"
        let vtt = try await convert(srt, "srt", to: "vtt")
        XCTAssertEqual(vtt, "WEBVTT\n\n1\n00:00:01.000 --> 00:00:02.000\nI &lt;3 you &amp; <i>me</i> --&gt;\n\n")
        let plain = try await convert(srt, "srt", to: "txt")
        XCTAssertEqual(plain, "I <3 you & me -->\n")
    }

    func testWebVTTMarkupDoesNotReachOtherFormats() async throws {
        let vtt = "WEBVTT\n\n00:01.000 --> 00:02.000\n<v Anna>Tom &amp; <b.loud>Jerry</b> &lt;3</v>\n\n00:03.000 --> 00:04.000\n<c></c>\n"
        let srt = try await convert(vtt, "vtt", to: "srt")
        XCTAssertEqual(srt, "1\n00:00:01,000 --> 00:00:02,000\nTom & <b>Jerry</b> <3\n\n")
        let plain = try await convert(vtt, "vtt", to: "txt")
        XCTAssertEqual(plain, "Tom & Jerry <3\n")
    }

    func testASSDrawingsSpacesAndOrder() async throws {
        let ass = """
        [Events]
        Dialogue: 0,0:00:05.00,0:00:06.00,D,,0,0,0,,second
        Dialogue: 0,0:00:01.00,0:00:02.00,D,,0,0,0,,{\\pos(1,2)}first\\hone
        Dialogue: 0,0:00:01.00,0:00:02.00,D,,0,0,0,,{\\p1}m 0 0 l 100 0 100 100{\\p0} sign
        Dialogue: 0,0:00:03.00,0:00:04.00,D,,0,0,0,,{\\an7\\p2}m 0 0 l 9 9
        """
        let plain = try await convert(ass, "ass", to: "txt")
        XCTAssertEqual(plain, "first\u{A0}one\nsign\nsecond\n")
    }

    // MARK: Tables

    func testRowWithOneEmptyCellIsKept() async throws {
        let tsv = try await convert("name\n\"\"\n\nBob\n\"\"", "csv", to: "tsv")
        XCTAssertEqual(tsv, "name\n\"\"\nBob\n\"\"\n")
        let csv = try await convert("[{\"n\":\"Ann\"},{\"n\":\"\"},{\"n\":\"Bob\"}]", "json", to: "csv")
        XCTAssertEqual(csv, "n\nAnn\n\"\"\nBob\n")
        XCTAssertEqual(DocumentProcessor.parseDelimitedTable(csv, separator: ",").rows, [["n": "Ann"], ["n": ""], ["n": "Bob"]])
    }

    // MARK: YAML

    func testVeryLargeAndSmallNumbersStayNumbers() async throws {
        let csv = try await convert("a: 1e200\nb: 1e-200\nc: 1.5\nd: 0e400\ne: 1e400\n", "yaml", to: "csv")
        XCTAssertFalse(csv.contains("NaN"), csv)
        let json = try await convert("a: 1e200\nb: -1e-200\nc: 1.5\ne: 1e400\n", "yaml", to: "json")
        let values = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any], json)
        XCTAssertEqual(values["a"] as? Double, 1e200)
        XCTAssertEqual(values["b"] as? Double, -1e-200)
        XCTAssertEqual(values["c"] as? Double, 1.5)
        XCTAssertEqual(values["e"] as? String, "1e400", "a number that no reader can hold stays text")
    }

    func testDeeplyNestedYAMLIsRefusedInsteadOfCrashing() throws {
        for (open, close) in [("[", "]"), ("{a: ", "}"), ("- ", "")] {
            let deep = String(repeating: open, count: 50_000) + "1" + String(repeating: close, count: 50_000)
            XCTAssertThrowsError(try YAMLText.read(deep), open)
            let fine = String(repeating: open, count: 100) + "1" + String(repeating: close, count: 100)
            XCTAssertNoThrow(try YAMLText.read(fine), open)
        }
    }

    func testLongInlineMapIsReadInReasonableTime() throws {
        let lines = (0..<20_000).map { "  \"key\($0)\": {\"v\": [\($0), \"it's, [text]\"]}" }
        let start = Date()
        let value = try YAMLText.read("{\n" + lines.joined(separator: ",\n") + "\n}\n") as? [String: Any]
        XCTAssertEqual(value?.count, 20_000)
        XCTAssertEqual((value?["key7"] as? [String: Any])?["v"] as? NSArray, [7, "it's, [text]"] as NSArray)
        XCTAssertLessThan(Date().timeIntervalSince(start), 30, "the time must not grow with the square of the length")
    }

    func testInlineListsOverSeveralLines() throws {
        XCTAssertEqual(try YAMLText.read("a: ['it''s ]', \"q\\\" ]\",\n  two] # end\nb: 1\n") as? NSDictionary,
                       ["a": ["it's ]", "q\" ]", "two"], "b": 1] as NSDictionary)
        XCTAssertThrowsError(try YAMLText.read("a: [1, 2\nb: 3\n"))
    }

    func testEmptyLineInsideAPlainTextIsALineBreak() throws {
        XCTAssertEqual(try YAMLText.read("a: one\n  two\n\n  three\n\n\n  four\n\nb: 2\n") as? NSDictionary,
                       ["a": "one two\nthree\n\nfour", "b": 2] as NSDictionary)
    }

    // MARK: Markdown

    func testStarsInCodeAndArithmeticStay() {
        func body(_ line: String) -> String {
            let html = DocumentProcessor.markdownToHTML(line)
            return html.components(separatedBy: "<body>")[1].components(separatedBy: "\n</body>")[0]
        }
        XCTAssertEqual(body("use `a*b*c` or `**x**`"), "<p>use <code>a*b*c</code> or <code>**x**</code></p>")
        XCTAssertEqual(body("5 * 3 * 2 = 30"), "<p>5 * 3 * 2 = 30</p>")
        XCTAssertEqual(body("2 ** 3 ** 4"), "<p>2 ** 3 ** 4</p>")
        XCTAssertEqual(body("**bold `x`** and *it*"), "<p><strong>bold <code>x</code></strong> and <em>it</em></p>")
    }

    // MARK: Drawings

    private func dxf(_ pairs: [(Int, Any)]) -> String {
        pairs.map { "\($0.0)\n\($0.1)\n" }.joined() + "0\nEOF\n"
    }

    func testBlocksAreDrawnWhereTheyArePlaced() {
        let text = dxf([
            (0, "SECTION"), (2, "BLOCKS"), (0, "BLOCK"), (2, "Bolt"), (10, 1), (20, 1),
            (0, "LINE"), (10, 1), (20, 1), (11, 3), (21, 1),
            (0, "CIRCLE"), (10, 1), (20, 1), (40, 2), (0, "ENDBLK"), (0, "ENDSEC"),
            (0, "SECTION"), (2, "ENTITIES"),
            (0, "INSERT"), (2, "BOLT"), (10, 100), (20, 50), (41, 2), (42, 2), (50, 90),
            (0, "INSERT"), (2, "bolt"), (10, 10), (20, 10), (41, -1),
            (0, "INSERT"), (2, "missing"), (10, 0), (20, 0), (0, "ENDSEC")
        ])
        let entities = DocumentProcessor.parseDXFEntities(text)
        XCTAssertEqual(entities.count, 4)
        guard entities.count == 4, case let .line(x1, y1, x2, y2) = entities[0], case let .circle(cx, cy, r) = entities[1],
              case let .line(_, _, mirroredX, _) = entities[2], case let .polyline(ring, closed) = entities[3] else {
            return XCTFail("\(entities)")
        }
        for (value, expected) in [(x1, 100.0), (y1, 50), (x2, 100), (y2, 54), (cx, 100), (cy, 50), (r, 4), (mirroredX, 8)] {
            XCTAssertEqual(value, expected, accuracy: 1e-9)
        }
        XCTAssertTrue(closed)
        XCTAssertTrue(ring.allSatisfy { abs(hypot($0.0 - 10, $0.1 - 10) - 2) < 1e-9 }, "the mirrored circle keeps its shape")
    }

    func testBlocksThatPlaceEachOtherEnd() {
        var pairs: [(Int, Any)] = [(0, "SECTION"), (2, "BLOCKS")]
        for name in ["A", "B"] {
            pairs += [(0, "BLOCK"), (2, name), (0, "LINE"), (11, 1)]
            for _ in 0..<4 { pairs += [(0, "INSERT"), (2, name == "A" ? "B" : "A")] }
            pairs += [(0, "ENDBLK")]
        }
        pairs += [(0, "ENDSEC"), (0, "SECTION"), (2, "ENTITIES"), (0, "INSERT"), (2, "A"), (0, "ENDSEC")]
        XCTAssertLessThan(DocumentProcessor.parseDXFEntities(dxf(pairs)).count, 1_000_000)
    }

    func testRoundedPolylinesStayRound() {
        // Two half circles between (0, 0) and (10, 0), then a straight line back.
        let ring = DocumentProcessor.parseDXFEntities(dxf([(0, "LWPOLYLINE"), (70, 1), (10, 0), (20, 0), (42, 1), (10, 10), (20, 0), (42, 1)]))
        guard case let .polyline(points, true)? = ring.first else { return XCTFail("\(ring)") }
        XCTAssertGreaterThan(points.count, 20)
        XCTAssertTrue(points.allSatisfy { abs(hypot($0.0 - 5, $0.1) - 5) < 1e-9 })
        XCTAssertEqual(points.map(\.1).min() ?? 0, -5, accuracy: 0.05, "a positive bulge turns to the left")

        let corner = DocumentProcessor.parseDXFEntities(dxf([(0, "LWPOLYLINE"), (70, 0), (10, 0), (20, 0), (10, 10), (20, 0), (42, -0.5)]))
        XCTAssertEqual(corner, [.polyline(points: [(0, 0), (10, 0)], closed: false)], "the last corner of an open line has no arc")
    }

    func testFullArcIsVisible() {
        XCTAssertEqual(DocumentProcessor.parseDXFEntities(dxf([(0, "ARC"), (10, 1), (20, 2), (40, 5), (50, 0), (51, 360)])), [.circle(cx: 1, cy: 2, r: 5)])
        XCTAssertEqual(DocumentProcessor.parseDXFEntities(dxf([(0, "ARC"), (10, 1), (20, 2), (40, 5), (50, 350), (51, 10)])),
                       [.arc(cx: 1, cy: 2, r: 5, startAngleDeg: 350, endAngleDeg: 10)])
    }

    func testLongFormattedTextIsReadable() {
        let text = dxf([(0, "MTEXT"), (40, 3), (3, "{\\fArial|b0;Hole }"), (3, "\\H2x;%%c8 "), (1, "\\S1^2;\\Psee \\{A\\} \\U+00B5m %%d")])
        XCTAssertEqual(DocumentProcessor.parseDXFEntities(text), [
            .text(x: 0, y: 0, height: 3, content: "Hole Ø8 1/2"), .text(x: 0, y: -5, height: 3, content: "see {A} µm °")
        ])
    }

    func testDamagedDrawingNumbersDoNotCrash() async throws {
        let text = dxf([(0, "LWPOLYLINE"), (70, "1e300"), (10, "nan"), (20, "inf"), (42, "1e308"), (10, 5), (20, 5), (0, "LINE"), (11, 4)])
        let svg = try await convert(text, "dxf", to: "svg")
        XCTAssertFalse(svg.contains("nan") || svg.contains("inf"), svg)
    }
}
