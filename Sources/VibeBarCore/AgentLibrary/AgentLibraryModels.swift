import Foundation

public enum AgentLibraryTarget: String, Codable, CaseIterable, Identifiable, Sendable {
    case codex, claude, cursor, gemini, grok, antigravity, mistralVibe, muse
    public var id: String { rawValue }
    public var mcpRelativePath: String {
        switch self {
        case .codex: ".codex/config.toml"
        case .claude: ".claude.json"
        case .cursor: ".cursor/mcp.json"
        case .gemini: ".gemini/settings.json"
        case .grok: ".grok/config.toml"
        // Shared by the Antigravity app and the agy CLI.
        case .antigravity: ".gemini/config/mcp_config.json"
        // `[[mcp_servers]]` array tables; Vibe rewrites the file under a flock.
        case .mistralVibe: ".vibe/config.toml"
        // `mcpServers` in Muse Code's user settings (`muse mcp add --user`).
        case .muse: ".config/muse/settings.json"
        }
    }
    public var instructionRelativePath: String? {
        switch self {
        case .codex: ".codex/AGENTS.md"
        case .claude: ".claude/CLAUDE.md"
        case .gemini: ".gemini/GEMINI.md"
        // Grok Build's bundled user guide: `~/.grok/AGENTS.md` holds global rules.
        case .grok: ".grok/AGENTS.md"
        // Vibe reads `$VIBE_HOME/AGENTS.md` as user-level instructions.
        case .mistralVibe: ".vibe/AGENTS.md"
        // Antigravity reads Gemini CLI's `.gemini/GEMINI.md`; see `instructionHost`.
        // Muse Code has no user rules file of its own that could be confirmed.
        case .cursor, .antigravity, .muse: nil
        }
    }
    /// Further global rule files this agent reads besides its host's file:
    /// Antigravity also reads `~/.gemini/config/GEMINI.md` and
    /// `~/.gemini/config/AGENTS.md`. The Library only ever links them to the
    /// shared source, so every location resolves to one file, which
    /// Antigravity loads once. They are never a row of their own.
    public var instructionAliasRelativePaths: [String] {
        self == .antigravity ? [".gemini/config/GEMINI.md", ".gemini/config/AGENTS.md"] : []
    }
    /// The agent whose global instruction file this agent reads instead of
    /// a file of its own. The file stays that agent's single row and receipt.
    public var instructionHost: AgentLibraryTarget? { self == .antigravity ? .gemini : nil }
    /// Every agent that reads this agent's instruction file, itself first.
    public var instructionReaders: [AgentLibraryTarget] {
        [self] + Self.allCases.filter { $0.instructionHost == self }
    }
    /// Agents that also read this agent's instruction file through a
    /// compatibility switch of their own (on by default): Grok Build's
    /// `compat.claude.agents` reads `~/.claude/CLAUDE.md`. Linking both files
    /// to one shared source makes such an agent read it twice; the Library
    /// says so and never changes the switch.
    public var instructionCompatReaders: [AgentLibraryTarget] { self == .claude ? [.grok] : [] }
    var isTOML: Bool { self == .codex || self == .grok || self == .mistralVibe }
    /// Vibe keeps servers as `[[mcp_servers]]` array tables named by a
    /// `name` key, not `[mcp_servers.<name>]` tables.
    var tomlArrayTables: Bool { self == .mistralVibe }
    /// A verified `enabled` flag with Codex's meaning.
    var supportsEnabled: Bool { self == .codex || self == .grok }
    var headerKey: String { self == .codex ? "http_headers" : "headers" }
}

public enum AgentLibraryFileStatus: String, Codable, Sendable {
    case ready, missing, invalid, unsafe, unsupported
}

public enum AgentMCPTransport: String, Codable, Sendable { case stdio, http, sse, unknown }

/// Explicit editing data only. Ordinary inventory never projects these values.
public indirect enum AgentLibraryValue: Codable, Equatable, Sendable {
    case string(String), integer(Int64), unsignedInteger(UInt64), number(Double), bool(Bool), array([AgentLibraryValue])
    case object([String: AgentLibraryValue]), null
    /// A TOML expression retained verbatim; changing or moving it is refused.
    case opaqueTOML(String)

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let value = try? c.decode(Bool.self) { self = .bool(value) }
        else if let value = try? c.decode(String.self) { self = .string(value) }
        else if let value = try? c.decode(Int64.self) { self = .integer(value) }
        else if let value = try? c.decode(UInt64.self) { self = .unsignedInteger(value) }
        else if let value = try? c.decode(Double.self) { self = .number(value) }
        else if let value = try? c.decode([AgentLibraryValue].self) { self = .array(value) }
        else {
            let value = try c.decode([String: AgentLibraryValue].self)
            if value.count == 1, case let .string(raw)? = value["$preservedTOML"] { self = .opaqueTOML(raw) }
            else { self = .object(value) }
        }
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let value): try c.encode(value)
        case .integer(let value): try c.encode(value)
        case .unsignedInteger(let value): try c.encode(value)
        case .number(let value): try c.encode(value)
        case .bool(let value): try c.encode(value)
        case .array(let value): try c.encode(value)
        case .object(let value): try c.encode(value)
        case .null: try c.encodeNil()
        case .opaqueTOML(let value): try c.encode(["$preservedTOML": value])
        }
    }
    var string: String? { if case .string(let value) = self { value } else { nil } }
    var object: [String: AgentLibraryValue]? { if case .object(let value) = self { value } else { nil } }
    var strings: [String]? {
        guard case .array(let values) = self else { return nil }
        let result = values.compactMap(\.string)
        return result.count == values.count ? result : nil
    }
    var stringMap: [String: String]? {
        guard let values = object else { return nil }
        let result = values.compactMapValues(\.string)
        return result.count == values.count ? result : nil
    }
}

public struct AgentMCPDefinition: Codable, Equatable, Sendable {
    public var name: String
    public var transport: AgentMCPTransport
    public var command: String?
    public var args: [String]
    public var environment: [String: String]
    public var url: String?
    public var headers: [String: String]
    public var rawFields: [String: AgentLibraryValue]
    public var sourceTarget: AgentLibraryTarget?
    /// Header and environment values (`headers.<key>`, `env.<key>`) whose
    /// text looks like a `${NAME}` reference but that the source agent sends
    /// as written. Every other `${NAME}` in `headers` and `environment` is a
    /// reference to the variable, in the Library's neutral spelling
    /// (`AgentMCPReferences`).
    public var literalValues: Set<String>
    /// A remote server's header helper: a shell command the agent runs to get
    /// request headers (`AgentLibraryTarget.headerHelperKey` names each
    /// agent's key). The command is shown and moved as written; it is never
    /// run, and its output never exists here.
    public var headersHelper: String?
    public init(name: String, transport: AgentMCPTransport = .stdio, command: String? = nil,
                args: [String] = [], environment: [String: String] = [:], url: String? = nil,
                headers: [String: String] = [:], rawFields: [String: AgentLibraryValue] = [:],
                sourceTarget: AgentLibraryTarget? = nil, literalValues: Set<String> = [],
                headersHelper: String? = nil) {
        self.name = name; self.transport = transport; self.command = command
        self.args = args; self.environment = environment; self.url = url
        self.headers = headers; self.rawFields = rawFields; self.sourceTarget = sourceTarget
        self.literalValues = literalValues
        self.headersHelper = headersHelper
    }
}

public struct AgentLibraryFileSummary: Sendable, Identifiable {
    public let target: AgentLibraryTarget
    public let path: String
    public let revision: String
    public let status: AgentLibraryFileStatus
    public let errorCode: String?
    public var id: String { target.rawValue }
}

public struct AgentMCPDefinitionSummary: Sendable, Identifiable {
    public let id: String
    public let name: String
    /// Opaque action identity accepted by read/delete/share.
    public let operationName: String
    public let target: AgentLibraryTarget
    public let path: String
    public let revision: String
    public let transport: AgentMCPTransport
    public let redactedDescription: String
    public let sharedWith: [AgentLibraryTarget]
    public let matchingTargets: [AgentLibraryTarget]
    public let status: AgentLibraryFileStatus
    public let errorCode: String?
    public let projectionOwned: Bool
    public let sharedSourceTarget: AgentLibraryTarget?
    /// Rows for one server name across targets share this identity. It is
    /// derived from the real name, so redacted display names cannot merge.
    public let groupID: String
    /// Targets this definition cannot be shared into, with the error code the
    /// share would fail with (transport, name rules, unportable fields).
    public let unsupportedTargets: [AgentLibraryTarget: String]
    /// The same refusals, itemised: which setting, why the target cannot
    /// carry it, and whether leaving it out would break authentication.
    /// Key names only; no value is ever part of a blocker.
    public let shareBlockers: [AgentLibraryTarget: [AgentMCPShareBlocker]]
    /// What the server is, whatever it is called (`AgentMCPEndpoint`):
    /// a digest of the normalised URL or command, nil when unknown.
    public let endpointID: String?
    /// The endpoint's host, or its command and package, redacted; nil when
    /// the endpoint is unknown. Never a full URL or argument list.
    public let endpointLabel: String?
    /// For every other agent with this name and the same endpoint whose
    /// definition is not equal: which settings differ (names, never values).
    public let differences: [AgentLibraryTarget: [AgentMCPSettingDifference]]
    /// Other server names (redacted) that reach the same endpoint, in any agent.
    public let sameEndpointNames: [String]

    public init(id: String, name: String, operationName: String, target: AgentLibraryTarget, path: String,
                revision: String, transport: AgentMCPTransport, redactedDescription: String,
                sharedWith: [AgentLibraryTarget], matchingTargets: [AgentLibraryTarget],
                status: AgentLibraryFileStatus, errorCode: String?, projectionOwned: Bool,
                sharedSourceTarget: AgentLibraryTarget?, groupID: String,
                unsupportedTargets: [AgentLibraryTarget: String],
                shareBlockers: [AgentLibraryTarget: [AgentMCPShareBlocker]] = [:],
                endpointID: String? = nil, endpointLabel: String? = nil,
                differences: [AgentLibraryTarget: [AgentMCPSettingDifference]] = [:],
                sameEndpointNames: [String] = []) {
        self.id = id; self.name = name; self.operationName = operationName; self.target = target
        self.path = path; self.revision = revision; self.transport = transport
        self.redactedDescription = redactedDescription; self.sharedWith = sharedWith
        self.matchingTargets = matchingTargets; self.status = status; self.errorCode = errorCode
        self.projectionOwned = projectionOwned; self.sharedSourceTarget = sharedSourceTarget
        self.groupID = groupID; self.unsupportedTargets = unsupportedTargets
        self.shareBlockers = shareBlockers; self.endpointID = endpointID; self.endpointLabel = endpointLabel
        self.differences = differences; self.sameEndpointNames = sameEndpointNames
    }
}

public struct AgentMCPInventory: Sendable {
    public let files: [AgentLibraryFileSummary]
    public let definitions: [AgentMCPDefinitionSummary]
}
public struct AgentMCPEditDocument: Sendable {
    public let definition: AgentMCPDefinition
    public let revision: String
}
public struct AgentInstructionSummary: Sendable, Identifiable {
    public let id: String
    public let target: AgentLibraryTarget?
    public let path: String
    public let resolvedPath: String?
    public let revision: String
    public let status: AgentLibraryFileStatus
    public let isSymlink: Bool
    public let isCanonical: Bool
    public let overridePath: String?
    public let projectionOwned: Bool
    public let errorCode: String?
    /// The leaf link's own text, as written by whoever created it.
    public let linkDestination: String?
    /// The agent reads the same file as the shared instructions: its link
    /// chain ends where the canonical file's does, whoever created the link
    /// (or the canonical file links to this agent's own file). Sharing is
    /// recognised by path alone; ownership is still `projectionOwned`.
    public let sharesCanonical: Bool
    /// Digest of the file's bytes when it could be read; lets the share state
    /// tell a regular file that already matches the canonical text from one
    /// that would conflict with it.
    public let contentDigest: String?
    /// The extra rule files the agents reading this row also load
    /// (`AgentLibraryTarget.instructionAliasRelativePaths`), each with
    /// whether it leads to the shared file. Empty for every other row.
    public let aliases: [AgentInstructionAlias]

    public init(id: String, target: AgentLibraryTarget?, path: String, resolvedPath: String?, revision: String,
                status: AgentLibraryFileStatus, isSymlink: Bool, isCanonical: Bool, overridePath: String?,
                projectionOwned: Bool, errorCode: String?, linkDestination: String?, sharesCanonical: Bool,
                contentDigest: String? = nil, aliases: [AgentInstructionAlias] = []) {
        self.id = id; self.target = target; self.path = path; self.resolvedPath = resolvedPath
        self.revision = revision; self.status = status; self.isSymlink = isSymlink; self.isCanonical = isCanonical
        self.overridePath = overridePath; self.projectionOwned = projectionOwned; self.errorCode = errorCode
        self.linkDestination = linkDestination; self.sharesCanonical = sharesCanonical
        self.contentDigest = contentDigest
        self.aliases = aliases
    }
}
/// One extra rule file an agent reads beside its host's instruction file.
public struct AgentInstructionAlias: Sendable, Identifiable, Equatable {
    /// The agent that reads it.
    public let target: AgentLibraryTarget
    public let path: String
    /// Missing, ready (a file or a link that can be read), or why not.
    public let status: AgentLibraryFileStatus
    /// Its link chain ends at the shared file.
    public let sharesCanonical: Bool
    /// A Library receipt covers the link and it is still as written.
    public let projectionOwned: Bool
    /// Holds something other than the shared file (a regular file with other
    /// text, or a link elsewhere): the Library leaves it and reports it.
    public let conflict: Bool
    public var id: String { path }
}
public struct AgentInstructionDocument: Sendable {
    public let id: String
    public let text: String
    public let revision: String
}
public struct AgentLibraryProblem: Sendable {
    public let target: AgentLibraryTarget?
    public let code: String
    /// The MCP server (real name; redact before showing) a problem is about,
    /// when one operation covers several servers.
    public let name: String?
    /// For a refused share: what exactly the target cannot carry.
    public let blockers: [AgentMCPShareBlocker]
    public init(target: AgentLibraryTarget?, code: String, name: String? = nil,
                blockers: [AgentMCPShareBlocker] = []) {
        self.target = target; self.code = code; self.name = name; self.blockers = blockers
    }
}
public struct AgentLibraryBackup: Codable, Sendable, Identifiable {
    public let id: String
    public let relativePath: String
    public let createdAt: Date
}
public struct AgentLibraryMutationResult: Sendable {
    public var changed: [AgentLibraryTarget]
    public var unchanged: [AgentLibraryTarget]
    public var problems: [AgentLibraryProblem]
    public var backups: [AgentLibraryBackup]
    public init(changed: [AgentLibraryTarget] = [], unchanged: [AgentLibraryTarget] = [],
                problems: [AgentLibraryProblem] = [], backups: [AgentLibraryBackup] = []) {
        self.changed = changed; self.unchanged = unchanged; self.problems = problems; self.backups = backups
    }
}

public enum AgentLibraryError: String, Error, LocalizedError, Sendable {
    case invalidHome, unsafePath, symlinkLoop, unsupportedTarget, invalidDocument, invalidDefinition
    case unsupportedTransport, unsupportedConversion, staleRevision, sameNameConflict, notFound
    case notOwnedProjection, projectionModified, backupMissing, invalidBackup, ioFailure, oversizedFile
    case missingCanonical, unsupportedTOML, ambiguousDefinition, invalidReceipt
    /// Claude Code held its configuration lock past the wait; nothing was written.
    case targetBusy
    /// A hook or managed block is still written into an agent; withdraw it first.
    case stillShared
    /// The confirmed plan no longer matches what would be written.
    case confirmationMismatch
    /// Block markers are broken, duplicated or nested; nothing is written.
    case corruptMarkers
    /// The file a definition renders to is larger than the Library reads
    /// back (`AgentLibraryFiles.maximumResourceBytes`); nothing is written.
    case renderedTooLarge
    /// The definition's headers or environment reference a variable in a way
    /// the target cannot read (it expands none, or not in that shape), or
    /// hold `${…}` text the target would expand; nothing is written.
    case unsupportedReference
    public var code: String { rawValue }
    public var errorDescription: String? { code }
}
