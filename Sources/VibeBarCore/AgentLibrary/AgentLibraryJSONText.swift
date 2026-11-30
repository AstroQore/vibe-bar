import Foundation

extension AgentLibraryTarget {
    /// The MCP file's owner reads comments in it. Gemini CLI strips `//` and
    /// `/* */` comments from `settings.json` before parsing; it does not
    /// accept trailing commas. Every other JSON file the Library writes is
    /// read as strict JSON by its agent, so a comment there stays an error
    /// (`invalidDocument`) exactly as before.
    var allowsJSONComments: Bool { self == .gemini }
}

/// A preserving editor for the JSON files the Library writes (MCP entries,
/// hooks). It never re-serialises a document: it diffs the decoded value
/// the caller wants against the value the file holds and changes only the
/// text of the members and elements that differ.
///
/// Guarantees:
/// - Every byte outside a touched member stays as it was: other members,
///   key order, indentation, spacing, number and string spellings,
///   comments (where the owning app reads JSONC), a byte-order mark, line
///   endings and the presence or absence of a final newline.
/// - Inside a changed object, existing members keep their order and text;
///   only values that differ are rewritten (recursively), members the
///   desired value no longer has are removed with their line and the comma
///   before them tidied, and new members are appended after the last one
///   in the surrounding style (the last member's indentation, the file's
///   line ending, indentation step and `:` spacing).
/// - A missing path is created as one new member on the nearest existing
///   object. Writing a value the file already holds leaves it
///   byte-identical, and removing a member that was appended restores the
///   original bytes.
/// - The result is decoded again and must mean exactly the desired value,
///   or nothing is returned.
///
/// Limits: text that is not JSON (or JSONC where allowed) is refused
/// (`invalidDocument`), as is editing an object that repeats a key
/// (`ambiguousDefinition`). Comments on their own line above a removed
/// member stay; an empty object written across lines (`{\n}`) comes back
/// as `{}` after one member is added and removed again; an object that
/// becomes empty is left as `{}` rather than removed.
struct AgentLibraryJSONText {
    static let bomBytes: [UInt8] = [0xEF, 0xBB, 0xBF]
    let bom: Bool
    /// The file's text without a byte-order mark.
    let text: [UInt8]
    let value: [String: AgentLibraryValue]
    let allowComments: Bool

    init(_ data: Data, allowComments: Bool) throws {
        var bytes = [UInt8](data)
        bom = bytes.starts(with: Self.bomBytes)
        if bom { bytes.removeFirst(Self.bomBytes.count) }
        guard let blanked = Self.blankComments(bytes, allowComments: allowComments),
              let decoded = try? JSONDecoder().decode([String: AgentLibraryValue].self, from: Data(blanked)) else {
            throw AgentLibraryError.invalidDocument
        }
        text = bytes
        value = decoded
        self.allowComments = allowComments
    }

    /// The file holding `desired`, changed only where it differs.
    func patched(_ desired: [String: AgentLibraryValue]) throws -> Data {
        if desired == value { return Data((bom ? Self.bomBytes : []) + text) }
        guard let blanked = Self.blankComments(text, allowComments: allowComments) else {
            throw AgentLibraryError.invalidDocument
        }
        var parser = Parser(bytes: blanked)
        let root = try parser.document()
        let style = Style(text: text, root: root, allowComments: allowComments)
        let editor = Editor(style: style)
        let rewritten = try editor.rewrite(root, in: text, old: .object(value), new: .object(desired))
        let output = (bom ? Self.bomBytes : []) + Array(text[..<root.start]) + rewritten + Array(text[root.end...])
        let check = try AgentLibraryJSONText(Data(output), allowComments: allowComments)
        guard Self.equivalent(.object(check.value), .object(desired)) else { throw AgentLibraryError.invalidDocument }
        return Data(output)
    }

    /// A new file: two-space indentation, `\n` line endings, a final newline.
    static func render(_ desired: [String: AgentLibraryValue]) throws -> Data {
        let editor = Editor(style: .fresh)
        return Data(try editor.render(.object(desired), indent: []) + [0x0A])
    }

    /// Equality with numbers compared by value, so a re-read `1` and `1.0`
    /// (which the decoder may tell apart) agree.
    static func equivalent(_ left: AgentLibraryValue, _ right: AgentLibraryValue) -> Bool {
        func number(_ value: AgentLibraryValue) -> Double? {
            switch value {
            case .integer(let v): Double(v)
            case .unsignedInteger(let v): Double(v)
            case .number(let v): v
            default: nil
            }
        }
        switch (left, right) {
        case (.object(let l), .object(let r)):
            return l.count == r.count && l.allSatisfy { key, value in r[key].map { equivalent(value, $0) } ?? false }
        case (.array(let l), .array(let r)):
            return l.count == r.count && zip(l, r).allSatisfy { equivalent($0, $1) }
        default:
            if let l = number(left), let r = number(right) { return l == r }
            return left == right
        }
    }

    // MARK: Comments

    /// A copy with every comment turned to spaces (line breaks kept), so
    /// offsets match the original. Without `allowComments` the text is
    /// returned as it is and a comment fails to decode. Nil for a block
    /// comment that never closes.
    static func blankComments(_ bytes: [UInt8], allowComments: Bool) -> [UInt8]? {
        guard allowComments else { return bytes }
        var b = bytes
        var i = 0
        var inString = false
        while i < b.count {
            let c = b[i]
            if inString {
                if c == UInt8(ascii: "\\") { i += 2; continue }
                if c == UInt8(ascii: "\"") { inString = false }
                i += 1
                continue
            }
            if c == UInt8(ascii: "\"") { inString = true; i += 1; continue }
            if c == UInt8(ascii: "/"), i + 1 < b.count, b[i + 1] == UInt8(ascii: "/") {
                while i < b.count, b[i] != 0x0A, b[i] != 0x0D { b[i] = 0x20; i += 1 }
                continue
            }
            if c == UInt8(ascii: "/"), i + 1 < b.count, b[i + 1] == UInt8(ascii: "*") {
                var j = i + 2
                while j + 1 < b.count, !(b[j] == UInt8(ascii: "*") && b[j + 1] == UInt8(ascii: "/")) { j += 1 }
                guard j + 1 < b.count else { return nil }
                for k in i...(j + 1) where b[k] != 0x0A && b[k] != 0x0D { b[k] = 0x20 }
                i = j + 2
                continue
            }
            i += 1
        }
        return b
    }

    // MARK: Structure

    struct Node {
        enum Kind { case object, array, scalar }
        var kind: Kind
        var start: Int
        var end: Int
        var items: [Item] = []
    }
    struct Item {
        /// Members only; nil for array elements.
        var key: String?
        var start: Int
        var keyEnd: Int
        var value: Node
        /// The comma after the value, if any.
        var comma: Int?
        var end: Int { value.end }
    }

    /// A strict JSON parser over comment-blanked bytes that records offsets.
    struct Parser {
        let bytes: [UInt8]
        var index = 0
        var depth = 0

        init(bytes: [UInt8]) { self.bytes = bytes }

        mutating func document() throws -> Node {
            skipSpace()
            let root = try value()
            guard root.kind == .object else { throw AgentLibraryError.invalidDocument }
            skipSpace()
            guard index == bytes.count else { throw AgentLibraryError.invalidDocument }
            return root
        }

        /// A single container that fills `bytes` exactly.
        mutating func container() throws -> Node {
            let node = try value()
            guard node.kind != .scalar, index == bytes.count else { throw AgentLibraryError.invalidDocument }
            return node
        }

        static func isSpace(_ c: UInt8) -> Bool { c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D }
        mutating func skipSpace() { while index < bytes.count, Self.isSpace(bytes[index]) { index += 1 } }

        mutating func value() throws -> Node {
            guard index < bytes.count else { throw AgentLibraryError.invalidDocument }
            let start = index
            switch bytes[index] {
            case UInt8(ascii: "{"), UInt8(ascii: "["):
                let isObject = bytes[index] == UInt8(ascii: "{")
                let close = isObject ? UInt8(ascii: "}") : UInt8(ascii: "]")
                depth += 1
                guard depth <= 512 else { throw AgentLibraryError.invalidDocument }
                defer { depth -= 1 }
                index += 1
                var items: [Item] = []
                skipSpace()
                if index < bytes.count, bytes[index] == close {
                    index += 1
                    return Node(kind: isObject ? .object : .array, start: start, end: index)
                }
                while true {
                    skipSpace()
                    let itemStart = index
                    var key: String?
                    var keyEnd = index
                    if isObject {
                        guard index < bytes.count, bytes[index] == UInt8(ascii: "\"") else { throw AgentLibraryError.invalidDocument }
                        try string()
                        keyEnd = index
                        key = try Self.decodeString(bytes, itemStart..<keyEnd)
                        skipSpace()
                        guard index < bytes.count, bytes[index] == UInt8(ascii: ":") else { throw AgentLibraryError.invalidDocument }
                        index += 1
                        skipSpace()
                    }
                    let child = try value()
                    skipSpace()
                    guard index < bytes.count else { throw AgentLibraryError.invalidDocument }
                    if bytes[index] == UInt8(ascii: ",") {
                        items.append(Item(key: key, start: itemStart, keyEnd: keyEnd, value: child, comma: index))
                        index += 1
                        continue
                    }
                    guard bytes[index] == close else { throw AgentLibraryError.invalidDocument }
                    items.append(Item(key: key, start: itemStart, keyEnd: keyEnd, value: child, comma: nil))
                    index += 1
                    return Node(kind: isObject ? .object : .array, start: start, end: index, items: items)
                }
            case UInt8(ascii: "\""):
                try string()
            case UInt8(ascii: "t"): try literal("true")
            case UInt8(ascii: "f"): try literal("false")
            case UInt8(ascii: "n"): try literal("null")
            case UInt8(ascii: "-"), UInt8(ascii: "0")...UInt8(ascii: "9"):
                try number()
            default:
                throw AgentLibraryError.invalidDocument
            }
            return Node(kind: .scalar, start: start, end: index)
        }

        mutating func string() throws {
            index += 1
            while index < bytes.count {
                let c = bytes[index]
                if c == UInt8(ascii: "\"") { index += 1; return }
                if c < 0x20 { throw AgentLibraryError.invalidDocument }
                index += c == UInt8(ascii: "\\") ? 2 : 1
            }
            throw AgentLibraryError.invalidDocument
        }
        mutating func literal(_ word: String) throws {
            let w = Array(word.utf8)
            guard index + w.count <= bytes.count, Array(bytes[index..<(index + w.count)]) == w else {
                throw AgentLibraryError.invalidDocument
            }
            index += w.count
        }
        mutating func number() throws {
            let start = index
            while index < bytes.count,
                  bytes[index] == UInt8(ascii: "-") || bytes[index] == UInt8(ascii: "+")
                    || bytes[index] == UInt8(ascii: ".") || bytes[index] == UInt8(ascii: "e") || bytes[index] == UInt8(ascii: "E")
                    || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(bytes[index]) {
                index += 1
            }
            guard index > start else { throw AgentLibraryError.invalidDocument }
        }
        static func decodeString(_ bytes: [UInt8], _ range: Range<Int>) throws -> String {
            let inner = bytes[(range.lowerBound + 1)..<(range.upperBound - 1)]
            if !inner.contains(UInt8(ascii: "\\")) {
                guard let text = String(bytes: inner, encoding: .utf8) else { throw AgentLibraryError.invalidDocument }
                return text
            }
            guard let text = try? JSONDecoder().decode(String.self, from: Data(bytes[range])) else {
                throw AgentLibraryError.invalidDocument
            }
            return text
        }
    }

    // MARK: Style

    /// How the file writes what the editor adds.
    struct Style {
        var newline: [UInt8] = [0x0A]
        var unit: [UInt8] = [0x20, 0x20]
        var colon: [UInt8] = Array(": ".utf8)
        var asciiOnly = false
        var pretty = true
        var allowComments = false

        static let fresh = Style()

        init() {}
        init(text: [UInt8], root: Node, allowComments: Bool) {
            self.allowComments = allowComments
            if let lf = text.firstIndex(of: 0x0A) {
                newline = lf > 0 && text[lf - 1] == 0x0D ? [0x0D, 0x0A] : [0x0A]
            }
            pretty = text[root.start..<root.end].contains(0x0A)
            let base = Editor.lineIndent(text, root.start)
            if let member = root.items.first(where: { Editor.aloneStart(text, $0.start) != nil }),
               let start = Editor.aloneStart(text, member.start) {
                let indent = Array(text[start..<member.start])
                if indent.count > base.count, indent.starts(with: base) { unit = Array(indent[base.count...]) }
            } else if let tab = Self.firstIndent(text) {
                unit = tab
            }
            if let first = root.items.first, first.keyEnd < first.value.start {
                let between = text[first.keyEnd..<first.value.start]
                if between.allSatisfy({ $0 == 0x20 || $0 == 0x09 || $0 == UInt8(ascii: ":") }),
                   between.filter({ $0 == UInt8(ascii: ":") }).count == 1 {
                    colon = Array(between)
                }
            }
            asciiOnly = !text.contains(where: { $0 >= 0x80 }) && Self.hasNonASCIIEscape(text)
        }
        /// The indentation of the first indented line, for a file whose root
        /// has no member on a line of its own.
        static func firstIndent(_ text: [UInt8]) -> [UInt8]? {
            var i = 0
            while let lf = text[i...].firstIndex(of: 0x0A) {
                var j = lf + 1
                while j < text.count, text[j] == 0x20 || text[j] == 0x09 { j += 1 }
                if j > lf + 1, j < text.count, text[j] != 0x0A, text[j] != 0x0D { return Array(text[(lf + 1)..<j]) }
                i = lf + 1
            }
            return nil
        }
        /// A `\u` escape of a character above U+007F: a file written with
        /// ASCII-only output (Python's default), whose new strings follow suit.
        static func hasNonASCIIEscape(_ text: [UInt8]) -> Bool {
            var i = 0
            while i + 5 < text.count {
                if text[i] == UInt8(ascii: "\\") {
                    if text[i + 1] == UInt8(ascii: "u"),
                       let hex = String(bytes: text[(i + 2)..<(i + 6)], encoding: .ascii), let code = UInt32(hex, radix: 16),
                       code >= 0x80 { return true }
                    i += 2
                    continue
                }
                i += 1
            }
            return false
        }
    }

    // MARK: Editing

    struct Editor {
        let style: Style

        /// Member order for keys the editor adds, so a new entry reads the
        /// way its agent writes one; other keys follow alphabetically.
        static let keyOrder = ["version", "name", "type", "transport", "command", "args", "env", "cwd", "url", "httpUrl",
                               "serverUrl", "headers", "http_headers", "matcher", "hooks", "timeout"]
        static func ordered(_ keys: [String]) -> [String] {
            keys.sorted { a, b in
                let x = keyOrder.firstIndex(of: a) ?? keyOrder.count
                let y = keyOrder.firstIndex(of: b) ?? keyOrder.count
                return x != y ? x < y : a < b
            }
        }

        static func isBlank(_ c: UInt8) -> Bool { c == 0x20 || c == 0x09 }
        /// The spaces and tabs that start the line holding `position`.
        static func lineIndent(_ text: [UInt8], _ position: Int) -> [UInt8] {
            var start = position
            while start > 0, text[start - 1] != 0x0A { start -= 1 }
            var end = start
            while end < text.count, isBlank(text[end]) { end += 1 }
            return Array(text[start..<end])
        }
        /// The start of the line holding `position` when only spaces and tabs
        /// precede it there; nil when it shares its line with earlier text.
        static func aloneStart(_ text: [UInt8], _ position: Int) -> Int? {
            var i = position
            while i > 0, isBlank(text[i - 1]) { i -= 1 }
            guard i > 0, text[i - 1] == 0x0A else { return nil }
            return i
        }
        /// Past the line break ending the line at `from`, when the rest of
        /// that line is only spaces, tabs and comments that end on it.
        func restOfLine(_ text: [UInt8], from: Int) -> Int? {
            var j = from
            while j < text.count {
                let c = text[j]
                if Self.isBlank(c) { j += 1; continue }
                if c == 0x0D, j + 1 < text.count, text[j + 1] == 0x0A { return j + 2 }
                if c == 0x0A { return j + 1 }
                if style.allowComments, c == UInt8(ascii: "/"), j + 1 < text.count {
                    if text[j + 1] == UInt8(ascii: "/") {
                        while j < text.count, text[j] != 0x0A, text[j] != 0x0D { j += 1 }
                        continue
                    }
                    if text[j + 1] == UInt8(ascii: "*") {
                        var k = j + 2
                        while k + 1 < text.count, !(text[k] == UInt8(ascii: "*") && text[k + 1] == UInt8(ascii: "/")) {
                            if text[k] == 0x0A { return nil }
                            k += 1
                        }
                        guard k + 1 < text.count else { return nil }
                        j = k + 2
                        continue
                    }
                }
                return nil
            }
            return nil
        }
        /// The line break position (before `\r\n` / `\n`) ending the line at
        /// `from`, when only spaces, tabs and comments lie between.
        func lineBreak(_ text: [UInt8], from: Int) -> Int? {
            guard let past = restOfLine(text, from: from) else { return nil }
            return past - (text[past - 1] == 0x0A && past >= 2 && text[past - 2] == 0x0D ? 2 : 1)
        }

        func parse(_ local: [UInt8]) throws -> Node {
            guard let blanked = AgentLibraryJSONText.blankComments(local, allowComments: style.allowComments) else {
                throw AgentLibraryError.invalidDocument
            }
            var parser = Parser(bytes: blanked)
            return try parser.container()
        }

        /// New text for `node` (whose offsets index `source`) holding `new`.
        func rewrite(_ node: Node, in source: [UInt8], old: AgentLibraryValue, new: AgentLibraryValue) throws -> [UInt8] {
            if old == new { return Array(source[node.start..<node.end]) }
            let base = Self.lineIndent(source, node.start)
            switch (node.kind, old, new) {
            case (.object, .object(let before), .object(let after)):
                let keys = node.items.compactMap(\.key)
                guard Set(keys).count == keys.count else { throw AgentLibraryError.ambiguousDefinition }
                var local = Array(source[node.start..<node.end])
                for item in node.items.reversed() {
                    guard let key = item.key, let was = before[key], let wanted = after[key], was != wanted else { continue }
                    let replacement = try rewrite(item.value, in: source, old: was, new: wanted)
                    local.replaceSubrange((item.value.start - node.start)..<(item.value.end - node.start), with: replacement)
                }
                for key in keys.reversed() where after[key] == nil {
                    let container = try parse(local)
                    guard let index = container.items.firstIndex(where: { $0.key == key }) else { throw AgentLibraryError.invalidDocument }
                    local = delete(local, container, index)
                }
                for key in Self.ordered(after.keys.filter { before[$0] == nil }) {
                    let container = try parse(local)
                    let value = after[key]!
                    local = try insert(local, container, at: container.items.count, base: base) { indent in
                        try self.string(key) + self.style.colon + self.render(value, indent: indent)
                    }
                }
                return local
            case (.array, .array(let before), .array(let after)):
                var prefix = 0
                while prefix < min(before.count, after.count), before[prefix] == after[prefix] { prefix += 1 }
                var suffix = 0
                while suffix < min(before.count, after.count) - prefix,
                      before[before.count - 1 - suffix] == after[after.count - 1 - suffix] { suffix += 1 }
                let oldMiddle = before.count - suffix - prefix
                let newMiddle = after.count - suffix - prefix
                let pairs = min(oldMiddle, newMiddle)
                var local = Array(source[node.start..<node.end])
                for offset in (0..<pairs).reversed() {
                    let index = prefix + offset
                    let item = node.items[index]
                    let replacement = try rewrite(item.value, in: source, old: before[index], new: after[index])
                    local.replaceSubrange((item.value.start - node.start)..<(item.value.end - node.start), with: replacement)
                }
                for index in ((prefix + pairs)..<(prefix + oldMiddle)).reversed() {
                    local = delete(local, try parse(local), index)
                }
                for offset in 0..<(newMiddle - pairs) {
                    let index = prefix + pairs + offset
                    let value = after[index]
                    local = try insert(local, try parse(local), at: index, base: base) { indent in
                        try self.render(value, indent: indent)
                    }
                }
                return local
            default:
                return try render(new, indent: base)
            }
        }

        /// `local` without item `index`: its own lines when it has them to
        /// itself (with a comment after it on its last line), and the comma
        /// that separated it.
        func delete(_ local: [UInt8], _ container: Node, _ index: Int) -> [UInt8] {
            let item = container.items[index]
            let isLast = index == container.items.count - 1
            let previousComma = index > 0 ? container.items[index - 1].comma : nil
            let after = item.comma.map { $0 + 1 } ?? item.end
            var ranges: [Range<Int>] = []
            if let lineStart = Self.aloneStart(local, item.start), let lineEnd = restOfLine(local, from: after) {
                ranges.append(lineStart..<lineEnd)
                if isLast, let comma = previousComma { ranges.append(comma..<(comma + 1)) }
            } else if isLast {
                ranges.append((previousComma ?? item.start)..<item.end)
            } else {
                var end = after
                while end < local.count, Self.isBlank(local[end]) { end += 1 }
                ranges.append(item.start..<end)
            }
            var out = local
            for range in ranges.sorted(by: { $0.lowerBound > $1.lowerBound }) { out.removeSubrange(range) }
            if container.items.count == 1, out.count >= 2,
               out[1..<(out.count - 1)].allSatisfy(Parser.isSpace) {
                out = [out[0], out[out.count - 1]]
            }
            return out
        }

        /// `local` with a new item before item `index` (or after the last),
        /// written the way its neighbours are. `render` gets the item's
        /// indentation.
        func insert(_ local: [UInt8], _ container: Node, at index: Int, base: [UInt8],
                    _ render: ([UInt8]) throws -> [UInt8]) throws -> [UInt8] {
            let open = local[0], close = local[local.count - 1]
            let interior = local[1..<(local.count - 1)]
            let comma = [UInt8(ascii: ",")]
            var out = local
            if container.items.isEmpty {
                let child = base + style.unit
                if interior.allSatisfy(Parser.isSpace) {
                    if style.pretty || interior.contains(0x0A) {
                        return [open] + style.newline + child + (try render(child)) + style.newline + base + [close]
                    }
                    return [open] + (try render(base)) + [close]
                }
                // Only comments inside: they stay where they are and the item
                // gets a line of its own after them, with the closing bracket
                // on the next line, so no comment shares a line with either
                // (a `//` comment would run on into the bracket, and removing
                // the item would take a comment on its line with it).
                let close = out.count - 1
                var lineEnd = close
                while lineEnd > 1, Self.isBlank(out[lineEnd - 1]) { lineEnd -= 1 }
                if out[lineEnd - 1] == 0x0A {
                    out.insert(contentsOf: child + (try render(child)) + style.newline, at: lineEnd)
                } else {
                    out.replaceSubrange(lineEnd..<close, with: style.newline + child + (try render(child)) + style.newline + base)
                }
                return out
            }
            let multiline = interior.contains(0x0A)
            if index == container.items.count {
                let last = container.items[index - 1]
                if multiline, let lineStart = Self.aloneStart(local, last.start) {
                    let indent = Array(local[lineStart..<last.start])
                    if let breakAt = lineBreak(local, from: last.end) {
                        out.insert(contentsOf: style.newline + indent + (try render(indent)), at: breakAt)
                        out.insert(contentsOf: comma, at: last.end)
                    } else {
                        out.insert(contentsOf: comma + style.newline + indent + (try render(indent)), at: last.end)
                    }
                } else {
                    out.insert(contentsOf: comma + separator(local, container) + (try render(base + style.unit)), at: last.end)
                }
                return out
            }
            let next = container.items[index]
            if multiline, let lineStart = Self.aloneStart(local, next.start) {
                let indent = Array(local[lineStart..<next.start])
                out.insert(contentsOf: indent + (try render(indent)) + comma + style.newline, at: lineStart)
            } else {
                out.insert(contentsOf: (try render(base + style.unit)) + comma + separator(local, container), at: next.start)
            }
            return out
        }

        /// What follows a comma between two items on one line.
        func separator(_ local: [UInt8], _ container: Node) -> [UInt8] {
            if container.items.count >= 2, let comma = container.items[0].comma {
                let between = Array(local[(comma + 1)..<container.items[1].start])
                if between.allSatisfy(Self.isBlank) { return between }
            }
            return style.colon.last == 0x20 ? [0x20] : []
        }

        // MARK: Rendering

        func render(_ value: AgentLibraryValue, indent: [UInt8]) throws -> [UInt8] {
            switch value {
            case .string(let text): return try string(text)
            case .integer(let number): return Array(String(number).utf8)
            case .unsignedInteger(let number): return Array(String(number).utf8)
            case .number(let number):
                guard number.isFinite, let data = try? JSONEncoder().encode(number) else { throw AgentLibraryError.invalidDefinition }
                return [UInt8](data)
            case .bool(let flag): return Array((flag ? "true" : "false").utf8)
            case .null: return Array("null".utf8)
            case .opaqueTOML: throw AgentLibraryError.unsupportedConversion
            case .array(let values):
                if values.isEmpty { return Array("[]".utf8) }
                guard style.pretty else {
                    return Array("[".utf8) + (try values.map { try render($0, indent: indent) })
                        .joined(separator: Array(",".utf8) + (style.colon.last == 0x20 ? [0x20] : [])) + Array("]".utf8)
                }
                let child = indent + style.unit
                let lines = try values.map { child + (try render($0, indent: child)) }
                return Array("[".utf8) + style.newline + lines.joined(separator: Array(",".utf8) + style.newline)
                    + style.newline + indent + Array("]".utf8)
            case .object(let members):
                if members.isEmpty { return Array("{}".utf8) }
                let keys = Self.ordered(Array(members.keys))
                guard style.pretty else {
                    return Array("{".utf8) + (try keys.map { try string($0) + style.colon + (try render(members[$0]!, indent: indent)) })
                        .joined(separator: Array(",".utf8) + (style.colon.last == 0x20 ? [0x20] : [])) + Array("}".utf8)
                }
                let child = indent + style.unit
                let lines = try keys.map { child + (try string($0)) + style.colon + (try render(members[$0]!, indent: child)) }
                return Array("{".utf8) + style.newline + lines.joined(separator: Array(",".utf8) + style.newline)
                    + style.newline + indent + Array("}".utf8)
            }
        }

        /// A JSON string: `"` `\` and control characters escaped, `/` kept,
        /// other characters written as they are (or as `\u` escapes in a file
        /// that keeps to ASCII).
        func string(_ text: String) throws -> [UInt8] {
            var out = "\""
            for scalar in text.unicodeScalars {
                switch scalar {
                case "\"": out += "\\\""
                case "\\": out += "\\\\"
                case "\n": out += "\\n"
                case "\r": out += "\\r"
                case "\t": out += "\\t"
                case "\u{08}": out += "\\b"
                case "\u{0C}": out += "\\f"
                default:
                    if scalar.value < 0x20 || (style.asciiOnly && scalar.value >= 0x80) {
                        for unit in String(scalar).utf16 { out += String(format: "\\u%04x", unit) }
                    } else {
                        out.unicodeScalars.append(scalar)
                    }
                }
            }
            return Array((out + "\"").utf8)
        }
    }
}
