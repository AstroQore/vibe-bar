import Foundation

/// How a client is shown Vibe Bar's tool names.
///
/// `dotted` (`quota.get`) is the published vocabulary and what every client
/// sees unless it is known to refuse it. `underscore` (`quota_get`) is the
/// same tool for a client that only accepts `[A-Za-z0-9_-]`.
public enum MCPToolNameStyle: String, Sendable, CaseIterable {
    case dotted
    case underscore
}

/// The two spellings of every tool name, and who gets which.
///
/// Antigravity (the desktop app and the `agy` CLI share one language server)
/// namespaces an MCP tool as `mcp_<server>_<tool>` and requires that whole
/// name to match `^[a-zA-Z0-9_-]{1,64}$`; a tool that fails is listed but can
/// never be enabled. A dot is legal under the MCP specification, so the dotted
/// names stay the default and the underscore spelling is an addition:
///
/// - `tools/call` accepts both spellings of every tool, always.
/// - `tools/list`, `initialize`'s instructions, the `vibebar://` resources and
///   error messages use one spelling per *request*, chosen by
///   `params._meta["vibebar/toolNames"]`.
/// - The `--mcp-stdio` bridge (one process per client) sets that key on every
///   request once it has seen a known strict client's `initialize`
///   (`strictClientNames`), or when it was started with
///   `--tool-names=underscore`. Nothing else is tagged, so every other client
///   keeps exactly the list it had.
///
/// The socket server is shared by every connection and cannot tell them
/// apart, which is why the choice travels inside each request rather than
/// being remembered by the server.
public enum MCPToolNaming {
    /// The request `_meta` key that selects a spelling.
    public static let metaKey = "vibebar/toolNames"

    /// `--tool-names=underscore` (or `--tool-names underscore`) beside
    /// `--mcp-stdio`. A manual override for a strict client the bridge does
    /// not recognise; the Library never writes it.
    public static let commandLineOption = "--tool-names"

    /// `initialize` `clientInfo.name` values of clients that refuse dotted
    /// names. `antigravity-client` is the name Antigravity's language server
    /// (app and `agy` alike) hands its MCP client.
    public static let strictClientNames: Set<String> = ["antigravity-client"]

    /// What the strictest known client accepts for its *prefixed* name.
    public static let strictNamePattern = "^[a-zA-Z0-9_-]{1,64}$"

    /// Every tool Vibe Bar can list, in its published (dotted) spelling.
    /// The memory tools are included whether or not a vault is bound: a name
    /// must resolve the same way regardless of the app's state.
    public static var dottedNames: [String] {
        MCPToolCatalog.all.map(\.name) + MemoryMCPSurface.tools.map(\.name)
    }

    /// `quota.get` → `quota_get`. Total and injective over `dottedNames`
    /// (`MCPToolNamingTests`), which is what makes the reverse lookup exact.
    public static func spelled(_ dotted: String, _ style: MCPToolNameStyle) -> String {
        switch style {
        case .dotted: return dotted
        case .underscore: return dotted.replacingOccurrences(of: ".", with: "_")
        }
    }

    private static let canonicalByName: [String: String] = {
        var map: [String: String] = [:]
        for name in dottedNames {
            map[name] = name
            map[spelled(name, .underscore)] = name
        }
        return map
    }()

    /// The dotted name a requested name stands for, under either spelling;
    /// `nil` for a name that is not a tool.
    public static func canonicalName(for requested: String) -> String? {
        canonicalByName[requested]
    }

    // MARK: Choosing a style

    /// The spelling a request asked for. Anything but an explicit
    /// `underscore` is the default.
    public static func style(params: MCPJSON?) -> MCPToolNameStyle {
        guard let raw = params?["_meta"]?[metaKey]?.stringValue,
              let style = MCPToolNameStyle(rawValue: raw)
        else { return .dotted }
        return style
    }

    /// `underscore` for a client known to refuse dotted names, else `nil`.
    public static func style(clientName: String?) -> MCPToolNameStyle? {
        guard let name = clientName?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        return strictClientNames.contains(name) ? .underscore : nil
    }

    public enum ArgumentError: Error, Equatable, CustomStringConvertible {
        case unknownValue(String)

        public var description: String {
            switch self {
            case let .unknownValue(value):
                return "vibebar: ignoring \(MCPToolNaming.commandLineOption)=\(value); "
                    + "expected one of: "
                    + MCPToolNameStyle.allCases.map(\.rawValue).joined(separator: ", ")
                    + "."
            }
        }
    }

    /// The style forced on the command line, if any.
    public static func style(arguments: [String]) throws -> MCPToolNameStyle? {
        var value: String?
        var iterator = arguments.dropFirst().makeIterator()
        while let argument = iterator.next() {
            if argument == commandLineOption {
                value = iterator.next() ?? ""
            } else if argument.hasPrefix(commandLineOption + "=") {
                value = String(argument.dropFirst(commandLineOption.count + 1))
            }
        }
        guard let value else { return nil }
        guard let style = MCPToolNameStyle(rawValue: value) else { throw ArgumentError.unknownValue(value) }
        return style
    }

    // MARK: Respelling prose

    private static let families: [String] = {
        var seen: [String] = []
        for name in dottedNames {
            guard let dot = name.firstIndex(of: ".") else { continue }
            let family = String(name[..<dot])
            if !seen.contains(family) { seen.append(family) }
        }
        return seen
    }()

    /// Rewrite every whole-token tool name (and `family.*` wildcard) in
    /// `text` into `style`. Only names Vibe Bar lists are touched, so
    /// `memory.json`, `muse.ai` or a model id never change.
    public static func respell(_ text: String, style: MCPToolNameStyle) -> String {
        guard style == .underscore, text.contains(".") else { return text }
        let tokens = dottedNames + families.map { $0 + ".*" }
        var result = text
        // Longest first, so no name is rewritten inside a longer one.
        for token in tokens.sorted(by: { $0.count > $1.count }) where result.contains(token) {
            result = replaceWholeTokens(token, with: token.replacingOccurrences(of: ".", with: "_"), in: result)
        }
        return result
    }

    private static func isNameCharacter(_ character: Character) -> Bool {
        character.isASCII && (character.isLetter || character.isNumber || character == "_" || character == "-")
    }

    private static func replaceWholeTokens(_ token: String, with replacement: String, in text: String) -> String {
        var output = ""
        var cursor = text.startIndex
        var searchStart = text.startIndex
        while let range = text.range(of: token, range: searchStart..<text.endIndex) {
            let before = range.lowerBound > text.startIndex ? text[text.index(before: range.lowerBound)] : nil
            let after = range.upperBound < text.endIndex ? text[range.upperBound] : nil
            let afterNext: Character? = {
                guard range.upperBound < text.endIndex else { return nil }
                let next = text.index(after: range.upperBound)
                return next < text.endIndex ? text[next] : nil
            }()
            let startsToken = before.map { !isNameCharacter($0) && $0 != "." } ?? true
            // A trailing dot ends the sentence unless a name character follows it.
            let endsToken = after.map { character in
                if isNameCharacter(character) { return false }
                if character == "." { return !(afterNext.map(isNameCharacter) ?? false) }
                return true
            } ?? true
            if startsToken, endsToken {
                output += text[cursor..<range.lowerBound]
                output += replacement
                cursor = range.upperBound
            }
            searchStart = range.upperBound
        }
        output += text[cursor..<text.endIndex]
        return output
    }

    // MARK: Respelling wire objects

    /// A tool as `tools/list` shows it in `style`.
    public static func listed(_ tool: MCPTool, style: MCPToolNameStyle) -> MCPTool {
        guard style == .underscore else { return tool }
        return MCPTool(
            name: spelled(tool.name, style),
            title: tool.title,
            description: respell(tool.description, style: style),
            inputSchema: tool.inputSchema
        )
    }

    /// An `isError` tool result with its text respelled; any other result is
    /// returned unchanged, because a successful answer is data the tool read
    /// (a transcript may quote `quota.get`) and must reach the caller intact.
    public static func respellingErrorResult(_ result: MCPJSON, style: MCPToolNameStyle) -> MCPJSON {
        guard style == .underscore,
              result["isError"]?.boolValue == true,
              var fields = result.objectValue,
              let content = fields["content"]?.arrayValue
        else { return result }
        fields["content"] = .array(content.map { item in
            guard var itemFields = item.objectValue, let text = itemFields["text"]?.stringValue else { return item }
            itemFields["text"] = .string(respell(text, style: style))
            return .object(itemFields)
        })
        return .object(fields)
    }

    public static func respelling(_ error: MCPRPCError, style: MCPToolNameStyle) -> MCPRPCError {
        guard style == .underscore else { return error }
        return MCPRPCError(code: error.code, message: respell(error.message, style: style), data: error.data)
    }
}
