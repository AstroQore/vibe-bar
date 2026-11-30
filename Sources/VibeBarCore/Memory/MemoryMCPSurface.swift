import Foundation

/// What the memory tools may do right now.
public enum MemoryMCPAvailability: Sendable {
    case ready(MemoryEngine, MemoryMCPPolicy)
    /// A vault is bound in the settings and its engine is not ready yet
    /// (launch, rebind): tools refuse with the string, but `initialize`
    /// still carries the memory instructions.
    case opening(String)
    /// No usable vault; the string is shown to the agent as is.
    case unavailable(String)
}

public struct MemoryMCPPolicy: Sendable, Equatable {
    public var allowWriteTools: Bool

    public init(allowWriteTools: Bool) {
        self.allowWriteTools = allowWriteTools
    }
}

/// The `memory.*` tools (`docs/memory-engine.md` § 8), kept apart from
/// `MCPToolCatalog` so the session/quota surface and this one can change
/// independently. `MCPServer` asks this type for its tools, routes
/// `memory.*` calls here, and appends `instructions` when a vault is bound.
///
/// Answers are compact text by default and `format: "json"` on request. A
/// call while no vault is bound is a clear tool error, not a stack trace;
/// write tools are always listed (like `skills.install`) and refuse while
/// their setting is off.
public final class MemoryMCPSurface: @unchecked Sendable {
    private let availability: @Sendable () async -> MemoryMCPAvailability

    public init(availability: @escaping @Sendable () async -> MemoryMCPAvailability) {
        self.availability = availability
    }

    public static let toolNames: Set<String> = Set(tools.map(\.name))
    public static let writeToolNames: Set<String> = ["memory.save", "memory.verify", "memory.supersede", "memory.forget", "memory.rehome"]

    public static func handles(_ name: String) -> Bool { toolNames.contains(name) }

    /// § 8's closing paragraph, sent only while a vault is bound.
    public static let instructions = """
        Shared memory: call memory.context once when you start a task (pass cwd and the task). \
        Call memory.search before asking the user something they may have told an agent before. \
        Call memory.save when you learn something that will matter in a later session; never save secrets. \
        If a memory write is refused, incomplete or fails, tell the user what was not saved and why; never let it pass silently.
        """

    public func instructions() async -> String? {
        switch await availability() {
        case .ready, .opening: return Self.instructions
        case .unavailable: return nil
        }
    }

    // MARK: Tools

    private static var format: MCPJSON {
        MCPToolCatalog.string("Answer shape: 'text' (default, compact) or 'json'.", enumValues: ["text", "json"])
    }

    private static var maxChars: MCPJSON {
        MCPToolCatalog.integer("Character budget for the answer. Results are never cut mid-chunk.", minimum: 200, maximum: 40_000)
    }

    private static var scope: MCPJSON {
        MCPToolCatalog.string("A segregated domain such as 'company' to search only it, '-company' to leave it out, or a note scope ('global', 'project:<slug>').")
    }

    private static var evidence: MCPJSON {
        .object([
            "type": .string("array"),
            "description": .string("Session refs, commands, paths or URLs that support the text."),
            "items": .object(["type": .string("string")])
        ])
    }

    public static let context = MCPTool(
        name: "memory.context",
        title: "Memory brief for a task",
        description: """
            Call once at the start of a task. Returns the user's standing preferences, the project hub's \
            state for 'cwd', open workstreams, and the notes most relevant to 'task', within 'maxChars' \
            (default 3000). Each item carries a trust tag, its id and an obsidian:// link.
            """,
        inputSchema: MCPToolCatalog.object(properties: [
            "cwd": MCPToolCatalog.string("Absolute working directory; selects the project hub."),
            "task": MCPToolCatalog.string("What you are about to do, in a sentence."),
            "maxChars": maxChars,
            "format": format
        ])
    )

    public static let search = MCPTool(
        name: "memory.search",
        title: "Search shared memory",
        description: """
            Search the shared memory vault before asking the user something they may have said before. \
            Substring match (CJK safe); queries under 3 characters match titles and tags only. Returns \
            ranked chunks with id, title, trust tag (prefixed with the domain for segregated notes, \
            e.g. [company · …]) and an obsidian:// link. Cold folders need 'includeCold'.
            """,
        inputSchema: MCPToolCatalog.object(
            properties: [
                "query": MCPToolCatalog.string("Words to find."),
                "scope": scope,
                "kind": MCPToolCatalog.string("Note kind.", enumValues: MemoryNoteKind.allCases.map(\.rawValue)),
                "project": MCPToolCatalog.string("Project slug (the hub's name); keeps notes in or linking that project."),
                "includeCold": MCPToolCatalog.boolean("Also search cold folders (archive). Default false."),
                "limit": MCPToolCatalog.integer("Maximum results, 1–30. Default 10.", minimum: 1, maximum: 30),
                "maxChars": maxChars,
                "format": format
            ],
            required: ["query"]
        )
    )

    public static let read = MCPTool(
        name: "memory.read",
        title: "Read one memory note",
        description: """
            Read one note by the id a memory tool returned, or one section of it by heading. Long notes \
            are cut at 'maxChars' (default 12000) on a line boundary and say so.
            """,
        inputSchema: MCPToolCatalog.object(
            properties: [
                "id": MCPToolCatalog.string("Note id (or basename for a note without one)."),
                "section": MCPToolCatalog.string("Heading text of the section to return."),
                "maxChars": maxChars,
                "format": format
            ],
            required: ["id"]
        )
    )

    public static let review = MCPTool(
        name: "memory.review",
        title: "Memory review queue",
        description: """
            The maintenance queue: candidates, conflicts, stale volatile notes, oversized and non-conforming \
            notes, duplicate basenames and proposals. Cold folders (archive) are never reviewed. Read-only; \
            a closing 'Next' line per category says which write tool settles it.
            """,
        inputSchema: MCPToolCatalog.object(properties: [
            "limit": MCPToolCatalog.integer("Maximum entries, 1–200. Default 50.", minimum: 1, maximum: 200),
            "scope": scope,
            "format": format
        ])
    )

    public static let save = MCPTool(
        name: "memory.save",
        title: "Remember something",
        description: """
            Save one fact, decision, runbook or preference that will matter in a later session. Vibe Bar \
            refuses secrets, merges a fact it already has, and links updates; the answer says what it \
            did. Claiming source 'verified' or 'user-stated' needs evidence. kind 'hub' with 'project' \
            creates hubs/<slug>.md ('text' is its lead paragraph; refused if the name exists); add \
            replaceLead to rewrite an existing hub's lead instead, the old lead kept under ## History. \
            Needs the memory write setting in Vibe Bar.
            """,
        inputSchema: MCPToolCatalog.object(
            properties: [
                "text": MCPToolCatalog.string("The one thing to remember, self-contained."),
                "title": MCPToolCatalog.string("One-line title. Derived from the text when omitted."),
                "kind": MCPToolCatalog.string("Default 'fact'. 'hub' creates a project's entry page and needs 'project'.", enumValues: MemoryNoteKind.allCases.map(\.rawValue)),
                "project": MCPToolCatalog.string("Project slug; the note gets scope project:<slug>. Required for kind 'hub' (the hub's file name)."),
                "evidence": evidence,
                "source": MCPToolCatalog.string("Default 'unverified'.", enumValues: MemorySource.allCases.map(\.rawValue)),
                "why": MCPToolCatalog.string("Why this matters later."),
                "scope": MCPToolCatalog.string("A segregated domain ('company') or a note scope ('global', 'project:<slug>'). Default: from cwd."),
                "cwd": MCPToolCatalog.string("Your working directory; picks the project and its domain."),
                "replaceLead": MCPToolCatalog.boolean("With kind 'hub': replace the lead paragraph (between title and state block) of the existing hub 'project'."),
                "format": format
            ],
            required: ["text"]
        )
    )

    public static let verify = MCPTool(
        name: "memory.verify",
        title: "Mark a memory verified",
        description: """
            You re-checked a note against reality and it holds: sets 'verified' to today and source to \
            'verified', adding any evidence. A candidate with evidence is promoted to active, first marking \
            any still-active note it replaces superseded. 'volatility' resets that key; lowering it (e.g. \
            'stable' for a record of what happened) needs evidence on the call. The answer says what changed. \
            Needs the memory write setting.
            """,
        inputSchema: MCPToolCatalog.object(
            properties: [
                "id": MCPToolCatalog.string("Note id."),
                "evidence": evidence,
                "volatility": MCPToolCatalog.string("New volatility; lowering it needs evidence.", enumValues: MemoryVolatility.allCases.map(\.rawValue)),
                "format": format
            ],
            required: ["id"]
        )
    )

    public static let supersede = MCPTool(
        name: "memory.supersede",
        title: "Correct a memory",
        description: """
            Notes are no longer true or say one thing several times: writes the replacement as one new note \
            and links them. Pass 'id', or 'ids' to merge several notes of one domain into it; each old note \
            stays, marked superseded. If a step fails the answer says what is on disk and memory.verify on \
            the replacement finishes it. Needs the memory write setting.
            """,
        inputSchema: MCPToolCatalog.object(
            properties: [
                "id": MCPToolCatalog.string("Id of the note being replaced."),
                "ids": .object([
                    "type": .string("array"),
                    "description": .string("Ids of several notes being replaced by this one (with or instead of 'id')."),
                    "items": .object(["type": .string("string")])
                ]),
                "text": MCPToolCatalog.string("The corrected statement."),
                "evidence": evidence,
                "why": MCPToolCatalog.string("What changed."),
                "format": format
            ],
            required: ["text", "why"]
        )
    )

    public static let forget = MCPTool(
        name: "memory.forget",
        title: "Forget a memory",
        description: """
            Archive a note that should no longer surface. Its status becomes archived and 'why' is kept as \
            archived_reason; 'mergedInto' records the current note its content moved to. Nothing is deleted. \
            Needs the memory write setting.
            """,
        inputSchema: MCPToolCatalog.object(
            properties: [
                "id": MCPToolCatalog.string("Note id."),
                "why": MCPToolCatalog.string("Why it should be forgotten; kept on the note."),
                "mergedInto": MCPToolCatalog.string("Id of the current note (same domain) that now holds its content."),
                "format": format
            ],
            required: ["id", "why"]
        )
    )

    public static let rehome = MCPTool(
        name: "memory.rehome",
        title: "Move a memory to another hub",
        description: """
            File a note under another existing hub: sets its scope to that hub's and its entities to link \
            [[project]] instead of the old scope's hub. Only those front-matter keys change; the body and \
            file stay. The hub must be current and in the note's domain. Needs the memory write setting.
            """,
        inputSchema: MCPToolCatalog.object(
            properties: [
                "id": MCPToolCatalog.string("Note id."),
                "project": MCPToolCatalog.string("Slug of the hub to file it under (the hub's file name)."),
                "format": format
            ],
            required: ["id", "project"]
        )
    )

    public static let tools: [MCPTool] = [context, search, read, review, save, verify, supersede, forget, rehome]

    // MARK: Calls

    /// Routes one `tools/call`. Argument errors throw `MCPRPCError`, as for
    /// every other tool; everything else is a tool result.
    public func call(name: String, rawArguments: MCPJSON?, clientName: String?) async throws -> MCPJSON {
        guard let tool = Self.tools.first(where: { $0.name == name }) else {
            throw MCPRPCError.invalidParams("Unknown tool '\(name)'.")
        }
        let arguments = try MCPArguments(tool: tool, raw: rawArguments)
        let json = try arguments.optionalEnum("format", MemoryAnswerFormat.self) == .json
        let engine: MemoryEngine
        let policy: MemoryMCPPolicy
        switch await availability() {
        case let .unavailable(reason), let .opening(reason):
            return Self.error("Shared memory is unavailable: \(reason)")
        case let .ready(readyEngine, readyPolicy):
            engine = readyEngine
            policy = readyPolicy
        }
        if Self.writeToolNames.contains(name), !policy.allowWriteTools {
            return Self.error(
                "Memory write tools are off. The user can turn on 'Allow agents to write memory' in Vibe Bar → Settings → MCP."
            )
        }
        let author = clientName.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 } ?? "unknown"

        switch name {
        case "memory.context":
            let result = await engine.context(
                cwd: try arguments.optionalString("cwd"),
                task: try arguments.optionalString("task"),
                maxChars: try arguments.optionalInt("maxChars", minimum: 200, maximum: 40_000) ?? 3_000
            )
            return try Self.answer(result, json: json, text: MemoryFormatting.text(result))
        case "memory.search":
            let query = try arguments.requiredString("query")
            guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw MCPRPCError.invalidParams("'query' must not be blank.")
            }
            let scopeArg = try arguments.optionalString("scope")
            let result = await engine.search(MemorySearchRequest(
                query: query,
                scope: scopeArg,
                kind: try arguments.optionalEnum("kind", MemoryNoteKind.self),
                project: try arguments.optionalString("project"),
                includeCold: try arguments.optionalBool("includeCold") ?? false,
                limit: try arguments.optionalInt("limit", minimum: 1, maximum: 30) ?? MemorySearchRequest.defaultLimit,
                maxChars: try arguments.optionalInt("maxChars", minimum: 200, maximum: 40_000) ?? MemorySearchRequest.defaultMaxChars
            ))
            return try Self.answer(result, json: json, text: MemoryFormatting.text(result))
        case "memory.read":
            let id = try arguments.requiredString("id")
            guard let result = await engine.read(
                handle: id,
                section: try arguments.optionalString("section"),
                maxChars: try arguments.optionalInt("maxChars", minimum: 200, maximum: 40_000) ?? MemoryEngine.defaultReadMaxChars
            ) else {
                return Self.error("No note with id '\(id)'. Use an id exactly as memory.search returned it.")
            }
            return try Self.answer(result, json: json, text: MemoryFormatting.text(result))
        case "memory.review":
            let result = await engine.review(
                limit: try arguments.optionalInt("limit", minimum: 1, maximum: 200) ?? 50,
                scope: try arguments.optionalString("scope")
            )
            return try Self.answer(result, json: json, text: MemoryFormatting.text(result))
        case "memory.save":
            let evidence = try arguments.optionalStringList("evidence") ?? []
            let result = await engine.save(MemorySaveRequest(
                text: try arguments.requiredString("text"),
                title: try arguments.optionalString("title"),
                kind: try arguments.optionalEnum("kind", MemoryNoteKind.self),
                project: try arguments.optionalString("project"),
                evidence: evidence,
                source: try arguments.optionalEnum("source", MemorySource.self),
                why: try arguments.optionalString("why"),
                scope: try arguments.optionalString("scope"),
                cwd: try arguments.optionalString("cwd"),
                author: author,
                replaceLead: try arguments.optionalBool("replaceLead") ?? false
            ))
            return try Self.write(result, json: json)
        case "memory.verify":
            let result = await engine.verify(
                handle: try arguments.requiredString("id"),
                evidence: try arguments.optionalStringList("evidence") ?? [],
                volatility: try arguments.optionalEnum("volatility", MemoryVolatility.self)
            )
            return try Self.write(result, json: json)
        case "memory.supersede":
            let handles = (try arguments.optionalString("id")).map { [$0] } ?? []
            let more = try arguments.optionalStringList("ids") ?? []
            guard !(handles + more).isEmpty else {
                throw MCPRPCError.invalidParams("Pass 'id' (the note being replaced) or 'ids' (several).")
            }
            let result = await engine.supersede(
                handles: handles + more,
                text: try arguments.requiredString("text"),
                evidence: try arguments.optionalStringList("evidence") ?? [],
                why: try arguments.requiredString("why"),
                author: author
            )
            return try Self.write(result, json: json)
        case "memory.forget":
            let result = await engine.forget(
                handle: try arguments.requiredString("id"),
                why: try arguments.requiredString("why"),
                mergedInto: try arguments.optionalString("mergedInto")
            )
            return try Self.write(result, json: json)
        case "memory.rehome":
            let result = await engine.rehome(
                handle: try arguments.requiredString("id"),
                project: try arguments.requiredString("project")
            )
            return try Self.write(result, json: json)
        default:
            throw MCPRPCError.invalidParams("Unknown tool '\(name)'.")
        }
    }

    // MARK: Result shaping

    static func answer<T: Encodable>(_ value: T, json: Bool, text: String) throws -> MCPJSON {
        if json {
            return .object([
                "content": .array([.object(["type": .string("text"), "text": .string(try MCPJSON.prettyText(value))])]),
                "structuredContent": try MCPJSON.encoding(value),
                "isError": .bool(false)
            ])
        }
        return .object([
            "content": .array([.object(["type": .string("text"), "text": .string(text)])]),
            "isError": .bool(false)
        ])
    }

    static func write(_ result: MemoryWriteResult, json: Bool) throws -> MCPJSON {
        guard result.action != .refused else { return error(result.message) }
        return try answer(result, json: json, text: MemoryFormatting.text(result))
    }

    static func error(_ message: String) -> MCPJSON {
        .object([
            "content": .array([.object(["type": .string("text"), "text": .string(message)])]),
            "isError": .bool(true)
        ])
    }
}

enum MemoryAnswerFormat: String, CaseIterable {
    case text, json
}

/// The MCP client names seen in `initialize`, for a note's `author`.
///
/// The socket transport hands every connection's lines to one shared
/// `MCPServer` without saying which connection a line came from, so a
/// `tools/call` cannot be tied to its own `initialize`. Rather than guess,
/// the name is used only while exactly one distinct client name has
/// connected since launch; otherwise `author` is `unknown`.
struct MemoryMCPClientNames {
    private var names: Set<String> = []

    mutating func record(_ raw: String) {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        names.insert(String(name.prefix(80)))
    }

    var unambiguousName: String? { names.count == 1 ? names.first : nil }
}
