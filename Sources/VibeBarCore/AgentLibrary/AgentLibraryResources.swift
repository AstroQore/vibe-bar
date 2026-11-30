import Foundation

/// File-per-item resources the Library keeps once and writes into each
/// selected agent's own folder, in that agent's own shape. Every folder below
/// was checked against the installed agent (binary strings, bundled docs or
/// an existing folder); agents whose user-level folder could not be confirmed
/// have no location and are never written.
public enum AgentResourceKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case subagent, command
    public var id: String { rawValue }

    public func location(_ target: AgentLibraryTarget) -> AgentResourceLocation? {
        switch (self, target) {
        case (.subagent, .claude): .init(directory: ".claude/agents", fileExtension: "md", format: .frontmatter)
        case (.subagent, .codex): .init(directory: ".codex/agents", fileExtension: "toml", format: .codexRole)
        case (.subagent, .grok): .init(directory: ".grok/agents", fileExtension: "md", format: .frontmatter)
        case (.command, .claude): .init(directory: ".claude/commands", fileExtension: "md", format: .frontmatter)
        // Cursor sends the whole file as the prompt: no frontmatter.
        case (.command, .cursor): .init(directory: ".cursor/commands", fileExtension: "md", format: .plainMarkdown)
        default: nil
        }
    }
    /// Listed for reference and never written: Codex no longer reads custom
    /// prompts (skills replaced them).
    public func readOnlyLocation(_ target: AgentLibraryTarget) -> AgentResourceLocation? {
        self == .command && target == .codex
            ? .init(directory: ".codex/prompts", fileExtension: "md", format: .plainMarkdown) : nil
    }
    public var targets: [AgentLibraryTarget] { AgentLibraryTarget.allCases.filter { location($0) != nil } }
    var storageKey: String { self == .subagent ? "subagents" : "commands" }
}

public enum AgentResourceFormat: String, Codable, Sendable { case frontmatter, codexRole, plainMarkdown }

public struct AgentResourceLocation: Equatable, Sendable {
    public let directory: String
    public let fileExtension: String
    public let format: AgentResourceFormat
    public func relativePath(_ name: String) -> String { directory + "/" + name + "." + fileExtension }
}

/// A native setting with no verified counterpart in other agents (model,
/// tools, effort, argument-hint…). Kept verbatim from the file it was
/// adopted from and written back only into that agent's own format.
public struct AgentResourceNativeField: Codable, Equatable, Sendable {
    public var key: String
    public var raw: String
    public init(key: String, raw: String) { self.key = key; self.raw = raw }
}

/// The canonical definition, stored under `~/.vibebar/agent_library/`.
/// `name`, `description` and `body` are the only fields converted between
/// agents.
public struct AgentResourceDefinition: Codable, Equatable, Sendable, Identifiable {
    public var kind: AgentResourceKind
    public var name: String
    public var description: String
    public var body: String
    public var nativeFields: [AgentResourceNativeField]
    public var nativeTarget: AgentLibraryTarget?
    public var id: String { kind.rawValue + ":" + name }
    public init(kind: AgentResourceKind, name: String, description: String = "", body: String = "",
                nativeFields: [AgentResourceNativeField] = [], nativeTarget: AgentLibraryTarget? = nil) {
        self.kind = kind; self.name = name; self.description = description; self.body = body
        self.nativeFields = nativeFields; self.nativeTarget = nativeTarget
    }
}

public struct AgentResourceDirectorySummary: Sendable, Identifiable {
    public let kind: AgentResourceKind
    public let target: AgentLibraryTarget
    public let path: String
    public let status: AgentLibraryFileStatus
    public let errorCode: String?
    public let isReadOnly: Bool
    public let fileCount: Int
    public var id: String { kind.rawValue + "|" + target.rawValue }
}

public struct AgentResourceFile: Sendable, Identifiable {
    public let kind: AgentResourceKind
    public let target: AgentLibraryTarget
    public let name: String
    public let path: String
    public let revision: String
    public let status: AgentLibraryFileStatus
    public let errorCode: String?
    /// The file as the Library reads it; nil when it cannot be parsed.
    public let parsed: AgentResourceDefinition?
    /// A Library receipt still matches these exact bytes.
    public let managed: Bool
    public let isReadOnly: Bool
    public var id: String { kind.rawValue + "|" + target.rawValue + "|" + name }
    public var isAdoptable: Bool { !isReadOnly && status == .ready && parsed != nil && !managed }
}

/// One Library definition with its per-agent copies and switch states.
public struct AgentResourceGroup: Sendable, Identifiable {
    public let definition: AgentResourceDefinition
    public let files: [AgentLibraryTarget: AgentResourceFile]
    public let states: [AgentLibraryTarget: AgentLibraryShareState]
    /// Fields a copy in that agent will not carry, by native key name.
    public let omittedFields: [AgentLibraryTarget: [String]]
    public var id: String { definition.id }
    public var managedTargets: [AgentLibraryTarget] {
        AgentLibraryTarget.allCases.filter { files[$0]?.managed == true }
    }
}

public struct AgentResourceInventory: Sendable {
    public let storeRevision: String
    public let storeStatus: AgentLibraryFileStatus
    public let storeErrorCode: String?
    public let groups: [AgentResourceGroup]
    /// Files in agent folders with no Library definition of that name.
    public let unmanaged: [AgentResourceFile]
    public let directories: [AgentResourceDirectorySummary]
    public static let empty = AgentResourceInventory(storeRevision: "missing", storeStatus: .missing, storeErrorCode: nil,
                                                     groups: [], unmanaged: [], directories: [])
}

/// Parsing and rendering of the three native shapes. Only `name`,
/// `description` and `body` are interpreted; every other key is kept as raw
/// text and never reinterpreted for another agent.
enum AgentResourceFormatter {
    static let reservedKeys: Set<String> = ["name", "description", "developer_instructions"]
    /// Per definition; well under the 512 KiB an agent file may be and the
    /// 4 MiB the whole store may be.
    static let maximumBodyBytes = 256 * 1024
    static let maximumDescriptionBytes = 4_000

    static func validName(_ name: String) -> Bool {
        name.range(of: #"^[a-z0-9](?:[a-z0-9_-]{0,62}[a-z0-9])?$"#, options: .regularExpression) != nil
    }
    /// The file name a resource lives at, or nil when the path is not one.
    static func parse(relativePath: String) -> (kind: AgentResourceKind, target: AgentLibraryTarget, name: String)? {
        for kind in AgentResourceKind.allCases {
            for target in kind.targets {
                guard let location = kind.location(target), relativePath.hasPrefix(location.directory + "/") else { continue }
                let leaf = String(relativePath.dropFirst(location.directory.count + 1))
                let suffix = "." + location.fileExtension
                guard leaf.hasSuffix(suffix) else { continue }
                let name = String(leaf.dropLast(suffix.count))
                if validName(name) { return (kind, target, name) }
            }
        }
        return nil
    }
    static func normalizedBody(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n").trimmingCharacters(in: .newlines)
    }
    /// Claude Code numbers `$0` as the first word, Cursor `$1`; a prompt
    /// using positional words is never moved between them.
    static func usesPositionalArguments(_ body: String) -> Bool {
        body.range(of: #"(?<![\\\w])\$[0-9]"#, options: .regularExpression) != nil
    }

    static func validate(_ definition: AgentResourceDefinition) throws {
        guard validName(definition.name),
              !definition.description.unicodeScalars.contains(where: { $0.value < 32 && $0 != "\n" && $0 != "\t" }),
              Set(definition.nativeFields.map(\.key)).count == definition.nativeFields.count,
              definition.nativeFields.allSatisfy({ !reservedKeys.contains($0.key) }),
              definition.nativeFields.isEmpty || definition.nativeTarget.flatMap(definition.kind.location) != nil
        else { throw AgentLibraryError.invalidDefinition }
        guard definition.description.utf8.count <= maximumDescriptionBytes,
              definition.body.utf8.count <= maximumBodyBytes,
              definition.nativeFields.reduce(0, { $0 + $1.raw.utf8.count }) <= maximumBodyBytes else {
            throw AgentLibraryError.oversizedFile
        }
        if definition.kind == .subagent {
            guard !definition.description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !definition.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw AgentLibraryError.invalidDefinition
            }
        }
    }

    /// Fields a copy in `target` drops, or the reason it cannot be written.
    static func conversion(_ definition: AgentResourceDefinition,
                           to target: AgentLibraryTarget) -> Result<[String], AgentLibraryError> {
        guard let location = definition.kind.location(target) else { return .failure(.unsupportedTarget) }
        if definition.kind == .command, usesPositionalArguments(definition.body), definition.nativeTarget != target {
            return .failure(.unsupportedConversion)
        }
        var omitted = definition.nativeTarget == target ? [] : definition.nativeFields.map(\.key)
        if location.format == .plainMarkdown && !definition.description.isEmpty { omitted.insert("description", at: 0) }
        return .success(omitted)
    }

    static func render(_ definition: AgentResourceDefinition, for target: AgentLibraryTarget) throws -> Data {
        try validate(definition)
        guard let location = definition.kind.location(target) else { throw AgentLibraryError.unsupportedTarget }
        if case .failure(let error) = conversion(definition, to: target) { throw error }
        let native = definition.nativeTarget == target ? definition.nativeFields.map(\.raw) : []
        let body = normalizedBody(definition.body)
        let text: String
        switch location.format {
        case .plainMarkdown:
            text = body + "\n"
        case .frontmatter:
            var header: [String] = []
            if definition.kind == .subagent { header.append("name: " + quote(definition.name)) }
            if definition.kind == .subagent || !definition.description.isEmpty {
                header.append("description: " + quote(definition.description))
            }
            header += native
            text = header.isEmpty ? body + "\n" : "---\n" + header.joined(separator: "\n") + "\n---\n\n" + body + "\n"
        case .codexRole:
            text = (["name = " + quote(definition.name), "description = " + quote(definition.description)] + native
                + ["developer_instructions = \"\"\"\n" + multilineBasic(body) + "\n\"\"\""]).joined(separator: "\n") + "\n"
        }
        let data = Data(text.utf8)
        // Escaping can grow a body that passed `validate` (every backslash
        // doubles in a Codex TOML role). A file larger than the Library reads
        // back would be one it could never edit or withdraw again.
        guard data.count <= AgentLibraryFiles.maximumResourceBytes else { throw AgentLibraryError.renderedTooLarge }
        // Honest conversion: what the agent will read back must be what the
        // Library meant, or nothing is written.
        guard let back = try? parse(data, kind: definition.kind, target: target, name: definition.name),
              equivalent(back, definition, in: target) else { throw AgentLibraryError.unsupportedConversion }
        return data
    }

    /// Whether a parsed file says what `definition` would write there.
    static func equivalent(_ file: AgentResourceDefinition, _ definition: AgentResourceDefinition,
                           in target: AgentLibraryTarget) -> Bool {
        guard let location = definition.kind.location(target) else { return false }
        let native = definition.nativeTarget == target ? definition.nativeFields : []
        let description = location.format == .plainMarkdown ? "" : definition.description
        return file.name == definition.name && file.description == description
            && normalizedBody(file.body) == normalizedBody(definition.body) && file.nativeFields == native
    }

    static func parse(_ data: Data, kind: AgentResourceKind, target: AgentLibraryTarget,
                      name: String) throws -> AgentResourceDefinition {
        guard let raw = String(data: data, encoding: .utf8) else { throw AgentLibraryError.invalidDocument }
        let text = raw.replacingOccurrences(of: "\r\n", with: "\n")
        let format = (kind.location(target) ?? kind.readOnlyLocation(target))?.format ?? .plainMarkdown
        var definition: AgentResourceDefinition
        switch format {
        case .plainMarkdown:
            definition = .init(kind: kind, name: name, body: normalizedBody(text))
        case .frontmatter:
            definition = try parseFrontmatter(text, kind: kind, name: name)
        case .codexRole:
            definition = try parseCodexRole(text, name: name)
        }
        // Always the agent the file came from: positional placeholders are
        // tied to it even when no other native field is.
        definition.nativeTarget = target
        return definition
    }

    // MARK: Markdown with YAML frontmatter

    static func parseFrontmatter(_ text: String, kind: AgentResourceKind, name: String) throws -> AgentResourceDefinition {
        var lines = text.components(separatedBy: "\n")
        guard lines.first == "---" else {
            guard kind == .command else { throw AgentLibraryError.invalidDefinition }
            return .init(kind: kind, name: name, body: normalizedBody(text))
        }
        guard let end = lines.indices.dropFirst().first(where: { lines[$0] == "---" || lines[$0] == "..." }) else {
            throw AgentLibraryError.invalidDocument
        }
        let header = Array(lines[1..<end])
        lines.removeSubrange(0...end)
        var entries: [(key: String, lines: [String])] = []
        for line in header {
            if let first = line.first, first != " ", first != "\t", first != "#", first != "-",
               let colon = line.firstIndex(of: ":") {
                let key = String(line[..<colon])
                guard key.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil,
                      !entries.contains(where: { $0.key == key }) else { throw AgentLibraryError.invalidDefinition }
                entries.append((key, [line]))
            } else if line.trimmingCharacters(in: .whitespaces).isEmpty || line.hasPrefix("#") {
                if !entries.isEmpty { entries[entries.count - 1].lines.append(line) }
            } else {
                guard !entries.isEmpty else { throw AgentLibraryError.invalidDefinition }
                entries[entries.count - 1].lines.append(line)
            }
        }
        var definition = AgentResourceDefinition(kind: kind, name: name, body: normalizedBody(lines.joined(separator: "\n")))
        for entry in entries {
            // Trailing blank or comment lines belong to no value.
            var raw = entry.lines
            while let last = raw.last, raw.count > 1,
                  last.trimmingCharacters(in: .whitespaces).isEmpty || last.hasPrefix("#") { raw.removeLast() }
            switch entry.key {
            case "name":
                guard kind == .subagent, try scalar(raw) == name else { throw AgentLibraryError.invalidDefinition }
            case "description":
                definition.description = try scalar(raw)
            default:
                definition.nativeFields.append(.init(key: entry.key, raw: raw.joined(separator: "\n")))
            }
        }
        if kind == .subagent && !entries.contains(where: { $0.key == "name" }) { throw AgentLibraryError.invalidDefinition }
        return definition
    }

    /// One YAML scalar: plain, single- or double-quoted, or a `|`/`>` block.
    static func scalar(_ lines: [String]) throws -> String {
        guard let first = lines.first, let colon = first.firstIndex(of: ":") else { throw AgentLibraryError.invalidDefinition }
        let value = first[first.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        let rest = Array(lines.dropFirst())
        if value.hasPrefix("|") || value.hasPrefix(">") {
            guard ["|", "|-", "|+", ">", ">-", ">+"].contains(value) else { throw AgentLibraryError.invalidDefinition }
            let indent = rest.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
                .map { $0.prefix(while: { $0 == " " }).count }.min() ?? 0
            guard indent > 0 || rest.allSatisfy({ $0.trimmingCharacters(in: .whitespaces).isEmpty }) else {
                throw AgentLibraryError.invalidDefinition
            }
            let body = rest.map { String($0.dropFirst(min(indent, $0.prefix(while: { $0 == " " }).count))) }
            let joined = value.hasPrefix("|") ? body.joined(separator: "\n")
                : body.split(separator: "", omittingEmptySubsequences: false)
                    .map { $0.joined(separator: " ") }.joined(separator: "\n")
            return joined.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let continuation = rest.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && !$0.hasPrefix("#") }
        if value.hasPrefix("\"") {
            let whole = ([value] + continuation).joined(separator: " ")
            guard whole.hasSuffix("\""), whole.count >= 2,
                  let decoded = try? JSONDecoder().decode(String.self, from: Data(whole.utf8)) else {
                throw AgentLibraryError.invalidDefinition
            }
            return decoded
        }
        if value.hasPrefix("'") {
            let whole = ([value] + continuation).joined(separator: " ")
            guard whole.hasSuffix("'"), whole.count >= 2 else { throw AgentLibraryError.invalidDefinition }
            let inner = String(whole.dropFirst().dropLast())
            guard !inner.replacingOccurrences(of: "''", with: "").contains("'") else { throw AgentLibraryError.invalidDefinition }
            return inner.replacingOccurrences(of: "''", with: "'")
        }
        guard !["[", "{", "&", "*", "!", "%", "@", "`"].contains(where: { value.hasPrefix($0) }) else {
            throw AgentLibraryError.invalidDefinition
        }
        let plain = ([value] + continuation).joined(separator: " ")
        let uncommented = plain.range(of: " #").map { String(plain[..<$0.lowerBound]) } ?? plain
        return uncommented.trimmingCharacters(in: .whitespaces)
    }

    static func quote(_ value: String) -> String { AgentLibraryTOML.quote(value) }

    // MARK: Codex agent role TOML

    static func parseCodexRole(_ text: String, name: String) throws -> AgentResourceDefinition {
        let lines = text.components(separatedBy: "\n")
        var strings: [String: String] = [:]
        var native: [AgentResourceNativeField] = []
        var seen: Set<String> = []
        var index = 0
        while index < lines.count {
            let line = lines[index]
            let content = AgentLibraryTOML.withoutComment(line).trimmingCharacters(in: .whitespaces)
            if content.isEmpty { index += 1; continue }
            // Tables and dotted keys have no flat representation here.
            guard !content.hasPrefix("["), let eq = AgentLibraryTOML.separator("=", in: content).first,
                  let keys = try? AgentLibraryTOML.keys(String(content[..<eq])), keys.count == 1,
                  seen.insert(keys[0]).inserted else { throw AgentLibraryError.unsupportedTOML }
            let key = keys[0]
            guard let lineEq = AgentLibraryTOML.separator("=", in: line).first else { throw AgentLibraryError.unsupportedTOML }
            let afterEq = line[line.index(after: lineEq)...]
            let value = afterEq.drop(while: { $0 == " " || $0 == "\t" })
            let start = index
            if value.hasPrefix("\"\"\"") || value.hasPrefix("'''") {
                let delimiter = String(value.prefix(3))
                // One scan from the opening delimiter through the rest of the
                // file: the decoder stops at the closing delimiter, and the
                // line it closed on is counted from what it left over.
                // Re-decoding the growing prefix once per line was quadratic.
                let source = ([String(value.dropFirst(3))] + lines[(index + 1)...]).joined(separator: "\n")
                guard let (decoded, rest) = try closeMultiline(source, delimiter: delimiter) else {
                    throw AgentLibraryError.unsupportedTOML
                }
                let restLines = rest.split(separator: "\n", omittingEmptySubsequences: false)
                index = lines.count - restLines.count
                let tail = String(restLines[0])
                guard AgentLibraryTOML.withoutComment(tail).trimmingCharacters(in: .whitespaces).isEmpty else {
                    throw AgentLibraryError.unsupportedTOML
                }
                if reservedKeys.contains(key) { strings[key] = decoded }
                else { native.append(.init(key: key, raw: lines[start...index].joined(separator: "\n"))) }
            } else {
                var expression = String(content[content.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
                while !AgentLibraryTOML.balanced(expression) && index + 1 < lines.count {
                    index += 1
                    expression += "\n" + AgentLibraryTOML.withoutComment(lines[index])
                }
                guard AgentLibraryTOML.balanced(expression) else { throw AgentLibraryError.unsupportedTOML }
                if reservedKeys.contains(key) {
                    guard let string = AgentLibraryTOML.parse(expression)?.string else { throw AgentLibraryError.invalidDefinition }
                    strings[key] = string
                } else {
                    native.append(.init(key: key, raw: lines[start...index].joined(separator: "\n")))
                }
            }
            index += 1
        }
        guard strings["name"] == name, let description = strings["description"],
              let body = strings["developer_instructions"] else { throw AgentLibraryError.invalidDefinition }
        return .init(kind: .subagent, name: name, description: description, body: normalizedBody(body), nativeFields: native)
    }

    /// Decodes a multiline string body up to its closing delimiter, or nil
    /// when `source` holds no closing delimiter yet.
    static func closeMultiline(_ source: String, delimiter: String) throws -> (String, String)? {
        let literal = delimiter == "'''"
        let quote: Character = literal ? "'" : "\""
        var chars = Array(source)
        // A newline right after the opening delimiter is not content.
        if chars.first == "\n" { chars.removeFirst() }
        var result = ""
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if c == quote {
                var run = 0
                while i + run < chars.count && chars[i + run] == quote { run += 1 }
                if run >= 3 {
                    guard run <= 5 else { throw AgentLibraryError.unsupportedTOML }
                    result += String(repeating: String(quote), count: run - 3)
                    return (result, String(chars[(i + run)...]))
                }
                result += String(repeating: String(quote), count: run); i += run; continue
            }
            if c == "\\" && !literal {
                guard i + 1 < chars.count else { return nil }
                let next = chars[i + 1]
                switch next {
                case "\\": result.append("\\"); i += 2
                case "\"": result.append("\""); i += 2
                case "n": result.append("\n"); i += 2
                case "t": result.append("\t"); i += 2
                case "r": result.append("\r"); i += 2
                case "b": result.append("\u{08}"); i += 2
                case "f": result.append("\u{0C}"); i += 2
                case "e": result.append("\u{1B}"); i += 2
                case "u", "U":
                    let width = next == "u" ? 4 : 8
                    guard i + 2 + width <= chars.count else { return nil }
                    guard let value = UInt32(String(chars[(i + 2)..<(i + 2 + width)]), radix: 16),
                          let scalar = Unicode.Scalar(value) else { throw AgentLibraryError.unsupportedTOML }
                    result.unicodeScalars.append(scalar); i += 2 + width
                case " ", "\t", "\n":
                    // Line-ending backslash: drop the newline and leading space.
                    var j = i + 1
                    while j < chars.count && (chars[j] == " " || chars[j] == "\t") { j += 1 }
                    guard j < chars.count else { return nil }
                    guard chars[j] == "\n" else { throw AgentLibraryError.unsupportedTOML }
                    while j < chars.count && (chars[j] == " " || chars[j] == "\t" || chars[j] == "\n") { j += 1 }
                    i = j
                default: throw AgentLibraryError.unsupportedTOML
                }
                continue
            }
            result.append(c); i += 1
        }
        return nil
    }

    /// A multiline basic string body that reads back as exactly `text`.
    static func multilineBasic(_ text: String) -> String {
        var out = ""
        let scalars = Array(text.unicodeScalars)
        var i = 0
        while i < scalars.count {
            let s = scalars[i]
            if s == "\"" {
                var run = 0
                while i + run < scalars.count && scalars[i + run] == "\"" { run += 1 }
                out += String(repeating: run >= 3 ? "\\\"" : "\"", count: run); i += run; continue
            }
            switch s {
            case "\\": out += "\\\\"
            case "\n", "\t": out.unicodeScalars.append(s)
            case "\r": out += "\\r"
            default:
                if s.value < 0x20 || s.value == 0x7F { out += String(format: "\\u%04X", s.value) }
                else { out.unicodeScalars.append(s) }
            }
            i += 1
        }
        return out
    }
}
