import Foundation

/// A narrow, preserving editor for MCP tables. Unrelated text is never
/// regenerated. Unsupported expressions remain opaque and cannot be changed.
///
/// Only the lines of the touched server change. A changed value is replaced
/// inside its own line, keeping the key as written, its indentation, the
/// spacing around `=` and a trailing comment. New keys go after the table's
/// last assignment, new servers after the last MCP table (or at the end of
/// the file), each in the shape the agent writes itself: bare keys where
/// TOML allows them, its usual key order, string maps as their own
/// `[…env]`-style sub-table, a blank line between tables. Removing a table
/// takes its header, its assignments and the blank line that separated it,
/// so adding a server and removing it again gives back the original bytes;
/// comments outside the table stay. A byte-order mark and CRLF line endings
/// (when every line break is one) are kept; a file without a final newline
/// gets none.
struct AgentLibraryTOML {
    struct Assignment {
        let key: String
        let value: AgentLibraryValue
        let range: Range<Int>
        let comment: String
        /// The first line up to the value: indentation, the key as written,
        /// `=` and the spaces after it.
        let prefix: String
        /// The last line after the value: spaces, a comment, a `\r`.
        let suffix: String
        let indent: String
    }
    struct Table {
        let path: [String]
        let range: Range<Int>
        let assignments: [String: Assignment]
        /// One past the header or the last assignment line; comments and
        /// blank lines after it are not the table's.
        let contentEnd: Int
    }
    let lines: [String]
    let tables: [Table]
    let entries: [String: [String: AgentLibraryValue]]
    /// Array-table mode (Vibe): every `[[mcp_servers]]` element is a table
    /// group keyed `#<index>`, named by its own `name` assignment, with its
    /// `[mcp_servers.<key>]` sub-tables attached to the element above them.
    let arrayTables: Bool
    /// Array-table mode: server name → element key.
    let elementKeys: [String: String]
    let bom: Bool
    /// Every line break is `\r\n`: lines are edited without the `\r` and
    /// written back with it.
    let crlf: Bool

    static let blank = CharacterSet(charactersIn: " \t\r")

    init(_ data: Data?, arrayTables: Bool = false) throws {
        var bytes = [UInt8](data ?? Data())
        let bom = bytes.starts(with: [0xEF, 0xBB, 0xBF])
        if bom { bytes.removeFirst(3) }
        let breaks = bytes.filter { $0 == 0x0A }.count
        let crlf = breaks > 0 && zip(bytes, bytes.dropFirst()).filter { $0 == 0x0D && $1 == 0x0A }.count == breaks
        guard var text = String(bytes: bytes, encoding: .utf8) else { throw AgentLibraryError.invalidDocument }
        if crlf { text = text.replacingOccurrences(of: "\r\n", with: "\n") }
        let lines = text.components(separatedBy: "\n")
        var headers: [(Int, [String])] = []
        var elementCount = 0
        var multiline: String?
        for (index, line) in lines.enumerated() {
            if let active = multiline {
                if Self.markerCount(active, in: line) % 2 == 1 { multiline = nil }
                continue
            }
            let content = Self.withoutComment(line).trimmingCharacters(in: Self.blank)
            for marker in ["\"\"\"", "'''"] where Self.markerCount(marker, in: content) % 2 == 1 {
                multiline = marker
            }
            if content.hasPrefix("[") {
                guard content.hasSuffix("]") else { throw AgentLibraryError.unsupportedTOML }
                let isArray = content.hasPrefix("[[")
                let body = String(content.dropFirst(isArray ? 2 : 1).dropLast(isArray ? 2 : 1))
                var path = try Self.keys(body)
                if path.first == "mcp_servers" {
                    if arrayTables {
                        // Elements are `[[mcp_servers]]`; their sub-tables `[mcp_servers.<key>]`.
                        if isArray {
                            guard path.count == 1 else { throw AgentLibraryError.unsupportedTOML }
                            elementCount += 1
                            path = ["mcp_servers", "#" + String(elementCount - 1)]
                        } else {
                            guard path.count >= 2, elementCount > 0,
                                  headers.last.map({ $0.1.first == "mcp_servers" }) == true else {
                                throw AgentLibraryError.unsupportedTOML
                            }
                            path = ["mcp_servers", "#" + String(elementCount - 1)] + path.dropFirst()
                        }
                    } else if isArray { throw AgentLibraryError.unsupportedTOML }
                }
                headers.append((index, path))
            } else if headers.isEmpty, content.hasPrefix("mcp_servers"), content.contains("=") {
                throw AgentLibraryError.unsupportedTOML
            }
        }
        guard multiline == nil else { throw AgentLibraryError.unsupportedTOML }
        var tables: [Table] = []
        var entries: [String: [String: AgentLibraryValue]] = [:]
        for (position, header) in headers.enumerated() {
            let end = position + 1 < headers.count ? headers[position + 1].0 : lines.count
            guard header.1.first == "mcp_servers" else { continue }
            if header.1.count == 1 && !arrayTables {
                if lines[(header.0 + 1)..<end].contains(where: { !Self.withoutComment($0).trimmingCharacters(in: Self.blank).isEmpty }) {
                    throw AgentLibraryError.unsupportedTOML
                }
                continue
            }
            let name = header.1[1]
            let range = header.0..<end
            let assignments = try Self.assignments(lines, in: (header.0 + 1)..<end)
            if tables.contains(where: { $0.path == header.1 }) { throw AgentLibraryError.ambiguousDefinition }
            tables.append(.init(path: header.1, range: range, assignments: assignments,
                                contentEnd: assignments.values.map(\.range.upperBound).max() ?? header.0 + 1))
            var fields = entries[name] ?? [:]
            if header.1.count == 2 {
                for (key, assignment) in assignments {
                    guard fields[key] == nil else { throw AgentLibraryError.ambiguousDefinition }
                    fields[key] = assignment.value
                }
            } else {
                let key = header.1.dropFirst(2).joined(separator: ".")
                guard fields[key] == nil else { throw AgentLibraryError.ambiguousDefinition }
                fields[key] = .object(assignments.mapValues(\.value))
            }
            entries[name] = fields
        }
        var elementKeys: [String: String] = [:]
        if arrayTables {
            // Re-key elements by their `name`; a nameless or repeated name is ambiguous.
            var named: [String: [String: AgentLibraryValue]] = [:]
            for (key, var fields) in entries {
                guard case .string(let name)? = fields.removeValue(forKey: "name"), !name.isEmpty,
                      named[name] == nil else { throw AgentLibraryError.ambiguousDefinition }
                named[name] = fields; elementKeys[name] = key
            }
            entries = named
        }
        self.lines = lines; self.tables = tables; self.entries = entries
        self.arrayTables = arrayTables; self.elementKeys = elementKeys
        self.bom = bom; self.crlf = crlf
    }

    /// The order an agent writes a server table's keys in (`codex mcp add`,
    /// `grok mcp add`, Vibe's model fields); other keys follow alphabetically.
    static let keyOrder = ["name", "transport", "command", "args", "env", "env_vars", "cwd", "url", "type",
                           "bearer_token_env_var", "http_headers", "headers", "env_http_headers", "http_headers_helper",
                           "headers_helper", "auth", "enabled",
                           "required", "prompt", "startup_timeout_sec", "tool_timeout_sec", "enabled_tools", "disabled_tools"]
    static func ordered<S: Sequence>(_ keys: S) -> [String] where S.Element == String {
        keys.sorted { a, b in
            let x = keyOrder.firstIndex(of: a) ?? keyOrder.count
            let y = keyOrder.firstIndex(of: b) ?? keyOrder.count
            return x != y ? x < y : a < b
        }
    }
    /// A map of plain values: written as a sub-table of its own, as Codex,
    /// Grok and Vibe write `env` and headers.
    static func isSubTable(_ value: AgentLibraryValue) -> Bool {
        guard case .object(let members) = value, !members.isEmpty else { return false }
        return members.values.allSatisfy { if case .object = $0 { false } else if case .opaqueTOML = $0 { false } else { true } }
    }

    /// `multilineArrays`: Grok writes each array element on its own line.
    func replacing(_ name: String, fields input: [String: AgentLibraryValue]?, multilineArrays: Bool = false) throws -> Data {
        var fields = input
        // An array element keeps its `name`; it is the element's identity.
        if arrayTables, fields != nil { fields?["name"] = .string(name) }
        let key = arrayTables ? elementKeys[name] : name
        let selected = key.map { key in tables.filter { $0.path[1] == key } } ?? []
        var edits = LineEdits()
        if selected.isEmpty {
            guard let fields else { throw AgentLibraryError.notFound }
            let at = tables.map(\.contentEnd).max()
                ?? (lines.lastIndex { !$0.trimmingCharacters(in: Self.blank).isEmpty }.map { $0 + 1 } ?? 0)
            let block = try group(name, root: fields, multilineArrays: multilineArrays)
            edits.insert(at, (at > 0 ? [""] : []) + block)
            return output(edits.applied(to: lines))
        }
        guard let fields else {
            edits.remove(removal(of: selected))
            return output(edits.applied(to: lines))
        }
        let nested = Set(selected.filter { $0.path.count > 2 }.map { $0.path.dropFirst(2).joined(separator: ".") })
        let groupEnd = selected.map(\.contentEnd).max()!
        var trailing: [String] = []
        var removed: [Table] = []
        for table in selected {
            let desired: [String: AgentLibraryValue]
            if table.path.count == 2 { desired = fields.filter { !nested.contains($0.key) } }
            else {
                let key = table.path.dropFirst(2).joined(separator: ".")
                guard let value = fields[key] else { removed.append(table); continue }
                guard let object = value.object else { throw AgentLibraryError.unsupportedTOML }
                desired = object
            }
            for (key, assignment) in table.assignments {
                if let value = desired[key] {
                    if value != assignment.value {
                        if case .opaqueTOML = value { throw AgentLibraryError.unsupportedTOML }
                        if case .opaqueTOML = assignment.value { throw AgentLibraryError.unsupportedTOML }
                        edits.replace(assignment.range, with: try replacement(assignment, value, multilineArrays: multilineArrays))
                    }
                } else { edits.replace(assignment.range, with: []) }
            }
            var newKeys = desired.keys.filter { table.assignments[$0] == nil }
            if table.path.count == 2 {
                // A new map becomes a sub-table after the server's tables, as the agent writes it.
                let subTables = Self.ordered(newKeys.filter { Self.isSubTable(desired[$0]!) })
                newKeys.removeAll { subTables.contains($0) }
                for key in subTables { trailing += [""] + (try subTable(name, key, desired[key]!, multilineArrays: multilineArrays)) }
            }
            if !newKeys.isEmpty {
                let indent = table.assignments.values.min { $0.range.lowerBound < $1.range.lowerBound }?.indent ?? ""
                edits.insert(table.contentEnd, try Self.ordered(newKeys).flatMap {
                    try Self.assignment(indent: indent, key: $0, value: desired[$0]!, multilineArrays: multilineArrays)
                })
            }
        }
        // A nested-only server can still acquire root fields without moving
        // or discarding its existing nested content.
        if !selected.contains(where: { $0.path.count == 2 }) {
            trailing = [""] + (try group(name, root: fields.filter { !nested.contains($0.key) }, multilineArrays: multilineArrays)) + trailing
        }
        if !trailing.isEmpty { edits.insert(groupEnd, trailing) }
        if !removed.isEmpty { edits.remove(removal(of: removed)) }
        return output(edits.applied(to: lines))
    }

    /// The lines of `assignment` holding `value` instead. A value on one
    /// line is replaced inside it. An array written one element per line
    /// keeps its bracket lines and every surviving element's line as they
    /// are (with their comments); a replaced element keeps its line's
    /// comment, new elements get lines of their own. Any other value
    /// spanning lines is rewritten, and the comments its lines held stay as
    /// comment lines above it, so none is lost.
    func replacement(_ assignment: Assignment, _ value: AgentLibraryValue, multilineArrays: Bool) throws -> [String] {
        let old = Array(lines[assignment.range])
        if old.count > 1, case .array(let wanted) = value, case .array(let had) = assignment.value,
           let edited = Self.elementLines(old, prefix: assignment.prefix, had: had, wanted: wanted) {
            return edited
        }
        let rendered = assignment.prefix
            + (try Self.render(value, multilineArrays: multilineArrays, indent: assignment.indent)) + assignment.suffix
        let comments = old.dropLast().compactMap { line -> String? in
            let comment = line.dropFirst(Self.withoutComment(line).count).trimmingCharacters(in: Self.blank)
            return comment.isEmpty ? nil : assignment.indent + comment
        }
        return comments + rendered.components(separatedBy: "\n")
    }

    /// `args = [` … one element per line … `]`, edited line by line; nil
    /// for any other layout.
    static func elementLines(_ old: [String], prefix: String, had: [AgentLibraryValue],
                             wanted: [AgentLibraryValue]) -> [String]? {
        func code(_ line: String) -> String { withoutComment(line).trimmingCharacters(in: blank) }
        guard old[0].hasPrefix(prefix), code(String(old[0].dropFirst(prefix.count))) == "[",
              code(old[old.count - 1]) == "]" else { return nil }
        // Interior lines: an element (with or without its comma) or nothing but a comment.
        var body: [(line: String, value: AgentLibraryValue?)] = []
        for line in old.dropFirst().dropLast() {
            var text = code(line)
            if text.isEmpty { body.append((line, nil)); continue }
            if text.hasSuffix(",") { text.removeLast(); text = text.trimmingCharacters(in: blank) }
            guard !text.isEmpty, separator(",", in: text).isEmpty, let element = parse(text) else { return nil }
            if case .array = element { return nil }
            if case .object = element { return nil }
            body.append((line, element))
        }
        let elements = body.indices.filter { body[$0].value != nil }
        guard elements.map({ body[$0].value! }) == had else { return nil }
        let indent = elements.first.map { String(body[$0].line.prefix { $0 == " " || $0 == "\t" }) }
            ?? String(old[0].prefix { $0 == " " || $0 == "\t" }) + "    "
        let trailingComma = elements.last.map { code(body[$0].line).hasSuffix(",") } ?? true
        func line(_ value: AgentLibraryValue, keeping original: String?) -> String? {
            guard let rendered = try? render(value, multilineArrays: false, indent: indent) else { return nil }
            let comment = original.map { String($0.dropFirst(withoutComment($0).count)) } ?? ""
            let spacing = comment.isEmpty ? "" : " "
            return indent + rendered + "," + spacing + comment.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
        }
        var front = 0
        while front < min(had.count, wanted.count), had[front] == wanted[front] { front += 1 }
        var back = 0
        while back < min(had.count, wanted.count) - front, had[had.count - 1 - back] == wanted[wanted.count - 1 - back] { back += 1 }
        let oldMiddle = front..<(had.count - back)
        let newMiddle = front..<(wanted.count - back)
        // Lines of the elements that go, in body positions; replacements reuse them in order.
        var result: [(line: String, isElement: Bool)] = []
        var elementIndex = 0
        var pending = Array(wanted[newMiddle])
        for (position, entry) in body.enumerated() {
            guard entry.value != nil else { result.append((entry.line, false)); continue }
            defer { elementIndex += 1 }
            if !oldMiddle.contains(elementIndex) {
                // New elements go where the changed ones were, or before the
                // first kept element after them.
                if elementIndex == oldMiddle.upperBound, !pending.isEmpty {
                    for value in pending { guard let text = line(value, keeping: nil) else { return nil }; result.append((text, true)) }
                    pending = []
                }
                result.append((entry.line, true))
                continue
            }
            _ = position
            if !pending.isEmpty {
                guard let text = line(pending.removeFirst(), keeping: entry.line) else { return nil }
                result.append((text, true))
            }
        }
        for value in pending { guard let text = line(value, keeping: nil) else { return nil }; result.append((text, true)) }
        // Every element but the last carries a comma; the last follows the array's own style.
        let last = result.lastIndex { $0.isElement }
        for index in result.indices where result[index].isElement {
            let text = result[index].line
            let body = withoutComment(text)
            var kept = body.count
            for character in body.reversed() { guard character == " " || character == "\t" || character == "\r" else { break }; kept -= 1 }
            let valueText = String(text.prefix(kept)), rest = String(text.dropFirst(kept))
            let hasComma = valueText.hasSuffix(",")
            if index != last, !hasComma { result[index].line = valueText + "," + rest }
            if index == last, hasComma, !trailingComma { result[index].line = String(valueText.dropLast()) + rest }
        }
        return [old[0]] + result.map(\.line) + [old[old.count - 1]]
    }

    /// A new server: its header, plain keys, then each map as a sub-table.
    func group(_ name: String, root fields: [String: AgentLibraryValue], multilineArrays: Bool) throws -> [String] {
        let subTables = Self.ordered(fields.keys.filter { Self.isSubTable(fields[$0]!) })
        var block = [arrayTables ? "[[mcp_servers]]" : "[mcp_servers." + Self.key(name) + "]"]
        for key in Self.ordered(fields.keys.filter { !subTables.contains($0) }) {
            block += try Self.assignment(indent: "", key: key, value: fields[key]!, multilineArrays: multilineArrays)
        }
        for key in subTables { block += [""] + (try subTable(name, key, fields[key]!, multilineArrays: multilineArrays)) }
        return block
    }
    func subTable(_ name: String, _ key: String, _ value: AgentLibraryValue, multilineArrays: Bool) throws -> [String] {
        guard let members = value.object else { throw AgentLibraryError.unsupportedTOML }
        let header = arrayTables ? "[mcp_servers." + Self.key(key) + "]"
            : "[mcp_servers." + Self.key(name) + "." + Self.key(key) + "]"
        return [header] + (try members.keys.sorted().flatMap {
            try Self.assignment(indent: "", key: $0, value: members[$0]!, multilineArrays: multilineArrays)
        })
    }
    static func assignment(indent: String, key: String, value: AgentLibraryValue, multilineArrays: Bool) throws -> [String] {
        (indent + Self.key(key) + " = " + (try render(value, multilineArrays: multilineArrays, indent: indent)))
            .components(separatedBy: "\n")
    }

    /// The lines a table's removal takes: its header and assignments, and
    /// the blank line before it (after it, for a table that opens the file).
    func removal(of removed: [Table]) -> Set<Int> {
        func isBlank(_ index: Int) -> Bool { lines[index].trimmingCharacters(in: Self.blank).isEmpty }
        var set = Set<Int>()
        for table in removed {
            set.formUnion(table.range.lowerBound..<table.contentEnd)
            if table.range.lowerBound > 0, isBlank(table.range.lowerBound - 1) { set.insert(table.range.lowerBound - 1) }
        }
        if set.contains(0) {
            var first = 0
            while set.contains(first) { first += 1 }
            if first < lines.count - 1, isBlank(first) { set.insert(first) }
        }
        return set
    }

    func output(_ lines: [String]) -> Data {
        var text = lines.joined(separator: "\n")
        if crlf { text = text.replacingOccurrences(of: "\n", with: "\r\n") }
        return (bom ? Data([0xEF, 0xBB, 0xBF]) : Data()) + Data(text.utf8)
    }

    /// Replacements of whole lines, applied from the bottom up. Insertions
    /// at one line keep the order they were made in and land after a
    /// replacement that starts there.
    struct LineEdits {
        var replacements: [(Range<Int>, [String])] = []
        var insertions: [Int: [String]] = [:]
        mutating func replace(_ range: Range<Int>, with lines: [String]) { replacements.append((range, lines)) }
        mutating func insert(_ index: Int, _ lines: [String]) { insertions[index, default: []] += lines }
        mutating func remove(_ indices: Set<Int>) {
            var runs: [Range<Int>] = []
            for index in indices.sorted() {
                if let last = runs.last, last.upperBound == index { runs[runs.count - 1] = last.lowerBound..<(index + 1) }
                else { runs.append(index..<(index + 1)) }
            }
            replacements += runs.map { ($0, []) }
        }
        func applied(to lines: [String]) -> [String] {
            var all = replacements.map { (range: $0.0, lines: $0.1, isInsertion: false) }
            all += insertions.map { (range: $0.key..<$0.key, lines: $0.value, isInsertion: true) }
            var result = lines
            for edit in all.sorted(by: { a, b in
                a.range.lowerBound != b.range.lowerBound ? a.range.lowerBound > b.range.lowerBound : !a.isInsertion && b.isInsertion
            }) {
                result.replaceSubrange(edit.range, with: edit.lines)
            }
            return result
        }
    }

    static func assignments(_ lines: [String], in range: Range<Int>) throws -> [String: Assignment] {
        var result: [String: Assignment] = [:]
        var index = range.lowerBound
        while index < range.upperBound {
            let line = lines[index]
            let code = withoutComment(line)
            let content = code.trimmingCharacters(in: blank)
            if content.isEmpty { index += 1; continue }
            guard let eq = separator("=", in: code).first else { throw AgentLibraryError.unsupportedTOML }
            let keyParts = try keys(String(code[..<eq]))
            guard keyParts.count == 1 else { throw AgentLibraryError.unsupportedTOML }
            let key = keyParts[0]
            guard result[key] == nil else { throw AgentLibraryError.ambiguousDefinition }
            var valueStart = code.index(after: eq)
            while valueStart < code.endIndex, code[valueStart] == " " || code[valueStart] == "\t" {
                valueStart = code.index(after: valueStart)
            }
            let prefix = String(line.prefix(code.distance(from: code.startIndex, to: valueStart)))
            var expression = String(code[valueStart...]).trimmingCharacters(in: blank)
            let start = index
            while !balanced(expression) && index + 1 < range.upperBound {
                index += 1
                expression += "\n" + withoutComment(lines[index])
            }
            guard balanced(expression) else { throw AgentLibraryError.unsupportedTOML }
            let value = parse(expression) ?? .opaqueTOML(expression)
            let comment = line.dropFirst(code.count)
            let last = lines[index]
            let lastCode = withoutComment(last)
            var kept = lastCode.count
            for character in lastCode.reversed() {
                guard character == " " || character == "\t" || character == "\r" else { break }
                kept -= 1
            }
            let indent = String(line.prefix { $0 == " " || $0 == "\t" })
            result[key] = .init(key: key, value: value, range: start..<(index + 1),
                                comment: comment.isEmpty ? "" : " " + comment,
                                prefix: prefix, suffix: String(last.dropFirst(kept)), indent: indent)
            index += 1
        }
        return result
    }
    /// A key as the agents write it: bare when TOML allows, quoted otherwise.
    static func key(_ key: String) -> String {
        !key.isEmpty && key.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") })
            ? key : string(key)
    }
    /// A basic string: `"` `\` and control characters escaped.
    static func string(_ value: String) -> String {
        var out = "\""
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            default:
                if scalar.value < 0x20 || scalar.value == 0x7F { out += String(format: "\\u%04X", scalar.value) }
                else { out.unicodeScalars.append(scalar) }
            }
        }
        return out + "\""
    }
    /// A value as the agents write it: `["a", "b"]` (one element per line
    /// for Grok), `{ K = "v" }` inline tables.
    static func render(_ value: AgentLibraryValue, multilineArrays: Bool, indent: String) throws -> String {
        switch value {
        case .string(let value): return string(value)
        case .integer(let value): return String(value)
        case .unsignedInteger(let value): return String(value)
        case .number(let value): guard value.isFinite else { throw AgentLibraryError.invalidDefinition }; return String(value)
        case .bool(let value): return value ? "true" : "false"
        case .array(let values):
            if multilineArrays && !values.isEmpty {
                let child = indent + "    "
                return "[\n" + (try values.map { child + (try render($0, multilineArrays: true, indent: child)) + "," })
                    .joined(separator: "\n") + "\n" + indent + "]"
            }
            return "[" + (try values.map { try render($0, multilineArrays: false, indent: indent) }).joined(separator: ", ") + "]"
        case .object(let values):
            if values.isEmpty { return "{}" }
            return "{ " + (try values.keys.sorted().map {
                key($0) + " = " + (try render(values[$0]!, multilineArrays: false, indent: indent))
            }).joined(separator: ", ") + " }"
        case .null, .opaqueTOML: throw AgentLibraryError.unsupportedTOML
        }
    }
    static func keys(_ value: String) throws -> [String] {
        let pieces = split(value.trimmingCharacters(in: .whitespaces), separator: ".")
        let keys = try pieces.map { piece -> String in
            let p = piece.trimmingCharacters(in: .whitespaces)
            if p.hasPrefix("\"") || p.hasPrefix("'") {
                guard let string = parse(p)?.string else { throw AgentLibraryError.unsupportedTOML }
                return string
            }
            guard !p.isEmpty, p.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }) else {
                throw AgentLibraryError.unsupportedTOML
            }
            return p
        }
        return keys
    }
    static func parse(_ value: String) -> AgentLibraryValue? {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("\""), value.hasSuffix("\""), !value.hasPrefix("\"\"\""),
           let data = value.data(using: .utf8), let decoded = try? JSONDecoder().decode(String.self, from: data) { return .string(decoded) }
        if value.hasPrefix("'"), value.hasSuffix("'"), !value.hasPrefix("'''") { return .string(String(value.dropFirst().dropLast())) }
        if value == "true" { return .bool(true) }; if value == "false" { return .bool(false) }
        let numeric = value.replacingOccurrences(of: "_", with: "")
        if let number = Int64(numeric) { return .integer(number) }
        if let number = UInt64(numeric) { return .unsignedInteger(number) }
        if let number = Double(numeric), number.isFinite { return .number(number) }
        if value.hasPrefix("["), value.hasSuffix("]") {
            let pieces = split(String(value.dropFirst().dropLast()), separator: ",").filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            let values = pieces.compactMap(parse)
            return values.count == pieces.count ? .array(values) : nil
        }
        if value.hasPrefix("{"), value.hasSuffix("}") {
            let pieces = split(String(value.dropFirst().dropLast()), separator: ",").filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            var object: [String: AgentLibraryValue] = [:]
            for piece in pieces {
                guard let eq = separator("=", in: piece).first,
                      let keys = try? keys(String(piece[..<eq])), keys.count == 1,
                      object[keys[0]] == nil, let v = parse(String(piece[piece.index(after: eq)...])) else { return nil }
                object[keys[0]] = v
            }
            return .object(object)
        }
        return nil
    }
    static func encode(_ value: AgentLibraryValue) throws -> String {
        switch value {
        case .string(let value): return quote(value)
        case .integer(let value): return String(value)
        case .unsignedInteger(let value): return String(value)
        case .number(let value): guard value.isFinite else { throw AgentLibraryError.invalidDefinition }; return String(value)
        case .bool(let value): return value ? "true" : "false"
        case .array(let values): return "[" + (try values.map(encode)).joined(separator: ", ") + "]"
        case .object(let values): return "{" + (try values.keys.sorted().map { quote($0) + " = " + (try encode(values[$0]!)) }).joined(separator: ", ") + "}"
        case .null, .opaqueTOML: throw AgentLibraryError.unsupportedTOML
        }
    }
    static func quote(_ value: String) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return String(decoding: try! encoder.encode(value), as: UTF8.self)
    }
    static func withoutComment(_ value: String) -> String {
        guard let index = separator("#", in: value).first else { return value }
        return String(value[..<index])
    }
    static func balanced(_ value: String) -> Bool {
        var quote: Character?
        var escaped = false
        var depth = 0
        for c in value {
            if let q = quote {
                if c == q && !escaped { quote = nil }
                if q == "\"" { escaped = c == "\\" && !escaped }
            } else if c == "\"" || c == "'" { quote = c; escaped = false }
            else if c == "[" || c == "{" { depth += 1 }
            else if c == "]" || c == "}" { depth -= 1 }
        }
        return quote == nil && depth == 0
    }
    static func separator(_ delimiter: Character, in value: String) -> [String.Index] {
        var result: [String.Index] = []
        var quote: Character?
        var escaped = false
        var depth = 0
        for index in value.indices {
            let c = value[index]
            if let q = quote {
                if c == q && !escaped { quote = nil }
                if q == "\"" { escaped = c == "\\" && !escaped }
            } else if c == "\"" || c == "'" { quote = c; escaped = false }
            else if c == delimiter && (delimiter == "#" || depth == 0) { result.append(index) }
            else if c == "[" || c == "{" { depth += 1 }
            else if c == "]" || c == "}" { depth -= 1 }
        }
        return result
    }
    static func split(_ value: String, separator delimiter: Character) -> [String] {
        var start = value.startIndex
        var parts: [String] = []
        for index in separator(delimiter, in: value) {
            parts.append(String(value[start..<index])); start = value.index(after: index)
        }
        parts.append(String(value[start...]))
        return parts
    }
    static func markerCount(_ marker: String, in value: String) -> Int {
        var count = 0
        var cursor = value.startIndex
        while let range = value.range(of: marker, range: cursor..<value.endIndex) {
            var slashes = 0
            var index = range.lowerBound
            while index > value.startIndex {
                index = value.index(before: index)
                guard value[index] == "\\" else { break }
                slashes += 1
            }
            if marker == "'''" || slashes % 2 == 0 { count += 1 }
            cursor = range.upperBound
        }
        return count
    }
}
