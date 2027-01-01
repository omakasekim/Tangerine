import Foundation

/// The part of YAML 1.2 that data files use: nested mappings and sequences, quoted and plain
/// scalars, literal and folded blocks, inline `[...]` and `{...}`, and comments. Anything beyond
/// that (anchors, aliases, tags, several documents) is refused with the line number, because
/// skipping it would lose data without a trace.
enum YAMLText {
    // MARK: - Writing

    static func write(_ value: Any) -> String {
        if let inline = inlineText(value) { return inline + "\n" }
        return block(value, indent: 0)
    }

    private static func block(_ value: Any, indent: Int) -> String {
        let pad = String(repeating: "  ", count: indent)
        var out = ""
        if let map = value as? [String: Any] {
            for (key, item) in map.sorted(by: { $0.key < $1.key }) {
                if let inline = inlineText(item) {
                    out += "\(pad)\(scalar(key)): \(inline)\n"
                } else {
                    out += "\(pad)\(scalar(key)):\n" + block(item, indent: indent + 1)
                }
            }
        } else if let list = value as? [Any] {
            for item in list {
                if let inline = inlineText(item) {
                    out += "\(pad)- \(inline)\n"
                } else {
                    // The nested block starts on the dash line: its first indent becomes "- ".
                    out += "\(pad)- " + block(item, indent: indent + 1).dropFirst(pad.count + 2)
                }
            }
        }
        return out
    }

    private static func inlineText(_ value: Any) -> String? {
        if let map = value as? [String: Any] { return map.isEmpty ? "{}" : nil }
        if let list = value as? [Any] { return list.isEmpty ? "[]" : nil }
        if value is NSNull { return "null" }
        if let text = value as? String { return scalar(text) }
        if let number = value as? NSNumber {
            return CFGetTypeID(number) == CFBooleanGetTypeID() ? (number.boolValue ? "true" : "false") : "\(number)"
        }
        return scalar("\(value)")
    }

    /// Quotes everything that a YAML reader could take for something other than this exact text.
    private static func scalar(_ text: String) -> String {
        let plain = text.range(of: #"^[\p{L}_][\p{L}\p{N}_ .,/()&'+-]*$"#, options: .regularExpression) != nil
            && !text.hasSuffix(" ")
            && !["true", "false", "null", "yes", "no", "on", "off", "y", "n"].contains(text.lowercased())
        if plain { return text }
        var out = "\""
        for unit in text.unicodeScalars {
            switch unit {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if unit.value < 0x20 || (0x7F...0x9F).contains(unit.value) || unit.value == 0x2028 || unit.value == 0x2029 || unit.value == 0xFEFF {
                    out += String(format: "\\u%04X", unit.value)
                } else {
                    out.unicodeScalars.append(unit)
                }
            }
        }
        return out + "\""
    }

    // MARK: - Reading

    static func read(_ text: String) throws -> Any {
        var parser = Parser(text)
        return try parser.document()
    }

    private struct Parser {
        /// Raw lines; `position` is the next one to read.
        var lines: [String]
        var position = 0
        /// How deep the value being read is nested.
        private var depth = 0
        /// A few hundred bytes of brackets would otherwise use up the stack and end the app.
        private static let deepest = 256

        init(_ text: String) {
            lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        }

        func failure(_ message: String) -> NSError {
            SafeOutput.failure("YAML line \(min(position + 1, lines.count)): \(message)")
        }

        mutating func document() throws -> Any {
            if let first = try peek(), first.text.hasPrefix("%") { throw failure("directives are not supported") }
            if let first = try peek(), first.text == "---" { position += 1 }
            guard let first = try peek() else { return [String: Any]() }
            let value = try node(minimum: first.indent)
            if let rest = try peek() {
                if rest.text == "..." { position += 1 }
                if let extra = try peek() {
                    throw failure(extra.text.hasPrefix("---") ? "several documents in one file are not supported" : "unexpected content '\(extra.text)'")
                }
            }
            return value
        }

        /// Next line with content, without its comment.
        mutating func peek() throws -> (indent: Int, text: String)? {
            while position < lines.count {
                let line = lines[position]
                let indent = line.prefix { $0 == " " }.count
                let body = Parser.withoutComment(String(line.dropFirst(indent)))
                if body.isEmpty { position += 1; continue }
                if body.hasPrefix("\t") { throw failure("tabs cannot be used for indentation") }
                return (indent, body)
            }
            return nil
        }

        static func withoutComment(_ text: String) -> String {
            var quote: Character?
            var previous: Character = " "
            var escaped = false
            var end = text.endIndex
            for index in text.indices {
                let ch = text[index]
                if let open = quote {
                    if escaped { escaped = false }
                    else if ch == "\\" && open == "\"" { escaped = true }
                    else if ch == open { quote = nil }
                } else if (ch == "\"" || ch == "'") && " [{,:-".contains(previous) {
                    quote = ch
                } else if ch == "#" && (previous == " " || previous == "\t") {
                    end = index
                    break
                }
                previous = ch
            }
            var result = String(text[..<end])
            while let last = result.last, last == " " || last == "\t" { result.removeLast() }
            return result
        }

        mutating func node(minimum: Int) throws -> Any {
            depth += 1
            defer { depth -= 1 }
            guard depth <= Parser.deepest else { throw failure("lists and maps are nested too deeply") }
            guard let line = try peek() else { return NSNull() }
            if line.text == "-" || line.text.hasPrefix("- ") { return try sequence(indent: line.indent) }
            if try keyEnd(line.text) != nil { return try mapping(indent: line.indent) }
            position += 1
            return try value(line.text, parentIndent: minimum - 1)
        }

        mutating func sequence(indent: Int) throws -> [Any] {
            var result: [Any] = []
            while let line = try peek(), line.indent == indent, line.text == "-" || line.text.hasPrefix("- ") {
                let rest = line.text.dropFirst()
                let content = rest.drop { $0 == " " }
                if content.isEmpty {
                    position += 1
                    if let next = try peek(), next.indent > indent {
                        result.append(try node(minimum: next.indent))
                    } else {
                        result.append(NSNull())
                    }
                } else if try content == "-" || content.hasPrefix("- ") || keyEnd(String(content)) != nil {
                    // A collection that starts on the dash line: continue as if the dash were indentation.
                    let inner = indent + 1 + (rest.count - content.count)
                    let raw = lines[position].dropFirst(indent + 1 + (rest.count - content.count))
                    lines[position] = String(repeating: " ", count: inner) + raw
                    result.append(try node(minimum: inner))
                } else {
                    position += 1
                    result.append(try value(String(content), parentIndent: indent))
                }
            }
            if let next = try peek(), next.indent > indent { throw failure("unexpected indentation") }
            return result
        }

        mutating func mapping(indent: Int) throws -> [String: Any] {
            var result: [String: Any] = [:]
            while let line = try peek(), line.indent == indent, line.text != "...", !line.text.hasPrefix("---") {
                guard let end = try keyEnd(line.text) else { throw failure("expected 'key: value', found '\(line.text)'") }
                let key = try keyText(String(line.text[..<end]))
                guard result[key] == nil else { throw failure("the key '\(key)' appears twice") }
                let rest = String(line.text[line.text.index(after: end)...].drop { $0 == " " })
                position += 1
                if rest.isEmpty {
                    if let next = try peek(), next.indent > indent || (next.indent == indent && (next.text == "-" || next.text.hasPrefix("- "))) {
                        result[key] = try node(minimum: next.indent)
                    } else {
                        result[key] = NSNull()
                    }
                } else {
                    result[key] = try value(rest, parentIndent: indent)
                }
            }
            if let next = try peek(), next.indent > indent { throw failure("unexpected indentation") }
            return result
        }

        /// Position of the colon that ends a key, or nil when the text is not a mapping entry.
        func keyEnd(_ text: String) throws -> String.Index? {
            if text.hasPrefix("[") || text.hasPrefix("{") { return nil }
            if text.hasPrefix("? ") { throw failure("complex keys are not supported") }
            var index = text.startIndex
            if let quote = text.first, quote == "\"" || quote == "'" {
                guard let close = Parser.closingQuote(text, from: text.startIndex) else { return nil }
                index = text.index(after: close)
                while index < text.endIndex, text[index] == " " { index = text.index(after: index) }
                guard index < text.endIndex, text[index] == ":" else { return nil }
                let next = text.index(after: index)
                return next == text.endIndex || text[next] == " " ? index : nil
            }
            while index < text.endIndex {
                let next = text.index(after: index)
                if text[index] == ":", next == text.endIndex || text[next] == " " { return index }
                index = next
            }
            return nil
        }

        func keyText(_ raw: String) throws -> String {
            let text = raw.trimmingCharacters(in: .whitespaces)
            if text == "<<" { throw failure("merge keys are not supported") }
            if text.hasPrefix("\"") || text.hasPrefix("'") {
                return (try quoted(text)) as String
            }
            if let first = text.first, "&*!".contains(first) { throw failure("anchors, aliases and tags are not supported") }
            return text
        }

        static func closingQuote<Text: StringProtocol>(_ text: Text, from start: String.Index) -> String.Index? {
            let quote = text[start]
            var index = text.index(after: start)
            while index < text.endIndex {
                let ch = text[index]
                let next = text.index(after: index)
                if ch == "\\" && quote == "\"" {
                    guard next < text.endIndex else { return nil }
                    index = text.index(after: next)
                    continue
                }
                if ch == quote {
                    if quote == "'", next < text.endIndex, text[next] == "'" {
                        index = text.index(after: next)
                        continue
                    }
                    return index
                }
                index = next
            }
            return nil
        }

        func quoted(_ text: String) throws -> String {
            guard let close = Parser.closingQuote(text, from: text.startIndex), text.index(after: close) == text.endIndex else {
                throw failure("a quoted text is not closed on its line")
            }
            let inner = text[text.index(after: text.startIndex)..<close]
            if text.hasPrefix("'") { return inner.replacingOccurrences(of: "''", with: "'") }
            var out = String.UnicodeScalarView()
            var units = Array(inner.unicodeScalars)[...]
            while let unit = units.popFirst() {
                guard unit == "\\", let code = units.popFirst() else { out.append(unit); continue }
                switch code {
                case "n": out.append("\n")
                case "t": out.append("\t")
                case "r": out.append("\r")
                case "0": out.append("\0")
                case "b": out.append("\u{8}")
                case "f": out.append("\u{C}")
                case "e": out.append("\u{1B}")
                case "\"", "\\", "/", " ": out.append(code)
                case "x", "u", "U":
                    let count = code == "x" ? 2 : (code == "u" ? 4 : 8)
                    let digits = String(String.UnicodeScalarView(units.prefix(count)))
                    units = units.dropFirst(count)
                    guard digits.count == count, var number = UInt32(digits, radix: 16) else { throw failure("invalid \\\(code) escape") }
                    // JSON style surrogate pair
                    if (0xD800..<0xDC00).contains(number), units.starts(with: "\\u".unicodeScalars),
                       let low = UInt32(String(String.UnicodeScalarView(units.dropFirst(2).prefix(4))), radix: 16), (0xDC00..<0xE000).contains(low) {
                        number = 0x10000 + ((number - 0xD800) << 10) + (low - 0xDC00)
                        units = units.dropFirst(6)
                    }
                    guard let scalar = Unicode.Scalar(number) else { throw failure("invalid \\\(code) escape") }
                    out.append(scalar)
                default: throw failure("unknown escape \\\(code)")
                }
            }
            return String(out)
        }

        /// A value that starts on the current line; `position` already points at the next one.
        mutating func value(_ text: String, parentIndent: Int) throws -> Any {
            guard let first = text.first else { return NSNull() }
            switch first {
            case "|", ">":
                return try blockScalar(header: text, parentIndent: parentIndent)
            case "\"", "'":
                return try quoted(text)
            case "[", "{":
                var full = text
                var brackets = Brackets()
                brackets.read(text)
                while brackets.open > 0 || brackets.quote != nil {
                    guard let next = try peek() else { throw failure("an inline list or map is not closed") }
                    brackets.read(" " + next.text)
                    full += " " + next.text
                    position += 1
                }
                var scanner = full[...]
                let result = try flow(&scanner, level: depth + 1)
                guard scanner.allSatisfy({ $0 == " " }) else { throw failure("unexpected text after an inline list or map") }
                return result
            case "&", "*", "!":
                throw failure("anchors, aliases and tags are not supported")
            case "@", "`", "%":
                throw failure("a plain text cannot start with '\(first)'")
            default:
                var full = text
                // A plain text may continue on deeper lines. A line break there is a space, and
                // every empty line is a line break.
                var start = position
                while let next = try peek(), next.indent > parentIndent {
                    if try keyEnd(next.text) != nil { throw failure("unexpected mapping inside a text") }
                    let empty = lines[start..<position].filter { $0.allSatisfy(\.isWhitespace) }.count
                    full += (empty == 0 ? " " : String(repeating: "\n", count: empty)) + next.text
                    position += 1
                    start = position
                }
                return Parser.plain(full)
            }
        }

        mutating func blockScalar(header: String, parentIndent: Int) throws -> String {
            let folded = header.hasPrefix(">")
            let flags = header.dropFirst()
            guard flags.allSatisfy({ "+-123456789".contains($0) }) else { throw failure("invalid block text header '\(header)'") }
            var content: [String] = []
            var indent = flags.first(where: \.isNumber).flatMap { Int(String($0)) }.map { max(0, parentIndent) + $0 }
            while position < lines.count {
                let line = lines[position]
                let depth = line.prefix { $0 == " " }.count
                if depth == line.count {
                    content.append(indent.map { String(line.dropFirst($0)) } ?? "")
                } else {
                    if indent == nil {
                        guard depth > parentIndent else { break }
                        indent = depth
                    }
                    guard depth >= indent! else { break }
                    content.append(String(line.dropFirst(indent!)))
                }
                position += 1
            }
            var trailing = 0
            while content.last?.isEmpty == true { content.removeLast(); trailing += 1 }
            guard !content.isEmpty else { return flags.contains("+") ? String(repeating: "\n", count: trailing) : "" }
            var out = content[0]
            var index = 1
            while index < content.count {
                if folded, !content[index - 1].isEmpty, !content[index - 1].hasPrefix(" "), !content[index].hasPrefix(" ") {
                    var blanks = 0
                    while content[index].isEmpty { blanks += 1; index += 1 }
                    if content[index].hasPrefix(" ") {
                        out += String(repeating: "\n", count: blanks + 1) + content[index]
                    } else {
                        out += (blanks == 0 ? " " : String(repeating: "\n", count: blanks)) + content[index]
                    }
                } else {
                    out += "\n" + content[index]
                }
                index += 1
            }
            if flags.contains("-") { return out }
            return out + "\n" + (flags.contains("+") ? String(repeating: "\n", count: max(0, trailing - (position >= lines.count ? 1 : 0))) : "")
        }

        /// Open brackets and quotes of an inline list or map, read line by line.
        struct Brackets {
            private(set) var open = 0
            private(set) var quote: Character?
            private var previous: Character = " "

            mutating func read(_ text: String) {
                var index = text.startIndex
                while index < text.endIndex {
                    let ch = text[index]
                    let next = text.index(after: index)
                    index = next
                    if let current = quote {
                        if ch == "\\" && current == "\"" {
                            if next < text.endIndex { index = text.index(after: next) }
                        } else if ch == current {
                            if current == "'", next < text.endIndex, text[next] == "'" {
                                index = text.index(after: next)
                            } else {
                                quote = nil
                                previous = ch
                            }
                        }
                        continue
                    }
                    if (ch == "\"" || ch == "'") && " [{,:".contains(previous) {
                        quote = ch
                    } else if ch == "[" || ch == "{" {
                        open += 1
                    } else if ch == "]" || ch == "}" {
                        open -= 1
                    }
                    previous = ch
                }
            }
        }

        func flow(_ rest: inout Substring, level: Int) throws -> Any {
            guard level <= Parser.deepest else { throw failure("lists and maps are nested too deeply") }
            func skip() { rest = rest.drop { $0 == " " } }
            skip()
            guard let first = rest.first else { throw failure("an inline list or map is not complete") }
            if first == "[" {
                rest.removeFirst()
                var list: [Any] = []
                while true {
                    skip()
                    if rest.first == "]" { rest.removeFirst(); return list }
                    list.append(try flow(&rest, level: level + 1))
                    skip()
                    if rest.first == "," { rest.removeFirst() } else if rest.first != "]" { throw failure("expected ',' or ']'") }
                }
            }
            if first == "{" {
                rest.removeFirst()
                var map: [String: Any] = [:]
                while true {
                    skip()
                    if rest.first == "}" { rest.removeFirst(); return map }
                    let key = try flowText(&rest, isKey: true)
                    skip()
                    guard rest.first == ":" else { throw failure("expected ':' in an inline map") }
                    rest.removeFirst()
                    skip()
                    guard map[key.text] == nil else { throw failure("the key '\(key.text)' appears twice") }
                    map[key.text] = rest.first == "," || rest.first == "}" ? NSNull() : try flow(&rest, level: level + 1)
                    skip()
                    if rest.first == "," { rest.removeFirst() } else if rest.first != "}" { throw failure("expected ',' or '}'") }
                }
            }
            let item = try flowText(&rest, isKey: false)
            return item.isQuoted ? item.text : Parser.plain(item.text)
        }

        private func flowText(_ rest: inout Substring, isKey: Bool) throws -> (text: String, isQuoted: Bool) {
            if let quote = rest.first, quote == "\"" || quote == "'" {
                guard let close = Parser.closingQuote(rest, from: rest.startIndex) else { throw failure("a quoted text is not closed") }
                let text = String(rest[...close])
                rest = rest[rest.index(after: close)...]
                return (try quoted(text), true)
            }
            if let first = rest.first, "&*!".contains(first) { throw failure("anchors, aliases and tags are not supported") }
            var out = ""
            while let ch = rest.first, !",]}[{".contains(ch) {
                if ch == ":" {
                    let next = rest.dropFirst().first
                    if next == nil || next == " " || next == "," || next == "}" {
                        if isKey { break }
                        throw failure("a map inside a list needs braces")
                    }
                }
                out.append(ch)
                rest.removeFirst()
            }
            let text = out.trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty else { throw failure("an inline list or map has an empty entry") }
            return (text, false)
        }

        /// Core schema: null, true/false, integers and decimals; everything else is text. Numbers
        /// that JSON could not hold exactly (leading zeros, too many digits) stay text.
        static func plain(_ text: String) -> Any {
            switch text {
            case "null", "Null", "NULL", "~": return NSNull()
            case "true", "True", "TRUE": return true
            case "false", "False", "FALSE": return false
            default: break
            }
            if text.range(of: #"^-?(0|[1-9][0-9]*)$"#, options: .regularExpression) != nil, let number = Int64(text) {
                return NSNumber(value: number)
            }
            if text.range(of: #"^-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][-+]?[0-9]+)?$"#, options: .regularExpression) != nil,
               text.filter(\.isNumber).count <= 15, let number = Double(text), number.isFinite {
                if (1e-100...1e100).contains(abs(number)) {
                    return NSDecimalNumber(string: text, locale: Locale(identifier: "en_US_POSIX"))
                }
                // Decimal numbers end near 1e127; what lies beyond them would become "not a number".
                // A text that is not zero but was read as zero is too small for any number.
                let isZero = text.prefix { $0 != "e" && $0 != "E" }.allSatisfy { "-0.".contains($0) }
                if isZero || number != 0 { return NSNumber(value: isZero ? 0 : number) }
            }
            return text
        }
    }
}
