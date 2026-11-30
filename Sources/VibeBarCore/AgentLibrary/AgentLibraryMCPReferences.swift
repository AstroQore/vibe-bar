import Foundation

/// How an agent reads a reference to an environment variable in an MCP
/// server's headers (remote) and environment (command). Only those two
/// positions are converted; `command`, `args` and `url` are copied as
/// written, as before.
enum AgentMCPReferenceSyntax: Equatable {
    /// `${NAME}` and `${NAME:-default}` anywhere in a value.
    case dollar
    /// `${env:NAME}` anywhere in a value; no default form.
    case cursor
    /// Dedicated keys naming the variable: `bearer_token_env_var`
    /// (`Authorization: Bearer <value>`), `env_http_headers` (a header whole)
    /// and `env_vars` (a variable passed on under its own name).
    /// `http_headers` and `env` are sent as written.
    case codex
    /// No reference is read: values are sent as written.
    case none
}

extension AgentLibraryTarget {
    var referenceSyntax: AgentMCPReferenceSyntax {
        switch self {
        // Claude Code (docs: `${VAR}`, `${VAR:-default}`), Grok Build (bundled
        // user guide, 07-mcp-servers.md), Gemini CLI (settings loader; taken
        // from the reference implementation, not run here) and Muse Code
        // 1.4.25 (bundled import guide: `${VAR}` and `${VAR:-default}` in
        // stdio `env` and header values).
        case .claude, .grok, .gemini, .muse: .dollar
        // cursor.com/docs "Config interpolation"; cursor-agent 2026.09.18.
        case .cursor: .cursor
        // codex-cli 0.172.0: `--bearer-token-env-var`, `env_http_headers`, `env_vars`.
        case .codex: .codex
        // Antigravity sends `mcp_config.json` as written; Mistral Vibe 3.1.4
        // passes `env` and `headers` through unchanged (its own
        // `api_key_env` is not used here).
        case .antigravity, .mistralVibe: .none
        }
    }
}

/// The Library's neutral spelling of a reference is `${NAME}` (or
/// `${NAME:-default}`), as Claude Code writes it. Each agent's own spelling
/// is read into it (`decode`) and written out of it (`encode`), so a
/// definition shared Claude → Cursor → Claude comes back as written.
/// No variable's value is ever read here: only names move.
enum AgentMCPReferences {
    static let namePattern = "[A-Za-z_][A-Za-z0-9_]*"
    /// `${NAME}` or `${NAME:-default}`.
    static let reference = try! NSRegularExpression(pattern: #"\$\{("# + namePattern + #")(:-[^}]*)?\}"#)
    static let cursorReference = try! NSRegularExpression(pattern: #"\$\{env:("# + namePattern + #")\}"#)
    static let wholeName = try! NSRegularExpression(pattern: "^" + namePattern + "$")

    static func range(_ value: String) -> NSRange { NSRange(value.startIndex..., in: value) }
    static func hasReference(_ value: String) -> Bool {
        reference.firstMatch(in: value, range: range(value)) != nil
    }
    static func hasDefault(_ value: String) -> Bool {
        reference.matches(in: value, range: range(value)).contains { $0.range(at: 2).location != NSNotFound }
    }
    static func isName(_ value: String) -> Bool { wholeName.firstMatch(in: value, range: range(value)) != nil }
    /// The variable a value is in whole (`${NAME}`, no default), or nil.
    static func whole(_ value: String) -> String? {
        guard value.hasPrefix("${"), value.hasSuffix("}") else { return nil }
        let name = String(value.dropFirst(2).dropLast())
        return isName(name) ? name : nil
    }
    /// The variable `Authorization: Bearer ${NAME}` names, or nil.
    static func bearer(_ key: String, _ value: String) -> String? {
        guard key.caseInsensitiveCompare("Authorization") == .orderedSame, value.hasPrefix("Bearer ") else { return nil }
        return whole(String(value.dropFirst("Bearer ".count)))
    }
    static func toCursor(_ value: String) -> String {
        reference.stringByReplacingMatches(in: value, range: range(value), withTemplate: "\\${env:$1}")
    }
    static func fromCursor(_ value: String) -> String {
        cursorReference.stringByReplacingMatches(in: value, range: range(value), withTemplate: "\\${$1}")
    }

    /// Muse's escape: `$$` for each `$` that comes before `$` or `{`.
    static func museEscape(_ value: String) -> String {
        var out = ""
        var chars = Array(value)[...]
        while let c = chars.popFirst() {
            out.append(c)
            if c == "$", let next = chars.first, next == "$" || next == "{" { out.append("$") }
        }
        return out
    }
    /// The literal text of a Muse value written with `$$` escapes, or nil
    /// when it also holds a real reference (one value cannot be both).
    static func museLiteral(_ value: String) -> String? {
        var out = ""
        var chars = Array(value)[...]
        while let c = chars.popFirst() {
            if c == "$", chars.first == "$" { chars.removeFirst(); out.append("$"); continue }
            if c == "$", chars.first == "{" { return nil }
            out.append(c)
        }
        return out
    }
    /// The neutral value of one value as `target` writes it in `headers`/`env`.
    static func neutral(_ value: String, target: AgentLibraryTarget) -> String {
        target.referenceSyntax == .cursor ? fromCursor(value) : value
    }

    /// Reads `target`'s references into `definition` (already holding the
    /// native `headers`/`env` maps). A value the target sends as written
    /// that merely looks like a reference is recorded in `literalValues`.
    /// Anything that cannot be read unambiguously makes the transport
    /// `unknown`, so it is shown read-only and never rewritten.
    static func decode(_ definition: inout AgentMCPDefinition, fields: [String: AgentLibraryValue],
                       target: AgentLibraryTarget) {
        switch target.referenceSyntax {
        case .dollar:
            // Muse Code documents `$$` for a `$` before `$` or `{` in a
            // value it expands: such a value is literal text.
            guard target == .muse else { return }
            for (key, value) in definition.headers where value.contains("$$") {
                guard let text = museLiteral(value) else { definition.transport = .unknown; return }
                definition.headers[key] = text
                if hasReference(text) { definition.literalValues.insert("headers." + key) }
            }
            for (key, value) in definition.environment where value.contains("$$") {
                guard let text = museLiteral(value) else { definition.transport = .unknown; return }
                definition.environment[key] = text
                if hasReference(text) { definition.literalValues.insert("env." + key) }
            }
            return
        case .cursor:
            definition.headers = definition.headers.mapValues(fromCursor)
            definition.environment = definition.environment.mapValues(fromCursor)
            return
        case .none, .codex:
            for (key, value) in definition.headers where hasReference(value) { definition.literalValues.insert("headers." + key) }
            for (key, value) in definition.environment where hasReference(value) { definition.literalValues.insert("env." + key) }
        }
        guard target.referenceSyntax == .codex else { return }
        let remote = fields["url"] != nil
        func has(_ map: [String: String], _ key: String) -> Bool {
            map.keys.contains { $0.caseInsensitiveCompare(key) == .orderedSame }
        }
        if remote {
            if let raw = fields["bearer_token_env_var"] {
                // A header written out beside the variable: which one Codex
                // sends is not something the Library guesses.
                guard let name = raw.string, isName(name), !has(definition.headers, "Authorization") else {
                    definition.transport = .unknown; return
                }
                definition.headers["Authorization"] = "Bearer ${" + name + "}"
            }
            if let raw = fields["env_http_headers"] {
                guard let map = raw.stringMap else { definition.transport = .unknown; return }
                for (key, name) in map {
                    guard isName(name), !has(definition.headers, key) else { definition.transport = .unknown; return }
                    definition.headers[key] = "${" + name + "}"
                }
            }
        } else if let raw = fields["env_vars"] {
            guard let names = envVarNames(raw) else { definition.transport = .unknown; return }
            for name in names {
                guard definition.environment[name] == nil else { definition.transport = .unknown; return }
                definition.environment[name] = "${" + name + "}"
            }
        }
    }

    /// Codex `env_vars`: names, or `{ name, source }` tables whose source is
    /// this machine (`local`, or none). Anything else is nil.
    static func envVarNames(_ value: AgentLibraryValue) -> [String]? {
        guard case .array(let items) = value else { return nil }
        var names: [String] = []
        for item in items {
            if let name = item.string, isName(name) { names.append(name); continue }
            guard let table = item.object, let name = table["name"]?.string, isName(name),
                  Set(table.keys).isSubset(of: ["name", "source"]),
                  table["source"] == nil || table["source"] == .string("local") else { return nil }
            names.append(name)
        }
        return names
    }

    struct Encoded {
        var headers: [String: String] = [:]
        var environment: [String: String] = [:]
        /// Codex's dedicated keys, set only while a reference needs them.
        var extra: [String: AgentLibraryValue] = [:]
    }

    /// `definition`'s headers and environment in `target`'s spelling, with
    /// the smallest change: a value whose neutral meaning is what the target
    /// already holds keeps the target's own spelling. A reference the target
    /// cannot read is refused (`unsupportedReference`); it is never written
    /// as a literal `${…}` and never resolved to the variable's value.
    static func encode(_ definition: AgentMCPDefinition, target: AgentLibraryTarget,
                       existing: [String: AgentLibraryValue]?) throws -> Encoded {
        let remote = definition.transport != .stdio
        let headers = remote ? definition.headers : [:]
        let environment = remote ? [:] : definition.environment
        // Literal `${…}` text stays literal on every target: written as is
        // where the target sends it as written, escaped where the target has
        // a documented escape (Muse's `$$`), refused everywhere else. A
        // literal never becomes a reference, nor a reference a literal.
        func literal(_ prefix: String, _ key: String) -> Bool {
            definition.literalValues.contains(prefix + key)
        }
        var result = Encoded()
        switch target.referenceSyntax {
        case .dollar, .cursor:
            let old = existing.map { (($0[target.headerKey]?.stringMap) ?? [:], ($0["env"]?.stringMap) ?? [:]) }
            for (key, value) in headers {
                result.headers[key] = try plain(value, old: old?.0[key], target: target,
                                                literal: literal("headers.", key))
            }
            for (key, value) in environment {
                result.environment[key] = try plain(value, old: old?.1[key], target: target,
                                                    literal: literal("env.", key))
            }
        case .none:
            for (key, value) in headers {
                guard literal("headers.", key) || !hasReference(value) else { throw AgentLibraryError.unsupportedReference }
                result.headers[key] = value
            }
            for (key, value) in environment {
                guard literal("env.", key) || !hasReference(value) else { throw AgentLibraryError.unsupportedReference }
                result.environment[key] = value
            }
        case .codex:
            // Unchanged meaning: keep Codex's own keys as they are written,
            // `env_vars` tables and all.
            if let existing {
                let current = AgentLibraryService.decode(name: definition.name, fields: existing, target: target)
                if current.transport == definition.transport, current.headers == headers,
                   current.environment == environment, current.literalValues == definition.literalValues {
                    result.headers = existing[target.headerKey]?.stringMap ?? [:]
                    result.environment = existing["env"]?.stringMap ?? [:]
                    for key in remote ? ["bearer_token_env_var", "env_http_headers"] : ["env_vars"] {
                        if let value = existing[key] { result.extra[key] = value }
                    }
                    return result
                }
            }
            var bearer: String?
            var fromEnv: [String: AgentLibraryValue] = [:]
            for key in headers.keys.sorted() {
                let value = headers[key]!
                if literal("headers.", key) || !hasReference(value) { result.headers[key] = value }
                else if bearer == nil, let name = Self.bearer(key, value) { bearer = name }
                else if let name = whole(value) { fromEnv[key] = .string(name) }
                else { throw AgentLibraryError.unsupportedReference }
            }
            var passed: [String] = []
            for key in environment.keys.sorted() {
                let value = environment[key]!
                if literal("env.", key) || !hasReference(value) { result.environment[key] = value }
                else if whole(value) == key { passed.append(key) }
                else { throw AgentLibraryError.unsupportedReference }
            }
            if let bearer { result.extra["bearer_token_env_var"] = .string(bearer) }
            if !fromEnv.isEmpty { result.extra["env_http_headers"] = .object(fromEnv) }
            if !passed.isEmpty {
                // The user's own `{ name, source }` tables stay while they
                // name the same variables.
                if let old = existing?["env_vars"], envVarNames(old)?.sorted() == passed {
                    result.extra["env_vars"] = old
                } else {
                    result.extra["env_vars"] = .array(passed.map(AgentLibraryValue.string))
                }
            }
        }
        return result
    }

    private static func plain(_ value: String, old: String?,
                              target: AgentLibraryTarget, literal: Bool) throws -> String {
        if literal {
            // Claude Code, Grok Build, Gemini CLI and Cursor document no
            // escape: the text would be expanded there.
            guard target == .muse else { throw AgentLibraryError.unsupportedReference }
            return museEscape(value)
        }
        if let old, neutral(old, target: target) == value { return old }
        guard target.referenceSyntax == .cursor, hasReference(value) else { return value }
        // Cursor's own spelling has no default form.
        guard !hasDefault(value) else { throw AgentLibraryError.unsupportedReference }
        return toCursor(value)
    }
}

extension AgentLibraryService {
    /// Brings what earlier versions delivered in line with what this one
    /// writes, touching only what Vibe Bar's receipts say it owns:
    /// Antigravity's extra rule-file links are added (or removed) to follow
    /// the Gemini CLI row, and an MCP copy that an earlier version wrote with
    /// a `${NAME}` the target sends as written is shared again in the
    /// target's own spelling. Entries the user owns are only reported
    /// (`unsupportedReference`, with the server's name). Nothing else is
    /// rewritten; the host calls this when the user opens the Library.
    public func reconcileDeliveries() -> AgentLibraryMutationResult {
        var result = reconcileInstructionAliases()
        result.merge(reconcileMCPReferences())
        return result
    }

    func reconcileMCPReferences() -> AgentLibraryMutationResult {
        var result = AgentLibraryMutationResult()
        guard let receipts = try? mcpReceipts() else { return result }
        for target in AgentLibraryTarget.allCases {
            guard let document = try? mcpFile(target) else { continue }
            for name in document.entries.keys.sorted() {
                let fields = document.entries[name]!
                let definition = Self.decode(name: name, fields: fields, target: target)
                guard !definition.literalValues.isEmpty else { continue }
                if let receipt = receipts[Self.operationToken(target: target, name: name)],
                   receipt.fingerprint == Self.definitionFingerprint(fields),
                   let source = try? mcpFile(receipt.source), let sourceFields = source.entries[name] {
                    let original = Self.decode(name: name, fields: sourceFields, target: receipt.source)
                    // Written by an earlier version with the source's values
                    // as they were: share it again, now converted. Keys of
                    // the target's own (timeouts, flags) are kept as written.
                    let delivered = original.transport == definition.transport && original.command == definition.command
                        && original.args == definition.args && original.url == definition.url
                        && original.headers == definition.headers && original.environment == definition.environment
                    if delivered, let revision = try? mcpFile(target).snapshot.revision {
                        do {
                            let shared = try shareMCPDefinition(source: receipt.source, name: name,
                                                                sourceRevision: source.snapshot.revision,
                                                                targets: [target: revision])
                            result.changed += shared.changed.filter { !result.changed.contains($0) }
                            result.backups += shared.backups
                            result.problems += shared.problems.map { .init(target: $0.target, code: $0.code, name: name) }
                        } catch { result.problems.append(.init(target: target, code: Self.code(error), name: name)) }
                        continue
                    }
                }
                result.problems.append(.init(target: target, code: AgentLibraryError.unsupportedReference.code, name: name))
            }
        }
        return result
    }
}
