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
    public static let writeToolNames: Set<String> = [
        "memory.save", "memory.verify", "memory.supersede", "memory.forget", "memory.rehome", "memory.tag"
    ]

    public static func handles(_ name: String) -> Bool { toolNames.contains(name) }

    /// § 8's closing paragraph, sent only while a vault is bound.
    public static let instructions = """
        Shared memory: call memory.context once when you start a task (pass cwd and a short task phrase with its key nouns). \
        Call memory.search with the user's name for the object and an action or symptom. Retry with different words on weak or truncated results. \
        Search before asking the user something they may have told an agent before, \
        when the work turns to a tool, service, model, host or person the opening brief did not cover, \
        and before you tell the user that something does not exist or cannot be done; \
        it searches every project unless you pass one, and each result lists the terms it 'matched', so drop weak hits. \
        Call memory.save in the same turn when the user states a lasting preference or fact. Also save what you learn if it will matter in a later session. Never save secrets. \
        Use memory.correction for task-only corrections and reassess them in memory.wrapup. \
        On resuming from a compacted summary, first call memory.context again to recover task state and recent corrections. Use memory.wrapup to check remaining points at task close. \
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

    private static var contextMaxChars: MCPJSON {
        MCPToolCatalog.integer(
            "Omit it: the default (\(MemoryEngine.contextDefaultMaxChars)) is sized for a start-of-task brief. "
                + "Values below \(MemoryEngine.contextMinimumMaxChars) are raised to it.",
            minimum: 200, maximum: 40_000
        )
    }

    private static var scope: MCPJSON {
        MCPToolCatalog.string("A segregated domain such as 'company' to search only it, '-company' to leave it out, or a note scope ('global', 'project:<slug>').")
    }

    private static func stringArray(_ description: String) -> MCPJSON {
        .object([
            "type": .string("array"),
            "description": .string(description),
            "items": .object(["type": .string("string")])
        ])
    }

    private static var searchScope: MCPJSON {
        MCPToolCatalog.string("Segregated domains (e.g. 'company') are left out unless this names one: 'company' searches only it. "
            + "Or a note scope ('global', 'project:<slug>'). Use a domain only for that domain's tasks.")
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
            Call at task start and first after a compacted summary. \
            Returns standing preferences, project state, open workstreams, entry pages, local skills and up to 6 task notes with trust tags, IDs and matches. \
            Recent corrections on this connection can come from earlier conversations in the same client. \
            Ignore unrelated corrections. Use memory.correction with withdraw for outdated entries. \
            Omit maxChars. If the task section is empty, use memory.search with 2–4 specific keywords.
            """,
        inputSchema: MCPToolCatalog.object(properties: [
            "cwd": MCPToolCatalog.string("Absolute working directory; selects the project hub."),
            "task": MCPToolCatalog.string("What you are about to do: a short phrase with the key nouns (names, components, error words), any language."),
            "maxChars": contextMaxChars,
            "format": format
        ])
    )

    public static let search = MCPTool(
        name: "memory.search",
        title: "Search shared memory",
        description: """
            Search shared memory with the user's name for the object and its action or symptom. \
            Use their words instead of code identifiers. If the first hit is irrelevant or truncated, retry with different words. \
            Keep maxChars and limit at their defaults. Start with ranked titles and matched words, then read excerpts or open an id.
            """,
        inputSchema: MCPToolCatalog.object(
            properties: [
                "query": MCPToolCatalog.string("Words to find."),
                "scope": searchScope,
                "kind": MCPToolCatalog.string("Note kind.", enumValues: MemoryNoteKind.allCases.map(\.rawValue)),
                "project": MCPToolCatalog.string("Project slug (the hub's name); keeps notes in or linking that project."),
                "includeCold": MCPToolCatalog.boolean("true: also search cold folders (archive), ranked by score. false: no archive fallback. Omitted: archive notes only when warm results are few."),
                "limit": MCPToolCatalog.integer("Maximum results, 1–30. Default 10.", minimum: 1, maximum: 30),
                "maxChars": MCPToolCatalog.integer(
                    "Budget for the ranked list and excerpts, default 4000. Leave it at the default.",
                    minimum: 200, maximum: 40_000
                ),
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
            are cut at 'maxChars' (default 12000) on a line boundary and say so. \
            For a segregated note, pass its domain in 'scope'.
            """,
        inputSchema: MCPToolCatalog.object(
            properties: [
                "id": MCPToolCatalog.string("Note id (or basename for a note without one)."),
                "scope": searchScope,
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
            notes, duplicate basenames, proposals, and weakly-linked notes (global, no tags, entities or \
            aliases, which recall finds only by their body), recent zero/weak searches, and important notes missing aliases. \
            Pass the domain in 'scope' to review its queries. Cold folders (archive) are never reviewed. \
            Read-only; a closing 'Next' line per category says which write tool settles it.
            """,
        inputSchema: MCPToolCatalog.object(properties: [
            "limit": MCPToolCatalog.integer("Maximum entries, 1–200. Default 50.", minimum: 1, maximum: 200),
            "scope": scope,
            "format": format
        ])
    )

    public static let correction = MCPTool(
        name: "memory.correction",
        title: "Record a task correction",
        description: """
            Call memory.save in the same turn when the user states a lasting preference or fact. \
            Use memory.correction for task-only corrections and reassess them in memory.wrapup. \
            Corrections stay local to this connection and the cwd domain. \
            Pass text to record, text and replaces to update, or withdraw alone to remove. Works with vault writes off.
            """,
        inputSchema: MCPToolCatalog.object(properties: [
            "text": .object([
                "type": .string("string"), "minLength": .int(1), "maxLength": .int(400),
                "description": .string("One or two sentences stating the correction and what it applies to. Omit with withdraw.")
            ]),
            "replaces": MCPToolCatalog.string("ID of the active correction this text replaces."),
            "withdraw": MCPToolCatalog.string("ID of the active correction the user withdrew."),
            "cwd": MCPToolCatalog.string("Working directory; selects the domain as in memory.context."),
            "format": format
        ])
    )

    public static let wrapup = MCPTool(
        name: "memory.wrapup",
        title: "Check memory points at task close",
        description: "Check each point for duplicates, conflicts, or credentials before saving. Provide cwd or project. Shows up to two related notes to compare and recent corrections still to review in the selected domain. Read-only, with suggested next calls.",
        inputSchema: MCPToolCatalog.object(properties: [
            "points": .object([
                "type": .string("array"), "minItems": .int(1), "maxItems": .int(12),
                "items": .object(["type": .string("string"), "minLength": .int(1), "maxLength": .int(400)])
            ]),
            "cwd": MCPToolCatalog.string("Working directory, used to resolve the project and its domain. Pass this or project."),
            "project": MCPToolCatalog.string("Project slug, as in memory.save. Pass this or cwd."),
            "scope": MCPToolCatalog.string("A segregated domain or note scope, as in memory.save."),
            "format": format
        ], required: ["points"])
    )

    public static let save = MCPTool(
        name: "memory.save",
        title: "Remember something",
        description: """
            Save one fact, decision, runbook or preference that will matter later. Refuses secrets, merges \
            a known fact, links updates; the answer says what it did. Source 'verified' or 'user-stated' \
            needs evidence. Give tags, entities (existing hub slugs) and aliases so recall finds it by name. \
            kind 'hub' with 'project' creates hubs/<slug>.md ('text' is its lead); replaceLead rewrites an \
            existing hub's lead, the old one kept under ## History. Needs the memory write setting.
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
                "correctionId": MCPToolCatalog.string("ID of the session correction this note records, if reworded. Use the correction’s domain."),
                "replaceLead": MCPToolCatalog.boolean("With kind 'hub': replace the lead paragraph (between title and state block) of the existing hub 'project'."),
                "tags": stringArray("Obsidian tags for the new note (up to 8; a leading # is dropped)."),
                "entities": stringArray("Slugs of existing hubs the note is about, in the note's domain (up to 8). An unknown hub refuses the call."),
                "aliases": stringArray("Other names for the note: another language, an abbreviation (up to 8)."),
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

    public static let tag = MCPTool(
        name: "memory.tag",
        title: "Tag a memory",
        description: """
            Add or remove a note's tags, entities (links to existing hubs in its domain) and aliases (other \
            names: another language, an abbreviation), so recall finds it by name. Only those front-matter \
            keys, 'evidence' when given, and 'updated' change; every other line stays byte for byte. Refused \
            for archived notes and cold folders; the scope's own hub link is moved with memory.rehome. Needs \
            the memory write setting.
            """,
        inputSchema: MCPToolCatalog.object(
            properties: [
                "id": MCPToolCatalog.string("Note id."),
                "addTags": stringArray("Tags to add."),
                "removeTags": stringArray("Tags to remove."),
                "addEntities": stringArray("Hub slugs to link (existing hubs in the note's domain)."),
                "removeEntities": stringArray("Hub slugs to unlink."),
                "addAliases": stringArray("Aliases to add."),
                "removeAliases": stringArray("Aliases to remove."),
                "evidence": stringArray("Why these names are right; appended alongside a change. Evidence alone is memory.verify's job."),
                "format": format
            ],
            required: ["id"]
        )
    )

    static let upfrontToolNames: Set<String> = ["memory.context", "memory.search", "memory.read"]

    public static let tools: [MCPTool] = [context, search, read, review, correction, wrapup, save, verify, supersede, forget, rehome, tag]

    // MARK: Calls

    /// Routes one `tools/call`. Argument errors throw `MCPRPCError`, as for
    /// every other tool; everything else is a tool result.
    public func call(
        name: String, rawArguments: MCPJSON?, clientName: String?, metadata: MCPJSON? = nil
    ) async throws -> MCPJSON {
        guard let tool = Self.tools.first(where: { $0.name == name }) else {
            throw MCPRPCError.invalidParams("Unknown tool '\(name)'.")
        }
        let arguments = try MCPArguments(tool: tool, raw: rawArguments)
        let json = try arguments.optionalEnum("format", MemoryAnswerFormat.self) == .json
        let session: MemoryCorrectionSession? = switch name {
        case "memory.context", "memory.correction", "memory.wrapup", "memory.save":
            MemoryCorrectionSession(metadata: metadata)
        default: nil
        }
        if name == "memory.correction", session == nil { return Self.error(Self.missingCorrectionSession) }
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
                maxChars: try arguments.optionalInt("maxChars", minimum: 200, maximum: 40_000) ?? MemoryEngine.contextDefaultMaxChars,
                queryClient: author, session: session
            )
            return try Self.answer(result, json: json, text: MemoryFormatting.text(result))
        case "memory.search":
            let query = try arguments.requiredString("query")
            guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw MCPRPCError.invalidParams("'query' must not be blank.")
            }
            let scopeArg = try arguments.optionalString("scope")
            // An explicit includeCold, true or false, is the caller's choice:
            // no archive fallback on top of it.
            let includeCold = try arguments.optionalBool("includeCold")
            let result = await engine.searchForTool(MemorySearchRequest(
                query: query,
                scope: scopeArg,
                kind: try arguments.optionalEnum("kind", MemoryNoteKind.self),
                project: try arguments.optionalString("project"),
                includeCold: includeCold ?? false,
                limit: try arguments.optionalInt("limit", minimum: 1, maximum: 30) ?? MemorySearchRequest.defaultLimit,
                maxChars: try arguments.optionalInt("maxChars", minimum: 200, maximum: 40_000) ?? MemorySearchRequest.defaultMaxChars,
                coldFallback: includeCold == nil,
                onlyNamedDomains: true
            ), client: author)
            return try Self.answer(result, json: json, text: MemoryFormatting.rankedSearchText(result))
        case "memory.read":
            let id = try arguments.requiredString("id")
            guard let result = await engine.readForTool(
                handle: id,
                scope: try arguments.optionalString("scope"),
                section: try arguments.optionalString("section"),
                maxChars: try arguments.optionalInt("maxChars", minimum: 200, maximum: 40_000) ?? MemoryEngine.defaultReadMaxChars
            ) else {
                return Self.error("No readable note with id '\(id)'. If it belongs to a segregated domain, name that domain in 'scope'.")
            }
            return try Self.answer(result, json: json, text: MemoryFormatting.text(result))
        case "memory.review":
            let result = await engine.review(
                limit: try arguments.optionalInt("limit", minimum: 1, maximum: 200) ?? 50,
                scope: try arguments.optionalString("scope"),
                includeWeaklyLinked: true,
                includeQueryMisses: true,
                includeMissingAliases: true
            )
            return try Self.answer(result, json: json, text: MemoryFormatting.text(result))
        case "memory.correction":
            guard let session else { return Self.error(Self.missingCorrectionSession) }
            return try await Self.recordCorrection(arguments, engine: engine, session: session, json: json)
        case "memory.wrapup":
            let rawPoints = arguments.present("points")?.arrayValue ?? []
            let points = rawPoints.compactMap(\.stringValue)
            guard (1...12).contains(rawPoints.count), points.count == rawPoints.count,
                  points.allSatisfy({ $0.count <= 400 && !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
            else { throw MCPRPCError.invalidParams("'points' must contain 1–12 non-blank strings of at most 400 characters.") }
            let cwd = try arguments.optionalString("cwd")
            let project = try arguments.optionalString("project")
            let scope = try arguments.optionalString("scope")
            guard [cwd, project].compactMap({ $0 }).contains(where: {
                !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }) else { throw MCPRPCError.invalidParams("Pass 'cwd' or 'project'.") }
            do {
                let result = try await engine.wrapup(
                    points: points.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) },
                    cwd: cwd, project: project, scope: scope, session: session
                )
                return try Self.answer(result, json: json, text: result.text)
            } catch let error as MemoryVaultWriteError {
                return Self.error(error.message)
            }
        case "memory.save":
            let evidence = try arguments.optionalStringList("evidence") ?? []
            let text = try arguments.requiredString("text")
            let cwd = try arguments.optionalString("cwd")
            let scope = try arguments.optionalString("scope")
            let correctionID = try Self.correctionID(arguments, key: "correctionId")
            if correctionID != nil, session == nil { return Self.error(Self.missingCorrectionSession) }
            var result = await engine.save(MemorySaveRequest(
                text: text,
                title: try arguments.optionalString("title"),
                kind: try arguments.optionalEnum("kind", MemoryNoteKind.self),
                project: try arguments.optionalString("project"),
                evidence: evidence,
                source: try arguments.optionalEnum("source", MemorySource.self),
                why: try arguments.optionalString("why"),
                scope: scope,
                cwd: cwd,
                author: author,
                replaceLead: try arguments.optionalBool("replaceLead") ?? false,
                tags: try arguments.optionalStringList("tags") ?? [],
                entities: try arguments.optionalStringList("entities") ?? [],
                aliases: try arguments.optionalStringList("aliases") ?? []
            ))
            if let session {
                let marked = await engine.markSavedCorrection(
                    session, cwd: cwd, scope: scope, text: text, id: correctionID, result: result
                )
                if correctionID != nil, !marked {
                    result.correctionNotice = "The session correction was not marked as saved. Check its ID, scope, working directory and the save result."
                }
            }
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
        case "memory.tag":
            let result = await engine.tag(MemoryTagRequest(
                handle: try arguments.requiredString("id"),
                addTags: try arguments.optionalStringList("addTags") ?? [],
                removeTags: try arguments.optionalStringList("removeTags") ?? [],
                addEntities: try arguments.optionalStringList("addEntities") ?? [],
                removeEntities: try arguments.optionalStringList("removeEntities") ?? [],
                addAliases: try arguments.optionalStringList("addAliases") ?? [],
                removeAliases: try arguments.optionalStringList("removeAliases") ?? [],
                evidence: try arguments.optionalStringList("evidence") ?? []
            ))
            return try Self.write(result, json: json)
        default:
            throw MCPRPCError.invalidParams("Unknown tool '\(name)'.")
        }
    }

    private static let missingCorrectionSession =
        "Session corrections require a session ID. Connect through Vibe Bar's MCP stdio bridge or use a client that sends threadId or sessionId in tools/call metadata. For a lasting preference or fact, call memory.save directly without correctionId."

    private static func correctionID(_ arguments: MCPArguments, key: String) throws -> UUID? {
        guard let raw = try arguments.optionalString(key) else { return nil }
        guard let id = UUID(uuidString: raw) else {
            throw MCPRPCError.invalidParams("'\(key)' must be a correction ID returned by memory.correction.")
        }
        return id
    }

    private static func recordCorrection(
        _ arguments: MCPArguments, engine: MemoryEngine, session: MemoryCorrectionSession, json: Bool
    ) async throws -> MCPJSON {
        let text = try arguments.optionalString("text")?.trimmingCharacters(in: .whitespacesAndNewlines)
        let replaces = try correctionID(arguments, key: "replaces")
        let withdraw = try correctionID(arguments, key: "withdraw")
        if withdraw != nil {
            guard text == nil, replaces == nil else {
                throw MCPRPCError.invalidParams("Pass 'withdraw' without 'text' or 'replaces'.")
            }
        } else {
            guard let text, (1...400).contains(text.count) else {
                throw MCPRPCError.invalidParams("'text' must contain 1–400 characters.")
            }
        }
        let cwd = try arguments.optionalString("cwd")
        do {
            let result = try await engine.recordCorrection(session, cwd: cwd, text: text, replaces: replaces, withdraw: withdraw)
            return try answer(result, json: json, text: result.text)
        } catch let error as MemoryVaultWriteError {
            return Self.error(error.message)
        } catch MemoryCorrectionStore.Failure.unknownCorrection {
            return Self.error("No active correction with that ID on this connection and domain.")
        } catch {
            return Self.error("The local session correction store could not save the change.")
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
