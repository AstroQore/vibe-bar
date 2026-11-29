import Foundation

/// Hooks make an agent run shell commands on its own events. This inventory
/// lists every entry already in the agents' hook files, whoever wrote it,
/// without executing anything; command text is redacted before it leaves
/// this file. The Library's own hooks are written entry by entry, only
/// after an explicit confirmation, in `AgentLibraryHookWrites.swift`.
public struct AgentHookSource: Sendable, Identifiable {
    public let target: AgentLibraryTarget
    public let path: String
    public let status: AgentLibraryFileStatus
    public let errorCode: String?
    public var id: String { target.rawValue + "|" + path }
}

public struct AgentHookEntry: Sendable, Identifiable {
    public let id: String
    public let target: AgentLibraryTarget
    public let path: String
    public let event: String
    public let matcher: String?
    /// `command`, `http`, `prompt`, `agent` — as the file names it.
    public let handlerType: String
    /// Redacted, single-line and truncated; never the raw command.
    public let summary: String
    public let timeout: Int?
}

public struct AgentHookInventory: Sendable {
    public let sources: [AgentHookSource]
    public let entries: [AgentHookEntry]
    public static let empty = AgentHookInventory(sources: [], entries: [])
}

extension AgentLibraryService {
    /// User-level hook files checked against each installed agent. Claude
    /// Code and Codex nest handlers under a matcher group; Cursor lists them
    /// flat under each event.
    public static let hookSources: [(target: AgentLibraryTarget, path: String)] = [
        (.claude, ".claude/settings.json"),
        (.codex, ".codex/hooks.json"),
        (.cursor, ".cursor/hooks.json"),
    ]

    public func hookInventory() -> AgentHookInventory {
        var sources: [AgentHookSource] = []
        var entries: [AgentHookEntry] = []
        for (target, relative) in Self.hookSources {
            do {
                let read = try files.readOnly(relative)
                guard let data = read.data else {
                    sources.append(.init(target: target, path: read.path, status: .missing, errorCode: nil)); continue
                }
                guard let root = try? JSONDecoder().decode([String: AgentLibraryValue].self, from: data) else {
                    throw AgentLibraryError.invalidDocument
                }
                entries += Self.hookEntries(root, target: target, path: read.path)
                sources.append(.init(target: target, path: read.path, status: .ready, errorCode: nil))
            } catch {
                sources.append(.init(target: target, path: files.home.appendingPathComponent(relative).path,
                                     status: Self.status(error), errorCode: Self.code(error)))
            }
        }
        return .init(sources: sources, entries: entries)
    }

    static func hookEntries(_ root: [String: AgentLibraryValue], target: AgentLibraryTarget, path: String) -> [AgentHookEntry] {
        guard let events = root["hooks"]?.object else { return [] }
        var result: [AgentHookEntry] = []
        for event in events.keys.sorted() {
            guard case .array(let groups)? = events[event] else { continue }
            for (groupIndex, group) in groups.enumerated() {
                guard let object = group.object else { continue }
                let matcher = object["matcher"]?.string.map(redactHookText)
                let handlers: [AgentLibraryValue]
                if case .array(let nested)? = object["hooks"] { handlers = nested } else { handlers = [group] }
                for (handlerIndex, handler) in handlers.enumerated() {
                    guard let fields = handler.object else { continue }
                    let text = fields["command"]?.string ?? fields["url"]?.string ?? fields["prompt"]?.string ?? ""
                    var timeout: Int?
                    if case .integer(let value)? = fields["timeout"] { timeout = Int(value) }
                    result.append(.init(id: [target.rawValue, event, String(groupIndex), String(handlerIndex)].joined(separator: "|"),
                                        target: target, path: path, event: event, matcher: matcher,
                                        handlerType: fields["type"]?.string ?? "command",
                                        summary: redactHookText(text), timeout: timeout))
                }
            }
        }
        return result
    }

    /// Credential-shaped text (keys, bearer tokens, JWTs, `*_TOKEN=` style
    /// assignments, `--token`-style flags, long token-like runs) is masked,
    /// whitespace collapsed and the result cut to 200 characters. The
    /// quote-aware assignment and flag rules run first, so a quoted value
    /// with spaces is masked whole before the generic redactor (which stops
    /// at the first space) can split it.
    public static func redactHookText(_ raw: String) -> String {
        var text = raw
        // A quoted value runs to its closing quote, or to the end when unclosed.
        let value = #"("[^"]*(?:"|$)|'[^']*(?:'|$)|[^\s&;'"]+)"#
        if let assignment = try? NSRegularExpression(
            pattern: #"(?i)\b([A-Za-z0-9_]*(?:key|token|secret|passw(?:or)?d|auth|cookie|credential)[A-Za-z0-9_]*)\s*=\s*"# + value) {
            text = assignment.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text),
                                                       withTemplate: "$1=" + VisibleSecretRedactor.placeholder)
        }
        if let flag = try? NSRegularExpression(
            pattern: #"(?i)(--?(?:api[-_]?key|token|secret|password|auth)(?:=|\s+))"# + value) {
            text = flag.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text),
                                                 withTemplate: "$1" + VisibleSecretRedactor.placeholder)
        }
        text = VisibleSecretRedactor.redact(text) ?? ""
        text = SafeLog.sanitize(text).replacingOccurrences(of: "\t", with: " ")
        return text.count > 200 ? String(text.prefix(199)) + "…" : text
    }
}
