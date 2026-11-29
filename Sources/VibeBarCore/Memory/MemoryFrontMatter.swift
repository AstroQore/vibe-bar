import Foundation

/// One front-matter value, as far as the engine's minimal YAML reader goes.
///
/// The reader understands exactly what format 2 needs — scalars, quoted
/// strings, inline and block lists, booleans — and nothing more. Anything
/// else (a block scalar, a nested map, a flow map, a malformed quote) is kept
/// as `.raw` with its original text, so a note the user wrote with YAML this
/// reader does not speak survives every engine write byte for byte.
public enum MemoryYAMLValue: Equatable, Sendable {
    case string(String)
    case bool(Bool)
    case list([String])
    case null
    /// The original text of a value this reader does not interpret.
    case raw(String)

    public var stringValue: String? {
        if case let .string(value) = self { return value }
        return nil
    }

    public var listValue: [String]? {
        switch self {
        case let .list(items): return items
        case let .string(value) where !value.isEmpty: return [value]
        default: return nil
        }
    }

    public var boolValue: Bool? {
        switch self {
        case let .bool(value): return value
        case let .string(value):
            switch value.lowercased() {
            case "true", "yes": return true
            case "false", "no": return false
            default: return nil
            }
        default: return nil
        }
    }
}

/// A Markdown note split into its front matter and body, editable one key at
/// a time without disturbing anything else.
///
/// Round-trip fidelity is the whole design: `render()` on an unmodified
/// document returns the input exactly, and `setting(_:to:)` replaces only the
/// lines of the key it names. Unknown keys, comments, key order, quote styles,
/// CRLF line endings and lines this reader could not parse stay as they were
/// (`docs/memory-engine.md` § 3 principle "the user's edits win").
public struct MemoryNoteDocument: Sendable, Equatable {
    public enum QuoteStyle: Sendable, Equatable { case plain, single, double }

    public struct Field: Sendable, Equatable {
        public let key: String
        public let value: MemoryYAMLValue
        /// Front-matter line indices this key occupies (its own line plus any
        /// block continuation).
        public let lines: Range<Int>
        public let quoteStyle: QuoteStyle
        public let isBlockList: Bool
        public let blockIndent: String
    }

    public let hasFrontMatter: Bool
    /// Everything before the first front-matter line: an optional BOM and the
    /// opening `---` with its newline.
    private var head: String
    /// Front-matter lines without their `\n`; a CRLF file keeps its `\r`.
    private var rawLines: [String]
    /// The closing delimiter line and everything after it.
    private var tail: String
    public private(set) var fields: [Field]
    /// Front-matter lines that are neither a key, a continuation, a comment
    /// nor blank. Preserved; reported as `unparsedFrontMatter`.
    public private(set) var unparsedLineCount: Int
    public let usesCRLF: Bool
    /// The Markdown after the front matter (or the whole text without one).
    public let body: String

    // MARK: Parsing

    public init(text: String) {
        let crlf = text.contains("\r\n")
        usesCRLF = crlf
        var scalars = Substring(text)
        var bom = ""
        if scalars.hasPrefix("\u{FEFF}") {
            bom = "\u{FEFF}"
            scalars = scalars.dropFirst()
        }
        // `components(separatedBy:)` splits on the `\n` code unit; Swift's
        // `split` would not, because `\r\n` is a single `Character`.
        let allLines = String(scalars).components(separatedBy: "\n")
        func stripped(_ line: String) -> String {
            line.hasSuffix("\r") ? String(line.dropLast()) : line
        }
        // A delimiter starts in column 0 (trailing blanks allowed): an
        // indented `---` or `...` is content, e.g. inside a block scalar.
        func delimiter(_ line: String) -> String {
            var text = Substring(stripped(line))
            while let last = text.last, last == " " || last == "\t" { text = text.dropLast() }
            return String(text)
        }
        guard allLines.count >= 2,
              delimiter(allLines[0]) == "---",
              let closing = allLines.indices.dropFirst().first(where: {
                  let marker = delimiter(allLines[$0])
                  return marker == "---" || marker == "..."
              })
        else {
            hasFrontMatter = false
            head = ""
            rawLines = []
            tail = text
            fields = []
            unparsedLineCount = 0
            body = text
            return
        }
        hasFrontMatter = true
        head = bom + allLines[0] + "\n"
        rawLines = Array(allLines[1..<closing])
        tail = allLines[closing...].joined(separator: "\n")
        let afterClosing = allLines.index(after: closing)
        body = afterClosing < allLines.count ? allLines[afterClosing...].joined(separator: "\n") : ""
        let parsed = Self.parseFields(rawLines.map(stripped))
        fields = parsed.fields
        unparsedLineCount = parsed.unparsed
    }

    public func value(_ key: String) -> MemoryYAMLValue? {
        fields.first { $0.key == key }?.value
    }

    public func string(_ key: String) -> String? {
        guard let value = value(key) else { return nil }
        switch value {
        case let .string(text): return text
        case let .bool(flag): return flag ? "true" : "false"
        default: return nil
        }
    }

    public var keys: [String] { fields.map(\.key) }

    public var duplicateKeys: [String] {
        var seen = Set<String>()
        var duplicates: [String] = []
        for field in fields where !seen.insert(field.key).inserted { duplicates.append(field.key) }
        return duplicates
    }

    // MARK: Rendering

    public func render() -> String {
        guard hasFrontMatter else { return tail }
        var out = head
        for line in rawLines { out += line + "\n" }
        out += tail
        return out
    }

    /// A copy with `key` set to `value`. An existing key keeps its position
    /// and, for a scalar, its quote style; a new key is appended at the end
    /// of the front matter. No other line changes.
    public func setting(_ key: String, to value: MemoryYAMLValue) -> MemoryNoteDocument {
        var copy = self
        if !copy.hasFrontMatter {
            // A note without front matter gains one. Only the engine's own
            // tool calls reach here, and only on a note the caller named.
            let newline = usesCRLF ? "\r\n" : "\n"
            let text = "---" + newline + "---" + newline + tail
            copy = MemoryNoteDocument(text: text)
        }
        let existing = copy.fields.first { $0.key == key }
        let rendered = Self.renderLines(
            key: key,
            value: value,
            quoteStyle: existing?.quoteStyle,
            blockIndent: existing.flatMap { $0.isBlockList ? $0.blockIndent : nil }
        ).map { copy.usesCRLF ? $0 + "\r" : $0 }
        if let existing {
            copy.rawLines.replaceSubrange(existing.lines, with: rendered)
        } else {
            // Append after the last non-blank line so a trailing blank line
            // the user kept stays trailing.
            var insertAt = copy.rawLines.count
            while insertAt > 0,
                  copy.rawLines[insertAt - 1].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                insertAt -= 1
            }
            copy.rawLines.insert(contentsOf: rendered, at: insertAt)
        }
        let parsed = Self.parseFields(copy.rawLines.map { $0.hasSuffix("\r") ? String($0.dropLast()) : $0 })
        copy.fields = parsed.fields
        copy.unparsedLineCount = parsed.unparsed
        return copy
    }

    public func setting(_ updates: [(String, MemoryYAMLValue)]) -> MemoryNoteDocument {
        updates.reduce(self) { $0.setting($1.0, to: $1.1) }
    }

    /// A brand-new note's text: front matter in the given order, then body.
    public static func compose(fields: [(String, MemoryYAMLValue)], body: String) -> String {
        var lines = ["---"]
        for (key, value) in fields {
            lines += renderLines(key: key, value: value, quoteStyle: nil, blockIndent: nil)
        }
        lines.append("---")
        return lines.joined(separator: "\n") + "\n" + body
    }

    // MARK: Field parsing

    private static let keyPattern = try! NSRegularExpression(
        pattern: #"^([A-Za-z0-9_][A-Za-z0-9_\-\.]*)[ \t]*:(?:[ \t]+(.*)|[ \t]*)$"#
    )

    private static func parseFields(_ lines: [String]) -> (fields: [Field], unparsed: Int) {
        var fields: [Field] = []
        var unparsed = 0
        var index = 0
        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") {
                index += 1
                continue
            }
            let range = NSRange(line.startIndex..., in: line)
            guard !line.hasPrefix(" "), !line.hasPrefix("\t"),
                  let match = keyPattern.firstMatch(in: line, range: range),
                  let keyRange = Range(match.range(at: 1), in: line)
            else {
                unparsed += 1
                index += 1
                continue
            }
            let key = String(line[keyRange])
            let rest = Range(match.range(at: 2), in: line).map { String(line[$0]) } ?? ""
            let restTrimmed = rest.trimmingCharacters(in: .whitespaces)

            // Continuation lines: indented, list items at column 0 that
            // belong to this key, and blank lines between them.
            var end = index + 1
            var continuation: [String] = []
            while end < lines.count {
                let next = lines[end]
                let nextTrimmed = next.trimmingCharacters(in: .whitespaces)
                if next.hasPrefix(" ") || next.hasPrefix("\t") || next.hasPrefix("- ") || next == "-" {
                    continuation.append(next)
                    end += 1
                } else if nextTrimmed.isEmpty {
                    // A run of blank lines belongs to the value when an
                    // indented line follows it (a block scalar's paragraphs).
                    var after = end
                    while after < lines.count, lines[after].trimmingCharacters(in: .whitespaces).isEmpty { after += 1 }
                    guard after < lines.count, lines[after].hasPrefix(" ") || lines[after].hasPrefix("\t") else { break }
                    continuation += lines[end..<after]
                    end = after
                } else {
                    break
                }
            }

            let value: MemoryYAMLValue
            var style = QuoteStyle.plain
            var isBlock = false
            var indent = "  "
            if restTrimmed.isEmpty || (restTrimmed.hasPrefix("#") && !continuation.isEmpty) {
                if continuation.isEmpty {
                    value = .null
                } else if let items = blockList(continuation) {
                    value = .list(items.items)
                    isBlock = true
                    indent = items.indent
                } else {
                    value = .raw(continuation.joined(separator: "\n"))
                }
            } else if restTrimmed.hasPrefix("|") || restTrimmed.hasPrefix(">") {
                value = .raw(([rest] + continuation).joined(separator: "\n"))
            } else if !continuation.isEmpty {
                // A scalar followed by indented lines is a multi-line plain
                // scalar or a structure this reader does not speak.
                value = .raw(([rest] + continuation).joined(separator: "\n"))
            } else {
                let parsed = scalarOrInlineList(restTrimmed)
                value = parsed.value
                style = parsed.style
            }
            fields.append(Field(
                key: key, value: value, lines: index..<end,
                quoteStyle: style, isBlockList: isBlock, blockIndent: indent
            ))
            index = end
        }
        return (fields, unparsed)
    }

    private static func blockList(_ lines: [String]) -> (items: [String], indent: String)? {
        var items: [String] = []
        var indent: String?
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            if trimmed.hasPrefix("#") { continue }
            guard trimmed == "-" || trimmed.hasPrefix("- ") else { return nil }
            if indent == nil {
                indent = String(line.prefix { $0 == " " || $0 == "\t" })
            }
            let itemText = trimmed == "-" ? "" : String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            let parsed = scalarOrInlineList(itemText)
            switch parsed.value {
            case let .string(text): items.append(text)
            case let .bool(flag): items.append(flag ? "true" : "false")
            case .null: items.append("")
            default: return nil
            }
        }
        return (items, indent ?? "  ")
    }

    private static func scalarOrInlineList(_ text: String) -> (value: MemoryYAMLValue, style: QuoteStyle) {
        if text.hasPrefix("[") {
            if let items = inlineList(text) { return (.list(items), .plain) }
            return (.raw(text), .plain)
        }
        if text.hasPrefix("{") { return (.raw(text), .plain) }
        if text.hasPrefix("\"") {
            if let parsed = doubleQuoted(text) { return (.string(parsed), .double) }
            return (.raw(text), .plain)
        }
        if text.hasPrefix("'") {
            if let parsed = singleQuoted(text) { return (.string(parsed), .single) }
            return (.raw(text), .plain)
        }
        var plain = text
        if let commentRange = plain.range(of: " #") {
            plain = String(plain[..<commentRange.lowerBound])
        }
        plain = plain.trimmingCharacters(in: .whitespaces)
        switch plain {
        case "true", "True", "TRUE": return (.bool(true), .plain)
        case "false", "False", "FALSE": return (.bool(false), .plain)
        case "", "~", "null", "Null", "NULL": return (.null, .plain)
        default: return (.string(plain), .plain)
        }
    }

    /// `"…"` with the escapes YAML defines that matter in practice. Anything
    /// after the closing quote other than a comment makes it unparseable.
    private static func doubleQuoted(_ text: String) -> String? {
        var result = ""
        var iterator = text.dropFirst().makeIterator()
        var closed = false
        var remainder = ""
        while let char = iterator.next() {
            if closed {
                remainder.append(char)
                continue
            }
            if char == "\\" {
                guard let escaped = iterator.next() else { return nil }
                switch escaped {
                case "n": result.append("\n")
                case "t": result.append("\t")
                case "\"": result.append("\"")
                case "\\": result.append("\\")
                case "/": result.append("/")
                case "u":
                    var hex = ""
                    for _ in 0..<4 { if let h = iterator.next() { hex.append(h) } }
                    guard let code = UInt32(hex, radix: 16), let scalar = Unicode.Scalar(code) else { return nil }
                    result.unicodeScalars.append(scalar)
                default: return nil
                }
            } else if char == "\"" {
                closed = true
            } else {
                result.append(char)
            }
        }
        guard closed else { return nil }
        let rest = remainder.trimmingCharacters(in: .whitespaces)
        guard rest.isEmpty || rest.hasPrefix("#") else { return nil }
        return result
    }

    private static func singleQuoted(_ text: String) -> String? {
        var result = ""
        let chars = Array(text.dropFirst())
        var index = 0
        while index < chars.count {
            let char = chars[index]
            if char == "'" {
                if index + 1 < chars.count, chars[index + 1] == "'" {
                    result.append("'")
                    index += 2
                    continue
                }
                let rest = String(chars[(index + 1)...]).trimmingCharacters(in: .whitespaces)
                guard rest.isEmpty || rest.hasPrefix("#") else { return nil }
                return result
            }
            result.append(char)
            index += 1
        }
        return nil
    }

    /// `[a, "b, c", 'd']`. Nested brackets inside an unquoted item fail the
    /// parse, which keeps the value raw rather than guessing.
    private static func inlineList(_ text: String) -> [String]? {
        guard let close = text.lastIndex(of: "]") else { return nil }
        let after = text[text.index(after: close)...].trimmingCharacters(in: .whitespaces)
        guard after.isEmpty || after.hasPrefix("#") else { return nil }
        let inner = text[text.index(after: text.startIndex)..<close]
        var items: [String] = []
        var current = ""
        var quote: Character?
        var chars = Array(inner)
        chars.append(",")
        var index = 0
        var sawContent = false
        while index < chars.count {
            let char = chars[index]
            if let open = quote {
                if char == "\\" && open == "\"" && index + 1 < chars.count {
                    current.append(char)
                    current.append(chars[index + 1])
                    index += 2
                    continue
                }
                if char == open {
                    if open == "'" && index + 1 < chars.count && chars[index + 1] == "'" {
                        current.append("''")
                        index += 2
                        continue
                    }
                    quote = nil
                }
                current.append(char)
            } else if char == "\"" || char == "'" {
                quote = char
                current.append(char)
            } else if char == "," {
                let item = current.trimmingCharacters(in: .whitespaces)
                if !item.isEmpty || sawContent {
                    let parsed = scalarOrInlineList(item)
                    switch parsed.value {
                    case let .string(value): items.append(value)
                    case let .bool(flag): items.append(flag ? "true" : "false")
                    case .null: if !item.isEmpty { items.append("") }
                    default: return nil
                    }
                }
                current = ""
                sawContent = true
            } else if char == "[" || char == "]" || char == "{" || char == "}" {
                return nil
            } else {
                current.append(char)
            }
            index += 1
        }
        guard quote == nil else { return nil }
        return items
    }

    // MARK: Value rendering

    static func renderLines(
        key: String,
        value: MemoryYAMLValue,
        quoteStyle: QuoteStyle?,
        blockIndent: String?
    ) -> [String] {
        switch value {
        case let .string(text):
            return ["\(key): \(renderScalar(text, preferred: quoteStyle))"]
        case let .bool(flag):
            return ["\(key): \(flag ? "true" : "false")"]
        case .null:
            return ["\(key):"]
        case let .raw(text):
            let lines = text.components(separatedBy: "\n")
            return ["\(key): \(lines[0])"] + lines.dropFirst()
        case let .list(items):
            if items.isEmpty { return ["\(key): []"] }
            let useBlock = blockIndent != nil || items.contains { $0.count > 40 }
            if useBlock {
                let indent = blockIndent ?? "  "
                return ["\(key):"] + items.map { "\(indent)- \(renderScalar($0, preferred: nil, inList: false))" }
            }
            return ["\(key): [" + items.map { renderScalar($0, preferred: nil, inList: true) }.joined(separator: ", ") + "]"]
        }
    }

    static func renderScalar(_ text: String, preferred: QuoteStyle?, inList: Bool = false) -> String {
        switch preferred {
        case .double?: return doubleQuote(text)
        case .single?: return "'" + text.replacingOccurrences(of: "'", with: "''") + "'"
        default: break
        }
        return isSafePlain(text, inList: inList) ? text : doubleQuote(text)
    }

    static func doubleQuote(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\t": out += "\\t"
            default:
                if scalar.value < 0x20 {
                    out += String(format: "\\u%04X", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out + "\""
    }

    private static let numberPattern = try! NSRegularExpression(pattern: #"^[-+]?(\d[\d_]*)?(\.\d+)?([eE][-+]?\d+)?$"#)

    static func isSafePlain(_ text: String, inList: Bool) -> Bool {
        guard !text.isEmpty,
              text == text.trimmingCharacters(in: .whitespaces),
              let first = text.first,
              !"-?:,[]{}#&*!|>'\"%@`".contains(first),
              !text.contains(": "), !text.hasSuffix(":"), !text.contains(" #"),
              !text.contains("\n"), !text.contains("\t")
        else { return false }
        if inList, text.contains(where: { ",[]{}\"'".contains($0) }) { return false }
        switch text.lowercased() {
        case "true", "false", "yes", "no", "null", "~", "on", "off": return false
        default: break
        }
        let range = NSRange(text.startIndex..., in: text)
        if numberPattern.firstMatch(in: text, range: range) != nil { return false }
        return true
    }
}
